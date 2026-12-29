import LlamaKitNotices

/// The libraries that run the downloaded models, for the app's notices screen, as
/// `VendoredLibraryNotice` has those of the audio files.
public struct SummaryLibraryNotice: Hashable, Identifiable, Sendable {
    public var name: String
    public var version: String
    public var sourceURL: String
    public var license: String
    /// The full licence text.
    public var text: String

    public var id: String { name }

    /// llama.cpp and the parts of other authors inside it, all from its source.
    public static func all() throws -> [SummaryLibraryNotice] {
        try LlamaKitNotices.libraries.map { library in
            SummaryLibraryNotice(
                name: library == "llama.cpp" ? library : "\(library) (in llama.cpp)", version: "b13368",
                sourceURL: "https://github.com/ggml-org/llama.cpp", license: LlamaKitNotices.license(of: library), text: try LlamaKitNotices.text(for: library)
            )
        }
    }
}
