# AvaNevis for iPhone

The home of AvaNevis on iPhone: the app, and the research behind it.

Version 1.0 is being prepared for the App Store and is not released yet. It is for iPhone only and has no sync. The iPad layout stays in the code (`TARGETED_DEVICE_FAMILY` in `App/Config/Shared.xcconfig`); until it is released, an iPad runs the iPhone app in a window. AvaNevis is a native SwiftUI app for iOS 26 or later that records with the microphone or imports an audio or video file, keeps the recording safe on the device, transcribes it on the device, shows it back, can find out who speaks when, and can summarise it with the system's on-device model or a downloaded one. The desktop app, `AmirArshad/ava-nevis`, is the reference product.

## Product rules

The same as the desktop app's.

- Recording and transcription happen on the device.
- No cloud processing, no telemetry, no analytics, no crash reporting and no background uploads.
- No hidden downloads. Setting up a model is an explicit step that shows its size first. A download you started goes on when you leave the app, over Wi-Fi only unless you allow cellular data, and stops when you cancel it or close the app in the app switcher. Models come from Hugging Face. Idle, the app opens no network connection.
- Summaries are started by the user, never automatically.
- A phone cannot record what other apps play. AvaNevis on iPhone records what the microphone hears.

## What is here

| Path | What it is |
|---|---|
| `AvaNevis.xcodeproj` | The Xcode project: the app and its tests |
| `App/AvaNevis/` | The app: screens, colours, system features |
| `App/AvaNevisWidgets/` | The Live Activity and the Control Center button |
| `App/AvaNevisShare/` | The share extension: AvaNevis in the share menu of other apps |
| `App/Config/` | Build settings, the Info.plist and entitlements |
| `Packages/AvaNevisKit/` | Everything that is not a screen, as a Swift package |
| `Packages/OpusKit/` | The Opus and Ogg libraries, with their licence notices |
| `Packages/LlamaKit/` | Runs the summary models you can download, with llama.cpp |
| `Packages/TinyASRKit/` | Speech recognition for about 50 languages, with TinyASR |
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
| `AVImport` | Reading a chosen audio or video file and converting its sound for the library |
| `AVTranscription` | Engines and the resumable transcription queue |
| `AVWork` | The one queue of all model work: its order, kept on disk, and one model in memory at a time |
| `AVSpeakers` | Finding who speaks when in a recording, on the device |
| `AVSummaries` | Summaries of transcripts with the system's on-device model or a downloaded one |
| `AVSharedFiles` | The folder for files shared from other apps, used by the app and the share extension |
| `AVIntents` | Shortcuts actions, shared with the Control Center extension |

## Build and test

You need a Mac with an Apple processor, Xcode 27 or later, an iOS simulator, and Rust ([rustup.rs](https://rustup.rs)), because one speech library is built from its source:

```sh
rustup target add aarch64-apple-ios aarch64-apple-ios-sim aarch64-apple-darwin
```

```sh
scripts/build.sh        # build the app for the simulator
scripts/test.sh         # all tests: on the Mac, then in the simulator
scripts/test.sh host    # package tests on the Mac only (fast)
scripts/test.sh changed # only what your changes since the upstream branch can affect
```

`changed` does not replace the full run before a phase or release ends. The package tests keep their files on a RAM disk, which is removed afterwards (`AVANEVIS_TEST_DISK=0` switches it off, and so does `AVANEVIS_PERF`). After a push nothing differs from the upstream branch: use `scripts/test.sh changed <commit>` with the commit from before your work. `build.sh` removes the app of the last build first, and builds for the processor of this Mac only; a simulator build is never shipped.

The scripts use the full Xcode even when `xcode-select` points elsewhere, and they never ask the keychain for credentials, so they can run unattended.

### Run on an iPhone or iPad

Set up once:

1. Copy `App/Config/Local.xcconfig.example` to `App/Config/Local.xcconfig` and set your developer team. That file is never committed.
2. Connect the device by cable, unlock it and tap Trust.
3. Turn on Developer Mode in Settings > Privacy & Security, and restart the device when asked.

Run `scripts/llama.sh` and `scripts/tinyasr.sh` once: the first fetches llama.cpp (80 MB) and checks it, the second fetches the source of TinyASR (1 MB), checks it and builds it. Then open `AvaNevis.xcodeproj` in Xcode, choose the AvaNevis scheme and the device, and press Run. If the first build says a `.mobileprovision` file cannot be found, press Run again: Xcode may have replaced the file during the build.

For speed, heat and battery, use the optimised build:

```sh
scripts/device.sh              # build Release, install it on the device and open it
scripts/device.sh --replace    # the same, even if the app is open on the device
scripts/device.sh --simulator  # the Release build in the simulator
scripts/device.sh --trial      # a page that tries which models work while the phone is locked
```

If no device is reachable, the script opens the Release build in the simulator instead and says so. That shows the screens; it is not a device test. Installing closes the app, so the script stops if AvaNevis is open on the device: a recording may be running.

You need the device connected to install a new build, read its logs or profile it. You do not need it to write code, build for the simulator or run the tests, and the installed app works without the Mac.

There is no hosted continuous integration while the repository is private.

## What the tests do and do not show

Tests run on a Mac and in the simulator. They cover logic: saving and recovering a capture at every step, the library's file formats, downloads against a local test server, the transcription queue.

They prove nothing about real audio, models, memory, heat or background behaviour. Those claims need a real iPhone or iPad. On an iPhone, sharing a file into the app, transcribing it, making a summary and finding speakers have worked. How well speakers are told apart, long recordings, calls, memory, heat and battery have not been tested there yet.

## Roadmap

For the first release in the App Store:

- Import an audio or video file, from Files, Photos or another app's share button, and transcribe it on the device. Of a video, only the sound is kept. Built.
- Summaries made on the device with Apple's built-in model, started by the user. Built; long recordings are still to be tested on a real iPhone.
- Finding speakers on the device, after its own model is set up. Built; a second pass that puts short turns right is still to be tested on a real iPhone.
- Better speaker detection: two models to choose from, each with a short reason. Built and tried on a real iPhone.
- Downloadable summary models beside Apple's, chosen by the user and run on the device. Built, for iPhones with enough memory; still to be tested on a real iPhone.
- Recording tags. Built.
- Persian and about 40 more languages, and the language picks the engine: you choose the languages you speak, and can change the model of each. Built; Persian was tried on a real iPhone.
- Quiet speech is evened out for transcription, in memory only; the recording stays as it is. Built; still to be tested on a real iPhone.
- A summary format for each kind of recording, as on the desktop: it follows the tag, or you pick one. Built; still to be tested on a real iPhone.
- Downloads, transcription and summaries that go on after you leave the app, where the device allows it, with one list of what is running and waiting. Built; work after leaving needs iOS 27, can be switched off, and has run on a locked iPhone in a trial only, not yet from the list itself.
- Light or dark, or as the system. Built.
- A simpler first start that ends with your first transcript. Built.

Later:

- Better transcription, where real use shows a need.
- Private sync with the desktop app, off until it is turned on.
- iPad, with its own layout, after tests on a real one.
- Questions about a recording, answered on the device with checked citations. No date; the desktop app has it.
- A stats page, also on the desktop: recordings, transcripts, summaries and chats, by model and by device, counted from the library itself.

## Licence and credits

The project is MIT-licensed (see [LICENSE](LICENSE)) like the desktop app. Third-party code and models keep their own licences; the app shows them on its notices screen.
