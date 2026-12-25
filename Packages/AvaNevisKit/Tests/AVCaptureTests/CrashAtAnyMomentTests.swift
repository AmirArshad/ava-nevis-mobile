import AVCore
import Foundation
import Testing
@testable import AVCapture

/// What recovery returns when the app dies, or the power goes, at any moment of a
/// recording: after every part of a write, before and after every flush, and at every
/// step of replacing the manifest.
///
/// Each test plays a recording on a disk that keeps two pictures of the capture's folder at
/// each of these moments, one per kind of accident, and recovers every picture with a new
/// recorder. The results, in order and without repetitions, are the history that is
/// compared. So a fact that reaches the disk one commit later changes a history, and how
/// often a file is written does not.
///
/// A line of a history is what recovery knows, then the recovered frames. The samples
/// themselves are compared for every picture.
@Suite(.timeLimit(.minutes(5))) struct CrashAtAnyMomentTests {
    @Test func whileRecording() async throws {
        try await expectHistory(
            deaths: """
            nothing:
            start 0, no input: 3500 4800
            start 2, Synthetic Microphone: 4800 8300 11801 15301 18802 19200 22700 26201 29701 33202 33600 37100 40601 \
            44101 47602 48000 51500 55001 58501 62002 62400 65900 69401 72901 76402 76800
            """,
            powerCuts: """
            nothing:
            start 0, no input: 4800
            start 2, Synthetic Microphone: 4800 19200 33600 48000 62400 76800
            """
        ) { stage in
            await stage.play(16)
        }
    }

    /// The first marker comes while audio waits, the second right after a commit.
    @Test func withMarkers() async throws {
        try await expectHistory(
            deaths: """
            nothing:
            start 0, no input: 3500 4800
            start 2, Synthetic Microphone: 4800 8300 9600
            start 2, Synthetic Microphone, marker 0.2: 9600 13100 16601 20101 23602 24000
            start 2, Synthetic Microphone, marker 0.2, marker 0.5: 24000 27500 31001 34501 38002 38400
            """,
            powerCuts: """
            nothing:
            start 0, no input: 4800
            start 2, Synthetic Microphone: 4800 9600
            start 2, Synthetic Microphone, marker 0.2: 9600 24000
            start 2, Synthetic Microphone, marker 0.2, marker 0.5: 24000 38400
            """
        ) { stage in
            await stage.play(2)
            await stage.recorder.addMarker()
            await stage.play(3)
            await stage.recorder.addMarker()
            await stage.play(4)
        }
    }

    @Test func withAPause() async throws {
        try await expectHistory(
            deaths: """
            nothing:
            start 0, no input: 3500 4800
            start 2, Synthetic Microphone: 4800 8300 11801 14400
            start 2, Synthetic Microphone, marker 0.3: 14400 17900 19200
            start 2, Synthetic Microphone, marker 0.3, userPause 0.3+59.9: 19200 22700 26201 29701 33202 33600 37100 \
            40601 44101 47602 48000
            """,
            powerCuts: """
            nothing:
            start 0, no input: 4800
            start 2, Synthetic Microphone: 4800 14400
            start 2, Synthetic Microphone, marker 0.3: 14400 19200
            start 2, Synthetic Microphone, marker 0.3, userPause 0.3+59.9: 19200 33600 48000
            """
        ) { stage in
            await stage.play(3)
            try await stage.recorder.pause()
            stage.bench.clock.advance(60)
            await stage.recorder.addMarker()
            try await stage.recorder.resume()
            await stage.play(8)
        }
    }

    @Test func withAnInterruption() async throws {
        try await expectHistory(
            deaths: """
            nothing:
            start 0, no input: 3500 4800
            start 2, Synthetic Microphone: 4800 8300 11801 14400 17900 19200
            start 2, Synthetic Microphone, interruption 0.3+89.9: 19200 22700 26201 29701 33202 33600 37100 40601 \
            44101 47602 48000
            """,
            powerCuts: """
            nothing:
            start 0, no input: 4800
            start 2, Synthetic Microphone: 4800 14400 19200
            start 2, Synthetic Microphone, interruption 0.3+89.9: 19200 33600 48000
            """
        ) { stage in
            await stage.play(3)
            await stage.send(.interruptionBegan)
            stage.bench.clock.advance(90)
            await stage.send(.interruptionEnded(shouldResume: true))
            await stage.play(8)
        }
    }

    /// Audio that is missing without a word, right after a commit.
    @Test func withAudioThatNeverCame() async throws {
        try await expectHistory(
            deaths: """
            nothing:
            start 0, no input: 3500 4800
            start 2, Synthetic Microphone: 4800 8300 11801 15301 18802 19200 22700 24000
            start 2, Synthetic Microphone, unknown 0.4+1.9: 24000 27500 31001 34501 38002 38400 41900 45401 48901 \
            52402 52800
            """,
            powerCuts: """
            nothing:
            start 0, no input: 4800
            start 2, Synthetic Microphone: 4800 19200 24000
            start 2, Synthetic Microphone, unknown 0.4+1.9: 24000 38400 52800
            """
        ) { stage in
            await stage.play(4)
            stage.bench.clock.advance(2)
            await stage.play(8)
        }
    }

    /// Once while the recording goes on, and once with a new start of the microphone.
    @Test func withOtherInputs() async throws {
        try await expectHistory(
            deaths: """
            nothing:
            start 0, no input: 3500 4800
            start 2, Synthetic Microphone: 4800 8300 11801 15301 18802 19200
            start 2, Headset: 19200 22700 26201 29701 33202 33600 37100 38400
            start 2, Car, routeChange 0.7+0.7: 38400 41900 45401 48901 52402 52800
            """,
            powerCuts: """
            nothing:
            start 0, no input: 4800
            start 2, Synthetic Microphone: 4800 19200
            start 2, Headset: 19200 33600 38400
            start 2, Car, routeChange 0.7+0.7: 38400 52800
            """
        ) { stage in
            await stage.play(2)
            await stage.send(.inputChanged(AudioInputDescriptor(name: "Headset"), needsReopen: false))
            await stage.play(5)
            await stage.send(.inputChanged(AudioInputDescriptor(name: "Car"), needsReopen: true))
            stage.bench.clock.advance(0.8)
            await stage.play(6)
        }
    }

    @Test func withAFailedWriteThatIsCutOff() async throws {
        try await expectHistory(
            deaths: """
            nothing:
            start 0, no input: 3500 4800
            start 2, Synthetic Microphone: 4800 8300 11801 15301 18802 19200 19700 19200 22700 26201 29701 33202 33600 \
            37100 40601 44101 47602 48000 51500 55001 58501 62002 62400
            """,
            powerCuts: """
            nothing:
            start 0, no input: 4800
            start 2, Synthetic Microphone: 4800 19200 33600 48000 62400
            """
        ) { stage in
            await stage.play(4)
            stage.bench.disk.failWrites([EIO])
            await stage.play(9)
        }
    }

    /// First in a piece that counts, then in a new one that also cannot be removed.
    @Test func withFailedWritesThatStay() async throws {
        try await expectHistory(
            deaths: """
            nothing:
            start 0, no input: 3500 4800
            start 2, Synthetic Microphone: 4800 8300 11801 15301 18802 19200 19700 19200 22700 26201 29701 33202 33600 \
            37100 40601 44101 47602 48000 48500 48000 51500 55001 58501 62002 62400 65900 69401 72901 76402 76800
            """,
            powerCuts: """
            nothing:
            start 0, no input: 4800
            start 2, Synthetic Microphone: 4800 19200 33600 48000 62400 76800
            """
        ) { stage in
            await stage.play(4)
            stage.bench.disk.failTruncates(true)
            stage.bench.disk.failWrites([EIO])
            await stage.play(6)
            stage.bench.disk.forbidRemoving(true)
            stage.bench.disk.failWrites([EIO])
            await stage.play(6)
            stage.bench.disk.forbidRemoving(false)
        }
    }

    /// Manifests fail from before a marker until after a piece is long enough.
    @Test func whileManifestsFail() async throws {
        try await expectHistory(
            deaths: """
            nothing:
            start 0, no input: 3500 4800
            start 2, Synthetic Microphone: 4800 8300 11801 15301 18802 19200 22700 26201 29701 33202 33600 37100 40601 \
            44101 47602 48000 51500 55001 58501 62002 62400
            start 2, Synthetic Microphone, marker 0.4: 62400 65900 69401 72901 76402 76800
            """,
            powerCuts: """
            nothing:
            start 0, no input: 4800
            start 2, Synthetic Microphone: 4800 19200 33600 48000 62400
            start 2, Synthetic Microphone, marker 0.4: 62400 76800
            """
        ) { stage in
            await stage.play(4)
            stage.bench.disk.failManifests(Array(repeating: EIO, count: 1_000))
            await stage.recorder.addMarker()
            await stage.play(6)
            stage.bench.disk.failManifests([])
            await stage.play(6)
        }
    }

    /// The failed piece is cut back, and the manifest that closes it does not get through.
    @Test func whileManifestsAndAWriteFail() async throws {
        try await expectHistory(
            deaths: """
            nothing:
            start 0, no input: 3500 4800
            start 2, Synthetic Microphone: 4800 8300 11801 15301 18802 19200 19700 19200 22700 26201 29701 33202 33600 \
            37100 40601 44101 47602 48000 51500 55001 58501 62002 62400
            """,
            powerCuts: """
            nothing:
            start 0, no input: 4800
            start 2, Synthetic Microphone: 4800 19200 33600 48000 62400
            """
        ) { stage in
            await stage.play(4)
            stage.bench.disk.failManifests(Array(repeating: EIO, count: 1_000))
            stage.bench.disk.failWrites([EIO])
            await stage.play(6)
            stage.bench.disk.failManifests([])
            await stage.play(3)
        }
    }

    @Test func whenTheDiskIsFull() async throws {
        try await expectHistory(
            deaths: """
            nothing:
            start 0, no input: 3500 4800
            start 2, Synthetic Microphone: 4800 8300 11801 15301 18802 19200 22700 26201 29701 33202 33600 37100 38400
            start 2, Synthetic Microphone, marker 0.8: 38400 38900 38400
            start 2, Synthetic Microphone, marker 0.8, storageFull: 38400
            nothing:
            """,
            powerCuts: """
            nothing:
            start 0, no input: 4800
            start 2, Synthetic Microphone: 4800 19200 33600 38400
            start 2, Synthetic Microphone, marker 0.8: 38400
            start 2, Synthetic Microphone, marker 0.8, storageFull: 38400
            nothing:
            """
        ) { stage in
            await stage.play(8)
            await stage.recorder.addMarker()
            stage.bench.disk.failAllWrites(ENOSPC)
            await stage.play(3)
            try await until("the end") { await stage.recorder.status().phase == .idle }
        }
    }

    /// With the file made while recording, and with one made again from the pieces.
    @Test(arguments: [true, false]) func whileSaving(liveEncodingWorks: Bool) async throws {
        try await expectHistory(
            deaths: """
            nothing:
            start 0, no input: 3500 4800
            start 2, Synthetic Microphone: 4800 8300 11801 15301 18802 19200 22700 24000
            start 2, Synthetic Microphone, marker 0.5: 24000 27500 31001 34501 38002 38400 41900 43200
            start 2, Synthetic Microphone, marker 0.5, stopped: 43200
            nothing:
            """,
            powerCuts: """
            nothing:
            start 0, no input: 4800
            start 2, Synthetic Microphone: 4800 19200 24000
            start 2, Synthetic Microphone, marker 0.5: 24000 38400 43200
            start 2, Synthetic Microphone, marker 0.5, stopped: 43200
            nothing:
            """
        ) { stage in
            if !liveEncodingWorks { stage.bench.encoders.failNextFinish() }
            await stage.play(5)
            await stage.recorder.addMarker()
            await stage.play(4)
            _ = try await stage.recorder.stop()
        }
    }

    @Test func whileDiscarding() async throws {
        try await expectHistory(
            deaths: """
            nothing:
            start 0, no input: 3500 4800
            start 2, Synthetic Microphone: 4800 8300 11801 15301 18802 19200
            nothing:
            """,
            powerCuts: """
            nothing:
            start 0, no input: 4800
            start 2, Synthetic Microphone: 4800 19200
            nothing:
            """
        ) { stage in
            await stage.play(5)
            try await stage.recorder.discard()
        }
    }

    // MARK: Committed audio that is gone

    /// Audio that was forced to disk is gone from the piece being written. No crash and no
    /// power cut does that, only a damaged file system or a drive that lies.
    ///
    /// The piece is the first one. It was committed ten times, a tenth of a second each.
    @Test(arguments: [
        // Kept seconds, then the gap that recovery reports.
        (kept: 0.5, missing: 0.5), (kept: 0.05, missing: 0.95),
    ]) func committedAudioThatIsGoneFromTheOpenPiece(kept: TimeInterval, missing: TimeInterval) async throws {
        let bench = Bench()
        let recorder = bench.recorder(configure: { $0.commitInterval = 0 })
        let id = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 1)
        try await expectGone(bench, id, piece: 1, kept: kept, from: 0, missing: missing)
    }

    /// The same for the whole file of a second piece, which held half a second.
    @Test func anOpenPieceThatIsGone() async throws {
        let bench = Bench()
        let recorder = bench.recorder(configure: { $0.pieceDuration = 1; $0.commitInterval = 0 })
        let id = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 1.5)
        try await expectGone(bench, id, piece: 2, kept: nil, from: 1, missing: 0.5)
    }

    /// While paused or interrupted, nothing more is written, and the count is exact.
    @Test(arguments: [true, false]) func committedAudioThatIsGoneDuringAPause(paused: Bool) async throws {
        let bench = Bench()
        let recorder = bench.recorder(configure: { $0.commitInterval = 0 })
        let id = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 1)
        if paused { try await recorder.pause() } else { bench.source.send(.interruptionBegan); await recorder.settle() }
        try await expectGone(bench, id, piece: 1, kept: 0.5, from: 0, missing: 0.5)
    }

    /// Cuts the piece, or removes it, and recovers.
    private func expectGone(
        _ bench: Bench, _ id: CaptureSessionID, piece: Int, kept: TimeInterval?, from start: TimeInterval,
        missing: TimeInterval, _ location: SourceLocation = #_sourceLocation
    ) async throws {
        if let kept {
            #expect(truncate(bench.pieceURL(id, piece).path, off_t(PCMFormat.capture.frames(in: kept) * 2)) == 0)
        } else {
            try FileManager.default.removeItem(at: bench.pieceURL(id, piece))
        }
        let next = bench.recorder()
        let folder = CaptureFolder(captures: bench.directories.captures, id: id, files: .live)
        #expect(folder.examine().raw?.incomplete == (missing > 0 ? [piece] : []), sourceLocation: location)
        _ = try await next.recover(id)
        let entry = try #require(bench.library.saved.first)
        let end = start + (kept ?? 0)
        #expect(isPattern(entry.samples, seconds: end), sourceLocation: location)
        let gaps = entry.capture.gaps
        #expect(gaps.map(\.reason) == (missing > 0 ? [.unknown] : []), sourceLocation: location)
        if let gap = gaps.first {
            #expect(near(gap.position, end) && near(gap.duration, missing), "\(gap)", sourceLocation: location)
        }
    }

    // MARK: Playing and comparing

    /// A recorder in the middle of a recording: a tenth of a second per chunk, a commit
    /// at the first and at every third one after it, a new piece after half a second.
    private struct Stage {
        let bench: Bench
        let recorder: CaptureRecorder

        /// The clock stands still, so that only the amount of audio decides on a commit.
        func play(_ chunks: Int) async {
            for _ in 0..<chunks {
                bench.source.deliver(seconds: 0.1)
                await recorder.tick()
            }
            await recorder.settle()
        }

        func send(_ event: AudioSourceEvent) async {
            bench.source.send(event)
            await recorder.settle()
        }
    }

    private static let request = TranscriptionRequest(engine: .appleSpeech)
    private static let sound = pattern(seconds: 2)

    private func expectHistory(
        deaths: String, powerCuts: String, _ location: SourceLocation = #_sourceLocation,
        _ act: (Stage) async throws -> Void
    ) async throws {
        let bench = Bench()
        let disk = PhotographedDisk(bench.disk.operations)
        var configuration = CaptureConfiguration()
        configuration.tickInterval = 1_000_000_000
        configuration.commitInterval = 0.3
        configuration.pieceDuration = 0.5
        let source = GatedSource(bench.source)
        // The recording begins when the microphone is open, not when the user asks.
        source.holdNextOpen(then: { bench.clock.advance(2) }).open()
        let recorder = CaptureRecorder(
            directories: bench.directories, encoders: bench.encoders, library: bench.library, makeSource: { source },
            clock: bench.clock, storage: bench.storage, configuration: configuration, files: disk.operations,
            hook: { _ in disk.photograph() }
        )
        _ = try await recorder.start(RecordingOptions(audioOnly: true, transcription: Self.request))
        try await act(Stage(bench: bench, recorder: recorder))
        disk.photograph()
        recorder.simulateProcessDeath()

        let pictures = disk.pictures
        let afterDeaths = try await history(pictures.deaths), afterPowerCuts = try await history(pictures.powerCuts)
        #expect(afterDeaths == deaths, sourceLocation: location)
        #expect(afterPowerCuts == powerCuts, sourceLocation: location)
    }

    private func history(_ pictures: [Bench]) async throws -> String {
        var lines: [(facts: String, frames: [Int])] = []
        for (facts, frames) in try await recovered(pictures) {
            if lines.last?.facts != facts { lines.append((facts, [])) }
            if let frames, lines[lines.count - 1].frames.last != frames { lines[lines.count - 1].frames.append(frames) }
        }
        return lines.map { ([$0.facts + ":"] + $0.frames.map(String.init)).joined(separator: " ") }.joined(separator: "\n")
    }

    /// In the order of the pictures, a few at a time.
    private func recovered(_ pictures: [Bench]) async throws -> [(facts: String, frames: Int?)] {
        try await withThrowingTaskGroup(of: (Int, (facts: String, frames: Int?)).self) { group in
            var results = [(facts: String, frames: Int?)?](repeating: nil, count: pictures.count)
            for (index, picture) in pictures.enumerated() {
                if index >= 6, let (done, result) = try await group.next() { results[done] = result }
                group.addTask { (index, try await recovered(picture)) }
            }
            for try await (done, result) in group { results[done] = result }
            return results.compactMap { $0 }
        }
    }

    private func recovered(_ picture: Bench) async throws -> (facts: String, frames: Int?) {
        let recorder = picture.recorder()
        guard let found = await recorder.recoverableCaptures().first else {
            let damaged = await recorder.damagedCaptures()
            return (damaged.first.map { "damaged, \($0.reason)" } ?? "nothing", nil)
        }
        let stopped = try await recorder.recover(found.id)
        let entry = try #require(picture.library.saved.first)
        let capture = entry.capture
        let length = PCMFormat.capture.duration(ofFrames: Int64(entry.samples.count))
        #expect(entry.samples == Array(Self.sound.prefix(entry.samples.count)))
        #expect(near(found.recoverableDuration, length) && near(stopped.duration, length) && near(capture.duration, length))
        #expect(found.audioOnly && capture.audioOnly)
        #expect(capture.transcription == Self.request)
        #expect(found.startedAt == capture.startedAt)
        #expect(stopped.endReason == capture.endReason)

        func number(_ value: Double) -> String { String(format: "%g", (value * 10_000).rounded() / 10_000) }
        var facts = ["start \(number(capture.startedAt.timeIntervalSince(ManualClock.start)))", capture.input?.name ?? "no input"]
        facts += capture.markers.map { "marker \(number($0))" }
        facts += capture.gaps.map { "\($0.reason) \(number($0.position))+\(number($0.duration))" }
        if capture.endReason != .recoveredAfterInterruption { facts.append("\(capture.endReason)") }
        return (facts.joined(separator: ", "), entry.samples.count)
    }
}

/// A disk that keeps a picture of the capture's folder at every moment that can matter,
/// as the app's death would leave it and as a power cut would.
///
/// A power cut takes everything that was not forced out: the end of a piece since its last
/// flush, a new piece whose folder entry was not flushed, and a manifest between its rename
/// and the flush of the folder. The committed count is never forced out, so a power cut may
/// leave any version of it so far, a half-written one, or none: a picture of each.
private final class PhotographedDisk: @unchecked Sendable {
    private let inner: CaptureFileOperations
    private let lock = NSRecursiveLock()
    private var folder: URL?
    /// Bytes of each piece that a power cut leaves.
    private var forced: [String: Int64] = [:]
    /// Forced out, but not yet its entry in the folder. The next step finds it done.
    private var unlisted: [String: Int64] = [:]
    private var manifest: Data?
    private var deaths: [Bench] = [], powerCuts: [Bench] = []
    private var lastDeath = "", lastPowerCut = ""
    /// Every content the committed count has had, and those pictured with the last power cut.
    private var counts: [Data?] = [nil]
    private var countsPictured = 0

    init(_ inner: CaptureFileOperations) { self.inner = inner }

    var pictures: (deaths: [Bench], powerCuts: [Bench]) { lock.withLock { (deaths, powerCuts) } }

    func photograph() {
        lock.withLock {
            forced.merge(unlisted) { $1 }
            unlisted = [:]
            takePictures()
        }
    }

    private func takePictures() {
        guard let folder else { return }
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
        func isTemporary(_ name: String) -> Bool { name.hasPrefix(CaptureFolder.temporaryManifestPrefix) }
        func size(_ name: String) -> Int64 {
            var info = stat()
            return stat(folder.appendingPathComponent(name).path, &info) == 0 ? Int64(info.st_size) : -1
        }
        /// What decides on the recovery. The same picture twice says nothing new.
        func description(_ sizes: [String: Int64], _ manifest: Data?) -> String {
            sizes.sorted { $0.key < $1.key }.map { "\(isTemporary($0.key) ? "temporary" : $0.key) \($0.value)" }.joined(separator: "\n")
                + (manifest.map { String(decoding: $0, as: UTF8.self) } ?? "none")
        }
        func picture(_ sizes: [String: Int64], _ manifest: Data?, count: Data?) -> Bench {
            let bench = Bench()
            let copy = bench.directories.captures.appendingPathComponent(folder.lastPathComponent)
            do {
                try FileManager.default.createDirectory(at: copy, withIntermediateDirectories: true)
                for (name, size) in sizes {
                    let file = copy.appendingPathComponent(name)
                    try FileManager.default.copyItem(at: folder.appendingPathComponent(name), to: file)
                    guard truncate(file.path, size) == 0 else { throw TestFailure() }
                }
                try manifest?.write(to: copy.appendingPathComponent(CaptureFolder.manifestName))
                try count?.write(to: copy.appendingPathComponent(CommittedCount.fileName))
            } catch {
                Issue.record("No picture: \(error)")
            }
            return bench
        }

        let others = names.filter { $0 != CaptureFolder.manifestName && $0 != CommittedCount.fileName }
        let count = try? Data(contentsOf: folder.appendingPathComponent(CommittedCount.fileName))
        if let count, counts.last != count { counts.append(count) }
        let all = Dictionary(uniqueKeysWithValues: others.map { ($0, size($0)) })
        let seen = try? Data(contentsOf: folder.appendingPathComponent(CaptureFolder.manifestName))
        let death = description(all, seen) + (count.map { "\($0 as NSData)" } ?? "no count")
        if death != lastDeath {
            lastDeath = death
            deaths.append(picture(all, seen, count: count))
        }
        var left = all
        for name in others where CaptureManifest.Piece.index(ofFile: name) != nil {
            left[name] = forced[name].map { min($0, all[name] ?? 0) }
        }
        if description(left, manifest) != lastPowerCut {
            lastPowerCut = description(left, manifest)
            countsPictured = 0
        }
        for count in counts[countsPictured...] { powerCuts.append(picture(left, manifest, count: count)) }
        countsPictured = counts.count
    }

    private static func name(_ fd: Int32) -> String {
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(fd, F_GETPATH, &path) == 0 else { return "" }
        return (path.withUnsafeBufferPointer { String(cString: $0.baseAddress!) } as NSString).lastPathComponent
    }

    var operations: CaptureFileOperations {
        var files = inner
        // An odd size, so that a crash also leaves half a frame.
        files.write = { [self] fd, bytes in
            try lock.withLock {
                photograph()
                defer { photograph() }
                return try inner.write(fd, UnsafeRawBufferPointer(rebasing: bytes.prefix(7_001)))
            }
        }
        files.sync = { [self] fd in
            try lock.withLock {
                photograph()
                try inner.sync(fd)
                var info = stat()
                guard fstat(fd, &info) == 0 else { throw TestFailure() }
                let name = Self.name(fd)
                if forced[name] == nil { unlisted[name] = Int64(info.st_size) } else { forced[name] = Int64(info.st_size) }
                takePictures()
            }
        }
        files.truncate = { [self] fd, length in
            try lock.withLock {
                photograph()
                defer { photograph() }
                try inner.truncate(fd, length)
            }
        }
        files.remove = { [self] url in
            try lock.withLock {
                photograph()
                defer { photograph() }
                try inner.remove(url)
                forced[url.lastPathComponent] = nil
            }
        }
        files.overwrite = { [self] fd, bytes in
            try lock.withLock {
                photograph()
                try inner.overwrite(fd, UnsafeRawBufferPointer(rebasing: bytes.prefix(20)))
                photograph()
                try inner.overwrite(fd, bytes)
                photograph()
            }
        }
        files.writeManifest = { [self] data, url in
            try lock.withLock {
                folder = url.deletingLastPathComponent()
                photograph()
                let temporary = folder!.appendingPathComponent("\(CaptureFolder.temporaryManifestPrefix)\(UUID().uuidString)")
                try data.prefix(data.count / 2).write(to: temporary)
                photograph()
                try data.write(to: temporary)
                photograph()
                try FileManager.default.removeItem(at: temporary)
                try inner.writeManifest(data, url)
                // Renamed, and the folder not forced out.
                photograph()
                manifest = data
                photograph()
            }
        }
        return files
    }
}
