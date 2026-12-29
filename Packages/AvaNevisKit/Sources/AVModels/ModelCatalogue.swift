import AVCore
import CryptoKit
import Foundation

/// One file of a pinned model, exactly as it must be when it is used. Install receipts
/// store this type, so a new field must be optional.
public struct PinnedFile: Hashable, Codable, Sendable {
    /// What is downloaded in place of a file that its source only has compressed (gzip).
    public struct Packed: Hashable, Codable, Sendable {
        /// At the source.
        public var path: String
        public var sizeBytes: Int64
        public var sha256: String

        public init(path: String, sizeBytes: Int64, sha256: String) {
            self.path = path
            self.sizeBytes = sizeBytes
            self.sha256 = sha256
        }
    }

    /// Relative to the model's folder, with `/` between components.
    public var path: String
    public var sizeBytes: Int64
    /// Lower-case hexadecimal.
    public var sha256: String
    /// `nil`: the file arrives as it is.
    public var packed: Packed?

    public init(path: String, sizeBytes: Int64, sha256: String, packed: Packed? = nil) {
        self.path = path
        self.sizeBytes = sizeBytes
        self.sha256 = sha256
        self.packed = packed
    }

    /// What arrives, under its name at the source.
    var download: PinnedFile {
        packed.map { PinnedFile(path: $0.path, sizeBytes: $0.sizeBytes, sha256: $0.sha256) } ?? self
    }
}

public enum ModelCatalogueError: Error, Hashable, Sendable {
    case missingManifest(String)
    case unsupportedSchema(Int)
    case invalid(String)
}

/// One place that serves a model's files, pinned to one commit. Install receipts
/// store this type, so a new field must be optional.
public struct ModelSource: Hashable, Codable, Sendable {
    public var host: String
    public var repository: String
    /// A full commit hash, never a branch or tag.
    public var revision: String

    public init(host: String, repository: String, revision: String) {
        self.host = host
        self.repository = repository
        self.revision = revision
    }

    /// For people: `huggingface.co/<repository>`.
    var name: String { "\(host)/\(repository)" }

    /// The path of a file's address: `/<repository>/resolve/<revision>/<path>`.
    func urlPath(of file: PinnedFile) -> String {
        "/\(repository)/resolve/\(revision)/\(file.download.path)"
    }

    fileprivate func check() throws(ModelCatalogueError) {
        guard SafePath.isHex(revision, count: 40) else { throw .invalid("revision") }
        guard DownloadPolicy.production.hosts.contains(host) else { throw .invalid("host \(host)") }
        let parts = repository.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2, parts.allSatisfy(SafePath.isComponent) else { throw .invalid("repository") }
    }
}

/// A model set pinned by source, revision, size and hash. A value of this
/// type has passed every check in `init`, so its paths are safe to join to a
/// folder and its addresses always name the pinned commit.
public struct PinnedModel: Hashable, Sendable {
    public let id: ModelID
    public let name: String
    public let purpose: String
    /// The original: whose files these are. Its repository and commit identify
    /// the set on disk and in transcripts, wherever the bytes came from.
    public let original: ModelSource
    /// Our own unmodified copy, asked first. It never identifies the set.
    public let mirror: ModelSource?
    public let license: String
    public let attribution: String
    /// Which variant of the model this is, for example `int8-v2`.
    public let variant: String
    public let files: [PinnedFile]
    /// For a model of certain languages: the codes its own file names.
    public let languages: [String]?

    public init(
        id: ModelID,
        name: String,
        purpose: String,
        host: String,
        repository: String,
        revision: String,
        license: String,
        attribution: String,
        variant: String,
        files: [PinnedFile],
        languages: [String]? = nil,
        mirror: ModelSource? = nil
    ) throws(ModelCatalogueError) {
        guard SafePath.isComponent(id.rawValue) else { throw .invalid("model ID") }
        let original = ModelSource(host: host, repository: repository, revision: revision)
        try original.check()
        try mirror?.check()
        // A plain name, so that no two sets can have the same text for a digest.
        guard SafePath.isComponent(variant) else { throw .invalid("variant") }
        for text in [name, purpose, license, attribution] where text.isEmpty {
            throw .invalid("a description field is empty")
        }
        guard !files.isEmpty else { throw .invalid("no files") }
        try SafePath.checkSet(files)

        self.id = id
        self.name = name
        self.purpose = purpose
        self.original = original
        self.mirror = mirror
        self.license = license
        self.attribution = attribution
        self.variant = variant
        self.files = files
        self.languages = languages
    }

    public var host: String { original.host }
    public var repository: String { original.repository }
    public var revision: String { original.revision }

    /// Every place a file may come from, in the order they are asked.
    public var sources: [ModelSource] { [mirror, original].compactMap(\.self) }

    /// All of `sources` in words, for whoever is asked to agree to a download.
    public var sourceDescription: String {
        guard let mirror else { return original.name }
        return "\(mirror.name), or from \(original.name) if that is not available"
    }

    /// What is downloaded. Always summed from the files, never typed by hand.
    public var totalSizeBytes: Int64 { files.reduce(0) { $0 + $1.download.sizeBytes } }

    /// The room for files that are unpacked beside what was downloaded.
    var unpackedBytes: Int64 { files.reduce(0) { $0 + ($1.packed == nil ? 0 : $1.sizeBytes) } }

    /// Core ML keeps a prepared copy of what it loads. The files of the other libraries are
    /// read where they lie.
    var isCopiedAtLoad: Bool { !files.allSatisfy { [".gguf", ".tzf", ".onnx"].contains(where: $0.path.hasSuffix) } }

    public var descriptor: ModelDescriptor {
        ModelDescriptor(
            id: id,
            name: name,
            purpose: purpose,
            kind: .pinnedDownload,
            downloadSize: totalSizeBytes,
            source: sourceDescription,
            revision: revision,
            variant: variant,
            license: license,
            attribution: attribution,
            languages: languages
        )
    }

    /// Identifies the exact set of files. It covers the files and the
    /// original they are pinned to. It leaves out the wording and the mirror: the
    /// bytes are the same from anywhere, so neither needs a new download.
    public var manifestDigest: String {
        var lines = [id.rawValue, host, repository, revision, variant]
        lines += files.sorted { $0.path < $1.path }.map { "\($0.path)\t\($0.sizeBytes)\t\($0.sha256)" }
        return SHA256.hash(data: Data(lines.joined(separator: "\n").utf8)).hexString
    }
}

/// The models the app can set up. Each comes from a manifest checked in with
/// the app; nothing about a model is looked up at run time.
public struct ModelCatalogue: Sendable {
    public let models: [PinnedModel]

    public init(models: [PinnedModel]) throws(ModelCatalogueError) {
        guard Set(models.map { $0.id.rawValue.lowercased() }).count == models.count else {
            throw .invalid("a model is listed twice")
        }
        self.models = models
    }

    public subscript(id: ModelID) -> PinnedModel? { models.first { $0.id == id } }

    /// Parakeet v3 through Core ML.
    public static let parakeetV3 = ModelID(rawValue: "parakeet-tdt-0.6b-v3-coreml")

    /// The models that find out who speaks when.
    public static let speakers = ModelID(rawValue: "speaker-diarization-coreml")

    /// The second model for that, on trial beside `speakers`. It needs `speakers` too.
    public static let speakersNemotron = ModelID(rawValue: "nemotron-3-diarization-coreml")

    /// The downloaded models that write summaries.
    public static let summaryBonsai = ModelID(rawValue: "ternary-bonsai-2-9b-gguf")
    public static let summaryGemma = ModelID(rawValue: "gemma-4-e4b-it-gguf")
    public static let summaryModels = [summaryBonsai, summaryGemma]

    static let manifestNames = [
        "parakeet-tdt-0.6b-v3-coreml.lock", "speaker-diarization-coreml.lock", "nemotron-3-diarization-coreml.lock",
        "ternary-bonsai-2-9b-gguf.lock", "gemma-4-e4b-it-gguf.lock",
    ]

    /// The catalogue shipped with the app.
    public static func bundled() throws -> ModelCatalogue {
        try ModelCatalogue(models: manifestNames.map { name in
            try ModelManifest.decode(Data(contentsOf: manifestURL(name))).pinnedModel()
        } + TinyASRManifest.decode(Data(contentsOf: manifestURL(TinyASRManifest.name))).pinnedModels())
    }

    static func manifestURL(_ name: String) throws(ModelCatalogueError) -> URL {
        guard let url = Bundle.module.url(forResource: name, withExtension: "json") else { throw .missingManifest(name) }
        return url
    }
}

/// The checked-in JSON. Field names follow the desktop's lock files; `variants`
/// also keeps the sets that earlier versions of the app installed.
struct ModelManifest: Codable, Hashable, Sendable {
    struct Model: Codable, Hashable, Sendable {
        var id: String
        var name: String
        var purpose: String
        var host: String
        var repository: String
        var revision: String
        /// Our own copy of the same files. The lines above name the original.
        var mirror: ModelSource?
        var license: String
        var attribution: String
        var defaultVariant: String
        var variants: [Variant]
    }

    struct Variant: Codable, Hashable, Sendable {
        var id: String
        var precision: String
        var totalSizeBytes: Int64
        var files: [PinnedFile]
    }

    static let supportedSchema = 1

    var schemaVersion: Int
    var model: Model

    static func decode(_ data: Data) throws -> ModelManifest {
        try JSONDecoder().decode(ModelManifest.self, from: data)
    }

    /// The default variant, or a named one, after every check.
    func pinnedModel(variant name: String? = nil) throws(ModelCatalogueError) -> PinnedModel {
        guard schemaVersion == Self.supportedSchema else { throw .unsupportedSchema(schemaVersion) }
        guard Set(model.variants.map(\.id)).count == model.variants.count else {
            throw .invalid("a variant is listed twice")
        }
        let wanted = name ?? model.defaultVariant
        guard let variant = model.variants.first(where: { $0.id == wanted }) else {
            throw .invalid("no variant \(wanted)")
        }
        let pinned = try PinnedModel(
            id: ModelID(rawValue: model.id),
            name: model.name,
            purpose: model.purpose,
            host: model.host,
            repository: model.repository,
            revision: model.revision,
            license: model.license,
            attribution: model.attribution,
            variant: variant.id,
            files: variant.files,
            mirror: model.mirror
        )
        guard pinned.totalSizeBytes == variant.totalSizeBytes else {
            throw .invalid("totalSizeBytes does not match the files")
        }
        return pinned
    }
}

/// The rules for a name that becomes part of a path on disk or in an address.
enum SafePath {
    /// The receipt sits beside the model's files, so no model file and no folder
    /// beside it may use its name.
    static let receiptName = "installed.json"

    /// A plain name: ASCII letters, digits, `.`, `_`, `-`, not starting with a
    /// dot. That rules out `..`, hidden files, separators and escapes.
    static func isComponent(_ text: String) -> Bool {
        guard !text.isEmpty, text.utf8.count <= 128, !text.hasPrefix(".") else { return false }
        return text.utf8.allSatisfy { byte in
            switch byte {
            case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
                 UInt8(ascii: "0")...UInt8(ascii: "9"),
                 UInt8(ascii: "."), UInt8(ascii: "_"), UInt8(ascii: "-"):
                true
            default:
                false
            }
        }
    }

    static func isRelativePath(_ path: String) -> Bool {
        path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { isComponent(String($0)) }
    }

    static func isHex(_ text: String, count: Int) -> Bool {
        text.utf8.count == count && text.utf8.allSatisfy {
            (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) || (UInt8(ascii: "a")...UInt8(ascii: "f")).contains($0)
        }
    }

    /// Checks a whole set: safe paths, sane sizes and hashes, no file listed
    /// twice (also on a volume that ignores case) and none used as a folder.
    static func checkSet(_ files: [PinnedFile]) throws(ModelCatalogueError) {
        var paths = Set<String>()
        var total: Int64 = 0
        for file in files {
            guard isRelativePath(file.path), file.path.lowercased().split(separator: "/").first != receiptName[...] else {
                throw .invalid("path \(file.path)")
            }
            guard isRelativePath(file.download.path) else { throw .invalid("path \(file.download.path)") }
            // Both count: a packed file and what is in it are on disk at the same time.
            for part in file.packed == nil ? [file] : [file, file.download] {
                guard part.sizeBytes > 0 else { throw .invalid("size of \(part.path)") }
                let (sum, overflow) = total.addingReportingOverflow(part.sizeBytes)
                guard !overflow else { throw .invalid("total size") }
                total = sum
                guard isHex(part.sha256, count: 64) else { throw .invalid("hash of \(part.path)") }
            }
            guard paths.insert(file.path.lowercased()).inserted else { throw .invalid("\(file.path) is listed twice") }
        }
        for path in paths {
            var parent = path
            while let slash = parent.lastIndex(of: "/") {
                parent = String(parent[..<slash])
                if paths.contains(parent) { throw .invalid("\(parent) is both a file and a folder") }
            }
        }
    }
}

extension Sequence where Element == UInt8 {
    var hexString: String {
        reduce(into: "") { $0 += String($1 >> 4, radix: 16) + String($1 & 15, radix: 16) }
    }
}
