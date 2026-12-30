import AVCore
@testable import AVModels
import CryptoKit
import Foundation
import Testing
import zlib

/// Files that their source only has compressed: what arrives is checked, unpacked while it
/// is staged, and what was in it is checked again.
@Suite(.timeLimit(.minutes(1))) struct PackedFileTests {
    private static let big = "fa.tzf", small = "vad.onnx"
    /// Compresses well, so that the two sizes differ clearly.
    private let contents: [(path: String, data: Data)] = [
        (big, Data((0..<1_500_000).map { UInt8(truncatingIfNeeded: $0 / 7) })), (small, Rig.bytes(20_000, seed: 9)),
    ]

    static func gzip(_ data: Data) -> Data {
        var stream = z_stream()
        deflateInit2_(&stream, 6, Z_DEFLATED, 15 + 16, 8, Z_DEFAULT_STRATEGY, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        defer { deflateEnd(&stream) }
        var output = [UInt8](repeating: 0, count: Int(deflateBound(&stream, UInt(data.count))))
        var input = [UInt8](data)
        return input.withUnsafeMutableBufferPointer { source in
            output.withUnsafeMutableBufferPointer { target in
                stream.next_in = source.baseAddress
                stream.avail_in = UInt32(source.count)
                stream.next_out = target.baseAddress
                stream.avail_out = UInt32(target.count)
                deflate(&stream, Z_FINISH)
                return Data(target[..<Int(stream.total_out)])
            }
        }
    }

    /// - Parameter change: what really is in the download, which is pinned as it is served.
    private func publish(on rig: Rig, packing change: (Data) -> Data = { gzip($0) }) throws -> PinnedModel {
        let files = contents.map { path, data in
            let packed = path == Self.big ? change(data) : Self.gzip(data)
            rig.server.serve(packed, at: Rig.address("models/\(path).gz"))
            return PinnedFile(
                path: path, sizeBytes: Int64(data.count), sha256: SHA256.hash(data: data).hexString,
                packed: .init(path: "models/\(path).gz", sizeBytes: Int64(packed.count), sha256: SHA256.hash(data: packed).hexString)
            )
        }
        return try PinnedModel(
            id: Rig.id, name: "Test", purpose: "Testing.", host: "huggingface.co", repository: "Test/model", revision: Rig.revisionA,
            license: "MIT", attribution: "Nobody", variant: "int4", files: files, languages: ["fa"]
        )
    }

    @Test func theUnpackedFilesAreInstalledAndTheDownloadIsWhatIsSaid() async throws {
        let rig = try await Rig()
        let model = try publish(on: rig)
        let download = model.files.reduce(0) { $0 + $1.packed!.sizeBytes }, unpacked = model.files.reduce(0) { $0 + $1.sizeBytes }
        #expect(model.totalSizeBytes == download && download < unpacked)
        #expect(model.descriptor.downloadSize == download && model.descriptor.languages == ["fa"])
        let store = try rig.store(model)
        let details = try #require(await store.details(of: Rig.id))
        #expect(details.totalBytes == download && details.neededBytes == download + unpacked + PinnedModelStore.storageMargin)
        #expect(await store.consentFacts(for: Rig.id, deviceName: "iPhone")?.downloadBytes == download)

        let log = await StateLog(store)
        try await store.install(Rig.id)
        try await rig.expectInstalled(store, model, contents: contents)
        #expect(await log.wait { $0 == .ready })
        #expect(await log.states.compactMap(\.received).max()! <= download)
        #expect(try await store.verifyInstalled(Rig.id))
        // A new start of the app still finds it.
        #expect(try await rig.store(model).verifiedLocation(of: Rig.id) == rig.installFolder())
    }

    @Test func aDownloadThatStoppedGoesOnAndNotFromTheStart() async throws {
        let rig = try await Rig()
        let model = try publish(on: rig)
        let address = Rig.address("models/\(Self.big).gz")
        rig.server.plan([.hangUp(after: 1_000)], for: address)
        await #expect(throws: ModelSetupError.self) { try await rig.store(model).install(Rig.id) }
        let store = try rig.store(model)
        #expect(await store.details(of: Rig.id)?.stagedBytes == 1_000)
        try await store.install(Rig.id)
        try await rig.expectInstalled(store, model, contents: contents)
        #expect(rig.server.requests.last { $0.path == address }?.headers["range"] == "bytes=1000-")
    }

    /// Cut off after the first file: it is not fetched again.
    @Test func aFileThatWasUnpackedIsKept() async throws {
        let rig = try await Rig()
        let model = try publish(on: rig)
        await #expect(throws: ModelSetupError.self) { try await rig.store(model, crashAt: .staged(Self.big)).install(Rig.id) }
        let store = try rig.store(model)
        #expect(await store.details(of: Rig.id)?.stagedBytes == model.files[0].packed!.sizeBytes)
        try await store.install(Rig.id)
        try await rig.expectInstalled(store, model, contents: contents)
        #expect(rig.server.requests.filter { $0.path == Rig.address("models/\(Self.big).gz") }.count == 1)
    }

    /// What was unpacked and kept needs no room a second time. A download alone still does.
    @Test func onlyWhatIsStillToBeUnpackedNeedsRoom() async throws {
        let rig = try await Rig()
        let model = try publish(on: rig)
        await #expect(throws: ModelSetupError.self) { try await rig.store(model, crashAt: .staged(Self.big)).install(Rig.id) }
        let rest = model.files[1].packed!.sizeBytes + model.files[1].sizeBytes + PinnedModelStore.storageMargin
        #expect(await (try rig.store(model)).details(of: Rig.id)?.neededBytes == rest)
        let tight = try rig.store(model, freeBytes: rest)
        try await tight.install(Rig.id)
        try await rig.expectInstalled(tight, model, contents: contents)

        let other = try await Rig()
        let packed = try publish(on: other), file = packed.files[0]
        let files = ModelFiles(directories: other.directories)
        try files.createFolder(files.partialFolder(packed))
        try Self.gzip(contents[0].data).write(to: files.partial(file, of: packed))
        #expect(await (try other.store(packed)).details(of: Rig.id)?.neededBytes
            == packed.files.reduce(0) { $0 + $1.sizeBytes } + packed.files[1].packed!.sizeBytes + PinnedModelStore.storageMargin)
    }

    /// Stopped while it unpacks: the verified download stays, and nothing half made beside it.
    @Test func aStoppedUnpackingLeavesOnlyTheDownload() async throws {
        let rig = try await Rig()
        let model = try publish(on: rig), file = model.files[0]
        let files = ModelFiles(directories: rig.directories)
        try files.createFolder(files.partialFolder(model))
        try Self.gzip(contents[0].data).write(to: files.partial(file, of: model))
        let work = Task {
            while !Task.isCancelled { await Task.yield() }
            return try await files.unpackChecked(file, of: model)
        }
        work.cancel()
        await #expect(throws: CancellationError.self) { _ = try await work.value }
        #expect(files.contents(files.partialFolder(model)).map(\.lastPathComponent) == [files.partial(file, of: model).lastPathComponent])
        #expect(try await files.unpackChecked(file, of: model))
    }

    /// Unpacked and checked, and then it cannot be moved to its place.
    @Test func anUnpackedFileThatCannotBeKeptLeavesOnlyTheDownload() async throws {
        let rig = try await Rig()
        let model = try publish(on: rig), file = model.files[0]
        let files = ModelFiles(directories: rig.directories)
        try files.createFolder(files.partialFolder(model))
        try Self.gzip(contents[0].data).write(to: files.partial(file, of: model))
        #expect(try await files.unpackChecked(file, of: model))
        // A file where the folder of the staged set should be.
        try Data("x".utf8).write(to: files.stagedFiles(model))
        #expect(throws: (any Error).self) { try files.keep(file, of: model) }
        #expect(files.contents(files.partialFolder(model)).map(\.lastPathComponent) == [files.partial(file, of: model).lastPathComponent])
    }

    /// The app was ended while it unpacked, so nothing could tidy up.
    @Test func theNextLaunchClearsWhatAnEndedUnpackingLeft() async throws {
        let rig = try await Rig()
        let model = try publish(on: rig), file = model.files[0]
        let files = ModelFiles(directories: rig.directories)
        try files.createFolder(files.partialFolder(model))
        try Self.gzip(contents[0].data).write(to: files.partial(file, of: model))
        try Data(count: 1000).write(to: files.unpacked(file, of: model))
        let store = try rig.store(model)
        await store.performHousekeeping()
        #expect(!FileManager.default.fileExists(atPath: files.unpacked(file, of: model).path))
        #expect(await store.details(of: Rig.id)?.stagedBytes == file.packed!.sizeBytes)
    }

    /// The download is the pinned one, and what is in it is not.
    @Test(arguments: ["other", "longer", "shorter", "no gzip", "cut off"])
    func aDownloadWithSomethingElseInItIsRefused(kind: String) async throws {
        let rig = try await Rig()
        let model = try publish(on: rig) { data in
            switch kind {
            case "other": Self.gzip(Data(data.map { $0 ^ 1 }))
            case "longer": Self.gzip(data + data + data)
            case "shorter": Self.gzip(data.dropLast())
            case "no gzip": Rig.bytes(9_000, seed: 3)
            default: Self.gzip(data).dropLast(12)
            }
        }
        let store = try rig.store(model)
        await #expect(throws: ModelSetupError.verificationFailed(file: Self.big)) { try await store.install(Rig.id) }
        await rig.expectNotInstalled(store)
        // Neither the download nor what came out of it stays.
        #expect(await store.details(of: Rig.id)?.stagedBytes == 0)
        let left = rig.stagingFolder().appendingPathComponent("partial").path
        #expect(try FileManager.default.contentsOfDirectory(atPath: left).isEmpty)
    }

    @Test func aDamagedDownloadIsRefusedBeforeItIsUnpacked() async throws {
        let rig = try await Rig()
        let model = try publish(on: rig)
        var wrong = Self.gzip(contents[0].data)
        wrong[500] ^= 1
        rig.server.serve(wrong, at: Rig.address("models/\(Self.big).gz"))
        let store = try rig.store(model)
        await #expect(throws: ModelSetupError.verificationFailed(file: Self.big)) { try await store.install(Rig.id) }
        await rig.expectNotInstalled(store)
    }

    @Test(arguments: [
        PinnedFile.Packed(path: "../a.gz", sizeBytes: 1, sha256: String(repeating: "a", count: 64)),
        PinnedFile.Packed(path: "a.gz", sizeBytes: 0, sha256: String(repeating: "a", count: 64)),
        PinnedFile.Packed(path: "a.gz", sizeBytes: 1, sha256: "a"),
    ])
    func theDownloadIsPinnedAsStrictlyAsTheFile(packed: PinnedFile.Packed) {
        let file = PinnedFile(path: "a", sizeBytes: 1, sha256: String(repeating: "b", count: 64), packed: packed)
        #expect(throws: ModelCatalogueError.self) { try SafePath.checkSet([file]) }
    }

    // MARK: TinyASR

    @Test func everyTinyASRModelIsPinnedWithItsVoiceModel() throws {
        let models = try ModelCatalogue.bundled().models.filter { $0.languages != nil }
        #expect(models.count == 38 && Set(models.map(\.name)).count == 38)
        for model in models {
            #expect(model.repository == "TelegramMessenger/TinyASR" && model.revision == "0b8ad96c026b90e3d47e20fa2b3d7b0c87a68239")
            #expect(model.sources == [
                ModelSource(host: "huggingface.co", repository: "avanevis/tinyasr", revision: "91522aa561607ea1a05cf259e853956a98ad33d0"),
                model.original,
            ])
            #expect(model.attribution.contains("https://huggingface.co/avanevis/tinyasr"))
            // The engine opens exactly these two.
            #expect(model.files.map(\.path) == [TinyASRLanguage("x", model: String(model.id.rawValue.dropFirst(8))).modelFile, TinyASRLanguage.voiceFile])
            #expect(model.files.allSatisfy { $0.packed != nil } && !model.isCopiedAtLoad)
            #expect((30_000_000..<43_000_000).contains(model.totalSizeBytes), "\(model.id)")
            #expect(model.attribution.contains("Silero Team") && model.attribution.contains("Apache License 2.0"))
            for file in model.files {
                #expect(DownloadPolicy.production.allows(try #require(URL(string: "https://huggingface.co\(model.original.urlPath(of: file))"))))
            }
        }
        let persian = try #require(models.first { $0.id == ModelID(rawValue: "tinyasr-fa") })
        #expect(persian.languages == ["fa"] && persian.totalSizeBytes == 35_815_690 + 1_936_861)
        #expect(persian.original.urlPath(of: persian.files[0]).hasSuffix("/models/fa.tzf.gz"))
        // As before there was our own copy: an installed set carries it and stays valid.
        #expect(persian.manifestDigest == "454e73682e16f756217fcb3d95e0a04fd9b4e717f8e7e785ad48ba417caf1a23")
    }

    /// What the app offers has to be in the model it names.
    @Test func everyOfferedLanguageIsInItsModel() throws {
        let catalogue = try ModelCatalogue.bundled()
        #expect(Set(TinyASRLanguage.offered.map(\.language)).count == TinyASRLanguage.offered.count)
        for offered in TinyASRLanguage.offered {
            #expect(catalogue[offered.model]?.languages?.contains(offered.code) == true, "\(offered.language)")
        }
    }
}
