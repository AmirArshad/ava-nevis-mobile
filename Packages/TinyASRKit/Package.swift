// swift-tools-version: 6.2
import PackageDescription

// TinyASRKit: speech to text with TinyASR, a Rust library, on the processor.
//
// The library is not in Git. scripts/tinyasr.sh builds it from its pinned source and
// puts it into `Frameworks`; the build and test scripts call it. See README.md.

let package = Package(
    name: "TinyASRKit",
    platforms: [
        .iOS(.v26),
        .macOS(.v26),
    ],
    products: [
        .library(name: "TinyASRKit", targets: ["TinyASRKit"]),
        .library(name: "TinyASRKitNotices", targets: ["TinyASRKitNotices"]),
    ],
    targets: [
        .binaryTarget(name: "tinyasr", path: "Frameworks/tinyasr.xcframework"),
        // The only target that calls C.
        .target(name: "TinyASRKit", dependencies: ["tinyasr"]),
        // The licence texts the app must show.
        .target(name: "TinyASRKitNotices", resources: [.process("Resources")]),
    ],
    swiftLanguageModes: [.v6]
)
