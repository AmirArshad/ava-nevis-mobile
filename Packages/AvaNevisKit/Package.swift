// swift-tools-version: 6.2
import PackageDescription

// AvaNevisKit: everything in the app that is not a screen.
//
// The package also builds for macOS so that logic tests run on the host with
// `swift test`, without a simulator. iOS-only code (the audio session, Live
// Activities) sits behind `#if os(iOS)`.
//
// Dependency rules (see AGENTS.md): pinned to exact versions, no analytics, no
// crash reporting, nothing that phones home.

let package = Package(
    name: "AvaNevisKit",
    platforms: [
        .iOS(.v26),
        .macOS(.v26),
    ],
    products: [
        .library(name: "AVCore", targets: ["AVCore"]),
        .library(name: "AVCapture", targets: ["AVCapture"]),
        .library(name: "AVEncoding", targets: ["AVEncoding"]),
        .library(name: "AVLibrary", targets: ["AVLibrary"]),
        .library(name: "AVTranscription", targets: ["AVTranscription"]),
        .library(name: "AVModels", targets: ["AVModels"]),
        .library(name: "AVIntents", targets: ["AVIntents"]),
        .library(name: "AVImport", targets: ["AVImport"]),
        .library(name: "AVSharedFiles", targets: ["AVSharedFiles"]),
        .library(name: "AVSummaries", targets: ["AVSummaries"]),
        .library(name: "AVSpeakers", targets: ["AVSpeakers"]),
        .library(name: "AVWork", targets: ["AVWork"]),
    ],
    dependencies: [
        // FluidAudio 0.18.8, Apache-2.0. Only the `Diarizer` trait: speech
        // recognition and finding speakers. Text-to-speech and the prebuilt
        // text-normalization binary stay out (GPL; scripts/check-bundle.sh). The
        // revision is the commit behind tag v0.18.8.
        .package(
            url: "https://github.com/FluidInference/FluidAudio.git",
            revision: "7e73ea3099706a21cf06e478c4440d1e9cdd0830",
            traits: ["Diarizer"]
        ),
        // Vendored libopus, libogg, libopusenc and opusfile, BSD. See its README.
        .package(path: "../OpusKit"),
        // Runs language models from GGUF files with the official build of llama.cpp, MIT.
        // scripts/llama.sh puts the library there. See its README.
        .package(path: "../LlamaKit"),
        // Speech to text with TinyASR, Apache-2.0. scripts/tinyasr.sh builds the library.
        .package(path: "../TinyASRKit"),
    ],
    targets: [
        // Shared types and the interfaces between modules. Depends on nothing.
        .target(name: "AVCore"),
        .testTarget(name: "AVCoreTests", dependencies: ["AVCore"]),

        // Microphone capture, crash-safe pieces on disk, recovery, discard.
        .target(name: "AVCapture", dependencies: ["AVCore"]),
        .testTarget(name: "AVCaptureTests", dependencies: ["AVCapture", "AVEncoding", "AVLibrary", "AVCore"]),

        // Ogg Opus writing and reading, M4A and WAV for sharing.
        .target(name: "AVEncoding", dependencies: ["AVCore", .product(name: "OpusKit", package: "OpusKit")]),
        .testTarget(name: "AVEncodingTests", dependencies: ["AVEncoding", "AVCore"]),

        // The recordings library in the desktop's file formats.
        .target(name: "AVLibrary", dependencies: ["AVCore"]),
        .testTarget(name: "AVLibraryTests", dependencies: ["AVLibrary", "AVCore"]),

        // The sound of audio and video files from outside the app.
        .target(name: "AVImport", dependencies: ["AVCore"]),
        .testTarget(
            name: "AVImportTests", dependencies: ["AVImport", "AVEncoding", "AVLibrary", "AVCore"], resources: [.copy("Fixtures")]
        ),

        // Files shared from other apps into the App Group container.
        .target(name: "AVSharedFiles", dependencies: ["AVCore"]),
        .testTarget(name: "AVSharedFilesTests", dependencies: ["AVSharedFiles", "AVCore"]),

        // Summaries of transcripts with the system's on-device model or a downloaded one.
        .target(name: "AVSummaries", dependencies: [
            "AVCore", .product(name: "LlamaKit", package: "LlamaKit"), .product(name: "LlamaKitNotices", package: "LlamaKit"),
        ]),
        .testTarget(name: "AVSummariesTests", dependencies: [
            "AVSummaries", "AVWork", "AVLibrary", "AVModels", "AVCore", .product(name: "LlamaKit", package: "LlamaKit"),
        ]),

        // Who speaks when, found on the device.
        .target(name: "AVSpeakers", dependencies: ["AVCore", "AVEncoding", .product(name: "FluidAudio", package: "FluidAudio")]),
        .testTarget(name: "AVSpeakersTests", dependencies: ["AVSpeakers", "AVWork", "AVModels", "AVLibrary", "AVEncoding", "AVCore"]),

        // The one order of transcriptions, speakers and summaries, kept on disk.
        .target(name: "AVWork", dependencies: ["AVCore"]),
        .testTarget(name: "AVWorkTests", dependencies: [
            "AVWork", "AVTranscription", "AVSpeakers", "AVSummaries", "AVLibrary", "AVModels", "AVEncoding", "AVCore",
        ]),

        // Explicit model setup: consent, download, verify, remove.
        .target(name: "AVModels", dependencies: ["AVCore"], resources: [.process("Resources")]),
        .testTarget(name: "AVModelsTests", dependencies: ["AVModels", "AVCore"]),

        // App Intents and the Live Activity's actions, shared by the app and its
        // widget extension.
        .target(name: "AVIntents", dependencies: ["AVCore"]),
        .testTarget(name: "AVIntentsTests", dependencies: ["AVIntents", "AVCore"]),

        // Engines and the resumable transcription queue.
        .target(
            name: "AVTranscription",
            dependencies: [
                "AVCore",
                .product(name: "FluidAudio", package: "FluidAudio"),
                .product(name: "TinyASRKit", package: "TinyASRKit"),
                .product(name: "TinyASRKitNotices", package: "TinyASRKit"),
            ]
        ),
        .testTarget(name: "AVTranscriptionTests", dependencies: [
            "AVTranscription", "AVWork", "AVModels", "AVLibrary", "AVEncoding", "AVSpeakers", "AVCore", .product(name: "TinyASRKit", package: "TinyASRKit"),
        ]),
    ],
    swiftLanguageModes: [.v6]
)
