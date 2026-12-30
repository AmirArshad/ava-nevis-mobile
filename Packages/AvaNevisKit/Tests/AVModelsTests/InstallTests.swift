import AVCore
@testable import AVModels
import Foundation
import Testing

@Suite(.timeLimit(.minutes(1))) struct InstallTests {
    @Test func nothingConnectsBeforeInstall() async throws {
        let rig = try await Rig()
        let model = try rig.publish()
        // An unfinished download from an earlier run must not go on by itself.
        rig.server.plan([.hangUp(after: 1_000)], for: Rig.address(Rig.big))
        await #expect(throws: ModelSetupError.self) { try await rig.store(model).install(Rig.id) }
        let before = rig.server.connectionCount

        let store = try rig.store(model)
        await store.performHousekeeping()
        #expect(await store.models() == [model.descriptor])
        #expect(await store.state(of: Rig.id) == .notInstalled)
        let details = try #require(await store.details(of: Rig.id))
        #expect(details.stagedBytes == 6_000)
        #expect(details.totalBytes == model.totalSizeBytes)
        #expect(await store.installedLocation(of: Rig.id) == nil)
        #expect(await store.consentFacts(for: Rig.id, deviceName: "iPhone") != nil)
        _ = await store.stateStream(of: Rig.id)
        #expect(await store.reserve(Rig.id) == nil)
        #expect(try await store.verifyInstalled(Rig.id) == false)
        await store.cancel(Rig.id)
        #expect(await store.state(of: Rig.id) == .notInstalled)
        #expect(rig.server.connectionCount == before)
    }

    @Test func fullInstall() async throws {
        let rig = try await Rig()
        let model = try rig.publish()
        let store = try rig.store(model)
        let log = await StateLog(store)
        try await store.install(Rig.id)
        try await rig.expectInstalled(store, model)

        #expect(await log.wait { $0 == .ready })
        let states = await log.states
        #expect(states.first == .notInstalled)
        #expect(states.last == .ready)
        #expect(states.dropLast().last == .verifying)
        let received = states.compactMap(\.received)
        #expect(received == received.sorted() && received.first == 0)
        #expect(states.count == received.count + 3)

        guard case .valid(let receipt) = ModelFiles(directories: rig.directories).receipt(in: rig.installFolder()) else {
            Issue.record("no valid receipt")
            return
        }
        #expect(receipt.manifestDigest == model.manifestDigest && receipt.files == model.files)
        #expect(try await store.verifyInstalled(Rig.id))

        // One request a file, with nothing personal in it.
        #expect(Set(rig.server.requests.map(\.path)) == Set(model.files.map { Rig.address($0.path) }))
        #expect(rig.server.requests.count == model.files.count)
        for request in rig.server.requests {
            #expect(request.headers["user-agent"] == "AvaNevis")
            #expect(request.headers["accept-language"] == "*")
            #expect(request.headers["accept-encoding"] == "identity")
            #expect(request.headers["cookie"] == nil && request.headers["authorization"] == nil)
            #expect(request.range == nil)
        }

        // Installing again, also in a later run, does nothing.
        try await store.install(Rig.id)
        try await rig.store(model).install(Rig.id)
        #expect(rig.server.requests.count == model.files.count)
        #expect(await store.details(of: Rig.id)?.updateAvailable == false)
    }

    @Test func modelFoldersAreLeftOutOfBackups() async throws {
        let rig = try await Rig()
        let model = try rig.publish()
        try await rig.store(model).install(Rig.id)
        for url in [rig.directories.models, rig.directories.modelStaging, rig.installFolder()] {
            #expect(try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        }
    }

    @Test(arguments: [1, 70_000, 1_999_999])
    func resumesAfterALostConnectionWithinOneInstall(offset: Int) async throws {
        let rig = try await Rig()
        let model = try rig.publish()
        rig.server.plan([.hangUp(after: offset)], for: Rig.address(Rig.big))
        let store = try rig.store(model, retries: 1)
        try await store.install(Rig.id)
        try await rig.expectInstalled(store, model)
        #expect(rig.server.requests(for: Rig.address(Rig.big)).map(\.range) == [nil, "bytes=\(offset)-"])
    }

    @Test func resumesInALaterRunAndFetchesOnlyWhatIsMissing() async throws {
        let rig = try await Rig()
        let model = try rig.publish()
        rig.server.plan([.hangUp(after: 500_000)], for: Rig.address(Rig.big))
        let first = try rig.store(model)
        await #expect(throws: ModelSetupError.self) { try await first.install(Rig.id) }
        #expect(await first.state(of: Rig.id).failureCode == "MODEL_DOWNLOAD_FAILED")
        await rig.expectNotInstalled(first)

        rig.server.clearLog()
        let second = try rig.store(model)
        let log = await StateLog(second)
        try await second.install(Rig.id)
        try await rig.expectInstalled(second, model)
        #expect(rig.server.requests(for: Rig.address("Encoder.mlmodelc/model.mil")).isEmpty)
        #expect(rig.server.requests(for: Rig.address(Rig.big)).map(\.range) == ["bytes=500000-"])
        // Progress starts from what was here already.
        #expect(await log.states.compactMap(\.received).first == 505_000)
    }

    @Test func attemptsAreBounded() async throws {
        let rig = try await Rig()
        let model = try rig.publish()
        rig.server.plan(Array(repeating: .hangUp(after: 10), count: 9), for: Rig.address(Rig.big))
        await #expect(throws: ModelSetupError.self) { try await rig.store(model, retries: 3).install(Rig.id) }
        #expect(rig.server.requests(for: Rig.address(Rig.big)).map(\.range) == [nil, "bytes=10-", "bytes=20-", "bytes=30-"])
    }

    @Test(arguments: [LoopbackServer.Behaviour.ignoreRange, .wrongRange, .status(416), .status(503)])
    func serversThatDoNotContinueAFile(behaviour: LoopbackServer.Behaviour) async throws {
        let rig = try await Rig()
        let model = try rig.publish()
        rig.server.plan([.hangUp(after: 1_000), behaviour], for: Rig.address(Rig.big))
        let store = try rig.store(model, retries: 2)
        try await store.install(Rig.id)
        try await rig.expectInstalled(store, model)
    }

    /// A sign-in page, for example, answers 200 with a body of its own.
    @Test(arguments: [LoopbackServer.Behaviour.body(Data("<html>sign in</html>".utf8)), .wrongTotal])
    func anAnswerOfAnotherSizeKeepsWhatHadArrived(behaviour: LoopbackServer.Behaviour) async throws {
        let rig = try await Rig()
        let model = try rig.publish()
        rig.server.plan([.hangUp(after: 500_000), behaviour], for: Rig.address(Rig.big))
        let store = try rig.store(model, retries: 1)
        await #expect(throws: ModelSetupError.self) { try await store.install(Rig.id) }
        #expect(await store.state(of: Rig.id).failureCode == "MODEL_DOWNLOAD_FAILED")
        #expect(await store.details(of: Rig.id)?.stagedBytes == 505_000)

        try await store.install(Rig.id)
        try await rig.expectInstalled(store, model)
        #expect(rig.server.requests(for: Rig.address(Rig.big)).last?.range == "bytes=500000-")
    }

    @Test func aMissingFileIsNotTriedAgain() async throws {
        let rig = try await Rig()
        let model = try rig.publish()
        rig.server.plan([.status(404)], for: Rig.address("vocab.json"))
        await #expect(throws: ModelSetupError.downloadFailed("the server returned an error (404)")) {
            try await rig.store(model, retries: 3).install(Rig.id)
        }
        #expect(rig.server.requests(for: Rig.address("vocab.json")).count == 1)
    }

    static let damage: [LoopbackServer.Behaviour] = [
        .body(Rig.bytes(300_000, seed: 99)), .body(Rig.bytes(299_999, seed: 3)), .body(Rig.bytes(300_001, seed: 3)),
        .shortWithoutLength(299_000), .shortWithoutLength(0),
    ]

    @Test(arguments: damage.indices)
    func damagedFileIsDeletedAndTheRestKept(index: Int) async throws {
        let rig = try await Rig()
        let model = try rig.publish()
        let bad = "Decoder.mlmodelc/weights/weight.bin"
        rig.server.plan([Self.damage[index]], for: Rig.address(bad))
        let store = try rig.store(model, retries: 3)
        await #expect(throws: ModelSetupError.verificationFailed(file: bad)) { try await store.install(Rig.id) }
        #expect(await store.state(of: Rig.id).failureCode == "MODEL_VERIFICATION_FAILED")
        await rig.expectNotInstalled(store)
        #expect(rig.server.requests(for: Rig.address(bad)).count == 1)
        #expect(!rig.exists(rig.partialFile(model, bad)))
        #expect(!rig.exists(rig.stagingFolder().appendingPathComponent("files/\(bad)")))
        #expect(await store.details(of: Rig.id)?.stagedBytes == 2_005_000)

        rig.server.clearLog()
        try await store.install(Rig.id)
        try await rig.expectInstalled(store, model)
        #expect(rig.server.requests.map(\.path) == [Rig.address(bad), Rig.address("vocab.json")])
    }

    @Test func redirectToAnAllowedPlaceIsFollowedWithTheRange() async throws {
        let rig = try await Rig()
        let model = try rig.publish()
        let delivery = LoopbackServer(hasArrived: rig.hasArrived)
        try await delivery.start()
        delivery.serve(Rig.contents()[1].data, at: "/blob")
        delivery.plan([.hangUp(after: 1_000)], for: "/blob")
        let target = LoopbackServer.Behaviour.redirect("http://127.0.0.1:\(delivery.port)/blob")
        rig.server.plan([target, target], for: Rig.address(Rig.big))
        let policy = DownloadPolicy(scheme: "http", hosts: ["127.0.0.1"], ports: [Int(rig.server.port), Int(delivery.port)])
        let store = try rig.store(model, retries: 1, policy: policy)
        try await store.install(Rig.id)
        try await rig.expectInstalled(store, model)
        #expect(delivery.requests.map(\.range) == [nil, "bytes=1000-"])
        #expect(delivery.requests.allSatisfy { $0.headers["user-agent"] == "AvaNevis" && $0.headers["cookie"] == nil })
    }

    @Test(arguments: ["http://localhost:PORT/x", "https://127.0.0.1:PORT/x", "http://127.0.0.1:1/x"])
    func redirectElsewhereIsRefused(target: String) async throws {
        let rig = try await Rig()
        let model = try rig.publish()
        let other = LoopbackServer()
        try await other.start()
        let address = target.replacingOccurrences(of: "PORT", with: "\(other.port)")
        rig.server.plan([.redirect(address)], for: Rig.address(Rig.big))
        // The other server's port is allowed, so its name or scheme decides.
        let policy = DownloadPolicy(scheme: "http", hosts: ["127.0.0.1"], ports: [Int(rig.server.port), Int(other.port)])
        let store = try rig.store(model, retries: 3, policy: policy)
        await #expect(throws: ModelSetupError.self) { try await store.install(Rig.id) }
        #expect(await store.state(of: Rig.id).failureCode == "MODEL_SOURCE_REFUSED")
        await rig.expectNotInstalled(store)
        #expect(other.connectionCount == 0)
        #expect(rig.server.requests(for: Rig.address(Rig.big)).count == 1)
    }

    @Test func endlessRedirectsStop() async throws {
        let rig = try await Rig()
        let model = try rig.publish()
        let path = Rig.address(Rig.big)
        rig.server.plan(Array(repeating: .redirect(path), count: 50), for: path)
        let store = try rig.store(model)
        await #expect(throws: ModelSetupError.self) { try await store.install(Rig.id) }
        #expect(rig.server.requests(for: path).count == DownloadRules.maximumRedirects + 1)
        // Every address was an approved one, so the message must not say otherwise.
        #expect(await store.state(of: Rig.id).failureCode == "MODEL_DOWNLOAD_FAILED")
    }

    @Test func cancelKeepsWhatArrivedAndInstallGoesOn() async throws {
        let rig = try await Rig()
        let model = try rig.publish()
        rig.server.plan([.stall(after: 400_000)], for: Rig.address(Rig.big))
        let store = try rig.store(model, retries: 3)
        let install = Task { try await store.install(Rig.id) }
        while FileState.of(rig.partialFile(model, Rig.big)).size != 400_000 { try await Task.sleep(for: .milliseconds(5)) }
        await #expect(throws: ModelSetupError.busy) { try await store.install(Rig.id) }
        await #expect(throws: ModelSetupError.busy) { try await store.remove(Rig.id) }
        await store.cancel(Rig.id)
        #expect(await store.state(of: Rig.id) == .notInstalled)
        await #expect(throws: ModelSetupError.cancelled) { try await install.value }
        #expect(await store.details(of: Rig.id)?.stagedBytes == 405_000)

        try await store.install(Rig.id)
        try await rig.expectInstalled(store, model)
        #expect(rig.server.requests(for: Rig.address(Rig.big)).map(\.range) == [nil, "bytes=400000-"])
    }

    @Test func waitsWhileTheServerIsAwayThenGoesOn() async throws {
        let rig = try await Rig()
        let model = try rig.publish()
        let store = try rig.store(model, retries: 500, delay: .milliseconds(20))
        await rig.server.stop()
        let log = await StateLog(store)
        let install = Task { try await store.install(Rig.id) }
        #expect(await log.wait { $0 == .waiting(.waitingForConnection) })
        try await rig.server.start()
        try await install.value
        try await rig.expectInstalled(store, model)
        #expect(await log.wait { $0 == .ready })
        let states = await log.states
        let waited = try #require(states.firstIndex(of: .waiting(.waitingForConnection)))
        #expect(states[waited...].contains { $0.received != nil })
    }

    @Test func notEnoughStorage() async throws {
        let rig = try await Rig()
        let model = try rig.publish()
        let needed = model.totalSizeBytes * 2 + PinnedModelStore.storageMargin
        let store = try rig.store(model, freeBytes: needed - 1)
        await #expect(throws: ModelSetupError.notEnoughStorage(neededBytes: needed, freeBytes: needed - 1)) {
            try await store.install(Rig.id)
        }
        #expect(await store.state(of: Rig.id).failureCode == "MODEL_STORAGE_LOW")
        #expect(rig.server.connectionCount == 0)
        try await rig.store(model, freeBytes: needed).install(Rig.id)
    }

    @Test func aDismissedFailureKeepsWhatArrived() async throws {
        let rig = try await Rig()
        let model = try rig.publish()
        rig.server.plan([.hangUp(after: 500_000), .stall(after: 10)], for: Rig.address(Rig.big))
        let store = try rig.store(model)
        await #expect(throws: ModelSetupError.self) { try await store.install(Rig.id) }
        let log = await StateLog(store)
        let connections = rig.server.connectionCount
        // As the app calls it.
        let service: any ModelSetupService = store
        await service.dismissFailure(of: Rig.id)
        #expect(await store.state(of: Rig.id) == .notInstalled)
        #expect(await log.wait { $0 == .notInstalled })
        #expect(await store.details(of: Rig.id)?.stagedBytes == 505_000)
        #expect(rig.server.connectionCount == connections)

        // Not a way to hide a download that runs.
        let install = Task { try await store.install(Rig.id) }
        while FileState.of(rig.partialFile(model, Rig.big)).size != 500_010 { try await Task.sleep(for: .milliseconds(5)) }
        await store.dismissFailure(of: Rig.id)
        #expect(await store.state(of: Rig.id).received != nil)
        await store.cancel(Rig.id)
        _ = await install.result
        try await store.install(Rig.id)
        await store.dismissFailure(of: Rig.id)
        try await rig.expectInstalled(store, model)
    }

    @Test func aFailedCheckOfInstalledFilesIsNotDismissed() async throws {
        let rig = try await Rig()
        let store = try rig.store(try rig.publish())
        try await store.install(Rig.id)
        let file = rig.installFolder().appendingPathComponent("vocab.json").path
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file)
        await #expect(throws: ModelSetupError.self) { try await store.verifyInstalled(Rig.id) }
        await store.dismissFailure(of: Rig.id)
        #expect(await store.state(of: Rig.id).failureCode == "MODEL_FILE_ERROR")
        #expect(await store.installedLocation(of: Rig.id) == nil)
    }

    @Test func unknownModel() async throws {
        let rig = try await Rig()
        let store = try rig.store(try rig.publish())
        let other = ModelID(rawValue: "other")
        await #expect(throws: ModelSetupError.unknownModel(other)) { try await store.install(other) }
        await #expect(throws: ModelSetupError.unknownModel(other)) { try await store.remove(other) }
        #expect(await store.state(of: other) == .notInstalled)
    }

    @Test func preparingIsShownOnlyForAnInstalledModel() async throws {
        let rig = try await Rig()
        let model = try rig.publish()
        let store = try rig.store(model)
        #expect(await store.reserve(Rig.id) == nil)
        #expect(await store.state(of: Rig.id) == .notInstalled)
        try await store.install(Rig.id)
        let use = try #require(await store.reserve(Rig.id))
        #expect(await store.state(of: Rig.id) == .preparing)
        #expect(await store.installedLocation(of: Rig.id) != nil)
        await #expect(throws: ModelSetupError.busy) { try await store.remove(Rig.id) }
        await store.release(use)
        try await rig.expectInstalled(store, model)
    }
}
