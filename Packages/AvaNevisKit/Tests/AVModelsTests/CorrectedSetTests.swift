import AVCore
@testable import AVModels
import CryptoKit
import Foundation
import Testing

/// The encoder's `model.mil` was once pinned by its git blob ID alone.
@Suite(.timeLimit(.minutes(1))) struct PinnedHashTests {
    /// The lock file still records a blob ID. It must not decide anything.
    @Test func onlyTheSHA256Decides() async throws {
        let url = scratchFolder.appendingPathComponent("AVModelsTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: url) }
        let files = ModelFiles(directories: AppDirectories(root: url, exports: url))
        // Longer than one reading step.
        let data = Rig.bytes(2_500_000, seed: 3)
        try data.write(to: url)
        func check(sha256: String, blobID: String) async throws -> FileCheck {
            let entry = """
            { "path": "model.mil", "sizeBytes": \(data.count), "sha256": "\(sha256)", "gitBlobSHA1": "\(blobID)" }
            """
            return try await files.check(JSONDecoder().decode(PinnedFile.self, from: Data(entry.utf8)), at: url)
        }
        let right = SHA256.hash(data: data).hexString
        let wrong = SHA256.hash(data: Rig.bytes(2_500_000, seed: 4)).hexString
        #expect(try await check(sha256: right, blobID: Self.gitBlobID(data)) == .good)
        #expect(try await check(sha256: wrong, blobID: Self.gitBlobID(data)) == .wrong)
        #expect(try await check(sha256: right, blobID: String(repeating: "0", count: 40)) == .good)
    }

    @Test func aWrongFileOfTheRightSizeIsNotInstalled() async throws {
        let rig = try await Rig()
        let model = try rig.publishCorrected()
        let store = try rig.store(model)
        rig.server.plan([.body(Rig.bytes(6_000, seed: 9))], for: Rig.address(Rig.correctedMil))
        await #expect(throws: ModelSetupError.verificationFailed(file: Rig.correctedMil)) { try await store.install(Rig.id) }
        await rig.expectNotInstalled(store)
        #expect(!rig.exists(rig.partialFile(model, Rig.correctedMil)))
        #expect(await store.details(of: Rig.id)?.stagedBytes == 0)

        try await store.install(Rig.id)
        try await rig.expectInstalled(store, model, contents: Rig.correctedContents())
        #expect(rig.server.requests(for: Rig.address(Rig.correctedMil)).count == 2)
    }

    /// The set was installed while the lock file had no SHA-256 for one file. The
    /// files are the pinned ones, so they are hashed where they lie and stay.
    @Test func aSetRecordedWithoutASHA256IsCheckedAndKept() async throws {
        let (rig, model) = try await rigWithEarlierRecord()
        let store = try rig.store(model)
        #expect(await store.stateStream(of: Rig.id).first { _ in true } == .ready)
        try await rig.expectInstalled(store, model, contents: Rig.correctedContents())
        #expect(await store.details(of: Rig.id)?.updateAvailable == false)
        #expect(await store.verifiedLocation(of: Rig.id) == rig.installFolder())
        // From now on it is recorded as any other set.
        let files = ModelFiles(directories: rig.directories)
        guard case .valid(let receipt) = files.receipt(in: rig.installFolder()) else {
            Issue.record("no valid receipt")
            return
        }
        #expect(receipt.files == model.files && receipt.manifestDigest == model.manifestDigest)
        #expect(rig.server.requests.isEmpty)
    }

    /// The record is not believed, only the hashes are.
    @Test func aSetRecordedWithoutASHA256LosesOnlyAWrongFile() async throws {
        let (rig, model) = try await rigWithEarlierRecord()
        try Rig.bytes(6_000, seed: 9).write(to: rig.installFolder().appendingPathComponent(Rig.correctedMil))
        let store = try rig.store(model)
        #expect(await store.state(of: Rig.id) == .notInstalled)
        #expect(await store.details(of: Rig.id)?.stagedBytes == model.totalSizeBytes - 6_000)
        #expect(rig.server.requests.isEmpty)
        try await store.install(Rig.id)
        try await rig.expectInstalled(store, model, contents: Rig.correctedContents())
        #expect(rig.server.requests.map(\.path) == [Rig.address(Rig.correctedMil)])
    }

    /// The corrected set as an app with the earlier lock file left it.
    private func rigWithEarlierRecord() async throws -> (Rig, PinnedModel) {
        let rig = try await Rig()
        let model = try rig.publishCorrected()
        try await rig.store(model).install(Rig.id)
        let url = rig.installFolder().appendingPathComponent("installed.json")
        var record = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        var files = try #require(record["files"] as? [[String: Any]])
        let index = try #require(files.firstIndex { $0["path"] as? String == Rig.correctedMil })
        files[index]["sha256"] = nil
        files[index]["gitBlobSHA1"] = Self.gitBlobID(Rig.correctedContents()[0].data)
        record["files"] = files
        // The digest covered the blob ID, so it was another one.
        record["manifestDigest"] = String(repeating: "0", count: 64)
        try JSONSerialization.data(withJSONObject: record).write(to: url)
        rig.server.clearLog()
        return (rig, model)
    }

    /// What `git hash-object` prints.
    private static func gitBlobID(_ data: Data) -> String {
        Insecure.SHA1.hash(data: Data("blob \(data.count)\0".utf8) + data).hexString
    }

    /// The form of every receipt so far, but for the one file.
    @Test func earlierReceiptsStillDecode() async throws {
        let rig = try await Rig()
        let old = try rig.publish()
        let hash = try #require(old.files.last?.sha256)
        let text = """
        {
          "files" : [ { "path" : "vocab.json", "sha256" : "\(hash)", "sizeBytes" : 1234 } ],
          "installedAt" : "2026-12-01T10:00:00Z",
          "manifestDigest" : "\(old.manifestDigest)",
          "modelID" : "test-model",
          "revision" : "\(Rig.revisionA)",
          "schemaVersion" : 1,
          "variant" : "int8"
        }
        """
        try FileManager.default.createDirectory(at: rig.installFolder(), withIntermediateDirectories: true)
        try Rig.contents()[3].data.write(to: rig.installFolder().appendingPathComponent("vocab.json"))
        try Data(text.utf8).write(to: rig.installFolder().appendingPathComponent("installed.json"))
        guard case .valid(let receipt) = ModelFiles(directories: rig.directories).receipt(in: rig.installFolder()) else {
            Issue.record("no valid receipt")
            return
        }
        #expect(receipt.files == [old.files[3]] && receipt.variant == "int8")
        #expect(try await rig.store(rig.publishCorrected()).state(of: Rig.id) == .updateRequired)

        // Receipts are still written in that form.
        let written = try JSONSerialization.jsonObject(with: JSONEncoder().encode(old.files[3])) as? [String: Any]
        #expect(written?.keys.sorted() == ["path", "sha256", "sizeBytes"])
    }
}

/// `int8` is installed and the catalogue asks for `int8-v2` of the same revision.
@Suite(.timeLimit(.minutes(1))) struct CorrectedSetTests {
    private func rigWithOldSet() async throws -> (Rig, PinnedModel) {
        let rig = try await Rig()
        try await rig.store(rig.publish()).install(Rig.id)
        let new = try rig.publishCorrected()
        rig.server.clearLog()
        return (rig, new)
    }

    @Test func theWholeNewSetReplacesTheOldOne() async throws {
        let (rig, new) = try await rigWithOldSet()
        let store = try rig.store(new)
        try await rig.expectUpdateRequired(store)
        #expect(await store.consentFacts(for: Rig.id, deviceName: "iPhone")?.downloadBytes == new.totalSizeBytes)
        let details = try #require(await store.details(of: Rig.id))
        #expect(details.totalBytes == new.totalSizeBytes && details.stagedBytes == 0)
        #expect(rig.server.requests.isEmpty)

        let log = await StateLog(store)
        try await store.install(Rig.id)
        try await rig.expectInstalled(store, new, contents: Rig.correctedContents())
        #expect(!rig.exists(rig.installFolder().appendingPathComponent("Encoder.mlmodelc")))
        // Also the files that are the same in both sets are fetched.
        #expect(rig.server.requests.map(\.path) == new.files.map { Rig.address($0.path) })
        #expect(await store.details(of: Rig.id)?.updateAvailable == false)
        #expect(await store.verifiedLocation(of: Rig.id) == rig.installFolder())
        #expect(await log.wait { $0 == .ready })
        #expect(await log.states.first == .updateRequired)
        #expect(await log.states.compactMap(\.received).first == 0)
    }

    @Test func cancelAndFailuresKeepTheOldSet() async throws {
        let (rig, new) = try await rigWithOldSet()
        let store = try rig.store(new)
        let vocab = Rig.address("vocab.json")
        rig.server.plan([.stall(after: 100), .status(404), .body(Rig.bytes(1_234, seed: 9))], for: vocab)
        let install = Task { try await store.install(Rig.id) }
        while FileState.of(rig.partialFile(new, "vocab.json")).size != 100 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(await store.verifiedLocation(of: Rig.id) == nil)
        #expect(await store.details(of: Rig.id)?.updateAvailable == true)
        await store.cancel(Rig.id)
        await #expect(throws: ModelSetupError.cancelled) { try await install.value }
        try await rig.expectUpdateRequired(store)
        // The state is the same after a cancel and after a failure, so the store says which it was.
        #expect(await store.lastInstallFailed(Rig.id) == false)

        await #expect(throws: ModelSetupError.downloadFailed("the server returned an error (404)")) { try await store.install(Rig.id) }
        try await rig.expectUpdateRequired(store)
        #expect(await store.lastInstallFailed(Rig.id))
        await #expect(throws: ModelSetupError.verificationFailed(file: "vocab.json")) { try await store.install(Rig.id) }
        try await rig.expectUpdateRequired(store)
        #expect(await store.lastInstallFailed(Rig.id))
        try await rig.expectUpdateRequired(try rig.store(new))

        try await store.install(Rig.id)
        try await rig.expectInstalled(store, new, contents: Rig.correctedContents())
        #expect(await store.lastInstallFailed(Rig.id) == false)
    }

    static let steps = Rig.correctedContents().map { PinnedModelStore.Step.staged($0.path) }
        + [.allVerified, .moved, .receiptWritten]

    @Test(arguments: steps)
    func killedAtEachStep(step: PinnedModelStore.Step) async throws {
        let (rig, new) = try await rigWithOldSet()
        let killed = try rig.store(new, crashAt: step)
        await #expect(throws: ModelSetupError.self) { try await killed.install(Rig.id) }
        let store = try rig.store(new)
        if step == .moved || step == .receiptWritten {
            // Finished from what is here, without the network.
            rig.server.clearLog()
            try await rig.expectInstalled(store, new, contents: Rig.correctedContents())
            #expect(rig.server.requests.isEmpty)
        } else {
            try await rig.expectUpdateRequired(killed)
            try await rig.expectUpdateRequired(store)
            try await store.install(Rig.id)
            try await rig.expectInstalled(store, new, contents: Rig.correctedContents())
        }
    }

    /// The old set still takes up its room, so it must not count as free.
    @Test func freeSpaceIsAskedForTheWholeNewSet() async throws {
        let (rig, new) = try await rigWithOldSet()
        let needed = new.totalSizeBytes * 2 + PinnedModelStore.storageMargin
        let store = try rig.store(new, freeBytes: needed - 1)
        #expect(await store.details(of: Rig.id)?.neededBytes == needed)
        await #expect(throws: ModelSetupError.notEnoughStorage(neededBytes: needed, freeBytes: needed - 1)) {
            try await store.install(Rig.id)
        }
        try await rig.expectUpdateRequired(store)
        #expect(rig.server.requests.isEmpty)
        try await rig.store(new, freeBytes: needed).install(Rig.id)
    }

    @Test func theOldSetCanBeRemoved() async throws {
        let (rig, new) = try await rigWithOldSet()
        await #expect(throws: ModelSetupError.self) { try await rig.store(new, crashAt: .removedStaging).remove(Rig.id) }
        let store = try rig.store(new)
        try await rig.expectUpdateRequired(store)
        let log = await StateLog(store)
        try await store.remove(Rig.id)
        #expect(await log.wait { $0 == .notInstalled })
        #expect(await log.states == [.updateRequired, .removing, .notInstalled])
        #expect(!rig.exists(rig.installFolder()))
    }

    /// What is left of an old set is not a part of the new one's download.
    @Test func anOldSetThatLostAFileIsNotCarriedOver() async throws {
        let (rig, new) = try await rigWithOldSet()
        try FileManager.default.removeItem(at: rig.installFolder().appendingPathComponent(Rig.big))
        let store = try rig.store(new)
        #expect(await store.state(of: Rig.id) == .notInstalled)
        #expect(await store.details(of: Rig.id)?.stagedBytes == 0)
        try await store.install(Rig.id)
        try await rig.expectInstalled(store, new, contents: Rig.correctedContents())
        #expect(rig.server.requests.count == new.files.count)
    }

    /// An earlier attempt left its own folder in place and could not be taken
    /// back. The next move must not delete the old set that was moved aside.
    @Test func aSecondMoveKeepsTheSetThatWasMovedAside() async throws {
        let (rig, new) = try await rigWithOldSet()
        await #expect(throws: ModelSetupError.self) { try await rig.store(new, crashAt: .moved).install(Rig.id) }
        let files = ModelFiles(directories: rig.directories)
        for (path, data) in Rig.correctedContents() {
            let url = files.stagedFiles(new).appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url)
        }
        try files.promote(new)
        try files.demote(new)
        try rig.expectFirstSetOnDisk()
        #expect(files.olderSet(new)?.receipt.variant == "int8")
    }

    /// The new files cannot be read after the move, for example on a device that
    /// was locked. The old set returns and the download is not lost.
    @Test func theOldSetReturnsWhenTheNewFilesCannotBeRead() async throws {
        let (rig, new) = try await rigWithOldSet()
        let moved = rig.installFolder().appendingPathComponent(Rig.correctedMil).path
        let store = try rig.store(new, checkpoint: { step in
            if step == .moved { try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: moved) }
        })
        await #expect(throws: ModelSetupError.self) { try await store.install(Rig.id) }
        try await rig.expectUpdateRequired(store)
        let staged = ModelFiles(directories: rig.directories).stagedFiles(new).appendingPathComponent(Rig.correctedMil).path
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: staged)
        rig.server.clearLog()
        try await rig.store(new).install(Rig.id)
        try await rig.expectInstalled(try rig.store(new), new, contents: Rig.correctedContents())
        #expect(rig.server.requests.isEmpty)
    }

    /// Everything else is asked for while the update runs.
    @Test func nothingElseGetsInTheWayOfAnUpdate() async throws {
        let (rig, new) = try await rigWithOldSet()
        let store = try rig.store(new)
        rig.server.plan([.stall(after: 100)], for: Rig.address("vocab.json"))
        let first = Task { try await store.install(Rig.id) }
        while FileState.of(rig.partialFile(new, "vocab.json")).size != 100 { try await Task.sleep(for: .milliseconds(5)) }
        await #expect(throws: ModelSetupError.busy) { try await store.install(Rig.id) }
        await #expect(throws: ModelSetupError.busy) { try await store.remove(Rig.id) }
        await #expect(throws: ModelSetupError.busy) { _ = try await store.verifyInstalled(Rig.id) }
        #expect(await store.reserve(Rig.id) == nil)
        #expect(await store.state(of: Rig.id).received != nil)
        await store.cancel(Rig.id)
        await #expect(throws: ModelSetupError.cancelled) { try await first.value }

        // Asked without a pause, also while the two sets trade places and the new
        // one is hashed.
        let install = Task { try await store.install(Rig.id) }
        while !Task.isCancelled {
            guard let use = await store.reserve(Rig.id) else { continue }
            let location = use.folder
            #expect(rig.exists(location.appendingPathComponent(Rig.correctedMil)))
            #expect(rig.exists(location.appendingPathComponent("installed.json")))
            await store.release(use)
            break
        }
        try await install.value
        try await rig.expectInstalled(store, new, contents: Rig.correctedContents())
    }

    // MARK: The catalogue changes again after an update was cut off

    enum CutOff: CaseIterable { case betweenTheRenames, afterTheMove, afterTheReceipt }

    /// Leaves the disk as an update from the first set to the corrected one does
    /// when the app is killed at that point.
    private func cutOff(_ rig: Rig, _ new: PinnedModel, _ point: CutOff) async throws {
        let step: PinnedModelStore.Step = switch point {
        case .betweenTheRenames: .allVerified
        case .afterTheMove: .moved
        case .afterTheReceipt: .receiptWritten
        }
        await #expect(throws: ModelSetupError.self) { try await rig.store(new, crashAt: step).install(Rig.id) }
        let replaced = rig.stagingFolder().appendingPathComponent("replaced")
        if point == .betweenTheRenames { try FileManager.default.moveItem(at: rig.installFolder(), to: replaced) }
        // The old set is still here, moved aside.
        #expect(rig.exists(replaced.appendingPathComponent("installed.json")))
    }

    @Test(arguments: CutOff.allCases)
    func aCutOffUpdateFollowedByAnotherRevision(point: CutOff) async throws {
        let (rig, new) = try await rigWithOldSet()
        try await cutOff(rig, new, point)
        let next = try rig.publish(revision: Rig.revisionB, seed: 80)
        rig.server.clearLog()

        let store = try rig.store(next)
        if point == .afterTheReceipt {
            // The corrected set is whole, so it is the one that stays.
            #expect(await store.state(of: Rig.id) == .updateRequired)
            #expect(ModelFiles(directories: rig.directories).olderSet(next)?.receipt.variant == "int8-v2")
        } else {
            try await rig.expectUpdateRequired(store)
        }
        #expect(!rig.exists(rig.stagingFolder()))
        #expect(rig.server.requests.isEmpty)
        try await store.install(Rig.id)
        try await rig.expectInstalled(store, next, seed: 80)
        #expect(!rig.exists(rig.installFolder()))
    }

    /// Which of the two sets is whole cannot be told yet, so both stay.
    @Test func aCutOffUpdateWithAReceiptThatCannotBeReadKeepsBothSets() async throws {
        let (rig, new) = try await rigWithOldSet()
        try await cutOff(rig, new, .afterTheReceipt)
        let receipt = rig.installFolder().appendingPathComponent("installed.json").path
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: receipt)
        let next = try rig.publish(revision: Rig.revisionB, seed: 80)
        await (try rig.store(next)).performHousekeeping()
        #expect(rig.exists(rig.installFolder()))
        #expect(rig.exists(rig.stagingFolder().appendingPathComponent("replaced/installed.json")))
        try await rig.store(next).discardPartial(Rig.id)
        #expect(rig.exists(rig.stagingFolder().appendingPathComponent("replaced/installed.json")))

        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: receipt)
        #expect(try await rig.store(next).state(of: Rig.id) == .updateRequired)
        #expect(!rig.exists(rig.stagingFolder()))
    }

    @Test(arguments: CutOff.allCases)
    func aCutOffUpdateFollowedByAnotherVariant(point: CutOff) async throws {
        let (rig, new) = try await rigWithOldSet()
        try await cutOff(rig, new, point)
        let next = try rig.publish(variant: "int8-v3", seed: 80)
        let store = try rig.store(next)
        if point == .afterTheReceipt {
            #expect(await store.state(of: Rig.id) == .updateRequired)
            #expect(await store.verifiedLocation(of: Rig.id) == nil)
            #expect(ModelFiles(directories: rig.directories).olderSet(next)?.receipt.variant == "int8-v2")
        } else {
            try await rig.expectUpdateRequired(store)
        }
        try await store.install(Rig.id)
        try await rig.expectInstalled(store, next, seed: 80)
    }
}
