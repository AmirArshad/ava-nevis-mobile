import AVCore
@testable import AVModels
import CryptoKit
import Foundation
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

    @Test(arguments: [false, true])
    func theOlderSetIsCheckedWhileAnUpdateDownloads(damaged: Bool) async throws {
        let rig = try await Rig()
        try await rig.store(rig.publish()).install(Rig.id)
        if damaged { try damage(rig) }
        let new = try rig.publish(revision: Rig.revisionB, seed: 50)
        rig.server.plan([.stall(after: 100)], for: Rig.address("vocab.json", Rig.revisionB))
        let store = try rig.store(new)
        let install = Task { try await store.install(Rig.id) }
        while FileState.of(rig.partialFile(new, "vocab.json")).size != 100 { try await Task.sleep(for: .milliseconds(5)) }

        #expect(await store.verifiedLocation(of: Rig.id) == (damaged ? nil : rig.installFolder()))
        #expect(rig.exists(rig.installFolder()) == !damaged)
        // The download is not disturbed.
        #expect(await store.state(of: Rig.id).received != nil)
        await store.cancel(Rig.id)
        await #expect(throws: ModelSetupError.cancelled) { try await install.value }
        #expect(await store.state(of: Rig.id) == (damaged ? .notInstalled : .ready))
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

/// One variant replaces another of the same revision, in the same folder.
@Suite(.timeLimit(.minutes(1))) struct VariantSwapTests {
    private func expectFirst(_ store: PinnedModelStore, _ rig: Rig) async throws {
        #expect(await store.verifiedLocation(of: Rig.id) == rig.installFolder())
        for (path, data) in Rig.contents() {
            #expect(try Data(contentsOf: rig.installFolder().appendingPathComponent(path)) == data)
        }
    }

    @Test func theOldVariantReturnsWhenTheNewOneIsDamagedByTheMove() async throws {
        let rig = try await Rig()
        try await rig.store(rig.publish()).install(Rig.id)
        let second = try rig.publish(variant: "int4", seed: 50)
        let vocab = rig.installFolder().appendingPathComponent("vocab.json")
        let store = try rig.store(second, checkpoint: { step in
            if step == .moved { try Rig.bytes(1_234, seed: 77).write(to: vocab) }
        })
        await #expect(throws: ModelSetupError.verificationFailed(file: "vocab.json")) { try await store.install(Rig.id) }
        try await expectFirst(store, rig)
        #expect(await store.details(of: Rig.id)?.updateAvailable == true)

        let later = try rig.store(second)
        #expect(await later.state(of: Rig.id) == .ready)
        try await expectFirst(later, rig)
        rig.server.clearLog()
        try await later.install(Rig.id)
        try await rig.expectInstalled(later, second, seed: 50)
        #expect(rig.server.requests.map(\.path) == [Rig.address("vocab.json")])
    }

    @Test(arguments: [false, true])
    func killedAfterTheMove(damaged: Bool) async throws {
        let rig = try await Rig()
        try await rig.store(rig.publish()).install(Rig.id)
        let second = try rig.publish(variant: "int4", seed: 50)
        await #expect(throws: ModelSetupError.self) { try await rig.store(second, crashAt: .moved).install(Rig.id) }
        if damaged { try Rig.bytes(1_234, seed: 77).write(to: rig.installFolder().appendingPathComponent("vocab.json")) }
        rig.server.clearLog()
        let store = try rig.store(second)
        if damaged {
            #expect(await store.state(of: Rig.id) == .ready)
            try await expectFirst(store, rig)
        } else {
            try await rig.expectInstalled(store, second, seed: 50)
        }
        #expect(rig.server.requests.isEmpty)
    }

    /// The new set is in place and hashed, and the receipt cannot be written.
    @Test func theOldVariantReturnsWhenTheReceiptCannotBeWritten() async throws {
        let rig = try await Rig()
        try await rig.store(rig.publish()).install(Rig.id)
        let second = try rig.publish(variant: "int4", seed: 50)
        let folder = rig.installFolder()
        let store = try rig.store(second, checkpoint: { step in
            guard step == .moved else { return }
            // A folder in the receipt's place.
            try FileManager.default.createDirectory(
                at: folder.appendingPathComponent("installed.json/x"), withIntermediateDirectories: true
            )
        })
        await #expect(throws: ModelSetupError.self) { try await store.install(Rig.id) }
        try await expectFirst(store, rig)
    }

    /// Killed between the two renames of the move.
    @Test func killedWhileTheVariantsTradePlaces() async throws {
        let rig = try await Rig()
        try await rig.store(rig.publish()).install(Rig.id)
        let second = try rig.publish(variant: "int4", seed: 50)
        await #expect(throws: ModelSetupError.self) { try await rig.store(second, crashAt: .allVerified).install(Rig.id) }
        try FileManager.default.moveItem(at: rig.installFolder(), to: rig.stagingFolder().appendingPathComponent("replaced"))
        rig.server.clearLog()
        let store = try rig.store(second)
        #expect(await store.state(of: Rig.id) == .ready)
        try await expectFirst(store, rig)
        try await store.install(Rig.id)
        try await rig.expectInstalled(store, second, seed: 50)
        #expect(rig.server.requests.isEmpty)
    }
}
