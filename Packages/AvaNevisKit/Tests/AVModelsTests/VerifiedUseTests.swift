import AVCore
@testable import AVModels
import CryptoKit
import Foundation
import Synchronization
import Testing

/// What an engine may load, and when.
@Suite(.timeLimit(.minutes(1))) struct VerifiedUseTests {
    private func damage(_ rig: Rig, _ path: String = "vocab.json") throws {
        let url = rig.installFolder().appendingPathComponent(path)
        let size = try #require(FileState.of(url).size)
        try Rig.bytes(Int(size), seed: 77).write(to: url)
    }

    private func setReadable(_ readable: Bool, _ rig: Rig) throws {
        let url = rig.installFolder().appendingPathComponent("vocab.json")
        try FileManager.default.setAttributes([.posixPermissions: readable ? 0o644 : 0], ofItemAtPath: url.path)
    }

    // MARK: While a model is in use

    private func expectBusy(_ store: PinnedModelStore, _ rig: Rig) async {
        await #expect(throws: ModelSetupError.busy) { _ = try await store.verifyInstalled(Rig.id) }
        await #expect(throws: ModelSetupError.busy) { try await store.remove(Rig.id) }
        #expect(rig.exists(rig.installFolder()))
    }

    @Test func aModelInUseIsNotCheckedOnRequestMovedOrDeletedAlsoOnceItIsLoaded() async throws {
        let rig = try await Rig()
        let model = try rig.publish()
        try await rig.store(model).install(Rig.id)

        let store = try rig.store(model)
        let setup: any ModelSetupService = store
        let use = try #require(await setup.reserve(Rig.id))
        #expect(use.folder == rig.installFolder())
        #expect(await store.state(of: Rig.id) == .preparing)
        await expectBusy(store, rig)

        await setup.finishedLoading(use)
        #expect(await store.state(of: Rig.id) == .ready)
        await expectBusy(store, rig)
        // Its files went missing all the same. Nothing is put in their place meanwhile.
        let away = rig.installFolder().appendingPathExtension("away")
        try FileManager.default.moveItem(at: rig.installFolder(), to: away)
        await #expect(throws: ModelSetupError.busy) { try await store.install(Rig.id) }
        try FileManager.default.moveItem(at: away, to: rig.installFolder())

        await setup.release(use)
        #expect(await store.state(of: Rig.id) == .ready)
        try await store.remove(Rig.id)
        #expect(await store.state(of: Rig.id) == .notInstalled)
    }

    @Test func everyHolderCounts() async throws {
        let rig = try await Rig()
        let store = try rig.store(try rig.publish())
        try await store.install(Rig.id)
        let first = try #require(await store.reserve(Rig.id))
        let second = try #require(await store.reserve(Rig.id))
        await store.finishedLoading(first)
        #expect(await store.state(of: Rig.id) == .preparing)
        // Twice is once.
        await store.release(first)
        await store.release(first)
        await expectBusy(store, rig)
        // A load that failed ends without `finishedLoading`.
        await store.release(second)
        #expect(await store.state(of: Rig.id) == .ready)
        try await store.remove(Rig.id)
        await store.release(second)
        #expect(await store.state(of: Rig.id) == .notInstalled)
    }

    @Test func aTaskThatWasCancelledHoldsNothing() async throws {
        let rig = try await Rig()
        let model = try rig.publish()
        try await rig.store(model).install(Rig.id)
        let store = try rig.store(model)
        var states = await store.stateStream(of: Rig.id).makeAsyncIterator()
        #expect(await states.next() == .ready)
        let check = Task { try await store.verifyInstalled(Rig.id) }
        #expect(await states.next() == .verifying)
        let waiting = Task { await store.reserve(Rig.id) }
        waiting.cancel()
        #expect(await waiting.value == nil)
        #expect(try await check.value)
        #expect(await store.state(of: Rig.id) == .ready)
        try await store.remove(Rig.id)
    }

    /// The files of a summary model take long to hash, and a recording can start meanwhile.
    @Test(.timeLimit(.minutes(1))) func whoeverIsCancelledDuringTheFirstCheckLeavesAtOnceAndItGoesOn() async throws {
        let rig = try await Rig()
        let model = try rig.publish()
        try await rig.store(model).install(Rig.id)
        let (gate, open) = AsyncStream<Void>.makeStream()
        let (began, begin) = AsyncStream<Void>.makeStream()
        let store = try rig.store(model, beforeUseCheck: {
            begin.yield()
            for await _ in gate {}
        })
        let stopped = Task { await store.reserve(Rig.id) }, other = Task { await store.reserve(Rig.id) }
        for await _ in began { break }
        stopped.cancel()
        // The check is still held here.
        #expect(await stopped.value == nil)
        await expectBusy(store, rig)
        open.finish()
        let use = try #require(await other.value)
        await store.release(use)
        #expect(await store.state(of: Rig.id) == .ready)
        try await store.remove(Rig.id)
    }

    @Test(.timeLimit(.minutes(1))) func aCheckThatNobodyWaitsForStillKeepsTheFiles() async throws {
        let rig = try await Rig()
        let model = try rig.publish()
        try await rig.store(model).install(Rig.id)
        let (gate, open) = AsyncStream<Void>.makeStream()
        let (began, begin) = AsyncStream<Void>.makeStream()
        let store = try rig.store(model, beforeUseCheck: {
            begin.yield()
            for await _ in gate {}
        })
        let stopped = Task { await store.reserve(Rig.id) }
        for await _ in began { break }
        stopped.cancel()
        #expect(await stopped.value == nil)
        #expect(await store.state(of: Rig.id) == .ready)
        await expectBusy(store, rig)
        open.finish()
        #expect(await store.verifiedLocation(of: Rig.id) == rig.installFolder())
        try await store.remove(Rig.id)
    }

    @Test func aFailedCheckDuringALoadStaysAfterItAndHoldsNothing() async throws {
        let rig = try await Rig()
        let model = try rig.publish()
        try await rig.store(model).install(Rig.id)
        try damage(rig)

        let store = try rig.store(model)
        #expect(await store.reserve(Rig.id) == nil)
        #expect(await store.state(of: Rig.id).failureCode == "MODEL_VERIFICATION_FAILED")
        try await store.remove(Rig.id)
    }

    @Test func aLoadDoesNotHideAnEarlierFailedCheck() async throws {
        let rig = try await Rig()
        let model = try rig.publish()
        try await rig.store(model).install(Rig.id)
        try setReadable(false, rig)
        defer { try? setReadable(true, rig) }

        let store = try rig.store(model)
        #expect(await store.verifiedLocation(of: Rig.id) == nil)
        #expect(await store.reserve(Rig.id) == nil)
        #expect(await store.state(of: Rig.id).failureCode == "MODEL_FILE_ERROR")
    }

    @Test func aLoadWaitsForACheckThatIsUnderWay() async throws {
        let rig = try await Rig()
        let model = try rig.publish()
        try await rig.store(model).install(Rig.id)

        let store = try rig.store(model)
        var states = await store.stateStream(of: Rig.id).makeAsyncIterator()
        #expect(await states.next() == .ready)
        let check = Task { try await store.verifyInstalled(Rig.id) }
        #expect(await states.next() == .verifying)
        #expect(await store.reserve(Rig.id) != nil)
        #expect(await store.state(of: Rig.id) == .preparing)
        #expect(try await check.value)
    }

    @Test func damageSinceTheLastRunIsFoundBeforeUse() async throws {
        let rig = try await Rig()
        let model = try rig.publish()
        try await rig.store(model).install(Rig.id)
        try damage(rig)
        rig.server.clearLog()

        let store = try rig.store(model)
        #expect(await store.verifiedLocation(of: Rig.id) == nil)
        #expect(await store.state(of: Rig.id).failureCode == "MODEL_VERIFICATION_FAILED")
        await rig.expectNotInstalled(store)
        #expect(rig.server.connectionCount == model.files.count)
        // Setup then fetches only the damaged file.
        try await store.install(Rig.id)
        try await rig.expectInstalled(store, model)
        #expect(rig.server.requests.map(\.path) == [Rig.address("vocab.json")])
        #expect(await store.verifiedLocation(of: Rig.id) == rig.installFolder())
    }

    /// A file that can no longer be read shows whether it is read again.
    @Test(arguments: [true, false])
    func filesAreHashedOnceInARun(installedInThisRun: Bool) async throws {
        let rig = try await Rig()
        let model = try rig.publish()
        var store = try rig.store(model)
        try await store.install(Rig.id)
        if !installedInThisRun {
            store = try rig.store(model)
            async let first = store.verifiedLocation(of: Rig.id)
            async let second = store.verifiedLocation(of: Rig.id)
            #expect(await [first, second] == [rig.installFolder(), rig.installFolder()])
        }
        try setReadable(false, rig)
        #expect(await store.verifiedLocation(of: Rig.id) == rig.installFolder())
        #expect(await store.state(of: Rig.id) == .ready)
        // The next run has seen nothing yet.
        #expect(try await rig.store(model).verifiedLocation(of: Rig.id) == nil)
    }

    @Test func filesThatCannotBeReadAreKeptAndNotUsed() async throws {
        let rig = try await Rig()
        let model = try rig.publish()
        try await rig.store(model).install(Rig.id)
        try setReadable(false, rig)
        rig.server.clearLog()

        let store = try rig.store(model)
        #expect(await store.verifiedLocation(of: Rig.id) == nil)
        #expect(await store.state(of: Rig.id).failureCode == "MODEL_FILE_ERROR")
        #expect(await store.installedLocation(of: Rig.id) == nil)
        #expect(rig.exists(rig.installFolder()))

        try setReadable(true, rig)
        try await store.install(Rig.id)
        #expect(await store.verifiedLocation(of: Rig.id) == rig.installFolder())
        try await rig.expectInstalled(store, model)
        #expect(rig.server.requests.isEmpty)
    }

    /// Damaged or not, an older set is neither used nor touched.
    @Test(arguments: [false, true])
    func theOlderSetIsNotHandedOutWhileAnUpdateDownloads(damaged: Bool) async throws {
        let rig = try await Rig()
        try await rig.store(rig.publish()).install(Rig.id)
        if damaged { try damage(rig) }
        let new = try rig.publish(revision: Rig.revisionB, seed: 50)
        rig.server.plan([.stall(after: 100)], for: Rig.address("vocab.json", Rig.revisionB))
        let store = try rig.store(new)
        let install = Task { try await store.install(Rig.id) }
        while FileState.of(rig.partialFile(new, "vocab.json")).size != 100 { try await Task.sleep(for: .milliseconds(5)) }

        #expect(await store.verifiedLocation(of: Rig.id) == nil)
        #expect(await store.installedLocation(of: Rig.id) == nil)
        #expect(rig.exists(rig.installFolder().appendingPathComponent("installed.json")))
        // The download is not disturbed.
        #expect(await store.state(of: Rig.id).received != nil)
        await store.cancel(Rig.id)
        await #expect(throws: ModelSetupError.cancelled) { try await install.value }
        #expect(await store.state(of: Rig.id) == .updateRequired)
        try await store.install(Rig.id)
        #expect(await store.verifiedLocation(of: Rig.id) == rig.installFolder(Rig.revisionB))
    }

    @Test func nothingIsHandedOutWhileTheFilesAreChecked() async throws {
        let rig = try await Rig()
        let store = try rig.store(try rig.publish())
        try await store.install(Rig.id)
        var seen = 0
        // The check is short; look until one was caught in the act.
        while seen == 0 {
            let check = Task { try await store.verifyInstalled(Rig.id) }
            for _ in 0..<200 {
                let before = await store.state(of: Rig.id)
                let location = await store.installedLocation(of: Rig.id)
                let after = await store.state(of: Rig.id)
                if before == .verifying, after == .verifying {
                    seen += 1
                    #expect(location == nil)
                }
                if after == .ready, seen > 0 { break }
            }
            #expect(try await check.value)
        }
        #expect(await store.installedLocation(of: Rig.id) != nil)
    }

    @Test func nothingIsHandedOutAfterACheckThatFailed() async throws {
        let rig = try await Rig()
        let store = try rig.store(try rig.publish())
        try await store.install(Rig.id)
        try setReadable(false, rig)
        await #expect(throws: ModelSetupError.self) { _ = try await store.verifyInstalled(Rig.id) }
        #expect(await store.state(of: Rig.id).failureCode == "MODEL_FILE_ERROR")
        #expect(await store.installedLocation(of: Rig.id) == nil)
        #expect(await store.verifiedLocation(of: Rig.id) == nil)
        // The next check that passes brings it back.
        try setReadable(true, rig)
        #expect(try await store.verifyInstalled(Rig.id))
        #expect(await store.installedLocation(of: Rig.id) == rig.installFolder())
    }

    @Test func aReceiptThatListsOtherFilesIsNotBelieved() async throws {
        let rig = try await Rig()
        let model = try rig.publish()
        try await rig.store(model).install(Rig.id)
        try damage(rig)
        let url = rig.installFolder().appendingPathComponent("installed.json")
        let good = try #require(model.files.first { $0.path == "vocab.json" }?.sha256)
        let damaged = SHA256.hash(data: Rig.bytes(1_234, seed: 77)).hexString
        let text = try String(contentsOf: url, encoding: .utf8)
        try Data(text.replacingOccurrences(of: good, with: damaged).utf8).write(to: url)

        let store = try rig.store(model)
        await rig.expectNotInstalled(store)
        try await store.install(Rig.id)
        try await rig.expectInstalled(store, model)
    }
}

/// The last look at the files before the receipt.
@Suite(.timeLimit(.minutes(1))) struct HashedOnceTests {
    private func hashedAgain(_ rig: Rig, _ model: PinnedModel, atMove: @escaping @Sendable () throws -> Void = {}) async throws -> [String] {
        let again = Mutex<[String]>([])
        let store = try rig.store(model, checkpoint: { step in
            if step == .moved { try atMove() }
            if case .hashingMoved(let file) = step { again.withLock { $0.append(file) } }
        })
        _ = try? await store.install(Rig.id)
        return again.withLock { $0 }
    }

    @Test func whatThisInstallHashedIsNotHashedAgain() async throws {
        let rig = try await Rig()
        let model = try rig.publish()
        #expect(try await hashedAgain(rig, model).isEmpty)
        try await rig.expectInstalled(try rig.store(model), model)
    }

    @Test func whatAnEarlierInstallStagedIsHashedOnce() async throws {
        let rig = try await Rig()
        let model = try rig.publish()
        await #expect(throws: ModelSetupError.self) { try await rig.store(model, crashAt: .allVerified).install(Rig.id) }
        #expect(try await hashedAgain(rig, model).isEmpty)
        try await rig.expectInstalled(try rig.store(model), model)
    }

    /// Written to, or another file of the same size in its place.
    @Test(arguments: [false, true]) func aFileThatChangedIsHashedAndRefused(isReplaced: Bool) async throws {
        let rig = try await Rig()
        let model = try rig.publish()
        let vocab = rig.installFolder().appendingPathComponent("vocab.json")
        let again = try await hashedAgain(rig, model) {
            if isReplaced {
                try Rig.bytes(1_234, seed: 77).write(to: vocab, options: .atomic)
            } else {
                let file = try FileHandle(forWritingTo: vocab)
                try file.write(contentsOf: Rig.bytes(1_234, seed: 77))
                try file.close()
            }
        }
        #expect(again == ["vocab.json"])
        await rig.expectNotInstalled(try rig.store(model))
    }

    /// Its dates say that nobody wrote to it.
    @Test func aFileThatChangedWithItsOldDateIsHashedAndRefused() async throws {
        let rig = try await Rig()
        let model = try rig.publish()
        let vocab = rig.installFolder().appendingPathComponent("vocab.json")
        let again = try await hashedAgain(rig, model) {
            var before = stat(), after = stat()
            #expect(stat(vocab.path, &before) == 0)
            let file = try FileHandle(forWritingTo: vocab)
            try file.write(contentsOf: Rig.bytes(1_234, seed: 77))
            try file.close()
            #expect(utimensat(AT_FDCWD, vocab.path, [before.st_atimespec, before.st_mtimespec], 0) == 0)
            #expect(stat(vocab.path, &after) == 0 && after.st_mtimespec.tv_nsec == before.st_mtimespec.tv_nsec && after.st_size == before.st_size)
        }
        #expect(again == ["vocab.json"])
        await rig.expectNotInstalled(try rig.store(model))
    }

    /// Nothing is remembered over an end of the app.
    @Test func afterAnEndOfTheAppEveryFileIsHashed() async throws {
        let rig = try await Rig()
        let model = try rig.publish()
        await #expect(throws: ModelSetupError.self) { try await rig.store(model, crashAt: .moved).install(Rig.id) }
        #expect(Set(try await hashedAgain(rig, model)) == Set(model.files.map(\.path)))
        try await rig.expectInstalled(try rig.store(model), model)
    }
}

/// One variant replaces another of the same revision, in the same folder.
@Suite(.timeLimit(.minutes(1))) struct VariantSwapTests {
    @Test func theOldVariantReturnsWhenTheNewOneIsDamagedByTheMove() async throws {
        let rig = try await Rig()
        try await rig.store(rig.publish()).install(Rig.id)
        let second = try rig.publishCorrected()
        let vocab = rig.installFolder().appendingPathComponent("vocab.json")
        let store = try rig.store(second, checkpoint: { step in
            if step == .moved { try Rig.bytes(1_234, seed: 77).write(to: vocab) }
        })
        await #expect(throws: ModelSetupError.verificationFailed(file: "vocab.json")) { try await store.install(Rig.id) }
        try await rig.expectUpdateRequired(store)

        let later = try rig.store(second)
        try await rig.expectUpdateRequired(later)
        rig.server.clearLog()
        try await later.install(Rig.id)
        try await rig.expectInstalled(later, second, contents: Rig.correctedContents())
        #expect(rig.server.requests.map(\.path) == [Rig.address("vocab.json")])
    }

    @Test(arguments: [false, true])
    func killedAfterTheMove(damaged: Bool) async throws {
        let rig = try await Rig()
        try await rig.store(rig.publish()).install(Rig.id)
        let second = try rig.publishCorrected()
        await #expect(throws: ModelSetupError.self) { try await rig.store(second, crashAt: .moved).install(Rig.id) }
        if damaged { try Rig.bytes(1_234, seed: 77).write(to: rig.installFolder().appendingPathComponent("vocab.json")) }
        rig.server.clearLog()
        let store = try rig.store(second)
        if damaged {
            try await rig.expectUpdateRequired(store)
        } else {
            try await rig.expectInstalled(store, second, contents: Rig.correctedContents())
        }
        #expect(rig.server.requests.isEmpty)
    }

    /// The new set is in place and hashed, and the receipt cannot be written.
    @Test func theOldVariantReturnsWhenTheReceiptCannotBeWritten() async throws {
        let rig = try await Rig()
        try await rig.store(rig.publish()).install(Rig.id)
        let second = try rig.publishCorrected()
        let folder = rig.installFolder()
        let store = try rig.store(second, checkpoint: { step in
            guard step == .moved else { return }
            // A folder in the receipt's place.
            try FileManager.default.createDirectory(
                at: folder.appendingPathComponent("installed.json/x"), withIntermediateDirectories: true
            )
        })
        await #expect(throws: ModelSetupError.self) { try await store.install(Rig.id) }
        try await rig.expectUpdateRequired(store)
    }

    /// Killed between the two renames of the move.
    @Test func killedWhileTheVariantsTradePlaces() async throws {
        let rig = try await Rig()
        try await rig.store(rig.publish()).install(Rig.id)
        let second = try rig.publishCorrected()
        await #expect(throws: ModelSetupError.self) { try await rig.store(second, crashAt: .allVerified).install(Rig.id) }
        try FileManager.default.moveItem(at: rig.installFolder(), to: rig.stagingFolder().appendingPathComponent("replaced"))
        rig.server.clearLog()
        let store = try rig.store(second)
        try await rig.expectUpdateRequired(store)
        try await store.install(Rig.id)
        try await rig.expectInstalled(store, second, contents: Rig.correctedContents())
        #expect(rig.server.requests.isEmpty)
    }
}
