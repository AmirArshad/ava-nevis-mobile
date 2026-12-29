import Foundation

/// The licence texts of llama.cpp and of the parts inside it. The official package has none.
public enum LlamaKitNotices {
    public static let libraries = ["llama.cpp", "nlohmann-json", "miniaudio", "xxhash", "rotate-bits", "wuffs", "public-domain"]

    /// Its short name, as the text says it.
    public static func license(of library: String) -> String {
        switch library {
        case "xxhash": "BSD-2-Clause"
        case "wuffs": "Apache-2.0 or MIT"
        case "miniaudio": "MIT-0"
        case "public-domain": "Public domain"
        default: "MIT"
        }
    }

    /// The notice for one of `libraries`.
    public static func text(for library: String) throws -> String {
        guard let url = Bundle.module.url(forResource: library, withExtension: "txt", subdirectory: nil) else {
            throw CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: "\(library).txt"])
        }
        return try String(contentsOf: url, encoding: .utf8)
    }
}
