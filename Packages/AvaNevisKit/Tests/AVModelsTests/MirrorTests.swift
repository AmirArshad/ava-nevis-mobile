import AVCore
@testable import AVModels
import Foundation
import Testing

/// Our own copy is asked first and the original second. Both are servers on
/// this Mac with small fixtures.
@Suite(.timeLimit(.minutes(1))) struct MirrorTests {
    private let paths = Rig.contents().map(\.path)
    private let vocab = "vocab.json"

    private func receipt(_ rig: Rig) throws -> InstallReceipt {
        guard case .valid(let receipt) = ModelFiles(directories: rig.directories).receipt(in: rig.installFolder()) else {
            throw ModelCatalogueError.invalid("receipt")
        }
        return receipt
    }

    private func sources(_ others: [String: [ModelSource]] = [:]) -> [String: [ModelSource]] {
        Dictionary(uniqueKeysWithValues: paths.map { ($0, others[$0] ?? [Rig.mirror]) })
    }

    @Test func theMirrorServesEverything() async throws {
        let rig = try await Rig()
        let model = try await rig.publishWithMirror()
        let store = try rig.store(model)
        try await store.install(Rig.id)
        try await rig.expectInstalled(store, model)
        #expect(rig.mirrorServer.requests.map(\.path) == paths.map(Rig.mirrorAddress))
        #expect(rig.server.connectionCount == 0)
        #expect(try receipt(rig).sources == sources())
        #expect(try receipt(rig).revision == Rig.revisionA)
    }

    @Test(arguments: [401, 403, 404, 410])
    func aFileTheMirrorDoesNotHaveComesFromTheOriginal(status: Int) async throws {
        let rig = try await Rig()
        let model = try await rig.publishWithMirror()
        rig.mirrorServer.plan([.status(status)], for: Rig.mirrorAddress(Rig.big))
        let store = try rig.store(model, retries: 2)
        try await store.install(Rig.id)
        try await rig.expectInstalled(store, model)
        // Asked once, and still asked for the files after it.
        #expect(rig.mirrorServer.requests.map(\.path) == paths.map(Rig.mirrorAddress))
        #expect(rig.server.requests.map(\.path) == [Rig.address(Rig.big)])
        #expect(try receipt(rig).sources == sources([Rig.big: [Rig.original]]))
    }

    @Test func aMirrorThatIsDownIsSkippedForTheWholeInstall() async throws {
        let rig = try await Rig()
        let model = try await rig.publishWithMirror()
        await rig.mirrorServer.stop()
        let store = try rig.store(model)
        try await store.install(Rig.id)
        try await rig.expectInstalled(store, model)
        #expect(rig.server.requests.map(\.path) == paths.map { Rig.address($0) })
        #expect(try receipt(rig).sources == sources(Dictionary(uniqueKeysWithValues: paths.map { ($0, [Rig.original]) })))
    }

    @Test func aMirrorThatKeepsFailingIsSkippedAfterItsAttempts() async throws {
        let rig = try await Rig()
        let model = try await rig.publishWithMirror()
        rig.mirrorServer.plan([.status(503), .status(503)], for: Rig.mirrorAddress(paths[0]))
        let store = try rig.store(model, retries: 1)
        try await store.install(Rig.id)
        try await rig.expectInstalled(store, model)
        #expect(rig.mirrorServer.requests.map(\.path) == [paths[0], paths[0]].map(Rig.mirrorAddress))
        #expect(rig.server.requests.count == paths.count)
    }

    @Test(arguments: [
        // The right size, too short, too long.
        LoopbackServer.Behaviour.body(Rig.bytes(1_234, seed: 99)), .body(Rig.bytes(1_233, seed: 4)),
        .body(Rig.bytes(1_235, seed: 4)), .shortWithoutLength(1_000),
    ])
    func aWrongFileFromTheMirrorIsRefusedAndNotReplacedSilently(behaviour: LoopbackServer.Behaviour) async throws {
        let rig = try await Rig()
        let model = try await rig.publishWithMirror()
        rig.mirrorServer.plan([behaviour], for: Rig.mirrorAddress(vocab))
        let store = try rig.store(model, retries: 2)
        await #expect(throws: ModelSetupError.verificationFailed(file: vocab)) { try await store.install(Rig.id) }
        #expect(await store.state(of: Rig.id).failureCode == "MODEL_VERIFICATION_FAILED")
        await rig.expectNotInstalled(store)
        #expect(rig.server.connectionCount == 0)
        #expect(rig.mirrorServer.requests(for: Rig.mirrorAddress(vocab)).count == 1)
        #expect(!rig.exists(rig.partialFile(model, vocab)))
    }

    @Test func aWrongFileFromTheOriginalIsRefusedToo() async throws {
        let rig = try await Rig()
        let model = try await rig.publishWithMirror()
        rig.mirrorServer.plan([.status(404)], for: Rig.mirrorAddress(vocab))
        rig.server.plan([.body(Rig.bytes(1_234, seed: 99))], for: Rig.address(vocab))
        let store = try rig.store(model)
        await #expect(throws: ModelSetupError.verificationFailed(file: vocab)) { try await store.install(Rig.id) }
        await rig.expectNotInstalled(store)
    }

    @Test func theOriginalIsNotNeeded() async throws {
        let rig = try await Rig()
        let model = try await rig.publishWithMirror()
        await rig.server.stop()
        let store = try rig.store(model)
        try await store.install(Rig.id)
        try await rig.expectInstalled(store, model)
    }

    @Test func bothDownFailsAndInstallsNothing() async throws {
        let rig = try await Rig()
        let model = try await rig.publishWithMirror()
        await rig.server.stop()
        await rig.mirrorServer.stop()
        let store = try rig.store(model)
        await #expect(throws: ModelSetupError.downloadFailed("the source could not be reached")) {
            try await store.install(Rig.id)
        }
        #expect(await store.state(of: Rig.id).failureCode == "MODEL_DOWNLOAD_FAILED")
        await rig.expectNotInstalled(store)
        // Both are asked again the next time.
        try await rig.mirrorServer.start()
        try await store.install(Rig.id)
        try await rig.expectInstalled(store, model)
    }

    /// The mirror breaks off, and is gone when the app asks for the rest.
    @Test(arguments: [false, true]) func theOriginalContinuesWhatTheMirrorBegan(inALaterRun: Bool) async throws {
        let rig = try await Rig()
        let model = try await rig.publishWithMirror()
        rig.mirrorServer.plan([.hangUp(after: 500_000), .status(404)], for: Rig.mirrorAddress(Rig.big))
        var store = try rig.store(model, retries: inALaterRun ? 0 : 1)
        if inALaterRun {
            await #expect(throws: ModelSetupError.self) { try await store.install(Rig.id) }
            // A connection that breaks is not a source without the file.
            #expect(rig.server.connectionCount == 0)
            store = try rig.store(model)
        }
        try await store.install(Rig.id)
        try await rig.expectInstalled(store, model)
        #expect(rig.server.requests.map(\.range) == ["bytes=500000-"])
        #expect(try receipt(rig).sources == sources([Rig.big: [Rig.mirror, Rig.original]]))
    }

    /// The mirror goes on with another file, also when it is asked again.
    @Test(arguments: [LoopbackServer.Behaviour.body(Data("<html>sign in</html>".utf8)), .wrongTotal])
    func theOriginalContinuesWhatTheMirrorCannot(behaviour: LoopbackServer.Behaviour) async throws {
        let rig = try await Rig()
        let model = try await rig.publishWithMirror()
        rig.mirrorServer.plan([.hangUp(after: 500_000), behaviour, behaviour], for: Rig.mirrorAddress(Rig.big))
        let store = try rig.store(model, retries: 2)
        try await store.install(Rig.id)
        try await rig.expectInstalled(store, model)
        #expect(rig.mirrorServer.requests(for: Rig.mirrorAddress(Rig.big)).count == 3)
        #expect(rig.server.requests.map(\.range) == ["bytes=500000-"])
        #expect(try receipt(rig).sources == sources([Rig.big: [Rig.mirror, Rig.original]]))
    }

    /// The hash of the whole file decides about both parts.
    @Test func aWrongBeginningFromTheMirrorIsCaughtAfterTheOriginalFinishedIt() async throws {
        let rig = try await Rig()
        let model = try await rig.publishWithMirror()
        rig.mirrorServer.serve(Rig.bytes(2_000_000, seed: 77), at: Rig.mirrorAddress(Rig.big))
        rig.mirrorServer.plan([.hangUp(after: 500_000), .status(404)], for: Rig.mirrorAddress(Rig.big))
        let store = try rig.store(model, retries: 1)
        await #expect(throws: ModelSetupError.verificationFailed(file: Rig.big)) { try await store.install(Rig.id) }
        await rig.expectNotInstalled(store)
        #expect(!rig.exists(rig.partialFile(model, Rig.big)))
        // Begun anew from the original alone, and recorded as that.
        rig.mirrorServer.plan([.status(404)], for: Rig.mirrorAddress(Rig.big))
        try await store.install(Rig.id)
        try await rig.expectInstalled(store, model)
        #expect(try receipt(rig).sources == sources([Rig.big: [Rig.original]]))
    }

    @Test(arguments: ["https://example.com/blob", "http://localhost:1/blob"])
    func aRedirectOfTheMirrorOutsideTheListIsRefused(target: String) async throws {
        let rig = try await Rig()
        let model = try await rig.publishWithMirror()
        rig.mirrorServer.plan([.redirect(target)], for: Rig.mirrorAddress(Rig.big))
        let store = try rig.store(model, retries: 2)
        await #expect(throws: ModelSetupError.self) { try await store.install(Rig.id) }
        #expect(await store.state(of: Rig.id).failureCode == "MODEL_SOURCE_REFUSED")
        #expect(rig.server.connectionCount == 0)
    }

    @Test func cancellingAtTheMirrorDoesNotAskTheOriginal() async throws {
        let rig = try await Rig()
        let model = try await rig.publishWithMirror()
        rig.mirrorServer.plan([.stall(after: 1_000)], for: Rig.mirrorAddress(Rig.big))
        let store = try rig.store(model)
        let install = Task { try await store.install(Rig.id) }
        while FileState.of(rig.partialFile(model, Rig.big)).size != 1_000 { try await Task.sleep(for: .milliseconds(5)) }
        await store.cancel(Rig.id)
        await #expect(throws: ModelSetupError.cancelled) { try await install.value }
        #expect(rig.server.connectionCount == 0)
    }

    /// Installed by the app as it was before the mirror: the same set, so no
    /// update, no download, and nothing claimed about where it came from.
    @Test func aSetInstalledBeforeTheMirrorStaysInstalled() async throws {
        let rig = try await Rig()
        try await rig.store(rig.publish()).install(Rig.id)
        let url = rig.installFolder().appendingPathComponent("installed.json")
        var record = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        #expect(record.removeValue(forKey: "sources") != nil)
        try JSONSerialization.data(withJSONObject: record).write(to: url)
        let model = try await rig.publishWithMirror()
        rig.server.clearLog()

        let store = try rig.store(model)
        try await rig.expectInstalled(store, model)
        #expect(await store.details(of: Rig.id)?.updateAvailable == false)
        #expect(await store.verifiedLocation(of: Rig.id) == rig.installFolder())
        try await store.install(Rig.id)
        #expect(rig.server.requests.isEmpty && rig.mirrorServer.connectionCount == 0)
        #expect(try receipt(rig).sources == nil)

        // One file is damaged later. Only its source becomes known.
        try Data(count: 1_234).write(to: rig.installFolder().appendingPathComponent(vocab))
        await #expect(throws: ModelSetupError.verificationFailed(file: vocab)) { try await store.verifyInstalled(Rig.id) }
        try await store.install(Rig.id)
        try await rig.expectInstalled(store, model)
        #expect(try receipt(rig).sources == [vocab: [Rig.mirror]])
    }

    /// The record outlives the staging folder it was made in.
    @Test func aRepairKeepsWhatIsKnownAboutTheOtherFiles() async throws {
        let rig = try await Rig()
        let model = try await rig.publishWithMirror()
        rig.mirrorServer.plan([.status(404)], for: Rig.mirrorAddress(Rig.big))
        let store = try rig.store(model)
        try await store.install(Rig.id)
        try Data(count: 1_234).write(to: rig.installFolder().appendingPathComponent(vocab))
        await #expect(throws: ModelSetupError.self) { try await store.verifyInstalled(Rig.id) }
        rig.mirrorServer.plan([.status(404)], for: Rig.mirrorAddress(vocab))
        try await rig.store(model).install(Rig.id)
        #expect(try receipt(rig).sources == sources([Rig.big: [Rig.original], vocab: [Rig.original]]))
    }

    @Test(arguments: [PinnedModelStore.Step.staged("vocab.json"), .allVerified, .moved])
    func theRecordSurvivesACrash(step: PinnedModelStore.Step) async throws {
        let rig = try await Rig()
        let model = try await rig.publishWithMirror()
        rig.mirrorServer.plan([.status(404)], for: Rig.mirrorAddress(Rig.big))
        await #expect(throws: (any Error).self) { try await rig.store(model, crashAt: step).install(Rig.id) }
        let store = try rig.store(model)
        try await store.install(Rig.id)
        try await rig.expectInstalled(store, model)
        #expect(try receipt(rig).sources == sources([Rig.big: [Rig.original]]))
    }

    /// Bytes from before anything was recorded stay unknown, also when a known
    /// source adds the rest.
    @Test func aPartWithoutARecordIsNotAttributed() async throws {
        let rig = try await Rig()
        let model = try await rig.publishWithMirror()
        rig.mirrorServer.plan([.hangUp(after: 500_000)], for: Rig.mirrorAddress(Rig.big))
        await #expect(throws: ModelSetupError.self) { try await rig.store(model).install(Rig.id) }
        try FileManager.default.removeItem(at: rig.stagingFolder().appendingPathComponent("sources.json"))
        let store = try rig.store(model)
        try await store.install(Rig.id)
        try await rig.expectInstalled(store, model)
        #expect(try receipt(rig).sources == ["Decoder.mlmodelc/weights/weight.bin": [Rig.mirror], vocab: [Rig.mirror]])
    }
}
