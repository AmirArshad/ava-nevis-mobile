import AVCore
@testable import AVModels
import Foundation
import Testing

@Suite(.timeLimit(.minutes(1))) struct UpdateTests {
    @Test func oldRevisionStaysUnusedUntilTheNewOneIsVerified() async throws {
        let rig = try await Rig()
        let old = try rig.publish()
        try await rig.store(old).install(Rig.id)
        let new = try rig.publish(revision: Rig.revisionB, seed: 50)
        let store = try rig.store(new)
        try await expectOld(store, rig)

        // A failed update.
        let vocab = Rig.address("vocab.json", Rig.revisionB)
        rig.server.plan([.body(Rig.bytes(1_234, seed: 7))], for: vocab)
        await #expect(throws: ModelSetupError.verificationFailed(file: "vocab.json")) { try await store.install(Rig.id) }
        try await expectOld(store, rig)
        try await expectOld(try rig.store(new), rig)

        // A cancelled one.
        rig.server.plan([.stall(after: 100)], for: vocab)
        let install = Task { try await store.install(Rig.id) }
        while FileState.of(rig.partialFile(new, "vocab.json")).size != 100 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(await store.installedLocation(of: Rig.id) == nil)
        try rig.expectFirstSetOnDisk()
        await store.cancel(Rig.id)
        await #expect(throws: ModelSetupError.cancelled) { try await install.value }
        try await expectOld(store, rig)

        try await store.install(Rig.id)
        try await rig.expectInstalled(store, new, seed: 50)
        #expect(!rig.exists(rig.installFolder(Rig.revisionA)))
        #expect(await store.details(of: Rig.id)?.updateAvailable == false)
    }

    @Test func anotherVariantOfTheSameRevisionReplacesTheFirst() async throws {
        let rig = try await Rig()
        try await rig.store(rig.publish()).install(Rig.id)
        let second = try rig.publish(variant: "int4", seed: 50)
        let store = try rig.store(second)
        try await expectOld(store, rig)
        try await store.install(Rig.id)
        try await rig.expectInstalled(store, second, seed: 50)
    }

    private func expectOld(_ store: PinnedModelStore, _ rig: Rig) async throws {
        try await rig.expectUpdateRequired(store)
        // It cannot be loaded, so it is not checked and never shown as loading.
        #expect(try await store.verifyInstalled(Rig.id) == false)
        #expect(await store.reserve(Rig.id) == nil)
        try await rig.expectUpdateRequired(store)
    }
}

@Suite(.timeLimit(.minutes(1))) struct RecoveryTests {
    @Test(arguments: [
        PinnedModelStore.Step.staged("Encoder.mlmodelc/model.mil"), .staged(Rig.big), .allVerified,
    ])
    func killedBeforeTheMove(step: PinnedModelStore.Step) async throws {
        let rig = try await Rig()
        let model = try rig.publish()
        await #expect(throws: ModelSetupError.self) { try await rig.store(model, crashAt: step).install(Rig.id) }
        let fetched = Set(rig.server.requests.map(\.path))
        rig.server.clearLog()

        let store = try rig.store(model)
        await rig.expectNotInstalled(store)
        #expect(await store.state(of: Rig.id) == .notInstalled)
        #expect(await store.details(of: Rig.id)?.stagedBytes ?? 0 > 0)
        #expect(rig.server.requests.isEmpty)
        try await store.install(Rig.id)
        try await rig.expectInstalled(store, model)
        #expect(fetched.isDisjoint(with: rig.server.requests.map(\.path)))
    }

    @Test func killedBetweenTheMoveAndTheReceipt() async throws {
        let rig = try await Rig()
        let model = try rig.publish()
        await #expect(throws: ModelSetupError.self) { try await rig.store(model, crashAt: .moved).install(Rig.id) }
        #expect(!rig.exists(rig.installFolder().appendingPathComponent("installed.json")))
        rig.server.clearLog()
        // Whole and correct: finished without the network.
        try await rig.expectInstalled(try rig.store(model), model)
        #expect(rig.server.requests.isEmpty)
    }

    @Test func killedBetweenTheMoveAndTheReceiptWithADamagedFile() async throws {
        let rig = try await Rig()
        let model = try rig.publish()
        await #expect(throws: ModelSetupError.self) { try await rig.store(model, crashAt: .moved).install(Rig.id) }
        try Rig.bytes(1_234, seed: 77).write(to: rig.installFolder().appendingPathComponent("vocab.json"))
        rig.server.clearLog()
        let store = try rig.store(model)
        await rig.expectNotInstalled(store)
        #expect(!rig.exists(rig.installFolder()))
        try await store.install(Rig.id)
        try await rig.expectInstalled(store, model)
        #expect(rig.server.requests.map(\.path) == [Rig.address("vocab.json")])
    }

    /// The install throws after the receipt is written: the new set is whole and used.
    @Test func anUpdateThatFailsWithTheNewSetInPlaceIsReportedReady() async throws {
        let rig = try await Rig()
        try await rig.store(rig.publish()).install(Rig.id)
        let new = try rig.publish(revision: Rig.revisionB, seed: 50)
        let store = try rig.store(new, crashAt: .receiptWritten)
        await #expect(throws: ModelSetupError.self) { try await store.install(Rig.id) }
        #expect(await store.installedLocation(of: Rig.id) != nil)
        #expect(await store.state(of: Rig.id) == .ready)
    }

    @Test func killedDuringAnUpdate() async throws {
        for step in [PinnedModelStore.Step.allVerified, .moved, .receiptWritten] {
            let rig = try await Rig()
            try await rig.store(rig.publish()).install(Rig.id)
            let new = try rig.publish(revision: Rig.revisionB, seed: 50)
            await #expect(throws: ModelSetupError.self) { try await rig.store(new, crashAt: step).install(Rig.id) }
            let store = try rig.store(new)
            if step == .allVerified {
                try await rig.expectUpdateRequired(store)
            } else {
                try await rig.expectInstalled(store, new, seed: 50)
                #expect(!rig.exists(rig.installFolder(Rig.revisionA)))
                #expect(try await store.verifyInstalled(Rig.id))
            }
        }
    }

    @Test func killedDuringRemove() async throws {
        let rig = try await Rig()
        let model = try rig.publish()
        try await rig.store(model).install(Rig.id)
        await #expect(throws: ModelSetupError.self) { try await rig.store(model, crashAt: .removedStaging).remove(Rig.id) }
        try await rig.expectInstalled(try rig.store(model), model)

        // Killed while the renamed folder was being deleted.
        let trash = rig.directories.modelStaging.appendingPathComponent(".trash")
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: rig.directories.models.appendingPathComponent("test-model"), to: trash.appendingPathComponent("x"))
        let store = try rig.store(model)
        await rig.expectNotInstalled(store)
        #expect(try rig.trash().isEmpty)
    }

    @Test func aFileMissingFromAnInstalledModel() async throws {
        let rig = try await Rig()
        let model = try rig.publish()
        let store = try rig.store(model)
        try await store.install(Rig.id)
        try FileManager.default.removeItem(at: rig.installFolder().appendingPathComponent("vocab.json"))
        rig.server.clearLog()
        // Noticed at once by the running service, and by the next one.
        await rig.expectNotInstalled(store)
        await rig.expectNotInstalled(try rig.store(model))
        try await store.install(Rig.id)
        try await rig.expectInstalled(store, model)
        #expect(rig.server.requests.map(\.path) == [Rig.address("vocab.json")])
    }

    @Test func verifyFindsDamageOfTheSameSize() async throws {
        let rig = try await Rig()
        let model = try rig.publish()
        let store = try rig.store(model)
        try await store.install(Rig.id)
        try Rig.bytes(1_234, seed: 77).write(to: rig.installFolder().appendingPathComponent("vocab.json"))
        await #expect(throws: ModelSetupError.verificationFailed(file: "vocab.json")) {
            _ = try await store.verifyInstalled(Rig.id)
        }
        await rig.expectNotInstalled(store)
        rig.server.clearLog()
        try await store.install(Rig.id)
        try await rig.expectInstalled(store, model)
        #expect(rig.server.requests.map(\.path) == [Rig.address("vocab.json")])
    }

    @Test func housekeepingDropsWhatTheCatalogueNoLongerNames() async throws {
        let rig = try await Rig()
        let model = try rig.publish()
        let staging = rig.directories.modelStaging
        let stale = [staging.appendingPathComponent("gone-model/x"), rig.stagingFolder(Rig.revisionB)]
        for folder in stale + [rig.installFolder(Rig.revisionB)] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("x".utf8).write(to: folder.appendingPathComponent("file"))
        }
        let store = try rig.store(model)
        await store.performHousekeeping()
        for folder in stale { #expect(!rig.exists(folder)) }
        #expect(!rig.exists(staging.appendingPathComponent("gone-model")))
        #expect(!rig.exists(rig.installFolder(Rig.revisionB)))
        await rig.expectNotInstalled(store)
    }

    @Test func aReceiptThatDoesNotFitIsNotBelieved() async throws {
        let rig = try await Rig()
        let model = try rig.publish()
        for text in ["", "{}", "not json"] {
            try FileManager.default.createDirectory(at: rig.installFolder(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: rig.installFolder().appendingPathComponent("installed.json"))
            await rig.expectNotInstalled(try rig.store(model))
            #expect(!rig.exists(rig.installFolder()))
        }
    }
}

@Suite(.timeLimit(.minutes(1))) struct RemoveTests {
    @Test func removesOnlyItsOwnFiles() async throws {
        let rig = try await Rig()
        let model = try rig.publish()
        let store = try rig.store(model)
        try await store.install(Rig.id)
        let bystanders = [
            rig.directories.models.appendingPathComponent("other-model/file"),
            rig.directories.recordings.appendingPathComponent("meeting_1.opus"),
        ]
        for file in bystanders {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("keep".utf8).write(to: file)
        }
        let log = await StateLog(store)
        try await store.remove(Rig.id)
        #expect(await log.wait { $0 == .notInstalled })
        #expect(await log.states == [.ready, .removing, .notInstalled])
        await rig.expectNotInstalled(store)
        #expect(!rig.exists(rig.directories.models.appendingPathComponent("test-model")))
        for file in bystanders { #expect(rig.exists(file)) }
        // Nothing there: nothing to do.
        try await store.remove(Rig.id)
    }

    @Test func removesAnUnfinishedDownload() async throws {
        let rig = try await Rig()
        let model = try rig.publish()
        rig.server.plan([.hangUp(after: 5)], for: Rig.address(Rig.big))
        let store = try rig.store(model)
        await #expect(throws: ModelSetupError.self) { try await store.install(Rig.id) }
        try await store.remove(Rig.id)
        #expect(await store.state(of: Rig.id) == .notInstalled)
        #expect(await store.details(of: Rig.id)?.stagedBytes == 0)
    }

    @Test func aLinkIsNotFollowedOutOfTheModelFolder() async throws {
        let rig = try await Rig()
        let model = try rig.publish()
        let outside = rig.root.appendingPathComponent("outside/\(Rig.revisionA)")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: outside.appendingPathComponent("file"))
        try FileManager.default.createDirectory(at: rig.directories.models, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: rig.directories.models.appendingPathComponent("test-model"), withDestinationURL: outside.deletingLastPathComponent()
        )
        let store = try rig.store(model)
        await rig.expectNotInstalled(store)
        try await store.remove(Rig.id)
        #expect(rig.exists(outside.appendingPathComponent("file")))
        #expect(!rig.exists(rig.directories.models.appendingPathComponent("test-model")))
    }

    /// Neither of the two roots nor a folder on the way may be a link.
    @Test(arguments: ["models", "model-staging", "model-staging/test-model"])
    func nothingIsWrittenThroughALink(path: String) async throws {
        let rig = try await Rig()
        let model = try rig.publish()
        let outside = rig.root.appendingPathComponent("outside")
        let link = rig.directories.root.appendingPathComponent(path)
        for folder in [outside, link.deletingLastPathComponent()] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        let files = ModelFiles(directories: rig.directories)
        #expect(throws: ModelFiles.OutsideModelFolders.self) { try files.requireInside(link.appendingPathComponent("a/b")) }
        #expect(throws: ModelFiles.OutsideModelFolders.self) { try files.createFolder(link.appendingPathComponent("a/b")) }
        // The link itself goes at launch if it is where a model's folder belongs.
        try? await rig.store(model).install(Rig.id)
        #expect(try FileManager.default.contentsOfDirectory(atPath: outside.path).isEmpty)
    }

    @Test func aModelBehindALinkIsNotInstalled() async throws {
        let rig = try await Rig()
        let model = try rig.publish()
        try await rig.store(model).install(Rig.id)
        let folder = rig.directories.models.appendingPathComponent("test-model")
        let outside = rig.root.appendingPathComponent("test-model")
        try FileManager.default.moveItem(at: folder, to: outside)
        try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: outside)
        await rig.expectNotInstalled(try rig.store(model))
        #expect(rig.exists(outside.appendingPathComponent(Rig.revisionA)))
    }

    @Test func deletingOutsideTheModelFoldersIsRefused() async throws {
        let rig = try await Rig()
        let files = ModelFiles(directories: rig.directories)
        let victim = rig.directories.root.appendingPathComponent("x")
        try FileManager.default.createDirectory(at: rig.directories.models, withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: victim)
        for url in [
            rig.directories.models.appendingPathComponent("../x"), victim, rig.directories.models,
            rig.directories.modelStaging, rig.directories.root, URL(fileURLWithPath: "/"),
        ] {
            #expect(throws: ModelFiles.OutsideModelFolders.self) { try files.discard(url) }
        }
        #expect(rig.exists(victim) && rig.exists(rig.directories.models))
    }
}
