import AVCore
import Foundation
import Testing
@testable import AVCapture

/// Rarer ways to lose audio, or to say something that is not true.
@Suite(.timeLimit(.minutes(5))) struct DamageAndHonestyTests {
    /// Manifests cannot be written for a while, but audio can. Then one audio write
    /// fails, a new piece starts, and the app dies. The first piece holds more
    /// committed audio than the old manifest knows.
    @Test func audioCommittedAfterTheLastManifestIsNotDropped() async throws {
        let bench = Bench()
        let recorder = bench.recorder(configure: { $0.commitInterval = 0 })
        let id = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 1)
        bench.disk.failManifests(Array(repeating: EIO, count: 1_000))
        await bench.record(recorder, seconds: 1)
        bench.disk.failWrites([EIO])
        await bench.record(recorder, seconds: 1)
        #expect(await recorder.status().capturedDuration == 3)
        #expect(bench.files(id).filter { $0.hasSuffix(".pcm") }.count == 2)

        bench.disk.failManifests([])
        _ = try await bench.recorder().recover(id)
        #expect(isPattern(bench.library.saved.first?.samples, seconds: 3))
    }

    /// The status right after the failed write, before the recording ends by itself.
    @Test(arguments: [ENOSPC, EIO]) func aRecordingThatCannotBeWrittenNeverLooksAlive(_ error: Int32) async throws {
        let bench = Bench()
        let recorder = bench.recorder(configure: { $0.commitInterval = 0 })
        _ = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 1)
        let stream = await recorder.statusStream()
        bench.disk.failAllWrites(error)
        await bench.record(recorder, seconds: 0.1)
        try await until("the end") { await recorder.status().phase == .idle }
        var seen: [RecorderStatus] = []
        for await status in stream {
            seen.append(status)
            if status.phase == .idle { break }
        }
        let afterTheFailure = seen.filter { $0.warnings.contains(.writeFailed) }
        #expect(!afterTheFailure.isEmpty)
        #expect(!afterTheFailure.contains { $0.phase == .recording && $0.audioArriving })
    }

    /// The recording ends by itself, and the user presses Stop or Discard while it is
    /// being saved. The save goes on: Stop gets its result, Discard is told it lost.
    @Test func stopAndDiscardWhileARecordingEndsByItself() async throws {
        let bench = Bench()
        let gate = AsyncStream<Void>.makeStream()
        let recorder = bench.recorder(hook: { step in if step == .encoded { for await _ in gate.stream {} } })
        let events = await recorder.eventStream()
        _ = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 1)
        bench.source.send(.interruptionBegan)
        await recorder.settle()
        bench.clock.advance(31 * 60)
        await recorder.tick()
        #expect(await recorder.status().phase == .stopping)
        #expect(await failure { () async throws(RecorderError) in try await recorder.discard() } == .superseded)
        // Stop has begun to wait before the recorder answers `status`.
        let stop = Task.immediate { try await recorder.stop() }
        _ = await recorder.status()
        gate.continuation.finish()
        let stopped = try await stop.value
        #expect(stopped.endReason == .interruptionNotResumed)
        #expect(isPattern(bench.library.saved.first?.samples, seconds: 1))
        #expect(bench.library.calls == 1)
        for await event in events where event != .interrupted {
            #expect(event == .endedEarly(stopped))
            break
        }
    }

    /// The disk hangs in a write. No audio reaches it, and the app should be told. The
    /// recorder itself is stuck in that write, so only its watchdog can do it.
    @Test func aHangingDiskIsNoticed() async throws {
        let bench = Bench()
        let hang = DispatchSemaphore(value: 0)
        // A test that fails half way must not leave the recorder's queue blocked.
        defer { hang.signal() }
        let hangs = Flag(), isHanging = Flag()
        var files = bench.disk.operations
        let write = files.write
        files.write = { fd, bytes in
            if hangs.isSet { hangs.isSet = false; isHanging.isSet = true; hang.wait() }
            return try write(fd, bytes)
        }
        var configuration = CaptureConfiguration()
        configuration.watchdogInterval = 0.2
        configuration.tickInterval = 0.05
        configuration.commitInterval = 0
        // Nothing is dropped, however long the watchdog takes to get its turn.
        configuration.memoryLimit = 100_000
        let recorder = CaptureRecorder(
            directories: bench.directories, encoders: bench.encoders, library: bench.library, makeSource: { bench.source },
            clock: bench.clock, storage: bench.storage, configuration: configuration, files: files, hook: nil
        )
        let last = LastStatus()
        let stream = await recorder.statusStream()
        let listener = Task { for await status in stream { last.value = status } }
        defer { listener.cancel() }
        _ = try await recorder.start(RecordingOptions())
        // Time passes only here, and always with audio.
        func deliver() { bench.clock.advance(0.1); bench.source.deliver(seconds: 0.1) }
        deliver()
        try await until("audio") { last.value?.audioArriving == true }
        hangs.isSet = true
        deliver()
        try await until("the hanging write") { isHanging.isSet }
        try await until("the warning") {
            deliver()
            return last.value?.warnings == [.storageSlow]
        }
        #expect(last.value?.audioArriving == false)
        #expect(last.value?.phase == .recording)
        // Somebody who asks now, or looks for the first time, hears the same.
        let asked = await recorder.status()
        #expect(asked.audioArriving == false && asked.warnings == [.storageSlow])
        var late = await recorder.statusStream().makeAsyncIterator()
        #expect(await late.next()?.warnings == [.storageSlow])

        // Writes flow again.
        hang.signal()
        try await until("the end of the warning") { last.value?.warnings == [] && last.value?.audioArriving == true }
        #expect(await recorder.status().warnings.isEmpty)
        #expect(await recorder.status().gaps.isEmpty)
        try await recorder.discard()
    }

    /// More audio than the queue holds arrives while the disk hangs. What is dropped
    /// has to show as a gap of the right length.
    @Test func audioDroppedBehindAHangingDiskBecomesAGap() async throws {
        let clock = ManualClock()
        let bench = Bench()
        let inbox = AudioInbox(clock: clock, sampleLimit: 48_000)
        for _ in 0..<30 { clock.advance(0.1); inbox.deliver(.audio([Int16](repeating: 1, count: 4_800))) }
        var kept = 0
        while let item = inbox.next() { if case .audio(let samples) = item.event { kept += samples.count } }
        #expect(kept == 48_000)

        // The recorder sees the same jump between arrival times.
        let recorder = bench.recorder()
        _ = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 1)
        bench.clock.advance(2)
        await bench.record(recorder, seconds: 1)
        _ = try await recorder.stop()
        let gaps = try #require(bench.library.saved.first).capture.gaps
        #expect(gaps.map(\.reason) == [.unknown] && near(gaps.first?.position, 1) && near(gaps.first?.duration, 2))
    }

    /// The same with the real recorder: the disk hangs until memory is full.
    @Test func audioDroppedWhileTheDiskHangsIsMarkedWithItsReasonAndLength() async throws {
        let bench = Bench()
        let hang = DispatchSemaphore(value: 0)
        defer { hang.signal() }
        let hangs = Flag(), isHanging = Flag()
        var files = bench.disk.operations
        let write = files.write
        files.write = { fd, bytes in
            if hangs.isSet { hangs.isSet = false; isHanging.isSet = true; hang.wait() }
            return try write(fd, bytes)
        }
        var configuration = CaptureConfiguration()
        configuration.tickInterval = 1_000_000_000
        configuration.commitInterval = 0
        configuration.memoryLimit = 2
        let recorder = CaptureRecorder(
            directories: bench.directories, encoders: bench.encoders, library: bench.library, makeSource: { bench.source },
            clock: bench.clock, storage: bench.storage, configuration: configuration, files: files, hook: nil
        )
        _ = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 1)
        func deliver(_ seconds: Double) {
            for _ in 0..<Int((seconds * 10).rounded()) { bench.clock.advance(0.1); bench.source.deliver(seconds: 0.1) }
        }
        hangs.isSet = true
        deliver(0.1)
        try await until("the hanging write") { isHanging.isSet }
        deliver(5)
        hang.signal()
        await recorder.settle()
        await bench.record(recorder, seconds: 1)
        let gaps = await recorder.status().gaps
        #expect(gaps.map(\.reason) == [.storageStall])
        #expect(near(gaps.first?.position, 3.1) && near(gaps.first?.duration, 3))
        let stopped = try await recorder.stop()
        #expect(near(stopped.duration, 4.1))
        #expect(bench.library.saved.first?.capture.gaps == gaps)
        #expect(bench.library.saved.first?.samples == SyntheticAudioSource.samples(0..<148_800) + SyntheticAudioSource.samples(292_800..<340_800))
    }

    /// Without a manifest nothing says how long the missing piece was.
    @Test func aMissingPieceWithoutAManifestIsMarked() async throws {
        let bench = Bench()
        let recorder = bench.recorder(configure: { $0.pieceDuration = 1; $0.commitInterval = 0 })
        let id = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 3.5)
        try FileManager.default.removeItem(at: bench.pieceURL(id, 2))
        try FileManager.default.removeItem(at: bench.folder(id).appendingPathComponent("manifest.json"))
        _ = try await bench.recorder().recover(id)
        let capture = try #require(bench.library.saved.first).capture
        #expect(capture.gaps == [CaptureGap(position: 1, duration: 0, reason: .unknown)])
    }

    enum FalsePiece: CaseIterable { case link, brokenLink, pipe, folder }

    private func put(_ kind: FalsePiece, at piece: URL, _ bench: Bench) throws {
        try? FileManager.default.removeItem(at: piece)
        switch kind {
        case .link:
            // To audio that is not this recording's.
            let elsewhere = bench.root.appendingPathComponent("elsewhere")
            try Data(repeating: 1, count: 96_000).write(to: elsewhere)
            try FileManager.default.createSymbolicLink(at: piece, withDestinationURL: elsewhere)
        case .brokenLink:
            try FileManager.default.createSymbolicLink(at: piece, withDestinationURL: bench.root.appendingPathComponent("nowhere"))
        case .pipe: #expect(mkfifo(piece.path, 0o644) == 0)
        case .folder: try FileManager.default.createDirectory(at: piece, withIntermediateDirectories: false)
        }
    }

    /// Only a plain file is a piece. Anything else counts as a missing one: the others are
    /// recovered, and the gap shows.
    @Test(arguments: FalsePiece.allCases, [true, false])
    func whatIsNoPlainFileIsAMissingPiece(_ kind: FalsePiece, hasManifest: Bool) async throws {
        let bench = Bench()
        let recorder = bench.recorder(configure: { $0.pieceDuration = 1; $0.commitInterval = 0 })
        let id = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 3.5)
        try put(kind, at: bench.pieceURL(id, 2), bench)
        if !hasManifest { try FileManager.default.removeItem(at: bench.folder(id).appendingPathComponent("manifest.json")) }
        _ = try await bench.recorder().recover(id)
        let saved = try #require(bench.library.saved.first)
        #expect(saved.capture.gaps.count == 1)
        #expect(near(saved.capture.gaps.first?.position, 1) && near(saved.capture.gaps.first?.duration, hasManifest ? 1 : 0))
        #expect(saved.samples == SyntheticAudioSource.samples(0..<48_000) + SyntheticAudioSource.samples(96_000..<168_000))
    }

    /// Alone in the folder it is no audio, but not "nothing was recorded" either: that folder
    /// would be deleted.
    @Test(arguments: FalsePiece.allCases, [true, false])
    func aFolderWithOnlyAFalsePieceIsKept(_ kind: FalsePiece, hasManifest: Bool) async throws {
        let bench = Bench()
        let folder = CaptureFolder(captures: bench.directories.captures, id: CaptureSessionID(), files: .live)
        try FileManager.default.createDirectory(at: folder.url, withIntermediateDirectories: true)
        if hasManifest { try CaptureManifest(sessionID: folder.id, startedAt: ManualClock.start, audioOnly: false).data().write(to: folder.manifestURL) }
        guard case .empty = folder.inspect() else { Issue.record("empty without the piece"); return }
        try put(kind, at: folder.pieceURL(1), bench)
        guard case .damaged(.noAudioFound, _) = folder.inspect() else { Issue.record("\(folder.inspect())"); return }
        _ = await bench.recorder().recoverableCaptures()
        #expect(bench.exists(folder.id))
    }

    /// It takes the place of a piece after the folder was looked at.
    @Test(arguments: FalsePiece.allCases) func aFalsePieceIsNotRead(_ kind: FalsePiece) throws {
        let bench = Bench()
        let folder = CaptureFolder(captures: bench.directories.captures, id: CaptureSessionID(), files: .live)
        try FileManager.default.createDirectory(at: folder.url, withIntermediateDirectories: true)
        let url = folder.pieceURL(1)
        try put(kind, at: url, bench)
        // So that a reader would get something from the pipe and not wait for ever.
        let pipe = kind == .pipe ? open(url.path, O_RDWR) : -1
        defer { if pipe >= 0 { close(pipe) } }
        if pipe >= 0 { #expect(Darwin.write(pipe, [1, 2, 3, 4], 4) == 4) }
        let piece = CaptureManifest.Piece(index: 1, frames: 2, state: .closed)
        var manifest = CaptureManifest(sessionID: folder.id, startedAt: ManualClock.start, audioOnly: false)
        manifest.pieces = [piece]
        #expect(!folder.canRead(.init(manifest: manifest)))
        #expect(try folder.read(piece, format: .capture, skipping: [ENOENT, EIO]) { _ in Issue.record("read") } == 0)
    }

    /// A piece that is only locked now is not gone: the capture stays for later.
    @Test func aPieceThatCannotBeOpenedNowIsNotAMissingOne() async throws {
        let bench = Bench()
        let recorder = bench.recorder(configure: { $0.pieceDuration = 1; $0.commitInterval = 0 })
        let id = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 2.5)
        #expect(chmod(bench.pieceURL(id, 2).path, 0) == 0)
        let next = bench.recorder()
        #expect(await failure { () async throws(RecorderError) in try await next.recover(id) } != nil)
        #expect(bench.library.saved.isEmpty && bench.exists(id))
        #expect(chmod(bench.pieceURL(id, 2).path, 0o644) == 0)
        _ = try await next.recover(id)
        #expect(isPattern(bench.library.saved.first?.samples, seconds: 2.5))
    }

    /// A failed write skips no number, so that it does not look like lost audio.
    @Test func aFailedNewPieceLeavesNoHole() async throws {
        let bench = Bench()
        let recorder = bench.recorder(configure: { $0.pieceDuration = 1; $0.commitInterval = 0 })
        let id = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 1)
        bench.disk.failWrites([EIO])
        await bench.record(recorder, seconds: 1)
        try FileManager.default.removeItem(at: bench.folder(id).appendingPathComponent("manifest.json"))
        _ = try await bench.recorder().recover(id)
        #expect(bench.library.saved.first?.capture.gaps == [])
        #expect(isPattern(bench.library.saved.first?.samples, seconds: 2))
    }

    enum FailedCut: CaseIterable { case refused, notSynced }

    /// A write fails half way and the rest cannot be cut off the piece, or the cut does
    /// not survive a power cut. The same audio goes into the next piece, and it must
    /// not be found twice, also when the manifest cannot be written for a while.
    @Test(arguments: FailedCut.allCases, [true, false])
    func audioWrittenAgainIsNeverFoundTwice(_ cut: FailedCut, manifestsWork: Bool) async throws {
        let bench = Bench()
        let recorder = bench.recorder(configure: { $0.commitInterval = 0 })
        let id = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 1)
        if cut == .refused { bench.disk.failTruncates(true) } else { bench.disk.loseUnsyncedTruncates() }
        bench.disk.failWrites([EIO])
        if !manifestsWork { bench.disk.failManifests(Array(repeating: EIO, count: 1_000)) }
        await bench.record(recorder, seconds: 1)
        let captured = await recorder.status().capturedDuration

        // The app dies here.
        bench.disk.failManifests([])
        _ = try await bench.recorder().recover(id)
        let samples = try #require(bench.library.saved.first?.samples)
        #expect(samples == SyntheticAudioSource.samples(0..<Int64(samples.count)))
        // Nobody can say what counts: rather an early end than a wrong recording.
        if cut == .refused, !manifestsWork {
            #expect(captured == 0 && samples.count >= 48_000)
        } else {
            #expect(near(captured, 2) && samples.count == 96_000)
        }
    }

    /// The manifest says that the end of the failed piece does not count. When it is lost
    /// too, the note beside the piece still does.
    @Test func audioWrittenAgainIsNotFoundTwiceWithoutTheManifest() async throws {
        let bench = Bench()
        let recorder = bench.recorder(configure: { $0.commitInterval = 0 })
        let id = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 1)
        bench.disk.failTruncates(true)
        bench.disk.failWrites([EIO])
        await bench.record(recorder, seconds: 1)
        try FileManager.default.removeItem(at: bench.folder(id).appendingPathComponent("manifest.json"))
        _ = try await bench.recorder().recover(id)
        let samples = try #require(bench.library.saved.first?.samples)
        #expect(samples == SyntheticAudioSource.samples(0..<96_000))
    }

    /// The audio could not be written again, so the end of the failed piece is its only
    /// copy, and nothing may say that it does not count.
    @Test func theEndOfAFailedPieceIsKeptWhenItIsTheOnlyCopy() async throws {
        let bench = Bench()
        bench.library.failNext()
        let recorder = bench.recorder(configure: { $0.commitInterval = 0 })
        let id = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 1)
        bench.disk.failTruncates(true)
        bench.disk.failWrites([EIO, EIO])
        await bench.record(recorder, seconds: 0.1)
        try await until("the end") { await recorder.status().phase == .idle }
        try FileManager.default.removeItem(at: bench.folder(id).appendingPathComponent("manifest.json"))
        _ = try await bench.recorder().recover(id)
        // The failing disk took 1001 bytes.
        #expect(bench.library.saved.first?.samples == SyntheticAudioSource.samples(0..<48_500))
    }

    /// The same when it was written again, but the piece that has it is gone since.
    @Test func theEndOfAFailedPieceCountsAgainWithoutTheNextPiece() async throws {
        let bench = Bench()
        let recorder = bench.recorder(configure: { $0.commitInterval = 0 })
        let id = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 1)
        bench.disk.failTruncates(true)
        bench.disk.failWrites([EIO])
        await bench.record(recorder, seconds: 1)
        try FileManager.default.removeItem(at: bench.folder(id).appendingPathComponent("manifest.json"))
        try FileManager.default.removeItem(at: bench.pieceURL(id, 2))
        _ = try await bench.recorder().recover(id)
        #expect(bench.library.saved.first?.samples == SyntheticAudioSource.samples(0..<48_500))
    }

    /// The same for the first write of a new piece, whose file cannot be removed.
    @Test(arguments: [true, false], [true, false])
    func aFailedNewPieceThatStaysIsNotCounted(truncateWorks: Bool, manifestIsLost: Bool) async throws {
        let bench = Bench()
        let recorder = bench.recorder(configure: { $0.pieceDuration = 1; $0.commitInterval = 0 })
        let id = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 1)
        bench.disk.failTruncates(!truncateWorks)
        bench.disk.forbidRemoving(true)
        bench.disk.failWrites([EIO])
        await bench.record(recorder, seconds: 1)
        #expect(bench.files(id).filter { $0.hasSuffix(".pcm") }.count == 3)
        #expect(near(await recorder.status().capturedDuration, 2))
        bench.disk.forbidRemoving(false)
        if manifestIsLost { try FileManager.default.removeItem(at: bench.folder(id).appendingPathComponent("manifest.json")) }
        _ = try await bench.recorder().recover(id)
        #expect(isPattern(bench.library.saved.first?.samples, seconds: 2))
        #expect(bench.library.saved.first?.capture.gaps == [])
    }

    /// A link named like a capture must not lead the clean-up out of the folder.
    @Test func aLinkIsNotACapture() async throws {
        let bench = Bench()
        let outside = bench.root.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: bench.directories.captures, withIntermediateDirectories: true)
        try Data("abcd".utf8).write(to: outside.appendingPathComponent("piece-000001.pcm"))
        var manifest = CaptureManifest(sessionID: .init(rawValue: "x"), startedAt: ManualClock.start, audioOnly: false)
        manifest.state = .saved
        try manifest.data().write(to: outside.appendingPathComponent("manifest.json"))
        try FileManager.default.createSymbolicLink(
            at: bench.directories.captures.appendingPathComponent("x.capture"), withDestinationURL: outside
        )
        await bench.recorder().housekeeping()
        #expect(try FileManager.default.contentsOfDirectory(atPath: outside.path).count == 2)
    }
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { get { lock.withLock { value } } set { lock.withLock { value = newValue } } }
}

private final class LastStatus: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: RecorderStatus?
    var value: RecorderStatus? { get { lock.withLock { stored } } set { lock.withLock { stored = newValue } } }
}
