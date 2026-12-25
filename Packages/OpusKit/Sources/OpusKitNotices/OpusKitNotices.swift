import Foundation

/// The licence texts of the vendored libraries. They live here because SwiftPM
/// resources need a target with a bundle accessor.
public enum OpusKitNotices {
    /// The notice for `library`, one of the names in `VENDORED.json`.
    public static func text(for library: String) throws -> String {
        guard let url = Bundle.module.url(forResource: library, withExtension: "txt", subdirectory: nil) else {
            throw CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: "\(library).txt"])
        }
        return try String(contentsOf: url, encoding: .utf8)
    }
}
