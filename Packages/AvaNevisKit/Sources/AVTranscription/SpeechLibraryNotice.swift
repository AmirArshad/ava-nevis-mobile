import TinyASRKitNotices

/// The library that runs TinyASR's models, for the app's notices screen, as
/// `VendoredLibraryNotice` has those of the audio files.
public struct SpeechLibraryNotice: Hashable, Identifiable, Sendable {
    public var name: String
    public var license: String
    public var sourceURL: String
    /// The full licence text.
    public var text: String

    public var id: String { name }

    /// TinyASR, the parts of other authors in it, and the voice model beside its models.
    public static func all() throws -> [SpeechLibraryNotice] {
        try TinyASRKitNotices.all().map { SpeechLibraryNotice(name: $0.name, license: $0.license, sourceURL: $0.sourceURL, text: $0.text) }
    }
}
