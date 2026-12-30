import AVCore
import Foundation

/// The checked-in list of TinyASR's models. Each is one file for a few languages. They share
/// one source, licence and voice model, so one lock file names them all.
struct TinyASRManifest: Codable, Hashable, Sendable {
    struct Model: Codable, Hashable, Sendable {
        var id: String
        var name: String
        var purpose: String
        var languages: [String]
        var file: PinnedFile
    }

    static let name = "tinyasr.lock"
    static let variant = "int4"

    var schemaVersion: Int
    var host: String
    var repository: String
    var revision: String
    /// Our own copy of the same files. The lines above name the original.
    var mirror: ModelSource?
    var license: String
    var attribution: String
    /// Finds where somebody speaks. Every model has its own copy: it is small, and removing
    /// one language can then never break another.
    var voiceActivity: PinnedFile
    var models: [Model]

    static func decode(_ data: Data) throws -> TinyASRManifest { try JSONDecoder().decode(TinyASRManifest.self, from: data) }

    func pinnedModels() throws -> [PinnedModel] {
        guard schemaVersion == ModelManifest.supportedSchema else { throw ModelCatalogueError.unsupportedSchema(schemaVersion) }
        return try models.map { model in
            guard !model.languages.isEmpty else { throw ModelCatalogueError.invalid("no languages for \(model.id)") }
            return try PinnedModel(
                id: ModelID(rawValue: model.id), name: model.name, purpose: model.purpose,
                host: host, repository: repository, revision: revision, license: license, attribution: attribution,
                variant: Self.variant, files: [model.file, voiceActivity], languages: model.languages, mirror: mirror
            )
        }
    }
}
