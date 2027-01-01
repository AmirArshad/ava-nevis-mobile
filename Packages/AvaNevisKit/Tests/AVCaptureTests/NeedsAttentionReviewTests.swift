import AVCore
import Foundation
import Synchronization
import Testing
@testable import AVCapture

// The review of "Needs attention": attempts to pass its guards. A failing test here is a finding.

private extension Bench {
    func cutOff(seconds: TimeInterval = 2.5) async throws -> CaptureSessionID {
        let recorder = recorder(configure: { $0.pieceDuration = 1; $0.commitInterval = 0 })
        let id = try await recorder.start(RecordingOptions())
        await record(recorder, seconds: seconds)
        return id
    }

    func saveFailed() async throws -> CaptureSessionID {
        library.failNext()
        let recorder = recorder(configure: { $0.pieceDuration = 1; $0.commitInterval = 0 })
        let id = try await recorder.start(RecordingOptions())
        await record(recorder, seconds: 2)
        _ = await failure { () async throws(RecorderError) in try await recorder.stop() }
        return id
    }

    func manifestURL(_ id: CaptureSessionID) -> URL { folder(id).appendingPathComponent("manifest.json") }
    var out: URL { root.appendingPathComponent("out", isDirectory: true) }
    func outNames() -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: out.path)) ?? []).sorted() }

    /// Bytes, file number, dates and mode of everything in the folder, and of the folder.
    func state(_ id: CaptureSessionID) throws -> [String: [String]] {
        var result: [String: [String]] = [:]
        for name in files(id) + ["."] {
            var info = stat()
            let url = folder(id).appendingPathComponent(name)
            #expect(lstat(url.path, &info) == 0)
            let bytes = name == "." ? 0 : (try? Data(contentsOf: url))?.hashValue ?? -1
            result[name] = ["\(bytes)", "\(info.st_size)", "\(info.st_ino)", "\(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec)", "\(info.st_mode)"]
        }
        return result
    }

    func recorder(storage: any FreeStorageProvider, files: CaptureFileOperations? = nil) -> CaptureRecorder {
        var configuration = CaptureConfiguration()
        configuration.tickInterval = 1_000_000_000
        return launches.add(whileOthersLive: false) {
            CaptureRecorder(
                directories: directories, encoders: encoders, library: library, makeSource: { [source] in source }, clock: clock,
                storage: storage, configuration: configuration, files: files ?? disk.operations, hook: nil
            )
        }
    }
}

private func exportFailure(_ work: () async throws(RawAudioExportError) -> RawAudioExport) async -> RawAudioExportError? {
    do { _ = try await work(); return nil } catch { return error }
}

private func samples(_ url: URL) throws -> [Int16] {
    let data = try Data(contentsOf: url)
    func number(_ at: Int) -> Int { (0..<4).reduce(0) { $0 | Int(data[at + $1]) << (8 * $1) } }
    #expect(number(4) == data.count - 8 && number(40) == data.count - 44)
    return Data(data.dropFirst(44)).withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
}

/// Like the real one: a folder that is not there has no volume to ask.
private struct AlmostFull: FreeStorageProvider {
    func freeBytes(at url: URL) -> Int64? { FileManager.default.fileExists(atPath: url.path) ? 1_000 : nil }
}

private struct Dice: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

@Suite(.timeLimit(.minutes(5))) struct NeedsAttentionCaptureReviewTests {
    // MARK: Export

    /// The first export of all: the target folder does not exist yet.
    @Test func theStorageIsCheckedAlsoWhenTheTargetFolderIsNotThereYet() async throws {
        let bench = Bench()
        let id = try await bench.cutOff()
        #expect(VolumeFreeStorage().freeBytes(at: bench.root) != nil)
        #expect(VolumeFreeStorage().freeBytes(at: bench.out) == nil, "the double below stands for this")
        let recorder = bench.recorder(storage: AlmostFull())
        let answer = await exportFailure { () async throws(RawAudioExportError) in try await recorder.exportRawAudio(of: id, to: bench.out) }
        #expect(answer == .storageFull(needed: 120_000 * 2 + 44))
        #expect(bench.outNames().isEmpty)
    }

    @Test func anExportIntoTheCaptureItselfIsRefused() async throws {
        let bench = Bench()
        let id = try await bench.cutOff()
        let before = try bench.state(id)
        let recorder = bench.recorder()
        _ = await exportFailure { () async throws(RawAudioExportError) in try await recorder.exportRawAudio(of: id, to: bench.folder(id)) }
        #expect(try bench.state(id) == before)
    }

    /// Damage of many kinds: the copy holds exactly what recovery saves, and the capture is
    /// the same afterwards.
    @Test(arguments: 0..<40) func theCopyIsWhatRecoverySaves(_ seed: UInt64) async throws {
        let bench = Bench()
        var dice = Dice(state: seed)
        let id = try await bench.cutOff(seconds: 3.5)
        for index in 1...4 {
            let piece = bench.pieceURL(id, index)
            let size = try Data(contentsOf: piece).count
            switch Int.random(in: 0..<7, using: &dice) {
            case 0: try FileManager.default.removeItem(at: piece)
            case 1: #expect(truncate(piece.path, off_t(Int.random(in: 0...size, using: &dice))) == 0)
            case 2:
                // More than was counted, with half a frame at the end.
                let handle = try FileHandle(forWritingTo: piece)
                try handle.seekToEnd()
                try handle.write(contentsOf: Data(repeating: 7, count: Int.random(in: 1...9_999, using: &dice)))
                try handle.close()
            case 3:
                let count = Int.random(in: 0...(size / 2), using: &dice)
                try Data().write(to: bench.folder(id).appendingPathComponent("piece-\(String(format: "%06d", index)).counts-\(count)"))
            default: break
            }
        }
        switch Int.random(in: 0..<4, using: &dice) {
        case 0: try FileManager.default.removeItem(at: bench.manifestURL(id))
        case 1: try Data("{\"state\": \"recording\", ".utf8).write(to: bench.manifestURL(id))
        default: break
        }
        guard !bench.files(id).filter({ $0.hasSuffix(".pcm") }).isEmpty else { return }
        let before = try bench.state(id)
        let recorder = bench.recorder()
        let export: RawAudioExport
        do { export = try await recorder.exportRawAudio(of: id, to: bench.out) } catch {
            #expect(error == .noReadableAudio && bench.outNames().isEmpty)
            #expect(try bench.state(id) == before)
            return
        }
        #expect(try bench.state(id) == before)
        #expect(await recorder.keptCaptures().captures.first?.audioDuration == export.duration)
        _ = try await recorder.recover(id)
        let isSame = try samples(export.file) == bench.library.saved.first?.samples
        #expect(isSame)
    }

    /// The disk refuses one write after the other, and the flush.
    @Test func aFailureAtAnyWriteLeavesNothing() async throws {
        let bench = Bench()
        let id = try await bench.cutOff()
        let before = try bench.state(id)
        var failures = 0
        for good in 0..<30 {
            let count = Counter()
            var files = CaptureFileOperations.live
            files.write = { fd, bytes in
                if count.next() == good { throw CaptureFileOperations.posixError(good.isMultiple(of: 2) ? ENOSPC : EIO) }
                return try CaptureFileOperations.live.write(fd, UnsafeRawBufferPointer(rebasing: bytes.prefix(20_000)))
            }
            files.sync = { _ in }
            let recorder = bench.recorder(storage: bench.storage, files: files)
            if await exportFailure({ () async throws(RawAudioExportError) in try await recorder.exportRawAudio(of: id, to: bench.out) }) != nil {
                failures += 1
                #expect(bench.outNames().isEmpty)
            } else {
                #expect(isPattern(try samples(bench.out.appendingPathComponent(bench.outNames()[0])), seconds: 2.5))
                break
            }
            #expect(try bench.state(id) == before)
        }
        #expect(failures > 10 && failures < 30)
        try? FileManager.default.removeItem(at: bench.out)
        var files = CaptureFileOperations.live
        files.sync = { _ in throw CaptureFileOperations.posixError(EIO) }
        let recorder = bench.recorder(storage: bench.storage, files: files)
        #expect(await exportFailure { () async throws(RawAudioExportError) in try await recorder.exportRawAudio(of: id, to: bench.out) } != nil)
        #expect(bench.outNames().isEmpty)
        #expect(try bench.state(id) == before)
    }

    // MARK: Facts

    /// "An action is offered only when it is real right now."
    @Test func anExportThatCannotReadAnythingIsNotOffered() async throws {
        let bench = Bench()
        let id = try await bench.cutOff()
        let pieces = (1...3).map { bench.pieceURL(id, $0).path }
        for piece in pieces { chmod(piece, 0) }
        defer { for piece in pieces { chmod(piece, 0o644) } }
        let recorder = bench.recorder()
        let kept = try #require(await recorder.keptCaptures().captures.first)
        #expect(await exportFailure { () async throws(RawAudioExportError) in try await recorder.exportRawAudio(of: id, to: bench.out) } == .noReadableAudio)
        #expect(!kept.canExportRawAudio)
        // `audioDuration` is what recovery would save once the files can be read, not what an
        // export would hold now. See `theDurationIsThatOfTheRecovery`.
        #expect(await recorder.recoverableCaptures().map(\.recoverableDuration) == [kept.audioDuration])
    }

    /// The finished file is whole and one raw piece is gone. `audioDuration` is documented as
    /// what recovery would save; how much an export holds, the export says itself. (This test
    /// first asked for the duration of the raw pieces. Then the two lists would have shown
    /// different lengths for one capture.)
    @Test func theDurationIsThatOfTheRecovery() async throws {
        let bench = Bench()
        let id = try await bench.saveFailed()
        try FileManager.default.removeItem(at: bench.pieceURL(id, 1))
        let recorder = bench.recorder()
        let kept = try #require(await recorder.keptCaptures().captures.first)
        let export = try await recorder.exportRawAudio(of: id, to: bench.out)
        #expect(await recorder.recoverableCaptures().map(\.recoverableDuration) == [kept.audioDuration])
        #expect(near(export.duration, 1) && export.unreadablePieces == 1)
        #expect(near(kept.audioDuration, try await recorder.recover(id).duration) && near(kept.audioDuration, 2))
    }

    // MARK: Leaving the list

    @Test func aRowThatWasSavedLongAgoDoesNotVanishSilently() async throws {
        let bench = Bench()
        let id = try await bench.saveFailed()
        // Marked saved, damaged, and closed for the moment.
        try Data("{\"schemaVersion\": 1, \"state\": \"saved\"}".utf8).write(to: bench.manifestURL(id))
        chmod(bench.manifestURL(id).path, 0)
        let recorder = bench.recorder()
        #expect(await recorder.keptCaptures().captures.map(\.id) == [id])
        chmod(bench.manifestURL(id).path, 0o644)
        let after = await recorder.keptCaptures()
        #expect(after.captures.map(\.id) + after.settled.map(\.id) == [id])
    }

    /// The Record screen lists with `recoverableCaptures()` only. What it offers can be deleted.
    @Test func whatIsOfferedAsRecoverableCanBeDiscarded() async throws {
        let bench = Bench()
        let id = try await bench.cutOff()
        chmod(bench.manifestURL(id).path, 0)
        let recorder = bench.recorder()
        #expect(await recorder.keptCaptures().captures.first?.condition == .unreadable)
        chmod(bench.manifestURL(id).path, 0o644)
        // Once, and not in a loop: after the first Delete there is nothing left to offer.
        #expect(await recorder.recoverableCaptures().map(\.id) == [id])
        #expect(await failure { () async throws(RecorderError) in try await recorder.discardRecoverable(id) } == nil)
        #expect(!bench.exists(id))
    }

    /// Marked saved, without saying as what, and the library does not have it. It stays listed.
    /// Recover and Delete then meet, and only one of them may happen, once.
    @Test func aBareSavedMarkIsSettledOnce() async throws {
        let bench = Bench()
        let id = try await bench.saveFailed()
        chmod(bench.manifestURL(id).path, 0)
        let recorder = bench.recorder()
        #expect(await recorder.keptCaptures().captures.map(\.id) == [id])
        chmod(bench.manifestURL(id).path, 0o644)
        try Data("{\"schemaVersion\": 1, \"state\": \"saved\"}".utf8).write(to: bench.manifestURL(id))
        let kept = await recorder.keptCaptures().captures
        #expect(kept.map(\.id) == [id])
        #expect(kept.first?.canRecover == true)
        async let one = try? recorder.recover(id)
        async let two = try? recorder.recover(id)
        async let gone: Void? = try? recorder.discardRecoverable(id)
        let saved = await [one, two].compactMap { $0?.recordingID }
        let deleted = await gone != nil
        #expect(saved.isEmpty == deleted, "\(saved) \(deleted)")
        #expect(Set(saved).count <= 1)
        let after = await recorder.keptCaptures()
        #expect(after.captures.isEmpty && !bench.exists(id))
        #expect(after.settled.map(\.outcome) == [saved.first.map { .saved($0) } ?? .discarded])
        // A late Delete does not call the saved one deleted.
        if !deleted { #expect(await failure { () async throws(RecorderError) in try await recorder.discardRecoverable(id) } == .superseded) }
    }

    // MARK: Delete

    @Test func anIDIsNeverAPath() async throws {
        let bench = Bench()
        let id = try await bench.cutOff()
        let precious = bench.root.appendingPathComponent("x.capture")
        try FileManager.default.copyItem(at: bench.folder(id), to: precious)
        let recorder = bench.recorder()
        let before = try bench.state(id)
        for text in ["../x", precious.deletingPathExtension().path, "", ".", "..", "/", "\(id)/", "./\(id)", "\(id).capture"] {
            let path = CaptureSessionID(rawValue: text)
            #expect(await failure { () async throws(RecorderError) in try await recorder.discardRecoverable(path) } == nil)
            #expect(await failure { () async throws(RecorderError) in try await recorder.recover(path) } == .noAudio)
            #expect(await exportFailure { () async throws(RawAudioExportError) in try await recorder.exportRawAudio(of: path, to: bench.out) } == .notFound)
        }
        #expect(try bench.state(id) == before)
        #expect(FileManager.default.fileExists(atPath: precious.appendingPathComponent("piece-000001.pcm").path))
        #expect(bench.library.forgottenCaptures.isEmpty && bench.library.calls == 0)
        #expect(await recorder.keptCaptures().settled.isEmpty)
    }

    @Test func linksAreNotFollowedByADelete() async throws {
        let bench = Bench()
        let id = try await bench.cutOff()
        let precious = bench.root.appendingPathComponent("precious")
        try FileManager.default.createDirectory(at: precious, withIntermediateDirectories: true)
        let audio = precious.appendingPathComponent("audio.pcm")
        try FileManager.default.copyItem(at: bench.pieceURL(id, 1), to: audio)
        // A folder of links, a link to a folder, and a piece that is a link.
        let link = bench.directories.captures.appendingPathComponent("linked.capture")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: precious)
        try FileManager.default.removeItem(at: bench.pieceURL(id, 1))
        try FileManager.default.createSymbolicLink(at: bench.pieceURL(id, 1), withDestinationURL: audio)
        try FileManager.default.createSymbolicLink(at: bench.folder(id).appendingPathComponent("folder"), withDestinationURL: precious)
        let recorder = bench.recorder()
        #expect(await recorder.keptCaptures().captures.map(\.id) == [id])
        try await recorder.discardRecoverable(CaptureSessionID(rawValue: "linked"))
        try await recorder.discardRecoverable(id)
        #expect(!bench.exists(id) && FileManager.default.fileExists(atPath: audio.path))
    }

    /// The names can be read and the folders behind them cannot: "nothing there" would be untrue.
    @Test func aListThatCouldNotLookAtEverythingSaysSo() async throws {
        let bench = Bench()
        let id = try await bench.cutOff()
        let recorder = bench.recorder()
        #expect(await recorder.keptCaptures().isComplete)
        let folder = bench.directories.captures.path
        chmod(folder, 0o400)
        let blocked = await recorder.keptCaptures()
        chmod(folder, 0o700)
        #expect(!blocked.isComplete && blocked.captures.isEmpty)
        let after = await recorder.keptCaptures()
        #expect(after.isComplete && after.captures.map(\.id) == [id])
    }

    /// One folder among several cannot be looked at. The others are listed, and the list does
    /// not claim to be all there is.
    @Test func oneFolderThatCannotBeLookedAtMakesTheListIncomplete() async throws {
        let bench = Bench()
        let hidden = try await bench.cutOff(), seen = try await bench.saveFailed()
        let code = Mutex<Int32>(0)
        let name = bench.folder(hidden).lastPathComponent
        var files = bench.disk.operations
        files.mode = { url in
            if url.lastPathComponent == name, case let code = code.withLock({ $0 }), code != 0 { throw CaptureFileOperations.posixError(code) }
            return try CaptureFileOperations.live.mode(url)
        }
        let recorder = bench.recorder(files: files)
        #expect(await recorder.keptCaptures().isComplete)
        for (error, isComplete) in [(EIO, false), (ENOENT, true)] {
            code.withLock { $0 = error }
            let kept = await recorder.keptCaptures()
            #expect(kept.captures.map(\.id) == [seen] && kept.isComplete == isComplete)
        }
    }

    /// Somebody has it open, so it is in no list. That does not mean that it is gone.
    @Test func aCaptureBeingRecoveredMakesTheListIncomplete() async throws {
        let bench = Bench()
        let id = try await bench.cutOff()
        let gate = Gate()
        let recorder = bench.recorder(hook: { if $0 == .encoded { await gate.pass() } })
        let recovery = Task { try await recorder.recover(id) }
        try await until("the recovery") { gate.isReached }
        let during = await recorder.keptCaptures()
        #expect(during.captures.isEmpty && !during.isComplete)
        gate.open()
        _ = try await recovery.value
        #expect(await recorder.keptCaptures().isComplete)
    }

    @Test func aSecondRecorderTouchesNothing() async throws {
        let bench = Bench()
        let id = try await bench.cutOff()
        let first = bench.recorder()
        _ = await first.keptCaptures()
        let before = try bench.state(id)
        let second = bench.recorder(whileOthersLive: true)
        #expect(await second.keptCaptures() == KeptCaptures(isComplete: false))
        #expect(await failure { () async throws(RecorderError) in try await second.discardRecoverable(id) } == .superseded)
        #expect(await exportFailure { () async throws(RawAudioExportError) in try await second.exportRawAudio(of: id, to: bench.out) } == .inUse)
        #expect(try bench.state(id) == before)
    }

    /// The library stops answering after it said "not saved". The user's discard stands, and the
    /// folder stays with its marker until the library can be asked to forget its copy.
    @Test(arguments: ["readable", "unreadable", "newer"]) func theLibraryFailsBetweenTheQuestionAndTheRemoval(_ kind: String) async throws {
        let bench = Bench()
        let id = try await bench.saveFailed()
        if kind == "unreadable" { chmod(bench.manifestURL(id).path, 0) }
        if kind == "newer" { try Data("{\"schemaVersion\": 5}".utf8).write(to: bench.manifestURL(id)) }
        let recorder = bench.recorder()
        #expect(await recorder.keptCaptures().captures.first?.deletion == .allowed)
        bench.library.refuseToForget(true)
        try await recorder.discardRecoverable(id)
        // The disk of these tests gives the new record the mode of the old one.
        chmod(bench.manifestURL(id).path, 0o644)
        #expect(bench.files(id).contains("piece-000001.pcm"))
        #expect(try bench.manifest(id).state == .discarded)
        #expect(await recorder.keptCaptures() == KeptCaptures(settled: [SettledCapture(id: id, outcome: .discarded)]))
        bench.library.refuseToForget(false)
        _ = await recorder.keptCaptures()
        #expect(!bench.exists(id))
    }

    /// The folder cannot be opened, so the delete fails and the row stays. Then the library's
    /// unlisted copy, perhaps the only one that can be read, must not be gone either.
    @Test func aDeleteThatFailsHasRemovedNothing() async throws {
        let bench = Bench()
        let id = try await bench.saveFailed()
        chmod(bench.folder(id).path, 0)
        defer { chmod(bench.folder(id).path, 0o755) }
        let recorder = bench.recorder()
        #expect(await recorder.keptCaptures().captures.first?.condition == .unreadable)
        #expect(await failure { () async throws(RecorderError) in try await recorder.discardRecoverable(id) } != nil)
        #expect(await recorder.keptCaptures().captures.map(\.id) == [id])
        #expect(bench.library.forgottenCaptures.isEmpty)
    }

    // MARK: Everything at once

    /// Whatever runs together, a capture ends in one place, and what was said is true.
    @Test(arguments: 0..<30) func manyActionsAtOnce(_ seed: UInt64) async throws {
        let bench = Bench()
        var dice = Dice(state: seed)
        let ids = [try await bench.cutOff(seconds: 1), try await bench.saveFailed(), try await bench.saveFailed()]
        // A crash right after the save: the library has the third one.
        let third = ids[2]
        let whole = try Data(contentsOf: bench.manifestURL(third))
        let rescue = bench.root.appendingPathComponent("rescue")
        try FileManager.default.copyItem(at: bench.folder(third), to: rescue)
        _ = try await bench.recorder().recover(third)
        try? FileManager.default.removeItem(at: bench.folder(third))
        try FileManager.default.moveItem(at: rescue, to: bench.folder(third))
        try whole.write(to: bench.manifestURL(third))

        let recorder = bench.recorder(hook: { _ in await Task.yield() })
        if Bool.random(using: &dice) { _ = await recorder.keptCaptures() }
        let plan = (0..<14).map { _ in (Int.random(in: 0..<6, using: &dice), ids.randomElement(using: &dice)!) }
        let offeredThird = await withTaskGroup(of: Bool.self) { group in
            for (action, id) in plan {
                group.addTask {
                    switch action {
                    case 0: _ = try? await recorder.recover(id)
                    case 1: try? await recorder.discardRecoverable(id)
                    case 2: _ = try? await recorder.exportRawAudio(of: id, to: bench.out)
                    case 3: await recorder.housekeeping()
                    case 4: return await recorder.recoverableCaptures().contains { $0.id == third }
                    default: return await recorder.keptCaptures().captures.contains { $0.id == third && $0.canRecover }
                    }
                    return false
                }
            }
            return await group.reduce(false) { $0 || $1 }
        }
        #expect(!offeredThird)
        let end = await recorder.keptCaptures()
        #expect(Set(end.captures.map(\.id)).isDisjoint(with: end.settled.map(\.id)))
        for id in ids {
            let isSaved = bench.library.saved.contains { $0.capture.sessionID == id }
            let outcome = end.settled.first { $0.id == id }?.outcome
            if end.captures.contains(where: { $0.id == id }) {
                #expect(!isSaved && bench.files(id).contains("piece-000001.pcm"))
            } else {
                #expect(isSaved != (outcome == .discarded), "\(String(describing: outcome))")
                #expect(!bench.exists(id))
            }
        }
        #expect(bench.library.saved.contains { $0.capture.sessionID == third })
        #expect(bench.outNames().allSatisfy { $0.hasSuffix(".wav") })
        #expect(await recorder.recoverableCaptures().map(\.id) == end.captures.map(\.id))
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = -1
    func next() -> Int { lock.withLock { value += 1; return value } }
}
