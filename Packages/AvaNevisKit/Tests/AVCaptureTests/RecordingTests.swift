import AVCore
import Foundation
import Synchronization
import Testing
@testable import AVCapture

@Suite(.timeLimit(.minutes(5))) struct RecordingTests {
    @Test func savesEverySampleInOrder() async throws {
        let bench = Bench()
        let recorder = bench.recorder(configure: { $0.pieceDuration = 2 })
        let request = TranscriptionRequest(engine: .parakeetV3)
        let id = try await recorder.start(RecordingOptions(audioOnly: true, transcription: request))
        await bench.record(recorder, seconds: 5.3)

        let status = await recorder.status()
        #expect(status.phase == .recording)
        #expect(status.sessionID == id)
        #expect(status.audioArriving)
        #expect(status.audioOnly)
        #expect(status.input == SyntheticAudioSource.defaultInput)
        #expect(status.capturedDuration > 4.2 && status.capturedDuration <= 5.3)
        #expect(bench.files(id).filter { $0.hasSuffix(".pcm") }.count >= 2)

        let stopped = try await recorder.stop()
        #expect(stopped.endReason == .stopped)
        #expect(near(stopped.duration, 5.3))
        let entry = try #require(bench.library.saved.first)
        #expect(entry.id == stopped.recordingID)
        #expect(isPattern(entry.samples, seconds: 5.3))
        #expect(entry.capture.sessionID == id)
        #expect(entry.capture.audioOnly)
        #expect(entry.capture.transcription == request)
        #expect(entry.capture.gaps.isEmpty)
        #expect(entry.capture.startedAt == ManualClock.start)
        #expect(bench.library.calls == 1)
        #expect(bench.library.rawAudioWasThere)
        #expect(bench.encoders.encodersMade == 1)
        #expect(!bench.exists(id))
        #expect(await recorder.status() == .idle)
        #expect(await recorder.recoverableCaptures().isEmpty)
    }

    @Test func folderStaysUntilTheLibraryHasReturned() async throws {
        let bench = Bench()
        let crash = CrashPoint(.libraryCommitted)
        let recorder = bench.recorder(hook: crash.hook)
        let id = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 1)
        Task { _ = try? await recorder.stop() }
        await crash.wait()
        #expect(bench.library.calls == 1)
        #expect(FileManager.default.fileExists(atPath: bench.pieceURL(id, 1).path))
        #expect(try bench.manifest(id).state == .encoded)
    }

    @Test func firstChunkIsCommittedAtOnceThenOncePerSecond() async throws {
        let bench = Bench()
        let recorder = bench.recorder()
        let id = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 0.1)
        #expect(try bench.manifest(id).frames == 4_800)
        func framesOnDisk() throws -> Int { try Data(contentsOf: bench.pieceURL(id, 1)).count / 2 }
        #expect(try framesOnDisk() == 4_800)
        await bench.record(recorder, seconds: 0.8)
        #expect(try framesOnDisk() == 4_800)
        await bench.record(recorder, seconds: 0.3)
        #expect(try framesOnDisk() > 40_000)
        #expect(try await recorder.status().capturedDuration == Double(framesOnDisk()) / 48_000)
    }

    /// Replacing the manifest costs two flushes, so it is written when it has something to
    /// say, and not each second because the piece has grown. When a piece is full, and
    /// before a stretch without audio, it has the exact count.
    @Test func theManifestIsWrittenOnlyWhenItSaysSomethingNew() async throws {
        let bench = Bench()
        let recorder = bench.recorder(configure: { $0.commitInterval = 0; $0.pieceDuration = 2 })
        let id = try await recorder.start(RecordingOptions())
        func file() throws -> UInt64 {
            var info = stat()
            guard stat(bench.folder(id).appendingPathComponent("manifest.json").path, &info) == 0 else { throw TestFailure() }
            return info.st_ino
        }
        func isExact() async throws -> Bool { try await near(bench.manifest(id).duration, recorder.status().capturedDuration) }
        await bench.record(recorder, seconds: 0.1)
        let first = try file()
        await bench.record(recorder, seconds: 1)
        #expect(try file() == first)

        await recorder.addMarker()
        #expect(try file() != first)
        #expect(try await isExact())
        bench.source.send(.inputChanged(AudioInputDescriptor(name: "Headset"), needsReopen: false))
        await bench.record(recorder, seconds: 0.1)
        #expect(try bench.manifest(id).input?.name == "Headset")

        // The piece is full: the count is there before the next piece begins.
        await bench.record(recorder, seconds: 0.8)
        #expect(await near(recorder.status().capturedDuration, 2))
        #expect(try await isExact())
        #expect(try bench.manifest(id).pieces.map(\.state) == [.open])
        await bench.record(recorder, seconds: 0.1)
        #expect(try bench.manifest(id).pieces.map(\.state) == [.closed, .open])

        await bench.record(recorder, seconds: 0.5)
        #expect(try await !isExact())
        try await recorder.pause()
        #expect(try await isExact())
        try await recorder.resume()
        await bench.record(recorder, seconds: 0.5)
        bench.source.send(.interruptionBegan)
        await recorder.settle()
        #expect(try await isExact())
        try await recorder.discard()
    }

    @Test func twoRecordingsInARow() async throws {
        let bench = Bench()
        let sources = [SyntheticAudioSource(), SyntheticAudioSource()]
        for source in sources {
            let recorder = bench.recorder(source: source)
            _ = try await recorder.start(RecordingOptions())
            source.deliver(seconds: 1)
            _ = try await recorder.stop()
        }
        #expect(bench.library.saved.count == 2)
    }

    @Test func startIsAnsweredOnceWithAnErrorAndLeavesNothing() async throws {
        let bench = Bench()
        bench.source.failNextOpens([.permissionDenied, .unavailable("busy")])
        let recorder = bench.recorder()
        #expect(await failure { () async throws(RecorderError) in try await recorder.start(RecordingOptions()) } == .microphoneDenied)
        #expect(await failure { () async throws(RecorderError) in try await recorder.start(RecordingOptions()) } == .startFailed("busy"))
        #expect(await recorder.status() == .idle)
        #expect(try FileManager.default.contentsOfDirectory(atPath: bench.directories.captures.path) == [])
        _ = try await recorder.start(RecordingOptions())
        #expect(await failure { () async throws(RecorderError) in try await recorder.start(RecordingOptions()) } == .invalidState(.recording))
    }

    @Test func aMicrophoneThatNeverOpensDoesNotHangTheStart() async throws {
        let bench = Bench()
        let recorder = bench.recorder(source: HangingSource())
        let start = Task { await failure { () async throws(RecorderError) in try await recorder.start(RecordingOptions()) } }
        try await until("the start") { await recorder.status().phase == .starting }
        bench.clock.advance(16)
        await recorder.tick()
        guard case .startFailed = await start.value else { Issue.record("no answer"); return }
        #expect(await recorder.status() == .idle)
    }

    @Test(arguments: [true, false]) func stopOrDiscardDuringStartAnswersBoth(stop: Bool) async throws {
        let bench = Bench()
        let recorder = bench.recorder(source: HangingSource())
        let start = Task { await failure { () async throws(RecorderError) in try await recorder.start(RecordingOptions()) } }
        try await until("the start") { await recorder.status().phase == .starting }
        if stop {
            #expect(await failure { () async throws(RecorderError) in try await recorder.stop() } == .noAudio)
        } else {
            try await recorder.discard()
        }
        #expect(await start.value == .superseded)
        #expect(await recorder.recoverableCaptures().isEmpty)
        #expect(bench.library.calls == 0)
    }

    /// Says that a recording is on when its microphone is asked to open.
    private struct ListeningSource: AudioSource {
        let inner: any AudioSource, listen: @Sendable () -> Void
        func open(deliver: @escaping @Sendable (AudioSourceEvent) -> Void) async throws(AudioSourceError) -> AudioInputDescriptor? {
            listen()
            return try await inner.open(deliver: deliver)
        }
        func close() async { await inner.close() }
        func shutDown() async { await inner.shutDown() }
    }

    enum End: CaseIterable {
        case stopped, discarded, noAudio, notSaved, storageRanOut, denied, neverOpens, stoppedWhileItOpens, discardedWhileItOpens, noStorage, noFolder
    }

    /// Model work waits from before the microphone opens until the recording is over, however that
    /// comes about. It would wait for ever after one that left the flag behind.
    @Test(arguments: End.allCases) func theFlagIsOnAsLongAsTheRecording(_ end: End) async throws {
        let bench = Bench(), flag = RecordingFlag(), seen = Mutex<[Bool]>([])
        let hangs = [.neverOpens, .stoppedWhileItOpens, .discardedWhileItOpens].contains(end)
        let source = ListeningSource(inner: hangs ? HangingSource() : bench.source) { seen.withLock { $0.append(flag.isOn) } }
        let recorder = bench.recorder(source: source, flag: flag, configure: { if end == .noStorage { $0.minimumRecordingTime = .infinity } })
        #expect(!flag.isOn)
        if end == .denied { bench.source.failNextOpens([.permissionDenied]) }
        if end == .noFolder {
            try FileManager.default.removeItem(at: bench.directories.captures)
            try Data().write(to: bench.directories.captures)
        }
        let start = Task { await failure { () async throws(RecorderError) in try await recorder.start(RecordingOptions()) } }
        if hangs {
            try await until("the start") { await recorder.status().phase == .starting }
            #expect(flag.isOn)
        }
        switch end {
        case .neverOpens:
            bench.clock.advance(16)
            await recorder.tick()
        case .stoppedWhileItOpens: _ = await failure { () async throws(RecorderError) in try await recorder.stop() }
        case .discardedWhileItOpens: try await recorder.discard()
        default: break
        }
        let refused = await start.value
        let records = [.stopped, .discarded, .noAudio, .notSaved, .storageRanOut].contains(end)
        #expect((refused == nil) == records)
        #expect(flag.isOn == records)
        #expect(seen.withLock { $0 }.allSatisfy { $0 })
        guard records else { return }

        if end != .noAudio { await bench.record(recorder, seconds: 1) }
        try await recorder.pause()
        #expect(flag.isOn)
        try await recorder.resume()
        if end == .notSaved { bench.library.failNext() }
        if end == .storageRanOut {
            bench.disk.failAllWrites(ENOSPC)
            await bench.record(recorder, seconds: 1)
        }
        if end == .discarded { try await recorder.discard() } else if end != .storageRanOut || flag.isOn { _ = try? await recorder.stop() }
        try await until("the end") { await recorder.status() == .idle }
        #expect(!flag.isOn)
        // And for the next one.
        _ = try? await recorder.start(RecordingOptions())
    }

    @Test func stopWithoutAudioSavesNothing() async throws {
        let bench = Bench()
        let recorder = bench.recorder()
        let id = try await recorder.start(RecordingOptions())
        #expect(await failure { () async throws(RecorderError) in try await recorder.stop() } == .noAudio)
        #expect(!bench.exists(id))
        #expect(bench.library.calls == 0)
        #expect(await failure { () async throws(RecorderError) in try await recorder.stop() } == .invalidState(.idle))
    }

    @Test func markersSitAtThePositionInTheAudio() async throws {
        let bench = Bench()
        let recorder = bench.recorder()
        let id = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 1.5)
        await recorder.addMarker()
        #expect(try bench.manifest(id).markers.count == 1)
        await bench.record(recorder, seconds: 1)
        await recorder.addMarker()
        _ = try await recorder.stop()
        let markers = try #require(bench.library.saved.first?.capture.markers)
        #expect(markers.count == 2 && near(markers[0], 1.5) && near(markers[1], 2.5))
    }

    @Test func aHangingMicrophoneCannotKeepTheRecordingFromBeingSaved() async throws {
        let bench = Bench()
        let source = HangingSource(hangsOnOpen: false)
        let recorder = bench.recorder(source: source)
        _ = try await recorder.start(RecordingOptions())
        source.inner.deliver(seconds: 1)
        let stop = Task { try await recorder.stop() }
        try await until("the stop") { await recorder.status().phase == .stopping }
        // The limit's timer starts a moment later; time passes until it fires.
        let time = Task { while !Task.isCancelled { bench.clock.advance(1); try? await Task.sleep(for: .milliseconds(1)) } }
        _ = try await stop.value
        time.cancel()
        #expect(isPattern(bench.library.saved.first?.samples, seconds: 1))
    }

    // MARK: Encoding

    @Test(arguments: [0, 1, 3]) func liveEncoderFailureStillSavesEverything(after appends: Int) async throws {
        let bench = Bench()
        bench.encoders.failOnce(afterAppends: appends)
        let recorder = bench.recorder(configure: { $0.pieceDuration = 1 })
        _ = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 5)
        #expect(await recorder.status().warnings.contains(.liveEncodingFailed))
        #expect(await recorder.status().phase == .recording)
        _ = try await recorder.stop()
        #expect(isPattern(bench.library.saved.first?.samples, seconds: 5))
        #expect(bench.encoders.encodersMade == 2)
    }

    @Test func encoderFailureAtTheEndEncodesAgain() async throws {
        let bench = Bench()
        bench.encoders.failNextFinish()
        let recorder = bench.recorder()
        _ = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 2)
        _ = try await recorder.stop()
        #expect(isPattern(bench.library.saved.first?.samples, seconds: 2))
    }

    @Test func anEncodedFileThatMissesAudioIsNotTrusted() async throws {
        let bench = Bench()
        bench.encoders.loseAudioOnce()
        let recorder = bench.recorder()
        _ = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 2)
        _ = try await recorder.stop()
        #expect(bench.encoders.encodersMade == 2)
        #expect(isPattern(bench.library.saved.first?.samples, seconds: 2))
    }

    // MARK: Streams

    @Test func levelsComeOnlyFromIncomingAudioAtTwentyPerSecond() async throws {
        let bench = Bench()
        let recorder = bench.recorder()
        let stream = await recorder.levelStream()
        _ = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 2)
        await bench.pass(recorder, seconds: 5)
        try await recorder.pause()
        await bench.pass(recorder, seconds: 5)
        var iterator = stream.makeAsyncIterator()
        var levels: [AudioLevel] = []
        for _ in 0..<40 { if let level = await iterator.next() { levels.append(level) } }
        #expect(levels.allSatisfy { $0.peak > 0 && $0.peak <= 1 && $0.rms > 0 && $0.rms <= $0.peak })
        // Exactly 40: the next one is the first after resuming.
        try await recorder.resume()
        bench.source.send(.audio([Int16](repeating: 16_384, count: 2_400)))
        await recorder.settle()
        #expect(await iterator.next() == AudioLevel(peak: 0.5, rms: 0.5))
    }

    @Test func statusStreamStartsWithTheCurrentStatusAndFollows() async throws {
        let bench = Bench()
        let recorder = bench.recorder()
        var iterator = await recorder.statusStream().makeAsyncIterator()
        #expect(await iterator.next()?.phase == .idle)
        _ = try await recorder.start(RecordingOptions())
        #expect(await iterator.next()?.phase == .starting)
        #expect(await iterator.next()?.phase == .recording)
        // Once per second also when nothing happens.
        bench.clock.advance(1.1)
        await recorder.tick()
        #expect(await iterator.next()?.audioArriving == false)
    }

    /// The real timer and the real clock, briefly.
    @Test func runsByItselfInRealTime() async throws {
        let bench = Bench()
        let source = SyntheticAudioSource(script: [.audio(seconds: .infinity)], chunkDuration: 0.02)
        let recorder = CaptureRecorder(
            directories: bench.directories, encoders: bench.encoders, library: bench.library, makeSource: { source }
        )
        // 50 ms of audio each.
        var levels = await recorder.levelStream().makeAsyncIterator()
        _ = try await recorder.start(RecordingOptions())
        for await status in await recorder.statusStream() where status.capturedDuration > 0 { break }
        for _ in 0..<4 { _ = await levels.next() }
        let stopped = try await recorder.stop()
        #expect(stopped.duration > 0.05)
        #expect(isPattern(bench.library.saved.first?.samples, seconds: stopped.duration))
    }

    @Test func aScriptPlaysThroughByItself() async throws {
        let bench = Bench()
        let other = AudioInputDescriptor(name: "Other Microphone")
        let source = SyntheticAudioSource(
            script: [
                .audio(seconds: 1), .interruption(seconds: 1, shouldResume: true), .audio(seconds: 1),
                .changeInput(other, needsReopen: true), .audio(seconds: 1), .mediaServicesReset, .audio(seconds: 1),
            ],
            pace: .asFastAsPossible
        )
        let recorder = bench.recorder(source: source)
        _ = try await recorder.start(RecordingOptions())
        try await until("the end of the script") { await recorder.tick(); return await recorder.status().capturedDuration >= 3.9 }
        _ = try await recorder.stop()
        let entry = try #require(bench.library.saved.first)
        #expect(isPattern(entry.samples, seconds: 4))
        #expect(entry.capture.input == other)
    }
}

/// A microphone whose system service does not answer.
final class HangingSource: AudioSource {
    let inner = SyntheticAudioSource()
    let hangsOnOpen: Bool
    init(hangsOnOpen: Bool = true) { self.hangsOnOpen = hangsOnOpen }

    func open(deliver: @escaping @Sendable (AudioSourceEvent) -> Void) async throws(AudioSourceError) -> AudioInputDescriptor? {
        if hangsOnOpen { await hang() }
        return try await inner.open(deliver: deliver)
    }
    func close() async { await hang() }
    func shutDown() async { await hang() }
    private func hang() async { await withUnsafeContinuation { (_: UnsafeContinuation<Void, Never>) in } }
}
