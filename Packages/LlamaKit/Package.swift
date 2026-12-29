// swift-tools-version: 6.2
import PackageDescription

// LlamaKit: runs a language model from a GGUF file, with the official build of llama.cpp.
//
// The library is not in Git. scripts/llama.sh gets it, checks it and puts it into
// `Frameworks`; the build and test scripts call it. See README.md.

let package = Package(
    name: "LlamaKit",
    platforms: [
        .iOS(.v26),
        .macOS(.v26),
    ],
    products: [
        .library(name: "LlamaKit", targets: ["LlamaKit"]),
        .library(name: "LlamaKitNotices", targets: ["LlamaKitNotices"]),
    ],
    targets: [
        .binaryTarget(name: "llama", path: "Frameworks/llama.xcframework"),
        // The only target that calls C.
        // Optimised in debug builds too: for each word it looks at every word of the model, and without
        // this that took as long as the model itself. SwiftPM accepts such a flag only in a package used
        // by path, as this one is.
        .target(name: "LlamaKit", dependencies: ["llama"], swiftSettings: [.unsafeFlags(["-O"])]),
        // The licence texts the app must show.
        .target(name: "LlamaKitNotices", resources: [.process("Resources")]),
    ],
    swiftLanguageModes: [.v6]
)
