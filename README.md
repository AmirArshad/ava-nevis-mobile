# AvaNevis for iPhone

AvaNevis records with the microphone, or takes an audio or video file, and turns it into text on your iPhone. It can find out who speaks when, and write a summary. All of that happens on the device. It is a native SwiftUI app for iOS 26 or later.

**Status:** version 1.0 is being prepared for the App Store and is not released yet. It is for iPhone only. Not in 1.0: an iPad layout (the code is here, but switched off with `TARGETED_DEVICE_FAMILY` in `App/Config/Shared.xcconfig`; an iPad runs the iPhone app in a window), sync with the desktop app, and questions about a recording.

More: [avanevis.com](https://avanevis.com), [privacy policy](https://avanevis.com/privacy.html), and the [desktop app](https://github.com/AmirArshad/ava-nevis) for Windows, macOS and Linux, which is the reference product.

## Product rules

The same as the desktop app's.

- Recording, transcription, speakers and summaries happen on the device.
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

`changed` does not replace the full run before a phase or release ends. The tests need the simulator `iPhone 18 Pro Max`; name another one with `AVANEVIS_SIMULATOR`. The package tests keep their files on a RAM disk, which is removed afterwards (`AVANEVIS_TEST_DISK=0` switches it off, and so does `AVANEVIS_PERF`). After a push nothing differs from the upstream branch: use `scripts/test.sh changed <commit>` with the commit from before your work. `build.sh` removes the app of the last build first, and builds for the processor of this Mac only; a simulator build is never shipped.

The scripts use the full Xcode even when `xcode-select` points elsewhere, and they never ask the keychain for credentials, so they can run unattended.

GitHub runs the same tests and a Release build for every pull request and every push to `main` (`.github/workflows/ci.yml`). A change to documentation alone skips them. For a pull request from outside, a maintainer starts them.

### Run on an iPhone

Set up once:

1. Copy `App/Config/Local.xcconfig.example` to `App/Config/Local.xcconfig`. Set your developer team, and an app identifier and app group of your own: the ones in this repository belong to the released app, and Apple gives each to one team only. That file is never committed. The app asks Apple for more memory and for work in the background (`App/Config/AvaNevis.entitlements`); whether a free account may sign that was not tried.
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

## What the tests do and do not show

Tests run on a Mac and in the simulator. They cover logic: saving and recovering a capture at every step, the library's file formats, downloads against a local test server, the transcription queue.

They prove nothing about real audio, models, memory, heat or background behaviour. Those claims need a real iPhone.

Worked on a real iPhone, in test builds before 1.0: recording and getting a recording back after the app was closed by force, import from Photos and from other apps, transcription (also of more than an hour, and after leaving the app on iOS 27), Persian, both speaker models, summaries with Apple's model and with a downloaded one, and a large download while the app was away.

Not tried on one yet: a locked recording of more than 30 minutes, a phone call during a recording, a Bluetooth microphone, and battery use.

## Roadmap

Built, for the first release in the App Store:

- Import of an audio or video file from Files, Photos or another app's share button. Of a video, only the sound is kept.
- Transcription in about 50 languages. You choose the languages you speak, the app picks the engine, and you can change the model of each. Quiet speech is evened out in memory; the recording stays as it is.
- Finding speakers, with one recommended model and a second one to choose.
- Summaries with Apple's on-device model, or with a downloaded one on iPhones with enough memory. The format follows the recording's tag, or you pick one.
- One list of what is running and waiting. Downloads go on after you leave the app; transcription and summaries do so with iOS 27, where the device allows it, and that can be switched off.

Later:

- Better transcription, where real use shows a need.
- Private sync with the desktop app, off until it is turned on.
- iPad, with its own layout, after tests on a real one.
- Questions about a recording, answered on the device with checked citations. No date; the desktop app has it.
- A stats page, counted from the library itself.

## Taking part

See [CONTRIBUTING.md](CONTRIBUTING.md). For a security or privacy problem, see [SECURITY.md](SECURITY.md) and do not open a public issue.

## Licence and credits

The code is MIT-licensed (see [LICENSE](LICENSE)), like the desktop app's.

The name AvaNevis, the app icon and the star mark are not part of that licence. You may use, change and publish the code, but an app that you publish needs a name and an icon of its own, and must not look as if it came from this project.

Third-party code, fonts and models keep their own licences: [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md). The app shows them under Licences and credits in Settings.
