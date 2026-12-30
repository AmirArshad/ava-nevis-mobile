import AVCore
@testable import AVModels
import CryptoKit
import Foundation
import Testing

/// Where the tests make their folders: scripts/test.sh names a folder on a RAM disk
/// in `AVANEVIS_TEST_FOLDER`, as they mostly wait for a real disk.
let scratchFolder = ProcessInfo.processInfo.environment["AVANEVIS_TEST_FOLDER"].map { URL(fileURLWithPath: $0, isDirectory: true) }
    ?? FileManager.default.temporaryDirectory

struct SimulatedCrash: Error {}

/// A temporary app container, a loopback server and a small pinned model on it.
final class Rig: Sendable {
    static let revisionA = String(repeating: "a1", count: 20)
    static let revisionB = String(repeating: "b2", count: 20)
    static let id = ModelID(rawValue: "test-model")
    static let big = "Encoder.mlmodelc/weights/weight.bin"

    let root: URL
    let directories: AppDirectories
    let server: LoopbackServer
    /// Serves the mirror of a model that has one. `server` is the original.
    let mirrorServer: LoopbackServer
    /// Whether a partial file of this size is on disk.
    let hasArrived: @Sendable (Int) -> Bool

    init() async throws {
        root = scratchFolder.appendingPathComponent("AVModelsTests-\(UUID().uuidString)")
        directories = AppDirectories(root: root.appendingPathComponent("app"), exports: root.appendingPathComponent("exports"))
        let partials = directories.modelStaging.appendingPathComponent("test-model")
        hasArrived = { count in
            [Rig.revisionA, Rig.revisionB].contains { revision in
                ["partial", "parts"].contains { kind in
                    let folder = partials.appendingPathComponent("\(revision)/\(kind)")
                    let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
                    return names.contains { name in
                        // The name of a part ends with its place in the file.
                        let place = kind == "partial" ? 0 : name.split(separator: ".")[0].split(separator: "-").last.flatMap { Int64($0) } ?? 0
                        return FileState.of(folder.appendingPathComponent(name)).size.map { $0 + place } == Int64(count)
                    }
                }
            }
        }
        server = LoopbackServer(hasArrived: hasArrived)
        mirrorServer = LoopbackServer(hasArrived: hasArrived)
        try await server.start()
    }

    /// What a kill at this moment leaves: a copy of all files, with the same servers.
    init(killed rig: Rig) throws {
        root = scratchFolder.appendingPathComponent("AVModelsTests-\(UUID().uuidString)")
        directories = AppDirectories(root: root.appendingPathComponent("app"), exports: root.appendingPathComponent("exports"))
        (server, mirrorServer, hasArrived) = (rig.server, rig.mirrorServer, rig.hasArrived)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: rig.directories.root, to: directories.root)
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    static func bytes(_ count: Int, seed: UInt64) -> Data {
        var state = seed
        var data = Data(capacity: count + 8)
        while data.count < count {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            withUnsafeBytes(of: state >> 8) { data.append(contentsOf: $0.prefix(7)) }
        }
        return data.prefix(count)
    }

    /// Four files in nested folders; the largest is 2 MB.
    static func contents(seed: UInt64 = 1) -> [(path: String, data: Data)] {
        [
            ("Encoder.mlmodelc/model.mil", bytes(5_000, seed: seed)),
            (big, bytes(2_000_000, seed: seed + 1)),
            ("Decoder.mlmodelc/weights/weight.bin", bytes(300_000, seed: seed + 2)),
            ("vocab.json", bytes(1_234, seed: seed + 3)),
        ]
    }

    /// What replaces `contents()` in the same revision: another encoder in another
    /// folder, and the other files unchanged.
    static func correctedContents() -> [(path: String, data: Data)] {
        [(correctedMil, bytes(6_000, seed: 50)), ("Encoder_v2.mlmodelc/weights/weight.bin", bytes(2_500_000, seed: 51))]
            + contents().dropFirst(2)
    }
    static let correctedMil = "Encoder_v2.mlmodelc/model.mil"

    func publishCorrected() throws -> PinnedModel {
        try publish(variant: "int8-v2", contents: Self.correctedContents())
    }

    /// Puts the files on the server and pins them.
    func publish(
        revision: String = revisionA, variant: String = "int8", seed: UInt64 = 1,
        contents: [(path: String, data: Data)]? = nil, mirror: ModelSource? = nil
    ) throws -> PinnedModel {
        let contents = contents ?? Self.contents(seed: seed)
        let model = try PinnedModel(
            id: Self.id, name: "Test", purpose: "Testing.", host: "huggingface.co", repository: "Test/model",
            revision: revision, license: "MIT", attribution: "Nobody", variant: variant,
            files: contents.map { path, data in
                PinnedFile(path: path, sizeBytes: Int64(data.count), sha256: SHA256.hash(data: data).hexString)
            },
            mirror: mirror
        )
        for (path, data) in contents { server.serve(data, at: Self.address(path, revision)) }
        return model
    }

    static let mirror = ModelSource(
        host: "huggingface.co", repository: "Mirror/model", revision: String(repeating: "c3", count: 20)
    )
    static let original = ModelSource(host: "huggingface.co", repository: "Test/model", revision: revisionA)

    /// The same model on both servers.
    func publishWithMirror() async throws -> PinnedModel {
        try await mirrorServer.start()
        for (path, data) in Self.contents() { mirrorServer.serve(data, at: Self.mirrorAddress(path)) }
        return try publish(mirror: Self.mirror)
    }

    static func mirrorAddress(_ path: String) -> String {
        "/\(mirror.repository)/resolve/\(mirror.revision)/\(path)"
    }

    static func address(_ path: String, _ revision: String = revisionA) -> String {
        "/Test/model/resolve/\(revision)/\(path)"
    }

    func store(
        _ models: PinnedModel...,
        retries: Int = 0,
        delay: Duration = .zero,
        policy: DownloadPolicy? = nil,
        freeBytes: Int64? = nil,
        crashAt: PinnedModelStore.Step? = nil,
        parts: (size: Int64, above: Int64)? = nil,
        transfer: (any PartTransfer)? = nil,
        allowsCellular: Bool = false,
        onConnect: @escaping @Sendable (_ allowsCellular: Bool) -> Void = { _ in },
        checkpoint: (@Sendable (PinnedModelStore.Step) throws -> Void)? = nil,
        beforeUseCheck: @escaping @Sendable () async -> Void = {}
    ) throws -> PinnedModelStore {
        var environment = PinnedModelStore.Environment.live
        let (origin, mirrorOrigin) = (server.origin, mirrorServer.origin)
        environment.origin = { $0 == Rig.mirror ? mirrorOrigin : origin }
        environment.policy = policy ?? DownloadPolicy(scheme: "http", hosts: ["127.0.0.1"], ports: [Int(server.port), Int(mirrorServer.port)])
        environment.retryDelays = Array(repeating: delay, count: retries)
        environment.waitLimit = .milliseconds(50)
        environment.freeBytes = { _ in freeBytes }
        environment.beforeUseCheck = beforeUseCheck
        environment.transfer = transfer
        if let parts { (environment.partSize, environment.smallFileLimit) = parts }
        if let checkpoint { environment.checkpoint = checkpoint }
        if let crashAt {
            environment.checkpoint = { if $0 == crashAt { throw SimulatedCrash() } }
        }
        // The Mac running the tests may itself be on a metered connection.
        environment.configuration = {
            onConnect($0)
            return DownloadRules.configuration(allowsCellular: true)
        }
        return PinnedModelStore(
            directories: directories, catalogue: try ModelCatalogue(models: models), allowsCellular: allowsCellular, environment: environment
        )
    }

    func installFolder(_ revision: String = revisionA) -> URL {
        directories.models.appendingPathComponent("test-model/\(revision)")
    }
    func stagingFolder(_ revision: String = revisionA) -> URL {
        directories.modelStaging.appendingPathComponent("test-model/\(revision)")
    }
    func partialFile(_ model: PinnedModel, _ path: String) -> URL {
        ModelFiles(directories: directories).partial(model.files.first { $0.path == path }!, of: model)
    }

    func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    /// Installed, whole, and nothing left behind.
    func expectInstalled(
        _ store: PinnedModelStore, _ model: PinnedModel, seed: UInt64 = 1, contents: [(path: String, data: Data)]? = nil
    ) async throws {
        #expect(await store.state(of: Self.id) == .ready)
        let folder = try #require(await store.installedLocation(of: Self.id))
        #expect(folder.lastPathComponent == model.revision)
        for (path, data) in contents ?? Self.contents(seed: seed) {
            #expect(try Data(contentsOf: folder.appendingPathComponent(path)) == data)
        }
        #expect(!exists(stagingFolder(model.revision)))
        #expect(try trash().isEmpty)
    }

    /// The first set is whole on disk and nothing hands it out.
    func expectUpdateRequired(_ store: PinnedModelStore) async throws {
        #expect(await store.state(of: Self.id) == .updateRequired)
        #expect(await store.stateStream(of: Self.id).first { _ in true } == .updateRequired)
        #expect(await store.installedLocation(of: Self.id) == nil)
        #expect(await store.verifiedLocation(of: Self.id) == nil)
        let details = try #require(await store.details(of: Self.id))
        #expect(details.updateAvailable && details.installedRevision == Self.revisionA)
        try expectFirstSetOnDisk()
    }

    func expectFirstSetOnDisk() throws {
        for (path, data) in Self.contents() {
            #expect(try Data(contentsOf: installFolder().appendingPathComponent(path)) == data)
        }
        #expect(exists(installFolder().appendingPathComponent("installed.json")))
    }

    func expectNotInstalled(_ store: PinnedModelStore) async {
        #expect(await store.installedLocation(of: Self.id) == nil)
        #expect(await store.state(of: Self.id) != .ready)
    }

    func trash() throws -> [String] {
        let url = directories.modelStaging.appendingPathComponent(".trash")
        return exists(url) ? try FileManager.default.contentsOfDirectory(atPath: url.path) : []
    }
}

/// Collects every state a subscriber hears.
actor StateLog {
    private(set) var states: [ModelSetupState] = []
    private var task: Task<Void, Never>?

    init(_ store: PinnedModelStore) async {
        let stream = await store.stateStream(of: Rig.id)
        task = Task { [weak self] in
            for await state in stream { await self?.add(state) }
        }
    }

    deinit { task?.cancel() }
    private func add(_ state: ModelSetupState) { states.append(state) }

    /// Waits for a state, at most ten seconds.
    func wait(until matches: @Sendable (ModelSetupState) -> Bool) async -> Bool {
        for _ in 0..<2_000 {
            if states.contains(where: matches) { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return false
    }
}

extension ModelSetupState {
    var received: Int64? { if case .downloading(let bytes, _, _) = self { bytes } else { nil } }
    var failureCode: String? { if case .failed(let code, _) = self { code } else { nil } }
}
