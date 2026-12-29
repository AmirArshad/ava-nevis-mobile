import Foundation

/// The licence texts of TinyASR, of the parts inside it and of the voice model beside its models.
public enum TinyASRKitNotices {
    public struct Notice: Hashable, Sendable {
        public var name: String
        public var license: String
        public var sourceURL: String
        public var text: String
    }

    public static func all() throws -> [Notice] {
        try [
            ("TinyASR", "Apache-2.0", "https://github.com/dkaraush/tinyasr", "tinyasr"),
            ("Rust standard library (in TinyASR)", "MIT", "https://github.com/rust-lang/rust", "rust"),
            ("Silero VAD", "MIT", "https://github.com/snakers4/silero-vad", "silero-vad"),
        ].map { name, license, source, file in
            guard let url = Bundle.module.url(forResource: file, withExtension: "txt") else {
                throw CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: "\(file).txt"])
            }
            return Notice(name: name, license: license, sourceURL: source, text: try String(contentsOf: url, encoding: .utf8))
        }
    }
}
