import AVCore
import AVEncoding
import Foundation
import Testing
@testable import AVCapture

private extension Bench {
    /// Cut off after three pieces of a second and a last, open one.
    func cutOff(audioOnly: Bool = false) async throws -> CaptureSessionID {
        let recorder = recorder(configure: { $0.pieceDuration = 1; $0.commitInterval = 0 })
        let id = try await recorder.start(RecordingOptions(audioOnly: audioOnly))
        await record(recorder, seconds: 3.5)
        return id
    }

    /// Stopped, with a finished file, and not in the library.
    func saveFailed() async throws -> CaptureSessionID {
        library.failNext()
        let recorder = recorder(configure: { $0.pieceDuration = 1; $0.commitInterval = 0 })
        let id = try await recorder.start(RecordingOptions())
        await record(recorder, seconds: 2)
        _ = await failure { () async throws(RecorderError) in try await recorder.stop() }
        #expect(try manifest(id).state == .encoded)
        return id
    }

    func make(_ name: String, _ files: [String: String]) throws -> CaptureSessionID {
        let id = CaptureSessionID(rawValue: name)
        try FileManager.default.createDirectory(at: folder(id), withIntermediateDirectories: true)
        for (file, text) in files { try Data(text.utf8).write(to: folder(id).appendingPathComponent(file)) }
        return id
    }

    func manifestPath(_ id: CaptureSessionID) -> String { folder(id).appendingPathComponent("manifest.json").path }

    /// Names, contents, dates and file numbers of everything in the folder, and its own date.
    func state(_ id: CaptureSessionID) throws -> [String: [String]] {
        var result: [String: [String]] = [:]
        for name in files(id) + ["."] {
            let url = folder(id).appendingPathComponent(name)
            var info = stat()
            #expect(lstat(url.path, &info) == 0)
            let data = name == "." ? Data() : try Data(contentsOf: url)
            result[name] = ["\(data.count) \(data.hashValue)", "\(info.st_ino)", "\(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec)", "\(info.st_mode)"]
        }
        return result
    }

    var out: URL { root.appendingPathComponent("out", isDirectory: true) }
    func outNames() -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: out.path)) ?? []).sorted() }
}

private func exportFailure(_ work: () async throws(RawAudioExportError) -> RawAudioExport) async -> RawAudioExportError? {
    do { _ = try await work(); return nil } catch { return error }
}

/// The samples after a header that is checked field by field.
private func wave(_ url: URL) throws -> [Int16] {
    let data = try Data(contentsOf: url)
    func number(_ at: Int, _ bytes: Int) -> Int { (0..<bytes).reduce(0) { $0 | Int(data[at + $1]) << (8 * $1) } }
    #expect(data.count >= 44)
    #expect(String(decoding: data[0..<4], as: UTF8.self) == "RIFF" && number(4, 4) == data.count - 8)
    #expect(String(decoding: data[8..<16], as: UTF8.self) == "WAVEfmt " && number(16, 4) == 16)
    #expect(number(20, 2) == 1 && number(22, 2) == 1 && number(24, 4) == 48_000)
    #expect(number(28, 4) == 96_000 && number(32, 2) == 2 && number(34, 2) == 16)
    #expect(String(decoding: data[36..<40], as: UTF8.self) == "data" && number(40, 4) == data.count - 44)
    let samples = Data(data[44...]).withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
    // The app's own reader agrees.
    let reader = try AudioFileDecoder().openReader(for: url)
    defer { reader.close() }
    #expect(reader.format == .capture && reader.frameCount == Int64(samples.count))
    return samples
}

@Suite(.timeLimit(.minutes(5))) struct KeptCaptureTests {
    private func only(_ recorder: CaptureRecorder) async throws -> KeptCapture {
        let kept = await recorder.keptCaptures().captures
        #expect(kept.count == 1)
        return try #require(kept.first)
    }

    // MARK: Conditions and facts

    @Test func aCaptureThatWasCutOff() async throws {
        let bench = Bench()
        let id = try await bench.cutOff(audioOnly: true)
        let kept = try await only(bench.recorder())
        let bytes = try bench.files(id).reduce(0) { try $0 + Data(contentsOf: bench.folder(id).appendingPathComponent($1)).count }
        #expect(near(kept.audioDuration, 3.5))
        #expect(kept == KeptCapture(
            id: id, condition: .cutOff, startedAt: ManualClock.start, audioDuration: kept.audioDuration, byteCount: Int64(bytes),
            audioOnly: true, canRecover: true, canExportRawAudio: true, deletion: .allowed, location: "captures/\(id).capture"
        ))
    }

    /// Also when the finished file has to be made again.
    @Test(arguments: [true, false]) func aCaptureThatWasEndedAndNotSaved(fileIsWhole: Bool) async throws {
        let bench = Bench()
        let id = try await bench.saveFailed()
        if !fileIsWhole { try Data([1]).write(to: bench.folder(id).appendingPathComponent("recording.raw")) }
        let kept = try await only(bench.recorder())
        #expect(kept.condition == .saveFailed && near(kept.audioDuration, 2))
        #expect(kept.canRecover && kept.canExportRawAudio && kept.deletion == .allowed)
    }

    /// The first try to recover it could not save it. It was cut off all the same.
    @Test func aRecoveryThatFailedDoesNotMakeItAnEndedOne() async throws {
        let bench = Bench()
        let id = try await bench.cutOff()
        bench.library.failNext()
        let recorder = bench.recorder()
        _ = await failure { () async throws(RecorderError) in try await recorder.recover(id) }
        #expect(try bench.manifest(id).endReason == .recoveredAfterInterruption)
        #expect(try await only(recorder).condition == .cutOff)
    }

    @Test func whatCannotBeReadSaysNothing() async throws {
        let bench = Bench()
        let id = try await bench.cutOff()
        chmod(bench.manifestPath(id), 0)
        defer { chmod(bench.manifestPath(id), 0o644) }
        let kept = try await only(bench.recorder())
        #expect(kept.condition == .unreadable && kept.deletion == .allowed)
        #expect(kept.startedAt == nil && kept.audioDuration == nil && kept.audioOnly == nil)
        #expect((kept.byteCount ?? 0) > 300_000)
        #expect(!kept.canRecover && !kept.canExportRawAudio)
    }

    @Test func aClosedFolderIsUnreadable() async throws {
        let bench = Bench()
        let id = try await bench.cutOff()
        chmod(bench.folder(id).path, 0)
        defer { chmod(bench.folder(id).path, 0o755) }
        let kept = try await only(bench.recorder())
        #expect(kept.condition == .unreadable && kept.byteCount == nil)
    }

    @Test func aNewerVersionsCaptureIsLeftAlone() async throws {
        let bench = Bench()
        let id = try bench.make("newer", ["manifest.json": "{\"schemaVersion\": 2, \"startedAt\": 1790000000}", "piece-000001.pcm": "abcd"])
        let recorder = bench.recorder()
        let kept = try await only(recorder)
        #expect(kept.condition == .newerVersion && kept.deletion == .allowed && kept.startedAt == nil)
        #expect(!kept.canRecover && !kept.canExportRawAudio)
        #expect(await exportFailure { () async throws(RawAudioExportError) in try await recorder.exportRawAudio(of: id, to: bench.out) } == .noReadableAudio)
        #expect(bench.outNames().isEmpty)
    }

    @Test func aDamagedRecordWithoutAudio() async throws {
        let bench = Bench()
        _ = try bench.make("damaged", ["manifest.json": "{\"schemaVersion\": 1, \"startedAt\": 1790000000, \"audioOnly\": true}"])
        let kept = try await only(bench.recorder())
        #expect(kept.condition == .noAudioFound && kept.deletion == .allowed && kept.audioDuration == 0)
        #expect(kept.startedAt == ManualClock.start && kept.audioOnly == true)
        #expect(!kept.canRecover && !kept.canExportRawAudio)
    }

    /// A start in 1970 is a placeholder, not a fact. Recovery needs some date; this list does not.
    @Test func aPlaceholderDateIsNotShown() async throws {
        let bench = Bench()
        let id = try await bench.cutOff()
        try Data("{\"startedAt\": 0}".utf8).write(to: URL(fileURLWithPath: bench.manifestPath(id)))
        let kept = try await only(bench.recorder())
        #expect(kept.condition == .cutOff && kept.startedAt == nil && kept.audioOnly == nil)
    }

    @Test(arguments: [true, false]) func whileTheLibraryCannotBeAskedNothingIsRemoved(readable: Bool) async throws {
        let bench = Bench()
        let id = try await bench.saveFailed()
        if !readable { chmod(bench.manifestPath(id), 0) }
        bench.library.refuseToAnswer(true)
        let recorder = bench.recorder()
        let kept = try await only(recorder)
        #expect(kept.condition == .libraryUnavailable && kept.deletion == .libraryUnavailable)
        #expect(!kept.canRecover && kept.canExportRawAudio == readable)
        let before = bench.files(id)
        guard case .saveFailed = await failure({ () async throws(RecorderError) in try await recorder.discardRecoverable(id) })
        else { Issue.record("discarded?"); return }
        #expect(bench.files(id) == before && bench.library.forgottenCaptures.isEmpty)
        chmod(bench.manifestPath(id), 0o644)
        #expect(try bench.manifest(id).state == .encoded)
        if readable { #expect(near(try await recorder.exportRawAudio(of: id, to: bench.out).duration, 2)) }
    }

    @Test func oldestFirstAndWithoutADateLast() async throws {
        let bench = Bench()
        let first = try await bench.cutOff()
        bench.clock.advance(60)
        let second = try await bench.saveFailed()
        let undated = try bench.make("0", ["something.opus": "abcd"])
        #expect(await bench.recorder().keptCaptures().captures.map(\.id) == [first, second, undated])
    }

    // MARK: One look for both lists

    static let fixtures = [
        "cut off", "save failed", "no manifest", "garbage", "damaged file", "missing piece", "unreadable", "newer", "no audio",
        "library silent", "empty",
    ]

    @Test(arguments: fixtures) func bothListsAgree(_ fixture: String) async throws {
        let bench = Bench()
        let id = try await ["save failed", "damaged file", "library silent"].contains(fixture) ? bench.saveFailed() : bench.cutOff()
        let manifest = URL(fileURLWithPath: bench.manifestPath(id))
        switch fixture {
        case "no manifest": try FileManager.default.removeItem(at: manifest)
        case "garbage": try Data("{\"schema".utf8).write(to: manifest)
        case "damaged file": try Data([1]).write(to: bench.folder(id).appendingPathComponent("recording.raw"))
        case "missing piece": try FileManager.default.removeItem(at: bench.pieceURL(id, 2))
        case "unreadable": chmod(manifest.path, 0)
        case "newer": try Data("{\"schemaVersion\": 9}".utf8).write(to: manifest)
        case "library silent": bench.library.refuseToAnswer(true)
        case "no audio", "empty":
            for index in 1...4 { try FileManager.default.removeItem(at: bench.pieceURL(id, index)) }
            if fixture == "empty" { try FileManager.default.removeItem(at: manifest) }
            try? FileManager.default.removeItem(at: bench.folder(id).appendingPathComponent("recording.raw"))
        default: break
        }
        defer { chmod(manifest.path, 0o644) }
        let recorder = bench.recorder()
        let kept = await recorder.keptCaptures().captures
        let offered = await recorder.recoverableCaptures()
        let damaged = await recorder.damagedCaptures()
        let recoverable = kept.filter { $0.condition == .cutOff || $0.condition == .saveFailed }
        #expect(recoverable.map(\.id) == offered.map(\.id))
        #expect(recoverable.map(\.startedAt) == offered.map(\.startedAt))
        #expect(recoverable.map(\.audioDuration) == offered.map(\.recoverableDuration))
        #expect(recoverable.allSatisfy(\.canRecover) && recoverable.count == kept.count { $0.canRecover })
        #expect(kept.count == offered.count + damaged.count)
        #expect(kept.count == (fixture == "empty" ? 0 : 1))
        if let one = offered.first {
            #expect(near(try await recorder.recover(one.id).duration, one.recoverableDuration))
        }
    }

    // MARK: Deleting what cannot be read

    /// The capture got as far as `encoded`, and what says so cannot be read. The library
    /// has the recording, and "discarded" would be untrue.
    @Test func anUnreadableCaptureThatTheLibraryHasIsNotDiscarded() async throws {
        let bench = Bench()
        let crash = CrashPoint(.libraryCommitted)
        let first = bench.recorder(hook: crash.hook)
        let id = try await first.start(RecordingOptions())
        await bench.record(first, seconds: 1)
        Task { _ = try? await first.stop() }
        await crash.wait()
        chmod(bench.manifestPath(id), 0)

        bench.library.refuseToAnswer(true)
        let recorder = bench.recorder()
        #expect(try await only(recorder).deletion == .libraryUnavailable)
        guard case .saveFailed = await failure({ () async throws(RecorderError) in try await recorder.discardRecoverable(id) })
        else { Issue.record("discarded?"); return }
        #expect(bench.exists(id) && bench.library.forgottenCaptures.isEmpty)

        bench.library.refuseToAnswer(false)
        #expect(await failure { () async throws(RecorderError) in try await recorder.discardRecoverable(id) } == .superseded)
        #expect(bench.library.forgottenCaptures.isEmpty)
        let saved = try #require(bench.library.saved.first)
        #expect(await recorder.keptCaptures() == KeptCaptures(settled: [SettledCapture(id: id, outcome: .saved(saved.id))]))
    }

    /// The user gave up a capture that could not be read, not two hours of audio.
    @Test func aCaptureThatCanBeReadAgainIsNotDeletedAsUnreadable() async throws {
        let bench = Bench()
        let id = try await bench.cutOff()
        chmod(bench.manifestPath(id), 0)
        let recorder = bench.recorder()
        #expect(try await only(recorder).condition == .unreadable)
        chmod(bench.manifestPath(id), 0o644)
        guard case .saveFailed = await failure({ () async throws(RecorderError) in try await recorder.discardRecoverable(id) })
        else { Issue.record("discarded?"); return }
        #expect(bench.files(id).count { $0.hasSuffix(".pcm") } == 4)
        // Shown as what it is, it can be deleted.
        #expect(try await only(recorder).condition == .cutOff)
        try await recorder.discardRecoverable(id)
        #expect(!bench.exists(id))
    }

    @Test func anUnreadableCaptureCanBeDeleted() async throws {
        let bench = Bench()
        let id = try await bench.cutOff()
        chmod(bench.manifestPath(id), 0)
        let recorder = bench.recorder()
        #expect(try await only(recorder).deletion == .allowed)
        try await recorder.discardRecoverable(id)
        #expect(!bench.exists(id))
        #expect(await recorder.keptCaptures().settled == [SettledCapture(id: id, outcome: .discarded)])
    }

    /// Hands off: another version's files are not removed by this one alone.
    @Test func aNewerCaptureThatTheLibraryHasIsNotOfferedAndNotTouched() async throws {
        let bench = Bench()
        let crash = CrashPoint(.libraryCommitted)
        let first = bench.recorder(hook: crash.hook)
        let id = try await first.start(RecordingOptions())
        await bench.record(first, seconds: 1)
        Task { _ = try? await first.stop() }
        await crash.wait()
        try Data("{\"schemaVersion\": 2}".utf8).write(to: URL(fileURLWithPath: bench.manifestPath(id)))
        let before = try bench.state(id)
        let recorder = bench.recorder()
        #expect(await recorder.keptCaptures().captures.isEmpty)
        #expect(await failure { () async throws(RecorderError) in try await recorder.discardRecoverable(id) } == .superseded)
        #expect(try bench.state(id) == before)
    }

    // MARK: What became of them

    @Test func whatIsRecoveredOrDiscardedIsSaid() async throws {
        let bench = Bench()
        let (one, two) = (try await bench.cutOff(), try await bench.saveFailed())
        let recorder = bench.recorder()
        #expect(await recorder.keptCaptures().settled.isEmpty)
        let recording = try await recorder.recover(one).recordingID
        try await recorder.discardRecoverable(two)
        let after = await recorder.keptCaptures()
        #expect(after.captures.isEmpty)
        #expect(Set(after.settled) == [SettledCapture(id: one, outcome: .saved(recording)), SettledCapture(id: two, outcome: .discarded)])
        #expect(await bench.recorder().keptCaptures() == KeptCaptures())
    }

    @Test(arguments: [true, false]) func whatTheLibraryKnowsIsSaidOnlyWhenItWasShown(isDeleted: Bool) async throws {
        let bench = Bench()
        let crash = CrashPoint(.libraryCommitted)
        let first = bench.recorder(hook: crash.hook)
        let id = try await first.start(RecordingOptions())
        await bench.record(first, seconds: 1)
        Task { _ = try? await first.stop() }
        await crash.wait()
        let recording = try #require(bench.library.saved.first).id

        bench.library.refuseToAnswer(true)
        let recorder = bench.recorder()
        #expect(try await only(recorder).condition == .libraryUnavailable)
        bench.library.refuseToAnswer(false)
        if isDeleted { bench.library.delete(id) }
        let outcome: SettledCapture.Outcome = isDeleted ? .recordingDeleted : .saved(recording)
        for _ in 0..<2 {
            #expect(await recorder.keptCaptures() == KeptCaptures(settled: [SettledCapture(id: id, outcome: outcome)]))
        }
        #expect(!bench.exists(id))
    }

    /// The ordinary clean-up after a crash.
    @Test func aSilentCleanUpIsNotMentioned() async throws {
        let bench = Bench()
        let crash = CrashPoint(.libraryCommitted)
        let first = bench.recorder(hook: crash.hook)
        _ = try await first.start(RecordingOptions())
        await bench.record(first, seconds: 1)
        Task { _ = try? await first.stop() }
        await crash.wait()
        #expect(await bench.recorder().keptCaptures() == KeptCaptures())
    }

    /// Neither a second folder clean-up that fails nor the user's delete brings a row back.
    @Test func aDeletedRecordingWhoseFolderStaysIsNotListed() async throws {
        let bench = Bench()
        let id = try await bench.saveFailed()
        let recorder = bench.recorder()
        #expect(try await only(recorder).condition == .saveFailed)
        bench.library.delete(id)
        bench.disk.forbidRemoving(true)
        bench.disk.failManifests([EIO, EIO])
        for _ in 0..<2 {
            #expect(await recorder.keptCaptures() == KeptCaptures(settled: [SettledCapture(id: id, outcome: .recordingDeleted)]))
        }
        #expect(bench.exists(id))
    }

    @Test func aCaptureThatIsNeededAgainLeavesTheSettledOnes() async throws {
        let bench = Bench()
        let id = try await bench.saveFailed()
        let recorder = bench.recorder()
        #expect(try await only(recorder).condition == .saveFailed)
        bench.disk.forbidRemoving(true)
        // The folder stays in state `encoded`, as after a crash.
        let whole = try Data(contentsOf: URL(fileURLWithPath: bench.manifestPath(id)))
        _ = try await recorder.recover(id)
        #expect(await recorder.keptCaptures().settled.count == 1)
        try whole.write(to: URL(fileURLWithPath: bench.manifestPath(id)))
        bench.library.lose(id)
        let again = await recorder.keptCaptures()
        #expect(again.captures.map(\.id) == [id] && again.settled.isEmpty)
    }

    @Test func aRowThatTurnsOutEmptyIsSaid() async throws {
        let bench = Bench()
        let id = try await bench.recorder().start(RecordingOptions())
        chmod(bench.manifestPath(id), 0)
        let recorder = bench.recorder()
        #expect(try await only(recorder).condition == .unreadable)
        chmod(bench.manifestPath(id), 0o644)
        #expect(await recorder.keptCaptures() == KeptCaptures(settled: [SettledCapture(id: id, outcome: .empty)]))
    }

    // MARK: Exporting

    @Test(arguments: ["cut off", "save failed"]) func anExportChangesNothingAndHoldsWhatRecoverySaves(_ kind: String) async throws {
        let bench = Bench()
        let id = try await kind == "cut off" ? bench.cutOff() : bench.saveFailed()
        let seconds = kind == "cut off" ? 3.5 : 2
        // Not even a leftover of the recorder itself goes.
        try Data("x".utf8).write(to: bench.folder(id).appendingPathComponent(".manifest.json.tmp-1"))
        let before = try bench.state(id)
        let recorder = bench.recorder()
        // Without a look at the list before: `encoded` captures can be exported unasked.
        let export = try await recorder.exportRawAudio(of: id, to: bench.out)
        #expect(try bench.state(id) == before)
        #expect(isPattern(try wave(export.file), seconds: seconds))
        #expect(near(export.duration, seconds) && export.unreadablePieces == 0)
        #expect(export.byteCount == Int64(try Data(contentsOf: export.file).count))
        #expect(bench.outNames() == [export.file.lastPathComponent])
        #expect(export.file.lastPathComponent.wholeMatch(of: /AvaNevis raw audio \d{4}-\d\d-\d\d \d\d\.\d\d\.wav/) != nil)

        // Never over the first one.
        let second = try await recorder.exportRawAudio(of: id, to: bench.out)
        #expect(second.file.lastPathComponent == export.file.deletingPathExtension().lastPathComponent + " 2.wav")
        #expect(near(try await recorder.recover(id).duration, seconds))
        #expect(isPattern(bench.library.saved.first?.samples, seconds: seconds))
        #expect(await exportFailure { () async throws(RawAudioExportError) in try await recorder.exportRawAudio(of: id, to: bench.out) } == .notFound)
    }

    @Test(arguments: ["missing", "closed", "defective", "missing without manifest", "short"])
    func aLostPieceIsLeftOutAndCounted(_ damage: String) async throws {
        let bench = Bench()
        let id = try await bench.cutOff()
        let piece = bench.pieceURL(id, 2)
        switch damage {
        case "closed": chmod(piece.path, 0)
        case "defective": bench.disk.failRead(call: 2)
        case "short": #expect(truncate(piece.path, 48_000) == 0)
        default: try FileManager.default.removeItem(at: piece)
        }
        if damage == "missing without manifest" { try FileManager.default.removeItem(atPath: bench.manifestPath(id)) }
        let recorder = bench.recorder()
        let export = try await recorder.exportRawAudio(of: id, to: bench.out)
        #expect(export.unreadablePieces == 1)
        let left = damage == "short" ? SyntheticAudioSource.samples(48_000..<72_000) : []
        let expected = SyntheticAudioSource.samples(0..<48_000) + left + SyntheticAudioSource.samples(96_000..<168_000)
        #expect(try wave(export.file) == expected)
        if damage == "missing" || damage == "short" {
            _ = try await recorder.recover(id)
            #expect(bench.library.saved.first?.samples == expected)
        }
    }

    @Test func withoutADateTheNameHasTheSession() async throws {
        let bench = Bench()
        let id = try await bench.cutOff()
        try Data("{\"startedAt\": 0}".utf8).write(to: URL(fileURLWithPath: bench.manifestPath(id)))
        let export = try await bench.recorder().exportRawAudio(of: id, to: bench.out)
        #expect(export.file.lastPathComponent == "AvaNevis raw audio \(id.rawValue.prefix(8)).wav")
    }

    @Test func whileAnExportRunsTheRowStaysAndNothingElseGetsIn() async throws {
        let bench = Bench()
        let id = try await bench.saveFailed()
        let gate = Gate()
        let recorder = bench.recorder(hook: { step in if step == .exportBegan { await gate.pass() } })
        let before = await recorder.keptCaptures()
        #expect(before.captures.count == 1)
        let export = Task { try await recorder.exportRawAudio(of: id, to: bench.out) }
        try await until("the export") { gate.isReached }

        #expect(await recorder.keptCaptures() == before)
        #expect(await recorder.recoverableCaptures().map(\.id) == [id])
        #expect(await exportFailure { () async throws(RawAudioExportError) in try await recorder.exportRawAudio(of: id, to: bench.out) } == .inUse)
        #expect(await failure { () async throws(RecorderError) in try await recorder.recover(id) } == .superseded)
        #expect(await failure { () async throws(RecorderError) in try await recorder.discardRecoverable(id) } == .superseded)
        // The library would now say that the capture is not needed. It still is.
        bench.library.delete(id)
        await recorder.housekeeping()
        #expect(bench.exists(id))
        gate.open()
        #expect(isPattern(try wave(await export.value.file), seconds: 2))
        #expect(await recorder.keptCaptures().settled == [SettledCapture(id: id, outcome: .recordingDeleted)])
        #expect(!bench.exists(id))
    }

    @Test(arguments: [true, false]) func noExportDuringARecoveryOrADiscard(recovery: Bool) async throws {
        let bench = Bench()
        let id = try await bench.cutOff()
        let gate = Gate()
        let recorder = bench.recorder(hook: { step in if step == .encoded || step == .willMarkDiscarded { await gate.pass() } })
        let other = Task { if recovery { _ = try await recorder.recover(id) } else { try await recorder.discardRecoverable(id) } }
        try await until("the other") { gate.isReached }
        #expect(await exportFailure { () async throws(RawAudioExportError) in try await recorder.exportRawAudio(of: id, to: bench.out) } == .inUse)
        gate.open()
        try await other.value
        #expect(await exportFailure { () async throws(RawAudioExportError) in try await recorder.exportRawAudio(of: id, to: bench.out) } == .notFound)
        #expect(bench.outNames().isEmpty)
    }

    @Test func aRunningRecordingAndAnUnknownOneAreNotExported() async throws {
        let bench = Bench()
        let recorder = bench.recorder()
        let id = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 1)
        #expect(await exportFailure { () async throws(RawAudioExportError) in try await recorder.exportRawAudio(of: id, to: bench.out) } == .inUse)
        let unknown = CaptureSessionID(rawValue: "../x")
        #expect(await exportFailure { () async throws(RawAudioExportError) in try await recorder.exportRawAudio(of: unknown, to: bench.out) } == .notFound)
        _ = try await recorder.stop()
    }

    @Test func withoutRoomNothingIsWritten() async throws {
        let bench = Bench()
        let id = try await bench.cutOff()
        let recorder = bench.recorder()
        let needed: Int64 = 168_000 * 2 + 44
        func result() async -> RawAudioExportError? {
            await exportFailure { () async throws(RawAudioExportError) in try await recorder.exportRawAudio(of: id, to: bench.out) }
        }
        bench.storage.set(needed - 1)
        #expect(await result() == .storageFull(needed: needed))
        #expect(!FileManager.default.fileExists(atPath: bench.out.path))
        // The room goes while the copy is being written.
        bench.storage.set(nil)
        bench.disk.failWrites([ENOSPC])
        #expect(await result() == .storageFull(needed: needed))
        bench.disk.failWrites([EIO])
        guard case .failed(let reason) = await result() else { Issue.record("exported?"); return }
        #expect(!reason.contains(bench.root.path))
        #expect(bench.outNames().isEmpty)
        bench.storage.set(needed)
        #expect(await result() == nil)
    }

    /// A recording that is running needs the room more.
    @Test func anExportLeavesTheReserveToARunningRecording() async throws {
        let bench = Bench()
        let id = try await bench.cutOff()
        let recorder = bench.recorder()
        _ = try await recorder.start(RecordingOptions())
        bench.storage.set(200_000_000)
        #expect(await exportFailure { () async throws(RawAudioExportError) in try await recorder.exportRawAudio(of: id, to: bench.out) }
            == .storageFull(needed: 168_000 * 2 + 44))
        try await recorder.discard()
        _ = try await recorder.exportRawAudio(of: id, to: bench.out)
    }

    /// Four gigabytes that take no room: the file is a hole.
    @Test func moreThanTheFormatHoldsIsRefused() async throws {
        let bench = Bench()
        let id = try await bench.cutOff()
        #expect(truncate(bench.pieceURL(id, 4).path, 4_300_000_000) == 0)
        let recorder = bench.recorder()
        #expect(await exportFailure { () async throws(RawAudioExportError) in try await recorder.exportRawAudio(of: id, to: bench.out) } == .tooLong)
        #expect(bench.outNames().isEmpty)
        #expect(CaptureFolder.waveSize(frames: (4_294_967_295 - 36) / 2, format: .capture) == 4_294_967_302)
        #expect(CaptureFolder.waveSize(frames: (4_294_967_295 - 36) / 2 + 1, format: .capture) == nil)
    }

    @Test func aCancelledExportLeavesNothing() async throws {
        let bench = Bench()
        let id = try await bench.cutOff()
        let gate = Gate()
        let recorder = bench.recorder(hook: { step in if step == .exportBegan { await gate.pass() } })
        let export = Task { try await recorder.exportRawAudio(of: id, to: bench.out) }
        try await until("the export") { gate.isReached }
        export.cancel()
        gate.open()
        await #expect(throws: RawAudioExportError.self) { try await export.value }
        #expect(bench.outNames().isEmpty)
        #expect(await recorder.keptCaptures().captures.map(\.id) == [id])
    }

    @Test func aFolderThatCannotBeWrittenGivesAnError() async throws {
        let bench = Bench()
        let id = try await bench.cutOff()
        try FileManager.default.createDirectory(at: bench.out, withIntermediateDirectories: true)
        chmod(bench.out.path, 0o555)
        defer { chmod(bench.out.path, 0o755) }
        let recorder = bench.recorder()
        guard case .failed = await exportFailure({ () async throws(RawAudioExportError) in try await recorder.exportRawAudio(of: id, to: bench.out) })
        else { Issue.record("exported?"); return }
        #expect(await recorder.keptCaptures().captures.count == 1)
    }

    /// By its own path, through a link, or a folder that would only be made there.
    @Test func anExportNeverGoesAmongTheCaptures() async throws {
        let bench = Bench()
        let id = try await bench.cutOff()
        let captures = bench.directories.captures
        let link = bench.root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: bench.folder(id))
        let before = try bench.state(id), names = try FileManager.default.contentsOfDirectory(atPath: captures.path).sorted()
        let recorder = bench.recorder()
        for target in [
            captures, bench.folder(id), captures.appendingPathComponent("new.capture"), link.appendingPathComponent("a/b"), link,
            bench.out.appendingPathComponent("../captures/\(id).capture"),
        ] {
            guard case .failed = await exportFailure({ () async throws(RawAudioExportError) in try await recorder.exportRawAudio(of: id, to: target) })
            else { Issue.record("exported into \(target.lastPathComponent)"); continue }
        }
        #expect(try bench.state(id) == before)
        #expect(try FileManager.default.contentsOfDirectory(atPath: captures.path).sorted() == names)
        // A folder whose name only begins the same is another folder.
        let beside = bench.root.appendingPathComponent("captures-shared")
        _ = try await recorder.exportRawAudio(of: id, to: beside)
    }

    @Test func whatADeadExportLeftGoesWithTheNextOne() async throws {
        let bench = Bench()
        let id = try await bench.cutOff()
        try FileManager.default.createDirectory(at: bench.out, withIntermediateDirectories: true)
        for name in [".raw-audio.tmp-\(UUID().uuidString)", ".raw-audio.tmp-mine", "mine.wav"] {
            try Data("x".utf8).write(to: bench.out.appendingPathComponent(name))
        }
        let export = try await bench.recorder().exportRawAudio(of: id, to: bench.out)
        #expect(bench.outNames() == [".raw-audio.tmp-mine", export.file.lastPathComponent, "mine.wav"].sorted())
    }

    /// Two exports into one folder: the second does not take the first one's file for a leftover.
    @Test func twoExportsAtOnceDoNotDisturbEachOther() async throws {
        let bench = Bench()
        let ids = [try await bench.cutOff(), try await bench.saveFailed()]
        let recorder = bench.recorder()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<2 { for id in ids { group.addTask {
                do { _ = try await recorder.exportRawAudio(of: id, to: bench.out) } catch RawAudioExportError.inUse {}
            } } }
            try await group.waitForAll()
        }
        #expect(bench.outNames().count >= 2 && bench.outNames().allSatisfy { $0.hasSuffix(".wav") })
    }

    // MARK: Delete without a marker

    /// Only a full disk is a reason to go on without the marker, and also then nothing goes
    /// while the library cannot be asked to forget its copy.
    @Test(arguments: [(EIO, true), (EIO, false), (ENOSPC, false)])
    func aDeleteWithoutItsMarkerRemovesNothing(_ error: Int32, libraryWorks: Bool) async throws {
        let bench = Bench()
        let id = try await bench.saveFailed()
        let recorder = bench.recorder()
        #expect(try await only(recorder).deletion == .allowed)
        let before = try bench.state(id)
        bench.disk.failManifests([error, error])
        bench.library.refuseToForget(!libraryWorks)
        #expect(await failure { () async throws(RecorderError) in try await recorder.discardRecoverable(id) } != nil)
        #expect(try bench.state(id) == before)
        #expect(bench.library.forgottenCaptures.isEmpty)
        let after = await recorder.keptCaptures()
        #expect(after.captures.map(\.id) == [id] && after.settled.isEmpty)
        bench.disk.failManifests([])
        bench.library.refuseToForget(false)
        try await recorder.discardRecoverable(id)
        #expect(!bench.exists(id))
    }

    @Test(arguments: [1, 2]) func aFullDiskDoesNotStopADelete(_ failures: Int) async throws {
        let bench = Bench()
        let id = try await bench.saveFailed()
        let recorder = bench.recorder()
        _ = await recorder.keptCaptures()
        bench.disk.failManifests(Array(repeating: ENOSPC, count: failures))
        try await recorder.discardRecoverable(id)
        #expect(!bench.exists(id) && bench.library.forgottenCaptures == [id])
    }

    // MARK: A mark "saved" that names no recording

    @Test(arguments: ["silent", "has it", "deleted"]) func theLibrarySaysWhatBecameOfAListedCapture(_ library: String) async throws {
        let bench = Bench()
        let id = try await bench.saveFailed()
        let recorder = bench.recorder()
        #expect(try await only(recorder).condition == .saveFailed)
        try Data("{\"schemaVersion\": 1, \"state\": \"saved\"}".utf8).write(to: URL(fileURLWithPath: bench.manifestPath(id)))
        switch library {
        case "silent":
            bench.library.refuseToAnswer(true)
            #expect(try await only(recorder).condition == .libraryUnavailable)
            #expect(bench.files(id).contains("piece-000001.pcm"))
        case "deleted":
            bench.library.delete(id)
            #expect(await recorder.keptCaptures() == KeptCaptures(settled: [SettledCapture(id: id, outcome: .recordingDeleted)]))
            #expect(!bench.exists(id))
        default:
            let recording = try await bench.library.commit(FinishedCapture(
                sessionID: id, audioFile: bench.folder(id).appendingPathComponent("recording.raw"), startedAt: ManualClock.start, duration: 2, audioOnly: false, endReason: .stopped
            ))
            #expect(await recorder.keptCaptures() == KeptCaptures(settled: [SettledCapture(id: id, outcome: .saved(recording))]))
            #expect(!bench.exists(id))
        }
    }
}
