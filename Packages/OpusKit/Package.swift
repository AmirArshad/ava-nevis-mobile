// swift-tools-version: 6.2
import PackageDescription

// OpusKit: the C libraries that write and read Ogg Opus files, vendored from
// pinned commits (see README.md and VENDORED.json). Upstream files are
// unmodified except for the patches listed there; all build configuration is here.

// `-O2`: the codec is far too slow unoptimized, also in debug builds.
// `-w`: warnings in upstream code are not ours to fix.
// SwiftPM allows such flags in a package used by path, as this one is.
let vendored: [CSetting] = [.unsafeFlags(["-O2", "-w"])]

let package = Package(
    name: "OpusKit",
    platforms: [
        .iOS(.v26),
        .macOS(.v26),
    ],
    products: [
        .library(name: "OpusKit", targets: ["COpusKit", "OpusKitNotices"]),
    ],
    targets: [
        .target(
            name: "COgg",
            path: "Vendor/ogg",
            exclude: ["COPYING"],
            sources: ["src"],
            publicHeadersPath: "include",
            cSettings: vendored
        ),
        // Floating point, plain C: no NEON or SSE code paths, so every
        // architecture compiles the same files.
        .target(
            name: "COpus",
            path: "Vendor/opus",
            exclude: ["COPYING"],
            sources: ["celt", "silk", "src"],
            publicHeadersPath: "include",
            cSettings: vendored + [
                .headerSearchPath("."),
                .headerSearchPath("celt"),
                .headerSearchPath("silk"),
                .headerSearchPath("silk/float"),
                .headerSearchPath("src"),
                .define("OPUS_BUILD"),
                .define("VAR_ARRAYS"),
                .define("HAVE_LRINT"),
                .define("HAVE_LRINTF"),
                .define("FLOAT_APPROX"),
                .define("ENABLE_HARDENING"),
                .define("PACKAGE_VERSION", to: "\"1.6.1\""),
            ]
        ),
        .target(
            name: "COpusEnc",
            dependencies: ["COpus"],
            path: "Vendor/libopusenc",
            exclude: ["COPYING"],
            sources: ["src"],
            publicHeadersPath: "include",
            cSettings: vendored + [
                .define("OPE_BUILD"),
                .define("OUTSIDE_SPEEX"),
                .define("RANDOM_PREFIX", to: "libopusenc"),
                .define("RESAMPLE_FULL_SINC_TABLE"),
                .define("PACKAGE_NAME", to: "\"libopusenc\""),
                .define("PACKAGE_VERSION", to: "\"0.3\""),
            ]
        ),
        // Without `opusurl` (http.c): the app has no networking code for audio.
        .target(
            name: "COpusFile",
            dependencies: ["COpus", "COgg"],
            path: "Vendor/opusfile",
            exclude: ["COPYING"],
            sources: ["src"],
            publicHeadersPath: "include",
            cSettings: vendored + [
                .define("OP_HAVE_LRINTF"),
            ]
        ),
        // What Swift imports: the libraries above plus one shim for a function
        // with a variable argument list.
        .target(name: "COpusKit", dependencies: ["COpus", "COpusEnc", "COpusFile"]),
        // The licence texts the app must show.
        .target(name: "OpusKitNotices", resources: [.process("Resources")]),
    ],
    swiftLanguageModes: [.v6],
    cLanguageStandard: .gnu11
)
