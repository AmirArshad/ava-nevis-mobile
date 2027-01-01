import AVCore
import AVEncoding
import Foundation
import Synchronization
import Testing
@testable import AVCapture
@testable import AVLibrary

// The real recorder, encoder and library together, on one set of folders. Only the
// microphone and the clock are made up.
//
// A crash is a copy of all folders taken at that moment: exactly what a killed
// process leaves, with nothing of the old objects in the way.

/// One set of folders with everything real on it.
private final class RealBench: Sendable {
    let root: URL
    let clock = ManualClock()
    let source = SyntheticAudioSource()
    let launches = Launches()

    init(copyOf other: URL? = nil) throws {
        root = scratchFolder.appendingPathComponent("real-pipeline-\(UUID().uuidString)")
        if let other {
            try FileManager.default.copyItem(at: other, to: root)
        } else {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    var directories: AppDirectories {
        AppDirectories(root: root.appendingPathComponent("AvaNevis"), exports: root.appendingPathComponent("Exports"))
    }

    func library(_ hooks: LibraryHooks = LibraryHooks()) -> FileRecordingLibrary {
        FileRecordingLibrary(directories: directories, hooks: hooks)
    }

    func recorder(
        _ library: any FinishedCaptureSink, source: (any AudioSource)? = nil, files: CaptureFileOperations = .live,
        clock: (any CaptureClock)? = nil, whileOthersLive: Bool = false, configure: (inout CaptureConfiguration) -> Void = { _ in },
        hook: (@Sendable (CaptureStep) async -> Void)? = nil
    ) -> CaptureRecorder {
        var configuration = CaptureConfiguration()
        configuration.tickInterval = 1_000_000_000
        configuration.pieceDuration = 1
        configure(&configuration)
        let source = source ?? self.source
        return launches.add(whileOthersLive: whileOthersLive) {
            CaptureRecorder(
                directories: directories, encoders: OpusFileEncoderFactory(), library: library, makeSource: { source },
                clock: clock ?? self.clock, storage: TestStorage(), configuration: configuration, files: files, hook: hook
            )
        }
    }

    func record(_ recorder: CaptureRecorder, seconds: TimeInterval) async {
        for _ in 0..<Int((seconds * 10).rounded()) {
            clock.advance(0.1)
            source.deliver(seconds: 0.1)
            await recorder.tick()
        }
        await recorder.settle()
    }

    /// Another recording, so that the library is not empty.
    @discardableResult
    func addEarlierRecording() async throws -> RecordingID {
        let source = SyntheticAudioSource()
        let recorder = recorder(library(), source: source)
        _ = try await recorder.start(RecordingOptions(audioOnly: true))
        clock.advance(1)
        source.deliver(seconds: 1)
        return try await recorder.stop().recordingID
    }

    func folder(_ id: CaptureSessionID) -> URL { directories.captures.appendingPathComponent("\(id).capture") }
    func exists(_ id: CaptureSessionID) -> Bool { FileManager.default.fileExists(atPath: folder(id).path) }
    func manifestURL(_ id: CaptureSessionID) -> URL { folder(id).appendingPathComponent("manifest.json") }
    /// Everything but the recorder's own lock file, which stays.
    func captures() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: directories.captures.path)) ?? []).filter { $0 != "recorder.lock" }
    }
    /// Every file below the app's folders that could hold sound, wherever it is.
    func soundFiles() -> [String] {
        let names = FileManager.default.enumerator(atPath: root.path)?.compactMap { $0 as? String } ?? []
        return names.filter { name in [".pcm", ".opus", ".wav", ".copying"].contains(where: name.contains) }
    }
    func libraryFiles() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: directories.recordings.path)) ?? []).sorted()
    }
    var audioCopies: [String] { libraryFiles().filter { $0.hasSuffix(".opus") } }
    var libraryFile: URL { directories.recordings.appendingPathComponent("meetings.json") }
}

private func decode(_ url: URL) throws -> [Int16] {
    let reader = try AudioFileDecoder().openReader(for: url)
    defer { reader.close() }
    var samples: [Int16] = []
    while case let block = try reader.read(maxFrames: 48_000), !block.isEmpty { samples += block }
    #expect(Int64(samples.count) == reader.frameCount)
    return samples
}

/// Every quarter of a second has to sound like the source at the same place. The
/// source never repeats itself exactly, but a tone nearly does, so the frame count
/// is checked by the caller.
private func sounds(_ samples: [Int16], like original: [Int16]) -> Bool {
    guard samples.count == original.count, !samples.isEmpty else { return false }
    let block = 12_000
    for start in stride(from: 0, to: samples.count, by: block) {
        var ab = 0.0, aa = 0.0, bb = 0.0
        for i in start..<min(start + block, samples.count) {
            let a = Double(samples[i]), b = Double(original[i])
            ab += a * b; aa += a * a; bb += b * b
        }
        // The swell passes through silence; only noise is left there.
        if bb / Double(block) < 1_000_000 { continue }
        if ab / (aa * bb).squareRoot() < 0.95 { return false }
    }
    return true
}

/// The library's audio of `id` is the source's first `seconds`, complete.
private func expectAudio(
    _ library: FileRecordingLibrary, _ id: RecordingID, seconds: TimeInterval, _ location: SourceLocation = #_sourceLocation
) async throws {
    let recording = try #require(await library.recording(id), sourceLocation: location)
    #expect(near(recording.duration, seconds), "\(recording.duration)", sourceLocation: location)
    let samples = try decode(await library.audioURL(for: id))
    #expect(samples.count == Int(PCMFormat.capture.frames(in: seconds)), sourceLocation: location)
    #expect(sounds(samples, like: pattern(seconds: seconds)), sourceLocation: location)
}

private func attempt<T: Sendable>(_ work: () async throws(RecorderError) -> T) async -> Result<T, RecorderError> {
    do { return .success(try await work()) } catch { return .failure(error) }
}

/// Copies the folders at each step of a run.
private final class Snapshots: @unchecked Sendable {
    private let lock = NSLock()
    private var taken: [(name: String, bench: RealBench)] = []
    let root: URL
    init(of root: URL) { self.root = root }
    var all: [(name: String, bench: RealBench)] { lock.withLock { taken } }
    func take(_ name: String) {
        do {
            let copy = try RealBench(copyOf: root)
            lock.withLock { taken.append((name, copy)) }
        } catch { Issue.record("No copy at \(name): \(error)") }
    }
}

@Suite(.timeLimit(.minutes(5))) struct RealPipelineTests {
    // MARK: The straight way

    @Test func aRecordingArrivesCompleteInTheLibrary() async throws {
        let bench = try RealBench()
        let library = bench.library()
        let recorder = bench.recorder(library)
        let request = TranscriptionRequest(engine: .parakeetV3, language: "de")
        let id = try await recorder.start(RecordingOptions(transcription: request))
        await bench.record(recorder, seconds: 4.3)
        await recorder.addMarker()
        let stopped = try await recorder.stop()

        #expect(stopped.endReason == .stopped)
        #expect(near(stopped.duration, 4.3))
        #expect(bench.captures().isEmpty)
        #expect(!bench.exists(id))
        let next = bench.library()
        #expect(try await next.recordings().map(\.id) == [stopped.recordingID])
        try await expectAudio(next, stopped.recordingID, seconds: 4.3)
        let recording = try #require(await next.recording(stopped.recordingID))
        #expect(recording.transcriptionRequest == request)
        #expect(recording.transcription == .pending)
        #expect(recording.endReason == .stopped)
        #expect(recording.markers.count == 1 && near(recording.markers.first, 4.3))
        #expect(recording.gaps.isEmpty)
        #expect(recording.inputName == "Synthetic Microphone")
    }

    @Test func audioOnlyIsSavedAndNotQueued() async throws {
        let bench = try RealBench()
        let recorder = bench.recorder(bench.library())
        _ = try await recorder.start(RecordingOptions(audioOnly: true, transcription: TranscriptionRequest(engine: .appleSpeech)))
        await bench.record(recorder, seconds: 1.5)
        let id = try await recorder.stop().recordingID
        let library = bench.library()
        let recording = try #require(await library.recording(id))
        #expect(recording.audioOnly)
        #expect(recording.transcription == .failed(code: TranscriptionStatus.audioOnlyCode, message: nil))
        #expect(recording.transcriptionRequest == TranscriptionRequest(engine: .appleSpeech))
        try await expectAudio(library, id, seconds: 1.5)
    }

    @Test func gapsArriveInTheLibrary() async throws {
        let bench = try RealBench()
        let recorder = bench.recorder(bench.library())
        _ = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 1)
        try await recorder.pause()
        bench.clock.advance(20)
        try await recorder.resume()
        await bench.record(recorder, seconds: 1)
        bench.source.send(.interruptionBegan)
        await recorder.settle()
        bench.clock.advance(40)
        bench.source.send(.interruptionEnded(shouldResume: true))
        await recorder.settle()
        await bench.record(recorder, seconds: 1)
        let id = try await recorder.stop().recordingID

        let library = bench.library()
        let gaps = try #require(await library.recording(id)).gaps
        #expect(gaps.map(\.reason) == [.userPause, .interruption])
        #expect(gaps.count == 2 && near(gaps[0].position, 1) && near(gaps[0].duration, 20))
        #expect(gaps.count == 2 && near(gaps[1].position, 2) && near(gaps[1].duration, 40))
        try await expectAudio(library, id, seconds: 3)
    }

    // MARK: Discard

    @Test func discardLeavesNothingAnywhere() async throws {
        let bench = try RealBench()
        let snapshots = Snapshots(of: bench.root)
        let recorder = bench.recorder(bench.library(), hook: { snapshots.take("\($0)") })
        let id = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 2)
        try await recorder.discard()
        #expect(!bench.exists(id))
        #expect(await recorder.recoverableCaptures().isEmpty)
        #expect(try await bench.library().recordings().isEmpty)
        #expect(bench.audioCopies.isEmpty)

        #expect(snapshots.all.map(\.name) == ["willMarkDiscarded", "markedDiscarded", "copyForgotten"])
        for (name, crashed) in snapshots.all where name != "willMarkDiscarded" {
            for _ in 0..<2 {
                let library = crashed.library()
                try await library.start()
                #expect(await crashed.recorder(library).recoverableCaptures().isEmpty)
                #expect(try await library.recordings().isEmpty)
            }
            #expect(crashed.captures().isEmpty)
        }
    }

    // MARK: Crashes

    /// Every step of the recorder and of the library during one Stop, each started
    /// again in both orders.
    @Test(arguments: [true, false]) func aCrashAtAnyStepOfSavingGivesExactlyOneRecording(otherRecordingsExist: Bool) async throws {
        let bench = try RealBench()
        if otherRecordingsExist { try await bench.addEarlierRecording() }
        let others = otherRecordingsExist ? 1 : 0
        let snapshots = Snapshots(of: bench.root)
        let library = bench.library(LibraryHooks(cut: { snapshots.take("library.\($0)") }))
        let recorder = bench.recorder(library, hook: { snapshots.take("\($0)") })
        let session = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 2.5)
        let id = try await recorder.stop().recordingID
        #expect(snapshots.all.map(\.name) == [
            "microphoneClosed", "lastAudioCommitted", "encoded", "markedEncoded",
            "library.commitStarted", "library.audioCopied", "library.audioInPlace", "library.noteWritten", "library.metadataSaved",
            "libraryCommitted", "markedSaved",
        ])

        // From here on the library has it, and nothing is offered.
        let savedAlready = ["library.metadataSaved", "libraryCommitted", "markedSaved"]
        for (name, snapshot) in snapshots.all {
            for libraryFirst in [true, false] {
                let crashed = try RealBench(copyOf: snapshot.root)
                let what = Comment(rawValue: "\(name), library first: \(libraryFirst)")
                let library = crashed.library()
                let recorder = crashed.recorder(library)
                if libraryFirst { try await library.start() }
                await recorder.housekeeping()
                let found = await recorder.recoverableCaptures()
                #expect(found.map(\.id) == (savedAlready.contains(name) ? [] : [session]), what)
                if savedAlready.contains(name) { #expect(crashed.captures().isEmpty, what) }
                for capture in found { _ = try await recorder.recover(capture.id) }
                try await library.start()

                // Once more, as at the launch after that.
                let again = crashed.library()
                try await again.start()
                let recordings = try await again.recordings()
                #expect(recordings.count == others + 1, what)
                #expect(crashed.captures().isEmpty, what)
                #expect(crashed.audioCopies.count == others + 1, what)
                #expect(crashed.libraryFiles().allSatisfy { !$0.hasPrefix(".") }, what)
                let saved = try #require(recordings.first { $0.id == id }, what)
                // Only before the last commit is anything still in memory.
                let seconds = name == "microphoneClosed" ? saved.duration : 2.5
                #expect(seconds >= 1.5, what)
                try await expectAudio(again, id, seconds: seconds)
            }
        }
    }

    /// The same for a crash while a recovery is running.
    @Test func aCrashAtAnyStepOfARecoveryGivesExactlyOneRecording() async throws {
        let bench = try RealBench()
        let start = Snapshots(of: bench.root)
        let first = bench.recorder(bench.library())
        let session = try await first.start(RecordingOptions())
        await bench.record(first, seconds: 2)
        start.take("recording")
        let seconds = try #require(await bench.recorder(bench.library()).recoverableCaptures().first).recoverableDuration

        let crashed = start.all[0].bench
        let snapshots = Snapshots(of: crashed.root)
        let library = crashed.library(LibraryHooks(cut: { snapshots.take("library.\($0)") }))
        _ = try await crashed.recorder(library, hook: { snapshots.take("\($0)") }).recover(session)
        #expect(snapshots.all.count == 9)
        for (name, again) in snapshots.all {
            let library = again.library()
            try await library.start()
            let recorder = again.recorder(library)
            for capture in await recorder.recoverableCaptures() { _ = try await recorder.recover(capture.id) }
            let recordings = try await library.recordings()
            #expect(recordings.count == 1, Comment(rawValue: name))
            #expect(recordings.first?.endReason == .recoveredAfterInterruption)
            try await expectAudio(library, try #require(recordings.first).id, seconds: seconds)
            #expect(again.captures().isEmpty)
        }
    }

    /// The commit was cut short and the user then discards the capture.
    @Test(arguments: [true, false]) func aDiscardAfterAnUnfinishedCommitNeverReappears(otherRecordingsExist: Bool) async throws {
        let bench = try RealBench()
        if otherRecordingsExist { try await bench.addEarlierRecording() }
        let others = otherRecordingsExist ? 1 : 0
        let snapshots = Snapshots(of: bench.root)
        let recorder = bench.recorder(bench.library(LibraryHooks(cut: { snapshots.take("\($0)") })))
        let session = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 1)
        _ = try await recorder.stop()
        for (name, crashed) in snapshots.all where name != "metadataSaved" {
            let library = crashed.library()
            let recorder = crashed.recorder(library)
            try await library.start()
            try await recorder.discardRecoverable(session)
            for _ in 0..<2 {
                let next = crashed.library()
                try await next.start()
                #expect(try await next.recordings().count == others, Comment(rawValue: name))
                #expect(await crashed.recorder(next).recoverableCaptures().isEmpty)
            }
        }
    }

    // MARK: The library's rule for copies without a capture

    /// The commit intent outlived the commit (its removal failed or did not reach
    /// the disk) and later the list is damaged or lost. The capture is long gone, so
    /// the copy in the library is the only one.
    @Test(arguments: ["damaged", "lost"]) func aSavedRecordingSurvivesALeftoverIntentAndALostList(_ list: String) async throws {
        let bench = try RealBench()
        let recordingsFolder = bench.directories.recordings
        // The folders could not be cleaned up with a protected file in them.
        defer { for name in bench.libraryFiles() { chflags(recordingsFolder.appendingPathComponent(name).path, 0) } }
        // Nothing can remove the intent while it is a file the system protects.
        let library = bench.library(LibraryHooks(cut: { step in
            guard step == .metadataSaved else { return }
            for name in try FileManager.default.contentsOfDirectory(atPath: recordingsFolder.path) where name.hasPrefix(CommitIntent.prefix) {
                #expect(chflags(recordingsFolder.appendingPathComponent(name).path, UInt32(UF_IMMUTABLE)) == 0)
            }
        }))
        let recorder = bench.recorder(library)
        let session = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 1)
        _ = try? await recorder.stop()
        // Without a protected intent the rest would show nothing.
        #expect(bench.libraryFiles().contains { $0.hasPrefix(CommitIntent.prefix) })
        for name in bench.libraryFiles() { #expect(chflags(recordingsFolder.appendingPathComponent(name).path, 0) == 0) }

        if list == "damaged" { try Data("[{".utf8).write(to: bench.libraryFile) } else { try FileManager.default.removeItem(at: bench.libraryFile) }
        try await bench.library().start()
        try await bench.addEarlierRecording()
        try await bench.library().start()
        try await bench.library().start()
        #expect(bench.audioCopies.count == 2 || bench.exists(session), "The only copy of the audio was removed.")

        // Whatever is offered then completes the library again.
        let again = bench.recorder(bench.library())
        for capture in await again.recoverableCaptures() { _ = try await again.recover(capture.id) }
        #expect(try await bench.library().recordings().count == 2)
    }

    /// The list is damaged while a recording runs. Stop saves the new one, the old
    /// bytes are kept, and the older audio is found again.
    @Test func aListDamagedWhileRecordingLosesNothing() async throws {
        let bench = try RealBench()
        let library = bench.library()
        let earlier = try await bench.addEarlierRecording()
        try await library.start()
        let recorder = bench.recorder(library)
        _ = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 1.2)
        let damage = Data("[{\"id\": ".utf8)
        try damage.write(to: bench.libraryFile)
        let id = try await recorder.stop().recordingID
        let backup = try #require(bench.libraryFiles().first { $0.hasPrefix("meetings.corrupt.") })
        #expect(try Data(contentsOf: bench.directories.recordings.appendingPathComponent(backup)) == damage)
        #expect(bench.captures().isEmpty)
        let next = bench.library()
        #expect(try await next.start().imported == [earlier])
        #expect(try await next.recordings().count == 2)
        try await expectAudio(next, id, seconds: 1.2)
        try await expectAudio(next, earlier, seconds: 1)
    }

    /// Playback or transcription has the audio open when the user deletes it.
    @Test func deletingWhileTheAudioIsOpen() async throws {
        let bench = try RealBench()
        let id = try await bench.addEarlierRecording()
        let library = bench.library()
        let reader = try AudioFileDecoder().openReader(for: await library.audioURL(for: id))
        defer { reader.close() }
        try await library.delete(id)
        #expect(try reader.read(maxFrames: 48_000).count > 0)
        #expect(bench.libraryFiles() == ["meetings.json"])
        #expect(try await bench.library().start().imported.isEmpty)
        #expect(try await bench.library().recordings().isEmpty)
    }

    // MARK: At the same time

    @Test func recoveryWhileRecordingAndTwice() async throws {
        let bench = try RealBench()
        let first = bench.recorder(bench.library())
        let old = try await first.start(RecordingOptions())
        await bench.record(first, seconds: 2)
        let taken = Snapshots(of: bench.root)
        taken.take("recording")
        let crashed = taken.all[0].bench

        let library = crashed.library()
        let recorder = crashed.recorder(library)
        let offered = try #require(await recorder.recoverableCaptures().first)
        // Nobody listens to the streams any more; the recording goes on.
        _ = await recorder.statusStream()
        let new = try await recorder.start(RecordingOptions())
        async let a = attempt { () async throws(RecorderError) in try await recorder.recover(old) }
        async let b = attempt { () async throws(RecorderError) in try await recorder.recover(old) }
        async let c = failure { () async throws(RecorderError) in try await recorder.discardRecoverable(old) }
        await crashed.record(recorder, seconds: 2)
        let results = await [a, b]
        let discarded = await c == nil
        // Both get the same recording when one comes after the other.
        let recovered = Set(results.compactMap { try? $0.get() })
        let stopped = try await recorder.stop()
        #expect(old != new)
        // Recover or Discard wins, never both.
        #expect(recovered.count == (discarded ? 0 : 1))
        #expect(try await library.recordings().count == 1 + recovered.count)
        #expect(crashed.captures().isEmpty)
        try await expectAudio(library, stopped.recordingID, seconds: 2)
        for one in recovered { try await expectAudio(library, one.recordingID, seconds: offered.recoverableDuration) }
    }

    @Test func twoRecordingsOfOneSecondBothStay() async throws {
        let bench = try RealBench()
        let library = bench.library()
        var ids: Set<RecordingID> = []
        for _ in 0..<2 {
            let source = SyntheticAudioSource()
            let recorder = bench.recorder(library, source: source)
            _ = try await recorder.start(RecordingOptions())
            bench.clock.advance(0.3)
            source.deliver(seconds: 0.3)
            ids.insert(try await recorder.stop().recordingID)
        }
        #expect(ids.count == 2)
        for id in ids { try await expectAudio(library, id, seconds: 0.3) }
    }

    // MARK: Captures that the library knows

    private func crashed(_ step: String, others: Bool = false) async throws -> (RealBench, CaptureSessionID, RecordingID) {
        let bench = try RealBench()
        if others { try await bench.addEarlierRecording() }
        let snapshots = Snapshots(of: bench.root)
        let library = bench.library(LibraryHooks(cut: { if "library.\($0)" == step { snapshots.take(step) } }))
        let recorder = bench.recorder(library, hook: { if "\($0)" == step { snapshots.take(step) } })
        let session = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 1)
        let id = try await recorder.stop().recordingID
        return (try #require(snapshots.all.first).bench, session, id)
    }

    /// Stop had saved the recording, but the recorder died before it knew. It is a
    /// saved recording like any other: the capture goes, and nothing the recorder does
    /// with it reaches the recording. Only the library deletes that.
    @Test(arguments: [true, false]) func discardingACaptureThatTheLibraryAlreadyHas(libraryFirst: Bool) async throws {
        let (crashed, session, id) = try await crashed("libraryCommitted")
        #expect(crashed.exists(session))
        let library = crashed.library()
        if libraryFirst { try await library.start() }
        let recorder = crashed.recorder(library)
        #expect(await recorder.recoverableCaptures().isEmpty)
        #expect(!crashed.exists(session))
        // Saying "discarded" would be untrue: the recording is in the library.
        #expect(await failure { () async throws(RecorderError) in try await recorder.discardRecoverable(session) } == .superseded)
        #expect(try await library.recordings().map(\.id) == [id])
        try await expectAudio(library, id, seconds: 1)
    }

    /// The copy in the library is whole and not listed yet, and neither the capture nor the
    /// list can be read, as before the first unlock. Delete must not take the copy along.
    @Test func whileNothingCanBeReadADeleteRemovesNothingInEitherPlace() async throws {
        let (crashed, session, _) = try await crashed("library.audioInPlace", others: true)
        let copies = crashed.libraryFiles()
        let pieces = try FileManager.default.contentsOfDirectory(atPath: crashed.folder(session).path).sorted()
        for url in [crashed.manifestURL(session), crashed.libraryFile] { chmod(url.path, 0) }
        let library = crashed.library()
        let recorder = crashed.recorder(library)
        let kept = await recorder.keptCaptures().captures
        #expect(kept.map(\.condition) == [.libraryUnavailable] && kept.map(\.deletion) == [.libraryUnavailable])
        guard case .saveFailed = await failure({ () async throws(RecorderError) in try await recorder.discardRecoverable(session) })
        else { Issue.record("discarded?"); return }
        #expect(crashed.libraryFiles() == copies)
        #expect(try FileManager.default.contentsOfDirectory(atPath: crashed.folder(session).path).sorted() == pieces)

        for url in [crashed.manifestURL(session), crashed.libraryFile] { chmod(url.path, 0o644) }
        #expect(await recorder.keptCaptures().captures.map(\.condition) == [.saveFailed])
        let id = try await recorder.recover(session).recordingID
        #expect(await recorder.keptCaptures() == KeptCaptures(settled: [SettledCapture(id: session, outcome: .saved(id))]))
        try await expectAudio(library, id, seconds: 1)
        #expect(await library.attention().items.isEmpty)
    }

    /// The same crash, but the user first deletes the recording in the library.
    @Test(arguments: [true, false]) func aDeletedRecordingIsNotOfferedAgain(relaunch: Bool) async throws {
        let (crashed, session, id) = try await crashed("libraryCommitted", others: true)
        var library = crashed.library()
        try await library.delete(id)
        #expect(crashed.exists(session))
        #expect(try await library.recordingID(forCapture: session) == .deleted)
        if relaunch {
            library = crashed.library()
            try await library.start()
        }
        let recorder = crashed.recorder(library)
        #expect(await failure { () async throws(RecorderError) in try await recorder.recover(session) } == .noAudio)
        #expect(await recorder.recoverableCaptures().isEmpty)
        #expect(await recorder.damagedCaptures().isEmpty)
        #expect(!crashed.exists(session))

        let next = crashed.library()
        #expect(try await next.start().imported.isEmpty)
        #expect(try await next.recordings().count == 1)
        try await next.deletePermanently(next.recentlyDeleted().map(\.id))
        #expect(crashed.soundFiles().count == 1)
        // The note about the deletion has done its work.
        #expect(crashed.libraryFiles().allSatisfy { !$0.hasPrefix(".") })
    }

    /// The recording is listed, but its audio is gone. The capture has the only copy
    /// and must not be cleaned up.
    @Test func aCaptureStaysWhenTheSavedAudioIsMissing() async throws {
        let (crashed, session, id) = try await crashed("libraryCommitted")
        for name in crashed.audioCopies { try FileManager.default.removeItem(at: crashed.directories.recordings.appendingPathComponent(name)) }
        let library = crashed.library()
        let recorder = crashed.recorder(library)
        #expect(await recorder.recoverableCaptures().map(\.id) == [session])
        #expect(try await recorder.recover(session).recordingID == id)
        try await expectAudio(library, id, seconds: 1)
    }

    /// Discarding after a commit that stopped half way.
    @Test(arguments: ["library.commitStarted", "library.audioCopied", "library.audioInPlace", "library.noteWritten"], [true, false])
    func aDiscardAlsoRemovesTheUnfinishedCopy(_ step: String, others: Bool) async throws {
        let (crashed, session, _) = try await crashed(step, others: others)
        let library = crashed.library()
        try await crashed.recorder(library).discardRecoverable(session)
        #expect(crashed.audioCopies.count == (others ? 1 : 0))
        #expect(crashed.soundFiles().count == (others ? 1 : 0))
        #expect(crashed.captures().isEmpty)
        let names = crashed.libraryFiles().filter { $0 != "meetings.json" }
        #expect(names.count == (others ? 2 : 0), "\(names)")
        #expect(try await crashed.library().start().imported.isEmpty)
        #expect(try await crashed.library().recordings().count == (others ? 1 : 0))
    }

    /// The marker is on disk, then the app dies. In both orders the library must not
    /// take the copy for a recording.
    @Test(arguments: [true, false]) func aDiscardCutShortNeverBecomesARecording(libraryFirst: Bool) async throws {
        let (crashed, session, _) = try await crashed("library.audioInPlace")
        let snapshots = Snapshots(of: crashed.root)
        try await crashed.recorder(crashed.library(), hook: { if $0 == .markedDiscarded { snapshots.take("marked") } }).discardRecoverable(session)
        let again = try #require(snapshots.all.first).bench
        #expect(again.exists(session) && again.audioCopies.count == 1)
        let library = again.library()
        if libraryFirst { #expect(try await library.start().imported.isEmpty) }
        await again.recorder(library).housekeeping()
        #expect(try await library.recordings().isEmpty)
        #expect(again.soundFiles().isEmpty)
        #expect(again.captures().isEmpty)
    }

    @Test func aLiveDiscardLeavesNoSoundAnywhere() async throws {
        let bench = try RealBench()
        let recorder = bench.recorder(bench.library())
        _ = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 2)
        #expect(!bench.soundFiles().isEmpty)
        try await recorder.discard()
        #expect(bench.soundFiles().isEmpty)
    }

    // MARK: One recorder

    @Test func aSecondRecorderLeavesARunningCaptureAlone() async throws {
        let bench = try RealBench()
        let library = bench.library()
        let running = bench.recorder(library)
        let session = try await running.start(RecordingOptions())
        await bench.record(running, seconds: 2)
        let second = bench.recorder(library, whileOthersLive: true)
        let offered = await second.recoverableCaptures()
        for capture in offered { _ = try? await second.recover(capture.id) }
        #expect(await second.damagedCaptures().isEmpty)
        await second.housekeeping()
        #expect(await failure { () async throws(RecorderError) in try await second.recover(session) } == .superseded)
        #expect(await failure { () async throws(RecorderError) in try await second.discardRecoverable(session) } == .superseded)
        guard case .startFailed = await failure({ () async throws(RecorderError) in try await second.start(RecordingOptions()) })
        else { Issue.record("started?"); return }
        #expect(bench.captures() == ["\(session).capture"])
        await bench.record(running, seconds: 2)
        let stopped = try? await running.stop()
        #expect(offered.isEmpty)
        let id = try #require(stopped).recordingID
        let duration = try await library.recording(id)?.duration
        #expect(near(duration, 4))

        // The first is gone: the second one may work now.
        running.simulateProcessDeath()
        _ = try await second.start(RecordingOptions())
        try await second.discard()
    }

    /// Also when the lock on the whole folder does not help, the capture's own does.
    @Test func aCaptureThatIsOpenElsewhereIsSkippedUntilItsProcessDies() async throws {
        let bench = try RealBench()
        let library = bench.library()
        let first = bench.recorder(library)
        let session = try await first.start(RecordingOptions())
        await bench.record(first, seconds: 2)
        first.simulateProcessDeath()

        let other = CaptureLocks()
        guard case .held = other.take(CaptureFolder(captures: bench.directories.captures, id: session, files: .live))
        else { Issue.record("not locked"); return }
        let recorder = bench.recorder(library)
        #expect(await recorder.recoverableCaptures().isEmpty)
        #expect(await recorder.damagedCaptures().isEmpty)
        #expect(await failure { () async throws(RecorderError) in try await recorder.recover(session) } == .superseded)
        #expect(await failure { () async throws(RecorderError) in try await recorder.discardRecoverable(session) } == .superseded)
        #expect(bench.exists(session))

        other.die()
        #expect(await recorder.recoverableCaptures().map(\.id) == [session])
        _ = try await recorder.recover(session)
        #expect(bench.captures().isEmpty)
    }

    @Test func capturesAreLeftOutOfBackups() async throws {
        let bench = try RealBench()
        let library = bench.library()
        try await library.setIncludedInDeviceBackup(true)
        func isExcluded() throws -> Bool? {
            try URL(fileURLWithPath: bench.directories.captures.path).resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
        }
        let recorder = bench.recorder(library)
        #expect(try isExcluded() == true)
        try FileManager.default.removeItem(at: bench.directories.captures)
        _ = try await recorder.start(RecordingOptions())
        #expect(try isExcluded() == true)
        try await recorder.discard()
    }
}

/// The real library behind failures that only show after its work was done.
private final class LateFailures: FinishedCaptureSink, @unchecked Sendable {
    let library: FileRecordingLibrary
    private let lock = NSLock()
    private var commitsToFail: Int, answersToFail: Int
    init(_ library: FileRecordingLibrary, commits: Int = 1, answers: Int) {
        self.library = library
        commitsToFail = commits
        answersToFail = answers
    }
    func commit(_ capture: FinishedCapture) async throws -> RecordingID {
        let id = try await library.commit(capture)
        if lock.withLock({ commitsToFail -= 1; return commitsToFail >= 0 }) { throw TestFailure() }
        return id
    }
    func recordingID(forCapture sessionID: CaptureSessionID) async throws -> CaptureSaveState {
        if lock.withLock({ answersToFail -= 1; return answersToFail >= 0 }) { throw TestFailure() }
        return try await library.recordingID(forCapture: sessionID)
    }
    func forgetUnfinishedCommit(of sessionID: CaptureSessionID) async throws {
        try await library.forgetUnfinishedCommit(of: sessionID)
    }
}

/// The seam between recorder and library, where one of them is wrong or cut short.
@Suite(.timeLimit(.minutes(5))) struct SaveSeamTests {
    /// A commit can fail after the new list is in place. Then the recording is saved,
    /// and "not saved" would be untrue.
    @Test func aCommitThatFailsAfterItSavedIsASuccess() async throws {
        let bench = try RealBench()
        let library = bench.library()
        let recorder = bench.recorder(LateFailures(library, answers: 0))
        _ = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 1)
        let stopped = try await recorder.stop()
        #expect(try await library.recordings().map(\.id) == [stopped.recordingID])
        #expect(bench.captures().isEmpty)
    }

    /// The library cannot be asked at Stop either, so Stop has to say "not saved".
    /// Whatever the user then does must end in a true answer.
    @Test(arguments: [true, false]) func afterAnUntoldSaveTheAnswersAreTrue(discard: Bool) async throws {
        let bench = try RealBench()
        let library = bench.library()
        let recorder = bench.recorder(LateFailures(library, answers: 1))
        let session = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 1)
        guard case .saveFailed = await failure({ () async throws(RecorderError) in try await recorder.stop() }) else { Issue.record("saved?"); return }
        let id = try #require(try await library.recordings().first).id
        if discard {
            // The recording stays, so this discard did not happen.
            #expect(await failure { () async throws(RecorderError) in try await recorder.discardRecoverable(session) } == .superseded)
        } else {
            let recovered = try await recorder.recover(session)
            #expect(recovered.recordingID == id && near(recovered.duration, 1) && recovered.endReason == .stopped)
        }
        #expect(try await library.recordings().map(\.id) == [id])
        #expect(bench.captures().isEmpty)
    }

    /// Two windows show the same offer: one recovers, then the other one acts.
    @Test func aDiscardAfterARecoveryDoesNotClaimToHaveDeleted() async throws {
        let bench = try RealBench()
        let first = bench.recorder(bench.library())
        let session = try await first.start(RecordingOptions())
        await bench.record(first, seconds: 1)
        let library = bench.library()
        let recorder = bench.recorder(library)
        let recovered = try await recorder.recover(session)
        #expect(await failure { () async throws(RecorderError) in try await recorder.discardRecoverable(session) } == .superseded)
        #expect(try await recorder.recover(session) == recovered)
        #expect(try await library.recordings().count == 1)
        // Once the user has deleted the recording there is nothing to show as saved.
        try await library.delete(recovered.recordingID)
        #expect(await failure { () async throws(RecorderError) in try await recorder.recover(session) } == .noAudio)
        #expect(try await library.recordings().isEmpty)
    }

    /// The library lists the recording, but part of its audio is gone. The capture
    /// holds the only whole copy.
    @Test(arguments: [true, false]) func aCaptureStaysWhenTheSavedAudioIsCutOff(libraryFirst: Bool) async throws {
        let bench = try RealBench()
        let snapshots = Snapshots(of: bench.root)
        let first = bench.recorder(bench.library(), hook: { if $0 == .libraryCommitted { snapshots.take("saved") } })
        let session = try await first.start(RecordingOptions())
        await bench.record(first, seconds: 2)
        let id = try await first.stop().recordingID
        let crashed = try #require(snapshots.all.first).bench
        let copy = crashed.directories.recordings.appendingPathComponent(try #require(crashed.audioCopies.first))
        #expect(truncate(copy.path, 5_000) == 0)

        let library = crashed.library()
        if libraryFirst { try await library.start() }
        let recorder = crashed.recorder(library)
        #expect(await recorder.recoverableCaptures().map(\.id) == [session])
        #expect(try await recorder.recover(session).recordingID == id)
        try await expectAudio(library, id, seconds: 2)
        #expect(crashed.captures().isEmpty)
    }

    /// The saved audio has its full length and is damaged. Only its bytes tell.
    @Test func aCaptureStaysWhenTheSavedAudioIsDamaged() async throws {
        let bench = try RealBench()
        let snapshots = Snapshots(of: bench.root)
        let first = bench.recorder(bench.library(), hook: { if $0 == .libraryCommitted { snapshots.take("saved") } })
        let session = try await first.start(RecordingOptions())
        await bench.record(first, seconds: 2)
        let id = try await first.stop().recordingID
        let crashed = try #require(snapshots.all.first).bench
        let copy = crashed.directories.recordings.appendingPathComponent(try #require(crashed.audioCopies.first))
        var data = try Data(contentsOf: copy)
        for index in data.count / 2 ..< data.count / 2 + 500 { data[index] ^= 0xFF }
        try data.write(to: copy)

        let library = crashed.library()
        let recorder = crashed.recorder(library)
        await recorder.housekeeping()
        #expect(crashed.exists(session))
        #expect(await recorder.recoverableCaptures().map(\.id) == [session])
        #expect(await recorder.keptCaptures().captures.map(\.repairs) == [id])
        #expect(try await recorder.recover(session).recordingID == id)
        try await expectAudio(library, id, seconds: 2)
        #expect(crashed.captures().isEmpty)
    }

    /// Part of the raw audio is gone, and the encoded file is damaged or cannot be opened. It
    /// still holds more: what is left of the raw audio must not take its place.
    @Test(arguments: ["whole", "damaged", "closed"]) func incompleteRawAudioDoesNotReplaceTheEncodedFile(_ how: String) async throws {
        let bench = try RealBench()
        let snapshots = Snapshots(of: bench.root)
        let first = bench.recorder(bench.library(), hook: { if $0 == .markedEncoded { snapshots.take("encoded") } })
        let session = try await first.start(RecordingOptions())
        await bench.record(first, seconds: 4)
        _ = try await first.stop()
        let crashed = try #require(snapshots.all.first).bench
        let encoded = crashed.folder(session).appendingPathComponent("recording.opus")
        // Two seconds are gone. The damage costs the file about one.
        for name in ["piece-000002.pcm", "piece-000003.pcm"] {
            try FileManager.default.removeItem(at: crashed.folder(session).appendingPathComponent(name))
        }
        var data = try Data(contentsOf: encoded)
        data[data.count / 2] ^= 1
        if how == "damaged" { try data.write(to: encoded) }
        if how == "closed" { chmod(encoded.path, 0) }

        let library = crashed.library()
        let recorder = crashed.recorder(library)
        #expect(await recorder.recoverableCaptures().map(\.id) == [session])
        if how == "closed" {
            guard case .saveFailed = await failure({ () async throws(RecorderError) in try await recorder.recover(session) }) else { Issue.record("saved?"); return }
            #expect(crashed.exists(session))
            chmod(encoded.path, 0o644)
        }
        let id = try await recorder.recover(session).recordingID
        #expect(near(try await library.recording(id)?.duration, 4))
        #expect(try Data(contentsOf: await library.audioURL(for: id)).count == data.count)
        #expect(crashed.captures().isEmpty)
    }

    /// The same when the capture has to be encoded again, which gives another size.
    @Test func cutOffAudioIsReplacedByANewEncoding() async throws {
        let bench = try RealBench()
        let snapshots = Snapshots(of: bench.root)
        let first = bench.recorder(bench.library(), hook: { if $0 == .libraryCommitted { snapshots.take("saved") } })
        let session = try await first.start(RecordingOptions())
        await bench.record(first, seconds: 2)
        let id = try await first.stop().recordingID
        let crashed = try #require(snapshots.all.first).bench
        let copy = crashed.directories.recordings.appendingPathComponent(try #require(crashed.audioCopies.first))
        #expect(truncate(copy.path, 5_000) == 0)
        #expect(truncate(crashed.folder(session).appendingPathComponent("recording.opus").path, 5_000) == 0)
        // Half the raw audio is gone too, so that the size is certainly another one.
        try FileManager.default.removeItem(at: crashed.folder(session).appendingPathComponent("piece-000002.pcm"))
        let library = crashed.library()
        let recorder = crashed.recorder(library)
        #expect(await recorder.recoverableCaptures().map(\.id) == [session])
        let recovered = try await recorder.recover(session)
        #expect(recovered.recordingID == id)
        #expect(crashed.captures().isEmpty)
        #expect(try await library.recordingID(forCapture: session) == .saved(id))
        #expect(try decode(await library.audioURL(for: id)).count == Int(PCMFormat.capture.frames(in: recovered.duration)))
    }

    /// A capture as a crash at `step` leaves it, after four seconds with a mark in the first and
    /// in the last one.
    private func crashed(at step: CaptureStep) async throws -> (RealBench, CaptureSessionID, RecordingID) {
        let bench = try RealBench()
        let snapshots = Snapshots(of: bench.root)
        let first = bench.recorder(bench.library(), hook: { if $0 == step { snapshots.take("crash") } })
        let session = try await first.start(RecordingOptions())
        // In short steps, so that a busy Mac does not put more audio into one piece.
        for step in 0..<20 {
            if step == 2 || step == 17 { await first.addMarker() }
            await bench.record(first, seconds: 0.2)
        }
        let id = try await first.stop().recordingID
        return (try #require(snapshots.all.first).bench, session, id)
    }

    private func audio(_ bench: RealBench) throws -> URL {
        bench.directories.recordings.appendingPathComponent(try #require(bench.audioCopies.first))
    }

    private func damage(_ file: URL, flipping bits: UInt8 = 0xFF) throws {
        var data = try Data(contentsOf: file)
        for index in data.count / 2 ..< data.count / 2 + 500 { data[index] ^= bits }
        try data.write(to: file)
    }

    private func pieces(_ bench: RealBench, _ session: CaptureSessionID) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(atPath: bench.folder(session).path).filter { $0.hasSuffix(".pcm") }.sorted()
            .map { bench.folder(session).appendingPathComponent($0) }
    }

    private func seconds(_ pieces: [URL]) throws -> TimeInterval {
        PCMFormat.capture.duration(ofFrames: Int64(try pieces.reduce(0) { try $0 + Data(contentsOf: $1).count } / PCMFormat.capture.bytesPerFrame))
    }

    /// A row from before the digest was noted.
    private func forgetDigest(_ bench: RealBench) throws {
        guard case .array(var rows) = try JSONValue.parse(Data(contentsOf: bench.libraryFile)).value, var row = rows[0].objectValue,
              var info = row["captureInfo"]?.objectValue else { throw TestFailure() }
        info["audioSha256"] = nil
        row["captureInfo"] = .object(info)
        rows[0] = .object(row)
        try JSONValue.array(rows).serialized().write(to: bench.libraryFile)
    }

    /// Marked saved, and the app died before the folder was gone. The mark says what was true
    /// then: the library is asked before the last other copy goes.
    @Test(arguments: ["whole", "damaged", "cut off", "gone"]) func theSavedMarkIsNotTakenAtItsWord(_ state: String) async throws {
        let (bench, session, id) = try await crashed(at: .markedSaved)
        #expect(try String(contentsOf: bench.manifestURL(session), encoding: .utf8).contains("\"state\" : \"saved\""))
        switch state {
        case "damaged": try damage(audio(bench))
        case "cut off": #expect(truncate(try audio(bench).path, 5_000) == 0)
        case "gone": try FileManager.default.removeItem(at: audio(bench))
        default: break
        }
        let library = bench.library()
        let recorder = bench.recorder(library)
        let kept = await recorder.keptCaptures().captures
        if state == "whole" {
            #expect(kept.isEmpty)
        } else {
            #expect(kept.map(\.id) == [session] && kept.map(\.repairs) == [id] && kept.map(\.canRecover) == [true])
            #expect(try await recorder.recover(session).recordingID == id)
        }
        #expect(bench.captures().isEmpty)
        #expect(try await library.recordings().count == 1)
        try await expectAudio(library, id, seconds: 4)
    }

    /// The clean-up had removed all audio already. What is left is no copy of anything.
    @Test func aMarkedCaptureWithoutAudioGoes() async throws {
        let (bench, session, _) = try await crashed(at: .markedSaved)
        for name in try FileManager.default.contentsOfDirectory(atPath: bench.folder(session).path) where name.hasSuffix(".pcm") || name.hasSuffix(".opus") {
            try FileManager.default.removeItem(at: bench.folder(session).appendingPathComponent(name))
        }
        try FileManager.default.removeItem(at: audio(bench))
        #expect(await bench.recorder(bench.library()).keptCaptures().captures.isEmpty)
        #expect(bench.captures().isEmpty)
    }

    @Test func aMarkedCaptureOfADeletedRecordingStaysDeleted() async throws {
        let (bench, _, id) = try await crashed(at: .markedSaved)
        let library = bench.library()
        try await library.delete(id)
        try await library.deletePermanently(library.recentlyDeleted().map(\.id))
        #expect(await bench.recorder(bench.library()).keptCaptures().captures.isEmpty)
        #expect(bench.captures().isEmpty && bench.soundFiles().isEmpty)
    }

    /// The new list has the audio again and does not know which capture it came from. That is no
    /// reason for a second recording of it, unless the audio is gone too.
    @Test(arguments: [true, false]) func aMarkedCaptureAfterTheListWasLost(hasAudio: Bool) async throws {
        let (bench, session, _) = try await crashed(at: .markedSaved)
        try FileManager.default.removeItem(at: bench.libraryFile)
        if !hasAudio { try FileManager.default.removeItem(at: audio(bench)) }
        let library = bench.library()
        let recorder = bench.recorder(library)
        #expect(await recorder.keptCaptures().captures.map(\.id) == (hasAudio ? [] : [session]))
        if !hasAudio { _ = try await recorder.recover(session) }
        #expect(bench.captures().isEmpty)
        let recordings = try await library.recordings()
        #expect(recordings.count == 1)
        try await expectAudio(library, try #require(recordings.first).id, seconds: 4)
    }

    /// The library's audio is damaged, and the capture has less or is damaged too. Neither is
    /// whole, so both stay and nobody is told that anything was repaired.
    @Test(arguments: ["less", "damaged"]) func neitherCopyIsWholeSoBothStay(_ rest: String) async throws {
        let (bench, session, _) = try await crashed(at: .libraryCommitted)
        let copy = try audio(bench)
        try damage(copy)
        let encoded = bench.folder(session).appendingPathComponent("recording.opus")
        if rest == "less" { #expect(truncate(encoded.path, 5_000) == 0) } else { try damage(encoded, flipping: 0x0F) }
        // Only the first and the last piece are left.
        for piece in try pieces(bench, session).dropFirst().dropLast() { try FileManager.default.removeItem(at: piece) }
        let left = try pieces(bench, session), length = try seconds(left)
        try #require(length < 2.9)
        let before = try Data(contentsOf: copy)
        for _ in 0..<2 {
            let recorder = bench.recorder(bench.library())
            #expect(await recorder.recoverableCaptures().map(\.id) == [session])
            guard case .saveFailed(let reason) = await failure({ () async throws(RecorderError) in try await recorder.recover(session) }) else { Issue.record("repaired?"); return }
            #expect(reason.text.contains("Both are kept."))
            #expect(try Data(contentsOf: copy) == before)
            #expect(try pieces(bench, session) == left)
            let out = bench.root.appendingPathComponent("out")
            do { #expect(near(try await recorder.exportRawAudio(of: session, to: out).duration, length)) } catch { Issue.record(error) }
        }
    }

    /// Shorter audio takes the place of audio that was cut off. The marks and gaps move with it.
    @Test func aShorterRepairChangesTheTimesOfTheRecording() async throws {
        let (bench, session, id) = try await crashed(at: .markedSaved)
        #expect(truncate(try audio(bench).path, 5_000) == 0)
        let all = try pieces(bench, session)
        let lost = try seconds([all[0]]), gap = try seconds([all[1]])
        try FileManager.default.removeItem(at: all[1])
        try FileManager.default.removeItem(at: bench.folder(session).appendingPathComponent("recording.opus"))
        let library = bench.library()
        let recorder = bench.recorder(library)
        try await library.rename(id, to: "Kept title")
        var changes = await library.changes().makeAsyncIterator()
        _ = await changes.next()
        let recovered = try await recorder.recover(session)
        #expect(recovered.recordingID == id && near(recovered.duration, 4 - gap))
        #expect(await changes.next() == .updated(id))
        let recording = try #require(await bench.library().recording(id))
        #expect(near(recording.duration, 4 - gap) && recording.title == "Kept title")
        #expect(recording.markers.count == 2 && near(recording.markers.first, 0.4) && near(recording.markers.last, 3.4 - gap), "\(recording.markers)")
        #expect(recording.gaps.count == 1 && near(recording.gaps.first?.position, lost) && near(recording.gaps.first?.duration, gap), "\(recording.gaps)")
        #expect(try decode(await library.audioURL(for: id)).count == Int(PCMFormat.capture.frames(in: recovered.duration)))
        #expect(bench.captures().isEmpty)
    }

    /// Part of the raw audio is gone. A damaged encoded file is saved only when more of it can be
    /// heard than what is left: zeros of the right size are no recording.
    @Test(arguments: [CaptureStep.markedEncoded, .markedSaved]) func aRuinedEncodedFileDoesNotCostTheRawAudio(_ step: CaptureStep) async throws {
        let (bench, session, _) = try await crashed(at: step)
        if step == .markedSaved { try FileManager.default.removeItem(at: audio(bench)) }
        let encoded = bench.folder(session).appendingPathComponent("recording.opus")
        try Data(count: Data(contentsOf: encoded).count).write(to: encoded)
        try FileManager.default.removeItem(at: pieces(bench, session)[1])
        let length = try seconds(pieces(bench, session))
        let library = bench.library()
        let recovered = try await bench.recorder(library).recover(session)
        #expect(near(recovered.duration, length))
        #expect(try decode(await library.audioURL(for: recovered.recordingID)).count == Int(PCMFormat.capture.frames(in: length)))
        #expect(bench.captures().isEmpty)
    }

    /// The library's audio is cut off, and the capture has a damaged file of the whole length.
    /// It is worth more, also at the second attempt after the list could not be written.
    @Test func aRepairWhoseListCouldNotBeWrittenCanBeTriedAgain() async throws {
        let (bench, session, id) = try await crashed(at: .markedSaved)
        #expect(truncate(try audio(bench).path, 5_000) == 0)
        try damage(bench.folder(session).appendingPathComponent("recording.opus"))
        let gone = try pieces(bench, session)
        for piece in gone.dropFirst() { try FileManager.default.removeItem(at: piece) }
        let isFull = Mutex(true)
        let library = bench.library(LibraryHooks(willWrite: { name in if name == "meetings.json", isFull.withLock({ $0 }) { throw POSIXError(.ENOSPC) } }))
        let recorder = bench.recorder(library)
        guard case .saveFailed = await failure({ () async throws(RecorderError) in try await recorder.recover(session) }) else { Issue.record("saved?"); return }
        #expect(bench.exists(session))
        isFull.withLock { $0 = false }
        #expect(try await recorder.recover(session).recordingID == id)
        #expect(bench.captures().isEmpty)
        #expect(try await library.recordingID(forCapture: session) == .saved(id))
    }

    /// The record is from before the digest was noted. The capture knows it.
    @Test(arguments: [CaptureStep.libraryCommitted, .markedSaved]) func theCaptureSpeaksForARecordWithoutADigest(_ step: CaptureStep) async throws {
        let (bench, session, id) = try await crashed(at: step)
        try forgetDigest(bench)
        try damage(audio(bench))
        let library = bench.library()
        let recorder = bench.recorder(library)
        #expect(await recorder.recoverableCaptures().map(\.id) == [session])
        #expect(try await recorder.recover(session).recordingID == id)
        try await expectAudio(library, id, seconds: 4)
    }

    /// The clean-up is cut short after it wrote the mark again. What was noted stays noted.
    @Test func aMarkWrittenAgainKeepsTheDigest() async throws {
        let (bench, session, _) = try await crashed(at: .libraryCommitted)
        var files = CaptureFileOperations.live
        files.remove = { _ in throw POSIXError(.EIO) }
        await bench.recorder(bench.library(), files: files).housekeeping()
        let text = try String(contentsOf: bench.manifestURL(session), encoding: .utf8)
        #expect(text.contains("\"state\" : \"saved\"") && text.contains("sha256"))
    }

    /// The app died after the commit and before the mark, and then the list was lost. Once found
    /// again, a recording that the user deletes stays deleted.
    @Test func aCaptureFindsItsRecordingInANewList() async throws {
        let (bench, session, _) = try await crashed(at: .libraryCommitted)
        try FileManager.default.removeItem(at: bench.libraryFile)
        let library = bench.library()
        var files = CaptureFileOperations.live
        files.remove = { _ in throw POSIXError(.EIO) }
        #expect(await bench.recorder(library, files: files).keptCaptures().captures.isEmpty)
        #expect(bench.exists(session))
        let id = try #require(await library.recordings().first).id
        #expect(try await library.recordings().count == 1)
        try await library.delete(id)
        try await library.deletePermanently(library.recentlyDeleted().map(\.id))
        #expect(await bench.recorder(bench.library()).keptCaptures().captures.isEmpty)
        #expect(bench.captures().isEmpty && bench.soundFiles().isEmpty)
    }

    /// Hours of audio are read when they are about to be saved, not for every list.
    @Test func aListReadsNoEncodedFile() async throws {
        let (bench, session, _) = try await crashed(at: .markedEncoded)
        let read = Mutex<[String]>([])
        var files = CaptureFileOperations.live
        files.digest = { url in
            read.withLock { $0.append(url.lastPathComponent) }
            return try DurableFile.sha256(of: url)
        }
        // The bytes changed and the size did not: only reading tells.
        try damage(bench.folder(session).appendingPathComponent("recording.opus"))
        let library = bench.library()
        let recorder = bench.recorder(library, files: files)
        #expect(await recorder.recoverableCaptures().map(\.id) == [session])
        #expect(await recorder.keptCaptures().captures.map(\.audioDuration).allSatisfy { near($0, 4) })
        #expect(read.withLock { $0 } == [])
        let id = try await recorder.recover(session).recordingID
        #expect(read.withLock { $0 } == ["recording.opus", "recording.opus"])
        try await expectAudio(library, id, seconds: 4)
    }

    /// In one process: saved, the folder could not be removed, then the copy is lost.
    @Test func aSavedCaptureIsOfferedAgainWhenItsCopyIsLost() async throws {
        let bench = try RealBench()
        let disk = TestDisk()
        var files = CaptureFileOperations.live
        files.remove = { url in try disk.operations.remove(url) }
        let library = bench.library()
        let recorder = bench.recorder(library, files: files)
        let session = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 1)
        disk.forbidRemoving(true)
        // Only the `encoded` marker is there, as when the disk was full.
        let encoded = bench.manifestURL(session)
        let id = try await recorder.stop().recordingID
        disk.forbidRemoving(false)
        var text = try String(contentsOf: encoded, encoding: .utf8)
        text = text.replacingOccurrences(of: "\"state\" : \"saved\"", with: "\"state\" : \"encoded\"")
        try Data(text.utf8).write(to: encoded)
        try FileManager.default.removeItem(at: await library.audioURL(for: id))
        #expect(await recorder.recoverableCaptures().map(\.id) == [session])
        #expect(try await recorder.recover(session).recordingID == id)
        try await expectAudio(library, id, seconds: 1)
    }

    /// Every step of a delete while a leftover capture is still there.
    @Test(arguments: [true, false]) func aCrashAtAnyStepOfADeleteLeavesAllOrNothing(others: Bool) async throws {
        let bench = try RealBench()
        if others { try await bench.addEarlierRecording() }
        let saved = Snapshots(of: bench.root)
        let first = bench.recorder(bench.library(), hook: { if $0 == .libraryCommitted { saved.take("saved") } })
        let session = try await first.start(RecordingOptions())
        await bench.record(first, seconds: 1)
        let id = try await first.stop().recordingID
        let start = try #require(saved.all.first).bench
        let snapshots = Snapshots(of: start.root)
        try await start.library(LibraryHooks(cut: { snapshots.take("\($0)") })).delete(id)
        #expect(snapshots.all.map(\.name) == [
            "deletionNoted", "entryWritten", "fileMoved(1)", "fileMoved(2)", "filesSetAside", "metadataSaved",
        ])
        for (name, snapshot) in snapshots.all {
            for libraryFirst in [true, false] {
                let crashed = try RealBench(copyOf: snapshot.root)
                let what = Comment(rawValue: "\(name), library first: \(libraryFirst)")
                let library = crashed.library()
                if libraryFirst { try await library.start() }
                let recorder = crashed.recorder(library)
                #expect(await recorder.recoverableCaptures().isEmpty, what)
                #expect(await recorder.damagedCaptures().isEmpty, what)
                #expect(crashed.captures().isEmpty, what)
                let isDeleted = name == "metadataSaved"
                for _ in 0..<2 {
                    let next = crashed.library()
                    #expect(try await next.start().imported.isEmpty, what)
                    #expect(try await next.recordings().contains { $0.id == id } == !isDeleted, what)
                    #expect(try await next.recordings().count == (others ? 1 : 0) + (isDeleted ? 0 : 1), what)
                    if !isDeleted { try await expectAudio(next, id, seconds: 1) }
                }
                #expect(!FileManager.default.fileExists(atPath: crashed.directories.recordings.appendingPathComponent(".deleted-captures.json").path), what)
                // Wherever it is and whatever it is called: there is one sound of it, and none
                // once Recently Deleted is empty.
                #expect(crashed.soundFiles().count == (others ? 1 : 0) + 1, what)
                let cleared = crashed.library()
                try await cleared.deletePermanently(cleared.recentlyDeleted().map(\.id))
                #expect(crashed.soundFiles().count == (others ? 1 : 0) + (isDeleted ? 0 : 1), what)
                _ = session
            }
        }
    }

    /// Every step of discarding a capture whose commit had stopped half way.
    @Test(arguments: [true, false]) func aCrashAtAnyStepOfADiscardNeverBringsItBack(others: Bool) async throws {
        let bench = try RealBench()
        if others { try await bench.addEarlierRecording() }
        let copied = Snapshots(of: bench.root)
        let first = bench.recorder(bench.library(LibraryHooks(cut: { if $0 == .noteWritten { copied.take("copied") } })))
        let session = try await first.start(RecordingOptions())
        await bench.record(first, seconds: 1)
        _ = try await first.stop()
        let start = try #require(copied.all.first).bench
        let snapshots = Snapshots(of: start.root)
        let discarding = start.recorder(
            start.library(LibraryHooks(cut: { snapshots.take("library.\($0)") })), hook: { snapshots.take("\($0)") }
        )
        try await discarding.discardRecoverable(session)
        #expect(snapshots.all.map(\.name) == ["willMarkDiscarded", "markedDiscarded", "library.copyForgotten", "copyForgotten"])
        for (name, snapshot) in snapshots.all {
            for libraryFirst in [true, false] {
                let crashed = try RealBench(copyOf: snapshot.root)
                let what = Comment(rawValue: "\(name), library first: \(libraryFirst)")
                let library = crashed.library()
                if libraryFirst { try await library.start() }
                let recorder = crashed.recorder(library)
                let isOffered = name == "willMarkDiscarded"
                #expect(await recorder.recoverableCaptures().map(\.id) == (isOffered ? [session] : []), what)
                let next = crashed.library()
                #expect(try await next.start().imported.isEmpty, what)
                #expect(try await next.recordings().count == (others ? 1 : 0), what)
                if !isOffered {
                    #expect(crashed.captures().isEmpty, what)
                    #expect(crashed.soundFiles().count == (others ? 1 : 0), what)
                    #expect(crashed.libraryFiles().allSatisfy { !$0.hasPrefix(".") }, what)
                }
            }
        }
    }

    /// The note about deletions is damaged, cut short, or from a later version.
    @Test(arguments: ["", "[\"abc", "{\"schemaVersion\": 2, \"sessions\": []}", "[1, 2]"])
    func aDamagedNoteAboutDeletionsNeverCostsANewRecording(_ content: String) async throws {
        let bench = try RealBench()
        try await bench.addEarlierRecording()
        let note = bench.directories.recordings.appendingPathComponent(".deleted-captures.json")
        try Data(content.utf8).write(to: note)
        let library = bench.library()
        let recorder = bench.recorder(library)
        _ = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 1)
        let id = try await recorder.stop().recordingID
        try await expectAudio(library, id, seconds: 1)
    }

    @Test func aNoteAboutDeletionsThatCannotBeReadNeverCostsANewRecording() async throws {
        let bench = try RealBench()
        try await bench.addEarlierRecording()
        let note = bench.directories.recordings.appendingPathComponent(".deleted-captures.json")
        try Data("[]".utf8).write(to: note)
        chmod(note.path, 0)
        let library = bench.library()
        let recorder = bench.recorder(library)
        let session = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 1)
        let id = try await recorder.stop().recordingID
        try await expectAudio(library, id, seconds: 1)
        #expect(!bench.exists(session))
    }

    // MARK: Locks

    /// How many files below `root` this process has open.
    private func openFiles(below root: URL) -> [String] {
        let base = root.lastPathComponent
        return (0..<getdtablesize()).compactMap { fd in
            var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            guard fcntl(fd, F_GETPATH, &path) == 0 else { return nil }
            let name = String(decoding: path.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
            return name.contains(base) ? URL(fileURLWithPath: name).lastPathComponent : nil
        }
    }

    /// Whatever way a capture ends, its lock goes and no file stays open.
    @Test func everyEndLetsGoOfTheLock() async throws {
        let bench = try RealBench()
        let source = SyntheticAudioSource()
        let sink = LateFailures(bench.library(), commits: 0, answers: 0)
        let recorder = bench.recorder(sink, source: source)
        for _ in 0..<5 {
            // A start that fails.
            source.failNextOpens([.unavailable("no")])
            #expect(await failure { () async throws(RecorderError) in try await recorder.start(RecordingOptions()) } != nil)
            // No audio at all.
            _ = try await recorder.start(RecordingOptions())
            #expect(await failure { () async throws(RecorderError) in try await recorder.stop() } == .noAudio)
            // Discarded.
            _ = try await recorder.start(RecordingOptions())
            bench.clock.advance(1); source.deliver(seconds: 1)
            await recorder.settle()
            try await recorder.discard()
            // Saved.
            _ = try await recorder.start(RecordingOptions())
            bench.clock.advance(1); source.deliver(seconds: 1)
            await recorder.settle()
            _ = try await recorder.stop()
            await recorder.settle()
            #expect(openFiles(below: bench.root) == [])
        }
        // A save that fails, a recovery that fails, then one that works.
        let library = bench.directories.recordings
        let session = try await recorder.start(RecordingOptions())
        bench.clock.advance(1); source.deliver(seconds: 1)
        await recorder.settle()
        chmod(library.path, 0o500)
        for isStop in [true, false] {
            let error = await failure { () async throws(RecorderError) in
                if isStop { _ = try await recorder.stop() } else { _ = try await recorder.recover(session) }
            }
            guard case .saveFailed = error else { Issue.record("\(String(describing: error))"); break }
            #expect(openFiles(below: bench.root) == [])
        }
        chmod(library.path, 0o755)
        _ = try await recorder.recover(session)
        #expect(openFiles(below: bench.root) == [])
        #expect(bench.captures().isEmpty)
    }

    /// The app builds its recorder again in the same process.
    @Test func aRecorderBuiltAgainTakesOverOnlyWhenTheFirstIsGone() async throws {
        let bench = try RealBench()
        let library = bench.library()
        var first: CaptureRecorder? = bench.recorder(library)
        weak let old = first
        await first?.housekeeping()
        let second = bench.recorder(library, whileOthersLive: true)
        guard case .startFailed = await failure({ () async throws(RecorderError) in try await second.start(RecordingOptions()) })
        else { Issue.record("started?"); return }
        first = nil
        for _ in 0..<200 where old != nil { try await Task.sleep(for: .milliseconds(5)) }
        #expect(old == nil)
        _ = try await second.start(RecordingOptions())
        try await second.discard()
    }

    /// The repair of a record from before digests could not be written. Its audio has the right
    /// size and is damaged, so the capture stays.
    @Test(arguments: ["copy", "list"]) func aFailedRepairIsNotTakenForASave(_ what: String) async throws {
        let (bench, session, _) = try await crashed(at: .markedSaved)
        try forgetDigest(bench)
        try damage(audio(bench))
        let recorder = bench.recorder(bench.library(LibraryHooks(willWrite: { name in
            if what == "list" ? name == "meetings.json" : name.hasSuffix(".copying") { throw POSIXError(.ENOSPC) }
        })))
        #expect(await recorder.recoverableCaptures().map(\.id) == [session])
        #expect(await failure({ () async throws(RecorderError) in try await recorder.recover(session) }) != nil)
        #expect(bench.exists(session))
    }

    /// Nobody knows what an encoded file holds that cannot be read, and only a part of the raw
    /// audio is left. Neither may replace the other.
    @Test func anEncodedFileThatCannotBeReadIsKept() async throws {
        let (bench, session, _) = try await crashed(at: .markedEncoded)
        let encoded = bench.folder(session).appendingPathComponent("recording.opus")
        let original = try Data(contentsOf: encoded)
        for piece in try pieces(bench, session).dropFirst() { try FileManager.default.removeItem(at: piece) }
        var files = CaptureFileOperations.live
        files.digest = { url in
            if url.lastPathComponent == "recording.opus", try Data(contentsOf: url) == original { throw POSIXError(.EIO) }
            return try DurableFile.sha256(of: url)
        }
        let recorder = bench.recorder(bench.library(), files: files)
        #expect(await recorder.recoverableCaptures().map(\.id) == [session])
        #expect(await failure({ () async throws(RecorderError) in try await recorder.recover(session) }) != nil)
        #expect(try Data(contentsOf: encoded) == original)
        #expect(try pieces(bench, session).count == 1)
    }

    /// The list was lost and the audio found again is damaged, so the capture is offered beside
    /// it. Deleting the damaged one leaves the capture.
    @Test func deletingDamagedAudioLeavesItsCapture() async throws {
        let (bench, session, _) = try await crashed(at: .markedSaved)
        try damage(audio(bench))
        try FileManager.default.removeItem(at: bench.libraryFile)
        let library = bench.library()
        let recorder = bench.recorder(library)
        #expect(await recorder.recoverableCaptures().map(\.id) == [session])
        try await library.delete(#require(await library.recordings().first).id)
        #expect(await recorder.recoverableCaptures().map(\.id) == [session])
        #expect(bench.exists(session))
    }
}
