# AvaNevis for iPhone and iPad

The home of AvaNevis on iPhone and iPad: the app, and the research behind it.

This branch holds a **proof of concept**. It is a native SwiftUI app for iOS and iPadOS 26 or later that records with the microphone, keeps the recording safe on the device, transcribes it on the device and shows it back. It is not a release. The desktop app, `AmirArshad/ava-nevis`, is the reference product.

## Product rules

The same as the desktop app's.

- Recording and transcription happen on the device.
- No cloud processing, no telemetry, no analytics, no crash reporting and no background uploads.
- No hidden downloads. Setting up a model is an explicit step that shows its size first. Idle, the app opens no network connection.
- Summaries are started by the user, never automatically.
- A phone cannot record what other apps play. AvaNevis on iPhone and iPad records what the microphone hears.

## What is here

| Path | What it is |
|---|---|
| `AvaNevis.xcodeproj` | The Xcode project: the app and its tests |
| `App/AvaNevis/` | The app: screens, colours, system features |
| `App/Config/` | Build settings, the Info.plist and entitlements |
| `Packages/AvaNevisKit/` | Everything that is not a screen, as a Swift package |
| `scripts/` | The build and test commands |
| `docs/ios-ipados-research.md` | The research note: what carries over from desktop and what Apple's rules change |

The package is split into modules:

| Module | What it owns |
|---|---|
| `AVCore` | Shared types and the interfaces between modules |
| `AVCapture` | Microphone capture, crash-safe pieces on disk, recovery, discard |
| `AVEncoding` | Ogg Opus writing and reading, M4A and WAV for sharing |
| `AVLibrary` | The recordings library in the desktop's file formats |
| `AVModels` | Model setup: consent, download, verify, remove |
| `AVTranscription` | Engines and the resumable transcription queue |

## Build and test

You need a Mac with Xcode 27 or later and an iOS simulator.

```sh
scripts/build.sh        # build the app for the simulator
scripts/test.sh         # all tests: on the Mac, then in the simulator
scripts/test.sh host    # package tests on the Mac only (fast)
```

The scripts use the full Xcode even when `xcode-select` points elsewhere, and they never ask the keychain for credentials, so they can run unattended.

To run on a device, copy `App/Config/Local.xcconfig.example` to `App/Config/Local.xcconfig` and set your developer team. That file is never committed.

There is no hosted continuous integration while the repository is private.

## What the tests do and do not show

Tests run on a Mac and in the simulator. They cover logic: saving and recovering a capture at every step, the library's file formats, downloads against a local test server, the transcription queue.

They prove nothing about real audio, models, memory, heat or background behaviour. Those claims need a real iPhone or iPad, and none has been made yet.

## Licence and credits

The project is MIT-licensed like the desktop app. Third-party code and models keep their own licences; the app shows them on its notices screen.
