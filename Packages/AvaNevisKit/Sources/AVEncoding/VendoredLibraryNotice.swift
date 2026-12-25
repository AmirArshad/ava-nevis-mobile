import OpusKitNotices

/// A third-party library compiled into the app and the notice its licence asks
/// to be shown.
public struct VendoredLibraryNotice: Hashable, Identifiable, Sendable {
    public var name: String
    public var version: String
    public var sourceURL: String
    /// The full licence text.
    public var text: String

    public var id: String { name }

    /// Every library this module brings in, for the app's notices screen.
    public static func all() throws -> [VendoredLibraryNotice] {
        try [
            ("libopus", "1.6.1", "https://github.com/xiph/opus"),
            ("libogg", "1.3.6", "https://github.com/xiph/ogg"),
            ("libopusenc", "0.3", "https://github.com/xiph/libopusenc"),
            ("opusfile", "0.12", "https://github.com/xiph/opusfile"),
        ].map { name, version, source in
            VendoredLibraryNotice(name: name, version: version, sourceURL: source, text: try OpusKitNotices.text(for: name))
        }
    }
}
