import AVCore
import AVFAudio
import Foundation
import Testing
@testable import AVCapture

/// Attacks on the manifest that is no longer written every second, on the committed count
/// and on the audio thread's tap.
///
/// `CrashAtAnyMomentTests` plays recordings that were thought out. Here chance puts them
/// together: pauses, interruptions, markers, other inputs, failing writes, cuts, removals
/// and manifests, in any order. At every step on the disk the folder is read as recovery
/// reads it, as the app's death would leave it and as a power cut would.
@Suite(.timeLimit(.minutes(5))) struct RandomRecordingTests {
    @Test(arguments: 0..<6) func nothingCommittedIsEverLost(seed: UInt64) async throws {
        _ = try await play(seed: seed, fullDisk: seed % 4 == 3)
    }

    struct Chance {
        var state: UInt64
        mutating func next(_ limit: Int) -> Int {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return Int((z ^ (z >> 31)) % UInt64(limit))
        }
    }

    /// Returns what recovery would say at each moment, without repetitions.
    func play(seed: UInt64, fullDisk: Bool) async throws -> [String] {
        var chance = Chance(state: seed &* 7_919 &+ 1)
        let bench = Bench()
        let watch = WatchedDisk(bench.disk.operations)
        var configuration = CaptureConfiguration()
        configuration.tickInterval = 1_000_000_000
        configuration.commitInterval = [0, 0.2, 0.3][chance.next(3)]
        configuration.pieceDuration = [0.1, 0.3, 0.5, 1][chance.next(4)]
        let recorder = CaptureRecorder(
            directories: bench.directories, encoders: bench.encoders, library: bench.library, makeSource: { bench.source },
            clock: bench.clock, storage: bench.storage, configuration: configuration, files: watch.operations,
            hook: { _ in watch.look() }
        )
        let id = try await recorder.start(RecordingOptions(audioOnly: true))
        watch.folder = CaptureFolder(captures: bench.directories.captures, id: id, files: .live)
        var manifestsFail = false, manifestsFailed = false
        for step in 0..<22 {
            guard await recorder.status().phase != .idle else { break }
            let what = chance.next(14)
            watch.note("step \(step): \(what)")
            switch what {
            case 0: await recorder.addMarker()
            case 1:
                if await recorder.status().phase == .recording { try? await recorder.pause() }
            case 2:
                bench.source.send(.interruptionBegan)
            case 3:
                let name = ["Headset", "Car", "Desk"][chance.next(3)]
                bench.source.send(.inputChanged(AudioInputDescriptor(name: name), needsReopen: chance.next(2) == 0))
            case 4: bench.clock.advance(2)
            case 5: bench.disk.failWrites([EIO])
            case 6: bench.disk.failTruncates(chance.next(2) == 0)
            case 7: bench.disk.forbidRemoving(chance.next(2) == 0)
            case 8:
                manifestsFail.toggle()
                manifestsFailed = true
                bench.disk.failManifests(manifestsFail ? Array(repeating: fullDisk ? ENOSPC : EIO, count: 100_000) : [])
            default: break
            }
            await recorder.settle()
            if await [.paused, .interrupted].contains(recorder.status().phase), chance.next(2) == 0 {
                bench.clock.advance(30)
                if chance.next(3) == 0 { await recorder.addMarker() }
                bench.source.send(.interruptionEnded(shouldResume: true))
                await recorder.settle()
                if await recorder.status().phase == .paused { try? await recorder.resume() }
                await recorder.settle()
            }
            for _ in 0..<chance.next(6) {
                bench.source.deliver(seconds: 0.1)
                await recorder.tick()
            }
            await recorder.settle()

            let status = await recorder.status()
            guard status.phase != .idle, status.phase != .stopping else { break }
            // What was shown as recorded has to be there from now on.
            let shown = PCMFormat.capture.frames(in: status.capturedDuration)
            watch.promise(shown)
            watch.look()
            if !manifestsFailed, let raw = watch.folder?.examine().raw {
                // A marker is written at once, a gap with the audio that ends it.
                #expect(raw.manifest.markers == status.markers, "seed \(seed), step \(step)")
                #expect(raw.manifest.gaps == Array(status.gaps.prefix(raw.manifest.gaps.count)), "seed \(seed), step \(step)")
            }
            // And with damage: a piece that lost its end, or is gone.
            let pieces = watch.pieces
            if !pieces.isEmpty {
                let piece = pieces[chance.next(pieces.count)], thousandth = chance.next(1_300)
                watch.lookWithDamage(to: piece, thousandth: thousandth)
            }
        }
        bench.disk.failManifests([])
        bench.disk.forbidRemoving(false)
        switch chance.next(3) {
        case 0 where await ![.idle, .stopping].contains(recorder.status().phase):
            watch.endsNow()
            try? await recorder.discard()
            #expect(!bench.exists(id) && bench.library.saved.isEmpty)
        case 1 where await recorder.status().phase != .idle:
            let shown = await recorder.status().capturedDuration
            let stopped = try? await recorder.stop()
            if let stopped {
                let entry = try #require(bench.library.saved.first)
                #expect(entry.samples == Array(WatchedDisk.sound.prefix(entry.samples.count)))
                #expect(near(stopped.duration, PCMFormat.capture.duration(ofFrames: Int64(entry.samples.count))))
                #expect(stopped.duration >= shown)
            } else {
                #expect(shown == 0)
            }
        default: recorder.simulateProcessDeath()
        }
        for problem in watch.problems { Issue.record("seed \(seed): \(problem)") }
        return watch.history
    }
}

@Suite(.timeLimit(.minutes(5))) struct CountOnlyWriteTests {
    enum Way: CaseIterable { case stop, pause, interruption }

    /// All audio is committed and only the manifest's count is old. Recovery does not need
    /// that count, so having no room for it for a moment says nothing about the recording.
    @Test(
        .disabled("Not fixed yet: a full disk at the write of the count alone ends the recording and calls it storageFull, although all audio is safe."),
        arguments: Way.allCases
    ) func noRoomForTheCountAloneEndsNothing(_ way: Way) async throws {
        let bench = Bench()
        let recorder = bench.recorder(configure: { $0.commitInterval = 0 })
        _ = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 2)
        #expect(await near(recorder.status().capturedDuration, 2))
        bench.disk.failManifests([ENOSPC])
        switch way {
        case .stop: break
        case .pause:
            #expect(await failure { () async throws(RecorderError) in try await recorder.pause() } == nil)
            #expect(await recorder.status().phase == .paused)
        case .interruption:
            bench.source.send(.interruptionBegan)
            await recorder.settle()
            #expect(await recorder.status().phase == .interrupted)
        }
        if way != .stop { bench.disk.failManifests([]) }
        if await recorder.status().phase != .idle { _ = try? await recorder.stop() }
        try await until("the save") { bench.library.saved.count == 1 }
        let entry = try #require(bench.library.saved.first)
        #expect(isPattern(entry.samples, seconds: 2))
        #expect(entry.capture.endReason == .stopped)
    }
}

@Suite(.timeLimit(.minutes(5))) struct StaleManifestTests {
    /// The end of the open piece is gone, with a marker in it. The recovery is cut short
    /// before and after its manifest, and the third one begins from the pieces again.
    @Test func aRecoveryOfARecoverySaysTheSame() async throws {
        let bench = Bench()
        let recorder = bench.recorder(configure: { $0.commitInterval = 0; $0.pieceDuration = 1 })
        let id = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 1.3)
        await recorder.addMarker()
        await bench.record(recorder, seconds: 0.4)
        await recorder.addMarker()
        await bench.record(recorder, seconds: 0.2)
        #expect(try bench.manifest(id).duration < 1.8)
        #expect(truncate(bench.pieceURL(id, 2).path, 48_000) == 0)
        for step in [CaptureStep.encoded, .markedEncoded] {
            let crash = CrashPoint(step)
            let next = bench.recorder(hook: crash.hook)
            Task { _ = try? await next.recover(id) }
            await crash.wait()
        }
        try Data([1]).write(to: bench.folder(id).appendingPathComponent("recording.raw"))
        _ = try await bench.recorder().recover(id)
        let entry = try #require(bench.library.saved.first)
        #expect(isPattern(entry.samples, seconds: 1.5))
        #expect(entry.capture.gaps.count == 1)
        #expect(near(entry.capture.gaps.first?.position, 1.5) && near(entry.capture.gaps.first?.duration, 0.4))
        #expect(entry.capture.markers.count == 2)
        #expect(near(entry.capture.markers.first, 1.3) && near(entry.capture.markers.last, 1.5))
        #expect(!bench.exists(id))
    }

    /// Three hours, a commit a second, a piece a minute. A "second" is short here, so that
    /// the test is.
    @Test func threeHours() throws {
        let bench = Bench()
        let folder = CaptureFolder(captures: bench.directories.captures, id: CaptureSessionID(rawValue: "long"), files: bench.disk.operations)
        try folder.create()
        let second = 24
        let writer = CaptureWriter(
            folder: folder, manifest: CaptureManifest(sessionID: folder.id, startedAt: ManualClock.start, audioOnly: false),
            pieceDuration: Double(60 * second) / 48_000
        )
        try writer.writeManifest()
        let sound = SyntheticAudioSource.samples(0..<Int64(10_800 * second))
        for commit in 0..<10_800 {
            try writer.append(Array(sound[(commit * second)..<((commit + 1) * second)]))
            try writer.writeManifestIfNeeded()
            writer.rollIfNeeded()
            guard commit % 997 == 0 || commit % 1_800 < 2 || commit == 10_799 else { continue }
            guard case .recoverable(let manifest, _, _) = folder.inspect() else { Issue.record("not recoverable"); return }
            #expect(manifest.frames == Int64((commit + 1) * second) && manifest.gaps.isEmpty)
        }
        guard case .recoverable(let manifest, _, _) = folder.inspect() else { return }
        #expect(manifest.pieces.map(\.index) == Array(1...180))
        var samples: [Int16] = []
        for piece in manifest.pieces { _ = try folder.read(piece, format: manifest.format, skipping: []) { samples += $0 } }
        #expect(samples == sound)
    }

    /// Deleting is cut short when the pieces are gone and the manifest too: neither the count
    /// nor the lock file brings a capture back.
    @Test func theCountAloneBringsNothingBack() async throws {
        let bench = Bench()
        let recorder = bench.recorder(configure: { $0.commitInterval = 0 })
        let id = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 1)
        recorder.simulateProcessDeath()
        for name in bench.files(id) where !["committed.count", "capture.lock"].contains(name) {
            try FileManager.default.removeItem(at: bench.folder(id).appendingPathComponent(name))
        }
        #expect(bench.files(id).contains("committed.count"))
        let next = bench.recorder()
        #expect(await next.keptCaptures().captures.isEmpty)
        #expect(!bench.exists(id))
    }
}

@Suite(.timeLimit(.minutes(5))) struct TapUnderPressureTests {
    /// One audio thread that never stops, a new tap again and again, another channel count
    /// and length each time, and a reader that is too slow. What was read and what was
    /// counted as dropped is together exactly what the taps handed over, in order.
    @Test func reopeningWhileTheInboxOverflowsLosesNoCount() async throws {
        final class Shared: @unchecked Sendable {
            let lock = NSLock()
            var tap: MicrophoneTap?
            /// How many sounds the audio thread may play, and has played.
            var allowed = 0, played = 0
            /// The first sample of each buffer that a tap handed over.
            var handedOver: [(number: Int, count: Int)] = []
        }
        let shared = Shared(), inbox = AudioInbox(clock: ManualClock(), sampleLimit: 4_000)
        func newTap() -> MicrophoneTap {
            MicrophoneTap { event in
                guard case .audio(let samples) = event, let first = samples.first else { return }
                shared.lock.withLock { shared.handedOver.append((Int(first), samples.count)) }
                inbox.deliver(event)
            }
        }
        shared.tap = newTap()
        let shapes = [(1, 480), (2, 960), (4, 64), (2, 1_200), (1, 1), (2, 31)]
        nonisolated(unsafe) let sounds = try (1...12_000).map { number in
            let (channels, frames) = shapes[number % shapes.count]
            let layout = try #require(AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | UInt32(channels)))
            let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channelLayout: layout)
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)))
            buffer.frameLength = AVAudioFrameCount(frames)
            for channel in 0..<channels { for frame in 0..<frames { buffer.floatChannelData![channel][frame] = Float(number) / 32_768 } }
            return buffer
        }
        Thread.detachNewThread {
            for (index, sound) in sounds.enumerated() {
                while shared.lock.withLock({ shared.allowed }) <= index { usleep(20) }
                let tap = shared.lock.withLock { shared.tap }
                tap?.take(sound)
                shared.lock.withLock { shared.played = index + 1 }
            }
        }
        var read: [(number: Int, count: Int, dropped: Int)] = []
        func readAll() {
            while let item = inbox.next() {
                guard case .audio(let samples) = item.event else { Issue.record("not audio"); return }
                #expect(samples.allSatisfy { $0 == samples[0] })
                read.append((Int(samples[0]), samples.count, item.dropped))
            }
        }
        for round in 1...150 {
            // The tap is closed while the thread plays.
            shared.lock.withLock { shared.allowed = round * 80 - 40 }
            if round % 3 > 0 { try await Task.sleep(for: .microseconds(50 * (round % 5))) }
            let old = shared.lock.withLock { shared.tap }
            old?.finish()
            let after = shared.lock.withLock { shared.handedOver.count }
            try await until("the thread's calls of the closed tap") { shared.lock.withLock { shared.played == shared.allowed } }
            #expect(shared.lock.withLock { shared.handedOver.count } == after)
            let new = newTap()
            shared.lock.withLock { shared.tap = new; shared.allowed = round * 80 }
            readAll()
            try await until("the new tap's audio") { shared.lock.withLock { shared.played == shared.allowed } }
            if round % 2 == 0 { readAll() }
        }
        shared.tap?.finish()
        readAll()
        let trailing = inbox.takeTrailingDrop()

        // Goes through what was handed over and finds each item, with the drop before it.
        var place = 0
        for item in read {
            var dropped = 0
            while place < shared.handedOver.count, shared.handedOver[place].number != item.number {
                dropped += shared.handedOver[place].count
                place += 1
            }
            guard place < shared.handedOver.count else { Issue.record("out of order or twice: \(item.number)"); return }
            #expect(shared.handedOver[place].count == item.count && item.dropped == dropped)
            place += 1
        }
        #expect(trailing == shared.handedOver[place...].reduce(0) { $0 + $1.count })
        #expect(zip(shared.handedOver, shared.handedOver.dropFirst()).allSatisfy { $0.number < $1.number })
        #expect(!read.isEmpty && read.contains { $0.dropped > 0 })
    }
}

/// A disk that lets recovery look at the folder before and after everything it does.
private final class WatchedDisk: @unchecked Sendable {
    static let sound = pattern(seconds: 12)
    private let inner: CaptureFileOperations
    private let lock = NSRecursiveLock()
    private var place: CaptureFolder?
    private var promised: Int64 = 0
    private var ends = false
    private var forced: [String: Int64] = [:]
    private var manifest: Data?
    private var lines: [String] = [], found: [String] = []
    private var lastStep = ""
    private var last: [String: String] = [:]
    private var lastSeen = ""

    init(_ inner: CaptureFileOperations) { self.inner = inner }

    var folder: CaptureFolder? {
        get { lock.withLock { place } }
        set { lock.withLock { place = newValue } }
    }
    var history: [String] { lock.withLock { lines } }
    var problems: [String] { lock.withLock { found } }
    func note(_ text: String) { lock.withLock { lastStep = text; lines.append(text); last = [:]; lastSeen = "" } }
    func promise(_ frames: Int64) { lock.withLock { promised = frames } }
    func endsNow() { lock.withLock { ends = true } }
    var pieces: [Int] {
        lock.withLock { names().compactMap(CaptureManifest.Piece.index(ofFile:)).sorted() }
    }

    private func names() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: place?.url.path ?? "")) ?? []).sorted()
    }

    func look() {
        lock.withLock {
            guard let place, place.exists else { return }
            // The same bytes say the same.
            let now = names().map { name -> String in
                let file = place.url.appendingPathComponent(name)
                var info = stat()
                _ = stat(file.path, &info)
                let content = name.hasSuffix(".pcm") || name.hasPrefix("recording.") ? nil : try? Data(contentsOf: file)
                return "\(name) \(info.st_size) \(forced[name] ?? -1) \(content?.base64EncodedString() ?? "")"
            }.joined(separator: "\n") + "\(manifest?.base64EncodedString() ?? "") \(promised) \(ends)"
            guard now != lastSeen else { return }
            lastSeen = now
            judge(place, "death")
            // Everything that was not forced out is gone; the committed count never was.
            powerCut(withCount: true)
            powerCut(withCount: false)
        }
    }

    private func powerCut(withCount: Bool) {
        copied { copy in
            for name in names() where CaptureManifest.Piece.index(ofFile: name) != nil {
                let file = copy.url.appendingPathComponent(name)
                guard let size = forced[name] else { try FileManager.default.removeItem(at: file); continue }
                guard truncate(file.path, min(size, Int64(try Data(contentsOf: file).count))) == 0 else { throw TestFailure() }
            }
            try? FileManager.default.removeItem(at: copy.manifestURL)
            try manifest?.write(to: copy.manifestURL)
            if !withCount { try? FileManager.default.removeItem(at: copy.url.appendingPathComponent("committed.count")) }
            judge(copy, withCount ? "power" : "power, no count")
        }
    }

    func lookWithDamage(to piece: Int, thousandth: Int) {
        lock.withLock {
            copied { copy in
                let file = copy.pieceURL(piece)
                let frames = Int64(try Data(contentsOf: file).count / 2)
                if thousandth >= 1_000 { try FileManager.default.removeItem(at: file) } else {
                    guard truncate(file.path, frames * Int64(thousandth) / 1_000 * 2) == 0 else { throw TestFailure() }
                }
                let seen = copy.examine()
                let gaps = seen.raw?.manifest.gaps.map { "\($0.reason) \(Int(($0.position * 1e4).rounded()))+\(Int(($0.duration * 1e4).rounded()))" }
                lines.append("damage \(piece) \(thousandth): \(gaps ?? []) \(seen.raw?.incomplete.sorted() ?? []) \(seen.raw?.manifest.frames ?? -1)")
            }
        }
    }

    private func copied(_ body: (CaptureFolder) throws -> Void) {
        guard let place else { return }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("review-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let copy = root.appendingPathComponent(place.url.lastPathComponent)
            try FileManager.default.copyItem(at: place.url, to: copy)
            try body(CaptureFolder(url: copy, files: .live))
        } catch { found.append("no picture at \(lastStep): \(error)") }
    }

    private func judge(_ folder: CaptureFolder, _ kind: String) {
        let seen = folder.examine()
        var line: String
        switch seen.finding {
        case .recoverable(let manifest, let file, _):
            var samples: [Int16] = []
            for piece in manifest.pieces {
                _ = try? folder.read(piece, format: manifest.format, skipping: []) { samples += $0 }
            }
            if samples != Array(Self.sound.prefix(samples.count)) { found.append("\(kind), \(lastStep): other samples") }
            if samples.count < promised { found.append("\(kind), \(lastStep): \(samples.count) of \(promised) frames") }
            if seen.raw?.incomplete.isEmpty == false { found.append("\(kind), \(lastStep): a loss that is none") }
            line = "\(manifest.startedAt.timeIntervalSince1970) \(manifest.input?.name ?? "-") \(manifest.markers) \(manifest.gaps.map { "\($0.reason) \($0.position) \($0.duration)" }) \(manifest.endReason.map { "\($0)" } ?? "-") \(file != nil)"
            line += " | \(samples.count)"
        case .saved, .discarded:
            line = "over"
        case .empty:
            if promised > 0, !ends { found.append("\(kind), \(lastStep): empty") }
            line = "empty"
        case .damaged(let reason, _):
            found.append("\(kind), \(lastStep): damaged, \(reason)")
            line = "damaged"
        }
        if last[kind] != line {
            last[kind] = line
            lines.append("\(kind): \(line)")
        }
    }

    private static func name(_ fd: Int32) -> String {
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(fd, F_GETPATH, &path) == 0 else { return "" }
        return (path.withUnsafeBufferPointer { String(cString: $0.baseAddress!) } as NSString).lastPathComponent
    }

    private func watched<Value>(_ work: () throws -> Value) rethrows -> Value {
        try lock.withLock {
            look()
            defer { look() }
            return try work()
        }
    }

    var operations: CaptureFileOperations {
        var files = inner
        files.write = { [self] fd, bytes in try watched { try inner.write(fd, UnsafeRawBufferPointer(rebasing: bytes.prefix(7_001))) } }
        files.sync = { [self] fd in
            try watched {
                try inner.sync(fd)
                var info = stat()
                guard fstat(fd, &info) == 0 else { throw TestFailure() }
                forced[Self.name(fd)] = Int64(info.st_size)
            }
        }
        files.truncate = { [self] fd, length in try watched { try inner.truncate(fd, length) } }
        files.remove = { [self] url in
            try watched {
                try inner.remove(url)
                forced[url.lastPathComponent] = nil
            }
        }
        files.overwrite = { [self] fd, bytes in
            try watched {
                try inner.overwrite(fd, UnsafeRawBufferPointer(rebasing: bytes.prefix(20)))
                look()
                try inner.overwrite(fd, bytes)
            }
        }
        files.writeManifest = { [self] data, url in
            try watched {
                try inner.writeManifest(data, url)
                look()
                manifest = data
            }
        }
        return files
    }
}
