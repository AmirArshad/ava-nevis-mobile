# AvaNevis on iPhone and iPad: what it would take

Research note, December 2026. This is not a design and not a commitment.

## 1. Scope and method

**Question.** What would it take to ship an iPhone and iPad app with the same product rules as the desktop app: on-device recording and transcription, no cloud processing, no telemetry, no background uploads, no hidden downloads, and model and add-on setup that stays explicit?

**What was read.** The public desktop repository `AmirArshad/ava-nevis` at commit `d64bf9bc` (release `v0.5.4`): `AGENTS.md`, the six contracts in `docs/development/contracts/`, and the code those contracts point at. All file paths in this note are relative to that repository.

**What was not done.** Nothing was run. The desktop app was not started, no model was downloaded and no transcription was performed. The reading happened on headless CPU-only Linux, which cannot build an iOS app or test audio hardware or local models. No statement here is a measurement.

**How to read the claims.** Each area below is split into three parts.

- *Read in the desktop repository* is fact, with the file it came from.
- *On iOS and iPadOS* is a statement about Apple's platforms. Each one is marked **(looked up)** when it was checked against a source listed in section 9, or **(not checked)** when it rests on general platform knowledge and must be confirmed before anyone relies on it.
- *Recommendation* is opinion.

**Classification.** Each area gets one of three labels.

- **Reuse as-is**: a named artifact can run on iOS or iPadOS unchanged.
- **Adapt**: the rules or the data stay, the wrapper around them changes.
- **Rewrite fully**: the code is desktop-only.

## 2. Short answer

Almost no desktop code can run on an iPhone or iPad. The desktop app is an Electron shell that starts a new Python process for each job and talks to it over standard input and output. iOS has no Electron and does not let an App Store app start child processes **(not checked)**. So the shell, the process model, the Python runtime, the Swift helper and the updater are all rewrites.

What carries over is worth more than the code:

- **The product rules and the contracts.** The recording, persistence and local AI contracts describe behavior that was learned the hard way (durable capture, discard that cannot come back, recovery, one model at a time, pinned downloads). They are the specification for a native app.
- **The on-disk library format.** `meetings.json`, Markdown transcripts and the caption timing files are plain data.
- **Some model files.** The Parakeet v3 ONNX files, the Speakrs Core ML files and the GGUF files are data, not programs. Whether each can be used depends on finding an iOS runtime for it, and that is open.
- **The desktop app's own Store mode.** The desktop already has a mode with no self-update and no downloaded code (`src/main/distribution-mode.js`). The iOS app is that mode, permanently.

Three things do not carry over at all, and they shape the product:

1. **System audio.** The desktop records the other side of a call from the computer's audio output. iOS offers no equivalent for an ordinary app. The first mobile version records the microphone only.
2. **Working in the background.** On desktop, transcription runs while the user does something else. On iPhone, graphics-processor work stops when the app leaves the screen **(looked up)**. Transcription has to be built to pause and resume.
3. **Model size and memory.** The default desktop summary model is 5.7 GB and asks for 16 GB of shared memory. No iPhone runs that. Summaries and Chat need a different, smaller model tier, or they wait for iPad.

The smallest useful version is: record with the microphone, keep the recording safe through interruptions and crashes, transcribe on the device with Parakeet v3 after an explicit model setup, read and play back the transcript, export it. Section 8 sequences this.

## 3. The desktop app as read

A short map, so the per-area sections make sense.

- **Stack.** Electron, plain JavaScript, Python, Swift and Rust (`AGENTS.md`). `package.json` pins Electron `46.0.0-beta.7` and version `0.5.4`.
- **Call path.** Renderer → `src/preload.js` → `src/main/` → `src/main/python-runtime.js` → Python, "spawned per call" (`AGENTS.md`).
- **Size.** About 98,000 lines of JavaScript under `src/` (38,000 of them in `src/renderer/`), about 40,600 lines of Python under `backend/`, about 2,200 lines of Swift in `swift/AudioCaptureHelper/Sources/`, and a 530-line Rust command-line program in `native/speakrs-cli/src/main.rs`. There are 252 JavaScript test files and 102 Python test files.
- **Engines.** New transcription uses Parakeet v3 by default or optional Qwen3-ASR (`AGENTS.md`, `docs/development/contracts/local-ai.md`). Whisper and its packages were removed in v0.5.0; old Whisper-era recordings stay readable (`local-ai.md`, "Transcription model cache and offline runtime"). The README does not mention Whisper at all. This is not a Whisper app.
- **Platforms.** Windows 10/11 x64, macOS 15+ on Apple Silicon, Linux x86_64 (`AGENTS.md`, `local-ai.md`).
- **Mobile today.** The only mention is one roadmap line, "Companion mobile apps (iOS / Android) for remote review" (`docs/initiatives/ROADMAP.md`). That describes a viewer. This note asks a larger question: a full on-device recorder and transcriber.

## 4. Area by area

### Summary table

| Area | Class | One-line reason |
|---|---|---|
| App shell and UI | Rewrite fully | Electron does not exist on iOS; the UI is desktop-shaped |
| IPC and process model | Rewrite fully | No child processes on iOS; the contracts stay as a specification |
| Microphone capture | Adapt | The durability rules stay; the capture API changes |
| System-audio capture | Rewrite fully, and leave out at first | The macOS capture APIs have no iOS equivalent for this use |
| Swift helper | Rewrite fully, except two small files | `main.swift` is macOS-only; `DeliveryGap.swift` and `PcmQueue.swift` are plain Swift |
| Python runtime | Rewrite fully | Per-call spawned Python cannot work; the modules become specifications |
| Parakeet v3 | Adapt | Same model, different runtime and possibly a different file format |
| Qwen3-ASR | Adapt, later | Runs as a separate program today; needs a library build |
| Model packaging and selection | Adapt | The pin-and-verify scheme stays; the downloader changes |
| Speaker identification | Adapt, unproven | Rust and Core ML are portable in principle; nothing is confirmed |
| Summaries and Chat | Rewrite the host, adapt the rules | `llama.cpp` can be a library, but the catalog models are too big for iPhone |
| Library, metadata, transcripts | Reuse the format, rewrite the code | The files are plain data; the Python that writes them is not portable |
| Search | Adapt | SQLite FTS5 schema stays; the Python around it is rewritten |
| Audio import and export | Rewrite fully | Depends on a bundled `ffmpeg` program |
| Updater | Rewrite fully (delete) | The App Store updates the app |
| Add-on downloads | Adapt | Weights only, never code; the desktop Store mode already works this way |
| Signing and distribution | Rewrite fully | App Store only; a different toolchain |

### 4.1 App shell and UI — rewrite fully

**Read in the desktop repository.**

- `src/main.js` is the Electron main process and "stays a composition root" (`AGENTS.md`). The renderer is plain HTML, CSS and JavaScript with no framework: one script per feature in `src/renderer/`, sharing one global scope, with `app.js` loaded last (`docs/development/contracts/ipc.md`, "Renderer conventions").
- The renderer reaches the system only through `window.electronAPI` (`ipc.md`). `src/preload.js` contains 83 `ipcRenderer` calls.
- The shell also owns a tray icon and Dock or taskbar status (`src/main/recording-presence-service.js`), a power-save blocker during recording (`docs/development/contracts/recording.md`), system notifications, and a first-launch setup wizard (`src/renderer/onboarding-wizard.js`).
- Settings contain desktop-only surfaces: graphics-card runtime setup, CUDA upgrade, device pickers for input and output, storage export.

**On iOS and iPadOS.**

- Electron does not run on iOS **(not checked)**.
- The renderer's HTML could in principle load in a web view, but every feature in it calls `window.electronAPI`, and the layout assumes a desktop window.

**Recommendation.** Write a native app in SwiftUI. Do not host the desktop renderer in a web view: a bridge with 83 entry points would have to be rebuilt anyway, and the result would feel like a desktop page on a phone. Treat these as the reusable parts:

- The user-facing wording rules: "recording", "audio", "Summaries & Chat" (`AGENTS.md`).
- The pure logic in `src/renderer/*-helpers.js`, each with a matching test in `tests/js/`. These are good behavior specifications for formatting, subtitle export, tags, speaker labels and retry rules.
- The navigation model of Record, History and Settings.

The tray icon's job (show that a recording is running when the window is not in front) maps to a Live Activity and the system's own microphone indicator **(not checked)**.

### 4.2 IPC and process model — rewrite fully

**Read in the desktop repository.**

- Every job is a separate Python process started by `src/main/python-runtime.js` (`spawnTrackedPython`, `spawnParakeetPython`). The recorder is a long-lived child that is controlled by exact text tokens on standard input (`stop`, `cancel`, `begin_capture`, mute commands) and reports with one JSON object per line on standard output (`recording.md`).
- The channel table in `ipc.md` ("IPC channel ownership") names which service owns which channel. It is described there as "the highest-risk surface in the repo".
- One queue (`src/main/ai-compute-queue.js`) lets only one heavy job run at a time, with wall-clock limits per job type (`local-ai.md`, "GPU compute serialization and timeouts"). A second rule keeps one summary model process loaded at a time (`src/main/summary-process-slot.js`).
- Cross-process safety is done with lock files (`meetings.json.lock`, `scan_recovery.lock`, `session.lock`, `capture_create.lock`) because several processes touch the same files (`docs/development/contracts/meeting-persistence.md`, `recording.md`).

**On iOS and iPadOS.**

- An App Store app cannot start child processes. It is one process, plus optional system-defined extensions **(not checked)**.
- With one process, the text protocols, the per-call start cost and most of the lock files have no purpose.

**Recommendation.** Replace processes with in-process Swift components that talk through typed interfaces. Keep the behavior the contracts define, because it is independent of processes:

- The recorder states `starting`, `recording`, `stopping`, `cancelling`, `idle`, and the rule that stop and cancel are mutually exclusive and the first one wins (`recording.md`).
- "Every start call gets exactly one answer" (`recording.md`).
- One heavy job at a time, and one loaded model at a time. On a phone this matters more than on desktop because memory is tighter.
- Per-job time limits that scale with recording length.

If the app later gains an extension that touches the library (a share extension for import, for example), file coordination returns as a requirement. Decide that before the storage layer is written.

### 4.3 Microphone capture — adapt

**Read in the desktop repository.**

- On macOS the microphone is read with the Python package `sounddevice` (`backend/audio/macos_recorder.py`, `requirements-macos.txt`).
- Audio is written to disk while recording, into a `{stem}.capture/` folder of track spools with a versioned manifest (`backend/audio/capture_manifest.py`, `backend/audio/track_spool.py`). The spool commits the first chunk at once and then at most once per second (`recording.md`, "Spool commits").
- After stop, the tracks are mixed and encoded to Opus at 48 kHz with `ffmpeg` (`backend/audio/compressor.py`; `OPUS_BITRATE = '128k'` in `backend/audio/constants.py`).
- Rules that protect the recording (`recording.md`): discard never saves and can never be brought back; an interrupted capture is offered for recovery at the next start; a microphone that delivers nothing produces a warning, not a stop; low disk space warns below 10 GB and is critical below 2 GB but never stops the recording; the finished file is forced to disk before the capture folder is deleted.
- A three-second countdown holds capture until the devices are open, so nothing from the countdown is kept and nothing after it is lost (`recording.md`, "Held start").
- "Record audio only" is fixed at start and saves a recording that is never queued for transcription (`recording.md`, "Audio-only captures").

**On iOS and iPadOS.**

- Capture goes through the system audio session and audio engine. `sounddevice` is not available **(not checked)**.
- A recording that starts while the app is on screen can continue when the app goes to the background or the phone is locked, if the app declares the audio background mode. A recording cannot be started from the background **(looked up, developer forum reports)**.
- A phone call, an alarm or another app can interrupt the audio session. Developer reports say that restarting the session after an interruption fails while the app is in the background **(looked up, developer forum reports; not confirmed in Apple's documentation)**.
- Files written while the device is locked need a data-protection class that allows it **(not checked)**.

**Recommendation.** Keep every durability rule and write new capture code.

- Keep the spool-and-manifest design. It is the reason a crash or a dead battery loses at most about a second. With one microphone track there is no post-stop mix, which removes most of the timing code in `backend/audio/track_placement.py` and `capture_alignment.py`.
- Treat an interruption the way the desktop treats a lost source: keep what was committed, warn the user, never discard. The desktop rule "never auto-stop" needs one honest exception on iOS: if the system will not let the session resume, the app must end the recording cleanly, save it, and tell the user with a notification. This follows the desktop's "ended early, never as a crash" wording (`recording.md`, "What the user is told").
- The desktop disk thresholds (10 GB and 2 GB) are sized for computers. They need new values for phones.
- The power-save blocker has no direct equivalent and is not needed: the audio background mode keeps the app running.

### 4.4 System-audio capture — rewrite fully, and leave out at first

**Read in the desktop repository.**

- On macOS, desktop audio comes from the bundled Swift helper, which prefers a CoreAudio process tap on macOS 14.2+ and falls back to ScreenCaptureKit (`docs/development/contracts/macos-audio.md`). On Windows it is loopback capture; on Linux it is a PipeWire or Pulse monitor source (`recording.md`).
- Capturing "both sides of a call through your microphone and desktop audio" is a headline feature (`README.md`).

**On iOS and iPadOS.**

- CoreAudio process taps and ScreenCaptureKit are macOS interfaces. iOS has no interface that lets an app record what other apps play **(not checked)**.
- The nearest thing is a screen-broadcast extension, which the user starts from a system picker and which receives app audio. It runs as a separate extension with a memory limit reported as 50 MB, and third-party documentation says it does not receive audio from several system players **(looked up, third-party and forum sources)**. Whether it receives call audio was not established.

**Recommendation.** Do not offer system-audio capture in the first versions. Say so plainly in the product description: on a phone, AvaNevis records what the microphone hears. An in-person meeting, a lecture, an interview, a voice note, or a call played on a speaker all work. A call on the same phone does not.

The broadcast-extension route should be judged separately and later. It conflicts with the product in three ways: a 50 MB extension cannot do the desktop's processing, the system shows a screen-recording indicator for something that is audio-only, and the result is unreliable across apps.

### 4.5 The existing Swift helper — rewrite fully, except two small files

**Read in the desktop repository.**

- `swift/AudioCaptureHelper/Package.swift` declares a macOS 13 command-line program linked against ScreenCaptureKit.
- `Sources/main.swift` (2,038 lines) contains the CoreAudio tap (`AudioHardwareCreateProcessTap`, marked `@available(macOS 14.2, *)`), the ScreenCaptureKit stream, and a protocol in which standard output carries raw float32 audio and standard error carries JSON status (`macos-audio.md`).
- `Sources/DeliveryGap.swift` (92 lines) and `Sources/PcmQueue.swift` (68 lines) import only Foundation. They hold the gap-measuring and bounded-queue logic.

**On iOS and iPadOS.** The helper exists to capture system audio and to hand it to another process. Neither applies (sections 4.2 and 4.4).

**Recommendation.** The helper being written in Swift does not make it reusable. `main.swift` is tied to macOS interfaces and to a pipe protocol.

**Reuse as-is:** `DeliveryGap.swift` and `PcmQueue.swift`, as source, if a later version ever needs to fill delivery gaps with silence (after an audio-session interruption, for example). They depend on nothing but Foundation, so they compile for iOS **(not checked by compiling)**. The mobile repository would need the desktop project's permission to copy them; both are MIT-licensed with the rest of the repository (`LICENSE.txt`).

### 4.6 Python runtime — rewrite fully

**Read in the desktop repository.**

- Packaged builds ship a standalone Python 3.14 with the backend beside it (`docs/development/contracts/packaging.md`, `src/main/python-runtime.js`).
- Python owns recording, post-processing, the recordings library, search, transcription adapters, the speaker pipeline, summaries and Chat retrieval (`backend/`).
- The macOS transcription runtime alone is 53 Python packages, including `mlx`, `numba`, `scipy`, `librosa` and `scikit-learn` (`build/parakeet/macos-metal.lock.json`).

**On iOS and iPadOS.**

- Python can be embedded in an iOS app as a library **(not checked)**, but it cannot be started as a separate program per job, and each package with compiled parts needs its own iOS build. Whether `mlx`, `numba` or `onnxruntime` Python packages have such builds was not checked and should be assumed not.

**Recommendation.** Do not embed Python. Port the behavior to Swift, module by module, and use the Python files and their tests as the specification. The modules with the most reusable logic and no native dependency are:

- `backend/meetings/` (library records, scan, delete, repair).
- `backend/transcription/formatting.py`, `captions.py` and `parakeet_segments.py` (transcript and caption shaping).
- `backend/common/text_language.py` (language detection from words, "no model").
- `backend/search/` (index building and queries).
- `backend/summaries/` and `backend/history_qa/` (prompts, language policy, citation checks), needed only when Summaries and Chat arrive.

This is the largest single cost of the project. About 40,600 lines of Python exist; a first version needs only a small part of them.

### 4.7 Transcription engines — adapt

**Read in the desktop repository.**

*Parakeet v3 (default).*

- The model is `parakeet-tdt-0.6b-v3`. It supports 25 European languages and detects the spoken language itself; a chosen language is kept only as a label (`local-ai.md`, "Platform policy").
- On macOS it runs through the Python package `parakeet-mlx` on Metal, with one weights file of 2,508,288,736 bytes (`build/parakeet/macos-metal.lock.json`, `backend/transcription/parakeet_mlx.py`).
- On Windows and Linux it runs through `onnx-asr` and ONNX Runtime with `int8` files totalling about 667 MB, plus a 2.3 MB Silero voice-activity model (`build/parakeet/linux-cpu.lock.json`, `backend/transcription/parakeet_onnx.py`).
- The `int8` path has a known hazard on x64 processors, where some chips overflow silently and produce garbled text; the app tests the arithmetic before loading the model (`local-ai.md`, "exact int8 arithmetic"). That check covers x64 only.
- A GPU request never falls back to the processor (`AGENTS.md`).

*Qwen3-ASR (optional).*

- Two models in GGUF format: 0.6B at 1,006,809,760 bytes and 1.7B at 1,607,208,832 bytes. The lock file gives the 1.7B model a minimum of 12 GiB of memory and the 0.6B model a minimum of 4 GiB (`build/qwen3-asr/qwen3-asr-models.lock.json`).
- It runs as a separate pinned program, CrispASR `v0.8.60`, never through ONNX Runtime (`local-ai.md`, "Qwen3-ASR local runtime").
- Audio is decoded in windows of up to 30 seconds (`local-ai.md`).

*Speaker-guided transcription.* When speaker identification is set up, new recordings run the speaker pass first and then transcribe per speaker window (`local-ai.md`, `backend/diarization/guided_transcription.py`).

**On iOS and iPadOS.**

- Neither Python runtime carries over (section 4.6).
- An open-source Swift library, FluidAudio, runs a Core ML conversion of Parakeet v3 on Apple devices including iOS, and also offers speaker models **(looked up)**. Its speed, memory use and accuracy on phones were not measured here.
- ONNX Runtime and Apple's MLX each have ways to run on iOS **(not checked)**.
- On iPhone, graphics-processor work is not allowed in the background, and the iOS 26 entitlement for it does not apply to iPhone **(looked up, Apple engineer reply on the developer forum)**.

**Recommendation.**

*Parakeet v3.* Keep the model, choose a new runtime. Three candidates, to be decided by measuring on real devices:

1. **Core ML conversion through a Swift library.** Least code to write. It introduces a different model file from a different publisher, so the transcripts may differ from the desktop's and the model needs its own pin, its own hosting copy and its own accuracy check.
2. **The existing `int8` ONNX files with ONNX Runtime for iOS.** **Reuse as-is** for the files: same bytes, same hashes, same hosting copy as desktop. The cost is rewriting what `onnx-asr` does around the model (audio features, decoding, voice-activity windows) in Swift, and proving the `int8` arithmetic is exact on Apple processors, since the desktop check was only ever about x64.
3. **The existing MLX weights with MLX for Swift.** The 2.5 GB file is too large to recommend for phones.

Start with option 1 for the first build and measure option 2 beside it. The decision rule should be accuracy against the desktop on the same recordings, then memory, then speed.

*No silent fallback.* The desktop rule that an explicit GPU request never falls back to the processor needs restating for iOS, where Core ML decides which chip runs the model. The rule that fits is: record which compute unit actually ran, as the desktop records `transcriptionDevice`, and never switch engines or models without the user.

*Background.* Build transcription to work in resumable pieces from the start. The desktop already has the state for this: a recording can be `pending`, and pending work is resumed at startup (`ipc.md`, `resume-pending-transcriptions`). On iPhone, add a checkpoint per audio window so that leaving the app pauses the job and returning continues it.

*Qwen3-ASR.* Leave it out of the first versions. The GGUF files are data and could be **reused as-is**, but only if CrispASR can be built as an iOS library, which was not checked. The 1.7B model's own stated minimum of 12 GiB rules it out on phones. Without Qwen3-ASR the mobile app has no Persian, Chinese, Japanese or Korean transcription, which the desktop README lists as the reason Qwen3-ASR exists. That is a product gap to state openly.

### 4.8 How models are packaged and selected — adapt

**Read in the desktop repository.**

- Catalog and lock files own every model reference, address, size and SHA-256 (`build/parakeet/*.lock.json`, `build/qwen3-asr/qwen3-asr-models.lock.json`, `src/ai-addon/catalog/`).
- Speech models download from the project's own copy first and the original repository second, both pinned to full commits; only specific HTTP failures move on to the second source (`src/ai-addon/model-mirrors.json`, `local-ai.md`, "Speech model downloads").
- Downloads are HTTPS only, limited to an exact host list, and each file is hashed before it is moved into place (`src/ai-addon/download-helpers.js`, `local-ai.md`, "Supply chain").
- Nothing downloads at first launch. The user can record at once; model setup needs consent and shows the download size and the free space needed first (`local-ai.md`, "Store distribution mode").
- No access token is stored or sent (`AGENTS.md`).
- Engine choice lives in Settings. A retry uses the chosen engine when it can take the recording, otherwise the saved one (`local-ai.md`, "Platform policy").

**On iOS and iPadOS.**

- An app's uncompressed size may not exceed 4 GB **(looked up)**.
- Apple offers hosting for large assets outside the app bundle, up to 200 GB, on iOS 26 and later **(looked up)**.
- An App Review guideline requires an app that downloads more resources to disclose the size and ask first **(looked up through forum citations; the official wording was not retrieved)**.

**Recommendation.** Keep the scheme exactly: a pinned catalog, a host list, a hash check before use, a size shown before consent, no tokens. Only the downloader changes, to the system's networking interface.

One choice is new on mobile. The 667 MB `int8` Parakeet model would fit inside the app bundle. Bundling it means transcription works from the first launch with no download at all, at the price of a much larger app. Not bundling it matches the desktop exactly. Either satisfies the product rules; section 8.3 lists this as a decision.

### 4.9 Speaker identification — adapt, unproven

**Read in the desktop repository.**

- Speakrs is the only speaker engine on every platform (`local-ai.md`). It is a Rust crate, pinned at `=0.8.1`, wrapped in a small command-line program (`native/speakrs-cli/Cargo.toml`, `native/speakrs-cli/src/main.rs`).
- On macOS it is built with the `coreml` feature and uses Core ML only; there is no processor fallback on any platform (`local-ai.md`).
- The macOS model pack is Core ML compiled models plus small data files, 272,600,614 bytes in total (`src/ai-addon/speakrs-model-files.json`, `coremlPins`).
- Speaker names are stored separately from the transcript and renaming never changes the transcript files (`meeting-persistence.md`).

**On iOS and iPadOS.**

- Rust compiles for iOS and Core ML exists on iOS **(not checked)**. Whether the Speakrs crate builds for iOS, and whether model files compiled for macOS load on iOS, was not checked.

**Recommendation.** Leave speaker identification out of the first slice and run a short feasibility test before promising it. Two routes:

1. **Adapt Speakrs.** Build the crate as a library called directly from Swift instead of a program. If the Core ML model pack loads unchanged, it is a **reuse as-is** artifact with the same hashes as desktop. This gives the same speaker results on both platforms.
2. **Use the speaker models of the Swift library chosen for transcription.** Less work if that library is already in the app, but different results from desktop.

Keep the storage rules either way: the `.speakers.json` sidecar bound to the transcript by hash, and non-destructive names.

### 4.10 Summaries and Chat — rewrite the host, adapt the rules

**Read in the desktop repository.**

- Summaries and Chat run pinned `llama.cpp` builds as separate programs: `llama-server` on a loopback address with a random per-launch key, or `llama-cli` as a fallback (`local-ai.md`, "Local History Q&A", "Summaries on the shared llama-server").
- The catalog's default model, Qwen3.5 9B, is 5,680,522,464 bytes, uses a 32,768-token context, and carries memory guidance of 16 GB of unified memory. The smallest model file pinned there, Bonsai 2 9B, is 2,556,640,128 bytes (`src/ai-addon/catalog/model-catalog.js`, `src/ai-addon/catalog/catalog-helpers.js`).
- Summaries are always started by the user. Opening Chat never downloads anything (`local-ai.md`).
- Chat answers must cite retrieved transcript passages, and an answer with an unsupported paragraph is refused (`local-ai.md`, "Source marks"; `backend/history_qa/citation_verifier.py`).
- There is no processor fallback and no cloud fallback (`AGENTS.md`).

**On iOS and iPadOS.**

- `llama.cpp` can be linked into an iOS app as a library **(not checked)**. Separate server and command-line programs cannot be started (section 4.2).
- An app's memory limit is well below the device's memory. Apple's documentation describes an entitlement for a higher limit on supported devices without giving numbers; one developer reports a ceiling near 6 GB on iPhone **(looked up; the number is anecdotal)**.
- Graphics-processor work stops when an iPhone app leaves the screen **(looked up)**.

**Recommendation.** Do not include Summaries and Chat in the first versions.

When they come:

- The catalog's current models do not fit phones. A mobile tier needs new, smaller models, each with its own pin and its own quality check against the desktop's summary and citation rules. A small model that cannot follow the citation format would be refused by the verifier most of the time, which is the correct behavior and a poor experience. This must be measured before it is promised.
- iPad models with more memory are the realistic first target (section 6).
- The rules port as written: user-triggered only, one loaded model, verified citations, a summary bound to its transcript by hash, no network at any point.
- The loopback server, its key, and the process-leftover cleanup all disappear, because the model runs inside the app.

Apple's own on-device language model interface is a separate option that needs no download. Whether it satisfies "no cloud processing" in every configuration, and whether it can follow the citation format, was not checked.

### 4.11 Recording library, import, search and storage

#### Library and transcripts — reuse the format, rewrite the code

**Read in the desktop repository.**

- Recordings, metadata, search, Chat threads and AI sidecars live in the app's user-data folder, never anywhere else (`AGENTS.md`).
- `meetings.json` is the library. The saved Markdown file is the source of truth for a transcript. Renaming changes metadata by ID and never renames files (`meeting-persistence.md`).
- Writes are atomic (temporary file, sync, rename). A damaged library is copied to `meetings.corrupt.*.json` before anything is overwritten (`meeting-persistence.md`).
- Caption timing files use a versioned schema and are bound to the transcript by a SHA-256 of its text (`meeting-persistence.md`).
- Python is the only writer; Node reads the file directly as a fast path, which is why record normalization exists twice (`meeting-persistence.md`, "Reading metadata from Node").

**On iOS and iPadOS.**

- Every app is sandboxed and can write only inside its own container **(not checked)**.
- Files in the container's documents area are included in the user's device and iCloud backups unless the app excludes them **(not checked)**.

**Recommendation.**

**Reuse as-is:** the on-disk format. Keep `meetings.json`, the `meeting_<id>.*` naming, Markdown transcripts and the caption schema unchanged. The reason is future exchange: the desktop can already export the whole library as a ZIP (`ipc.md`, `export-user-data-zip`), and a shared format makes moving recordings between phone and computer a matter of copying files. A local database would be more usual for an iOS app and would close that door.

Rewrite the code that reads and writes it. With one writer in one process, the lock files and the duplicated normalization go away. Keep atomic writes and the damaged-library backup.

Backups need a product decision. A device backup to iCloud uploads the recordings in the background. It is the user's own Apple account and the user's own setting, and it is what protects them from a lost phone. But it is not obviously within "no background uploads". Section 8.3 lists this.

Model files must be excluded from backup in any case, since they can be downloaded again.

#### Search — adapt

**Read in the desktop repository.** Search is a disposable SQLite FTS5 index rebuilt from the library files, with the tokenizer `porter unicode61 remove_diacritics 2`. The library files stay the only source of truth (`meeting-persistence.md`, "Derived History Search Index"; `backend/search/`). Search works without any AI add-on (`README.md`).

**On iOS and iPadOS.** SQLite ships with the system. Whether the system build includes FTS5 with that tokenizer was not checked.

**Recommendation.** Keep the schema and the "index is disposable, files are the truth" rule. Rewrite the building and querying code in Swift. If the system SQLite lacks what is needed, the app can carry its own SQLite.

#### Import and export — rewrite fully

**Read in the desktop repository.**

- Import accepts one MP3, WAV or Opus file, converts it with the bundled `ffmpeg` into an app-owned staging folder, and only then adds it to the library. The original is never touched (`ipc.md`, "Local audio import"; `meeting-persistence.md`, "Local audio import commit"; `src/main/audio-import-service.js`).
- Export writes Markdown, plain text, JSON, SRT and VTT (`README.md`; `ipc.md`, "Transcript & subtitle export").
- Recordings are stored as `.opus`; the library scan accepts `.opus` and `.wav` (`meeting-persistence.md`).

**On iOS and iPadOS.**

- A bundled `ffmpeg` program cannot be started (section 4.2).
- Files outside the app come through the system document picker, which grants access to the one file the user picked **(not checked)**.
- The system can decode common formats such as MP3, WAV and AAC. Whether it reads and writes Opus in the Ogg container that the desktop uses was not checked.

**Recommendation.** Use the system's audio decoding and the system document picker. Keep the staging rule: copy the picked file into the app first, then add it. Add M4A to the accepted formats, because that is what phones produce.

The storage format is a real decision. Writing true `.opus` files keeps recordings interchangeable with desktop but probably needs an Opus library in the app. Writing a system-native format is simpler and would need the desktop to learn to import it. Section 8.3 lists this.

Export maps to the share sheet and to saving into the Files app.

### 4.12 Updater and add-on downloads

#### Updater — rewrite fully (delete)

**Read in the desktop repository.**

- Direct builds check GitHub Releases for updates 5 seconds after startup work begins and every 6 hours. This is the only network connection the app may open without a user action (`local-ai.md`, "Idle network").
- Store builds never check, never self-update and never download runtime code. `resolveDistributionMode` already recognizes a Mac App Store build through `process.mas` (`src/main/distribution-mode.js`, `packaging.md`, "Distribution mode").

**Recommendation.** The iOS app has no updater. The App Store delivers updates. This makes the mobile app stricter than the desktop direct build: with no update check, it should open **no** network connection at all unless the user starts a model download. That is a claim worth testing on a real device with a network capture before release, as the desktop does for its own builds (`local-ai.md`, "A new BrowserWindow ... needs a new packaged idle capture").

#### Add-on downloads — adapt

**Read in the desktop repository.** In Store mode, runtimes are bundled and read-only, and only pure model weights download into user data after explicit setup (`local-ai.md`, "Store distribution mode (zero runtime code downloads)").

**On iOS and iPadOS.** Apps may not download code that changes what the app does after review **(looked up through secondary sources)**. Model weights are data.

**Recommendation.** The desktop's Store mode is the template: all code in the signed app, weights fetched on request. Keep the setup flow's guarantees from `local-ai.md`: a cancel restores what was there before, a failed file never counts as ready, and removal deletes only app-managed files.

Two iOS details need care:

- A download that continues while the app is in the background is allowed by the system and is still user-initiated. It must be visible in the app and cancellable, so that it is never a hidden download.
- If Apple's hosting is used instead of the project's current hosting, choose the mode in which the system downloads nothing until the app asks. A mode in which the system fetches or updates model files by itself would break the "no hidden downloads" rule.

### 4.13 Signing and distribution — rewrite fully

**Read in the desktop repository.**

- macOS builds are signed with a Developer ID and notarized when credentials are present, and ad-hoc signed otherwise. Releases are published on GitHub (`packaging.md`, "macOS & Windows signing and notarization"; `.github/workflows/`).
- The macOS app is not sandboxed and enables several hardened-runtime exceptions, including JIT and disabled library validation (`build/entitlements.mac.plist`).
- A Mac App Store build is recognized in code but its sandbox prototype is still open and not built (`docs/store/DISTRIBUTION_PARITY_MATRIX.md`, item `MAC-3`).
- The app identifier is `com.avanevis.app` (`packaging.md`).
- The project is MIT-licensed (`LICENSE.txt`). The Parakeet model is CC-BY-4.0 (`build/parakeet/macos-metal.lock.json`). Installers carry source offers for FFmpeg and soxr (`packaging.md`).

**On iOS and iPadOS.**

- Distribution is through the App Store and TestFlight, with an Apple Developer Program membership. The sandbox cannot be turned off, and the exceptions the macOS build uses are not available **(not checked)**.
- Building needs a Mac with Xcode **(not checked)**.
- The App Store asks for a privacy declaration and a privacy manifest that states reasons for certain system calls, such as reading file timestamps and free disk space **(not checked)**.

**Recommendation.**

- Plan a separate build pipeline on macOS. None of the Electron packaging carries over.
- The unsolved `MAC-3` sandbox prototype matters here. An iOS app answers the same questions (does everything work inside a sandbox, with all code signed in the bundle) with no way out. Work done for iOS would inform `MAC-3`, and the reverse.
- The privacy declaration can honestly say that no data is collected, if the app contains no analytics or crash-reporting library. Apple's own optional analytics are controlled by the user in system settings and are outside the app.
- Avoid FFmpeg and soxr on iOS. Both are under licences that are awkward to satisfy inside a statically linked App Store app, and the system provides decoding and resampling.
- Keep the model attributions and third-party notices (`THIRD_PARTY_NOTICES.md`) as an in-app screen.
- Decide the app identifier and whether the iOS app and a future Mac App Store app are sold as one product.

## 5. Apple rules that force a different design than Electron

| Rule | What it changes | Status |
|---|---|---|
| **App Store sandbox.** One process, own container only, all code signed in the bundle | No Python child processes, no bundled `ffmpeg`, `llama-server` or Speakrs programs, no helper. Everything becomes a library inside the app | Not checked |
| **No downloaded code** | Only model weights can be fetched. Matches the desktop Store mode | Looked up (secondary sources) |
| **Background audio** | Recording continues in the background only if started on screen, with the audio background mode. It cannot start from the background | Looked up (forum reports) |
| **Audio interruptions** | Calls and alarms can stop capture, and resuming in the background may fail. The app needs a "recording ended early" path the desktop only has for lost sources | Looked up (forum reports) |
| **No background graphics-processor work on iPhone** | Transcription cannot be assumed to finish after the user leaves the app. Jobs must pause and resume | Looked up (Apple engineer on forum) |
| **Memory limit per app** | The desktop's summary models do not fit. Only one model can be loaded, and it must be small | Looked up (number is anecdotal) |
| **App size limit of 4 GB** | The app can bundle the small Parakeet files but nothing larger | Looked up |
| **Disclose size and ask before downloading** | Already a desktop rule. Reuse the consent screen design | Looked up (forum citations) |
| **Microphone permission** | One system prompt with a purpose text, asked at first recording. The app must handle refusal and "ask again in Settings". The desktop's two separate macOS permissions for system audio disappear | Not checked |
| **Files** | Import through the system picker gives access to one picked file; copy it in. Export through the share sheet. Optionally show the recordings folder in the Files app | Not checked |
| **Backups** | Device and iCloud backups include app documents by default. Decide whether recordings are in or out | Not checked |
| **Data protection while locked** | Recording with the phone locked needs a file-protection class that allows writing | Not checked |
| **No system-audio capture** | The desktop's second track does not exist. Microphone only | Not checked |
| **Privacy manifest and declaration** | Reasons must be declared for file-timestamp and disk-space calls, both of which the desktop design relies on | Not checked |

## 6. Where iPhone and iPad actually differ

Most of the app is the same on both. These are the real differences.

| Topic | iPhone | iPad |
|---|---|---|
| **Multitasking** | One app on screen. Leaving the app pauses model work | The app can stay on screen beside another app or in a window, so transcription keeps running while the user works elsewhere. The layout must handle resizing and more than one window |
| **Memory** | Tightest. Transcription only at first | Models with more memory make Summaries and Chat plausible. This is the main reason to treat iPad as the first target for that feature |
| **Audio session** | Phone calls interrupt recording. Built-in microphones, headsets | No cellular calls on most models, so fewer interruptions. External USB microphones and audio interfaces are more common, so an input picker matters more |
| **External display** | Mirrors the screen | Can extend to a second display. The desktop app has no external-display feature, so nothing needs porting; the layout only has to tolerate the larger window |
| **Files** | Picker and share sheet | The same, plus drag and drop of audio files in and transcripts out between apps |
| **Keyboard** | None | Hardware keyboards are common. The desktop's shortcuts (`src/renderer/keyboard-shortcut-helpers.js`) are the list to carry over, along with pointer support |
| **Layout** | One column: Record, History, Settings as tabs | Sidebar with list and detail side by side, close to the desktop's History view |

The multitasking, audio-session and memory rows above rest on the same sources as section 5. The rest is not checked.

## 7. Risks and unknowns

In order of how much they could change the plan.

1. **Transcription quality and speed on real phones is unmeasured.** Everything else depends on Parakeet v3 running acceptably on the oldest supported iPhone. Nothing in this research could test that.
2. **Interruptions.** If recording cannot be resumed after a phone call in the background, long recordings on iPhone are less reliable than on desktop, and the product has to say so.
3. **A recording-only phone app is a smaller product.** Without system audio it cannot do the desktop's headline job of capturing both sides of an online call.
4. **Porting cost.** The persistence and recording contracts are long because the edge cases are real. A Swift port that skips them will lose recordings in the ways the desktop already learned to avoid.
5. **Two codebases.** Every rule in the contracts would exist twice. The desktop already pays this cost once, between Python and JavaScript normalization, and documents it as a hazard.
6. **Language coverage.** Without Qwen3-ASR, mobile supports only the 25 European languages of Parakeet v3.
7. **Speaker identification and Summaries and Chat are both unproven on iOS.** Neither should appear in any public promise until a test on a device says so.

## 8. Sequenced plan

### 8.1 The smallest useful iPhone slice

One sentence: record with the microphone, never lose the recording, transcribe it on the phone, read it back.

In scope:

1. Record from the microphone, started on screen, continuing with the phone locked or the app in the background.
2. Audio written to disk as it is captured, with a manifest, so that a crash or a dead battery loses about a second at most.
3. Stop saves. Discard deletes and can never come back. An interrupted recording is offered for recovery at next launch.
4. An interruption the app cannot recover from ends the recording cleanly, saves it, and tells the user.
5. Parakeet v3 set up from Settings or a first-launch step, with the size shown before the download, a visible and cancellable download, and a hash check before use.
6. Transcription after stop, on the device, in resumable pieces. A recording can wait as "not transcribed" and be retried.
7. "Record audio only" as on desktop.
8. A list of recordings, a transcript view with timestamps that jump to the audio, rename and delete.
9. Export of the transcript as Markdown or plain text through the share sheet.
10. The library on disk in the desktop's format.
11. No network connection of any kind except the model download the user starts.

Out of scope for this slice: system audio, speaker identification, Summaries and Chat, Qwen3-ASR, import, search, tags, subtitle export, any sync.

Done means, on a real device: a one-hour recording survives a forced quit, a locked screen and a phone call; the transcript matches the desktop's on the same audio within an agreed tolerance; and a network capture shows no connection during recording, transcription or idle.

### 8.2 What comes next

**Second slice, still iPhone.** Import from Files (MP3, WAV, M4A, Opus if feasible). Full-text search. Tags. SRT and VTT export. A Live Activity for the running recording.

**What iPad adds.** A sidebar layout with list and detail. Resizable windows and more than one window. Keyboard shortcuts and pointer support. Drag and drop for import and export. An input picker for external microphones. Transcription that continues while the app shares the screen.

**Later, each behind its own feasibility test.**

- Speaker identification, after proving that Speakrs or an alternative runs on iOS.
- Summaries and Chat, iPad first, after finding a model small enough that still passes the citation rules.
- Qwen3-ASR 0.6B, if its runtime can be built as a library.
- Moving recordings between phone and computer by file export and import. The desktop's own notes on private sync (`docs/initiatives/MEETING_OBJECTS_AND_PRIVATE_SYNC.md`) set the bar: explicit, opt-in, user-controlled storage, no hosted service.

### 8.3 What must be decided before any code

1. **Is a microphone-only phone app worth shipping?** This is the product question. Everything below assumes yes.
2. **Scope: full recorder, or the "remote review" companion the roadmap names?** They are different apps.
3. **Lowest supported iOS version and oldest supported device.** This sets memory, the available system features, and whether Apple's asset hosting can be used.
4. **Parakeet runtime: a Core ML conversion or the existing `int8` ONNX files.** Decided by a measured comparison on devices, with the desktop's output as the reference.
5. **Bundle the transcription model in the app, or download it on explicit setup.**
6. **Where models are hosted:** the project's current copies, or Apple's hosting in a mode that downloads only on request.
7. **Audio storage format:** true `.opus` for exchange with desktop, or a system-native format.
8. **Library storage:** keep the desktop file format (recommended here) or use a database.
9. **Backups:** are recordings included in device and iCloud backups, excluded, or the user's choice? This is where "no background uploads" meets a system feature.
10. **Is the recordings folder visible in the Files app?**
11. **What happens when the system will not let a recording resume?** The desktop rule is "never auto-stop". iOS needs a stated exception.
12. **UI technology.** This note recommends native SwiftUI over a web view.
13. **Where the code lives and how the two apps share rules.** A separate repository with the desktop contracts as the shared specification, or one repository.
14. **App identity:** identifier, name, and whether it is one product with a future Mac App Store build.
15. **Who tests on devices.** Nothing in this plan can be accepted without real iPhones and iPads, and the desktop project's own rule is to base claims on device evidence, never on automated checks alone (`AGENTS.md`).

## 9. Sources

### Desktop repository, read at commit `d64bf9bc`

- `AGENTS.md`, `README.md`, `LICENSE.txt`, `package.json`
- `docs/development/contracts/recording.md`, `macos-audio.md`, `local-ai.md`, `meeting-persistence.md`, `ipc.md`, `packaging.md`
- `docs/initiatives/ROADMAP.md`, `docs/initiatives/MEETING_OBJECTS_AND_PRIVATE_SYNC.md`, `docs/store/DISTRIBUTION_PARITY_MATRIX.md`
- `swift/AudioCaptureHelper/Package.swift` and `Sources/`
- `native/speakrs-cli/Cargo.toml` and `src/main.rs`
- `build/parakeet/*.lock.json`, `build/qwen3-asr/qwen3-asr-models.lock.json`, `build/entitlements.mac.plist`
- `src/ai-addon/catalog/`, `src/ai-addon/model-mirrors.json`, `src/ai-addon/speakrs-model-files.json`
- `src/main/python-runtime.js`, `src/main/audio-import-service.js`, `src/preload.js`
- `backend/audio/`, `backend/transcription/`, `requirements-macos.txt`

The contracts were read in full except `ipc.md`, of which the conventions, checklists, channel table and import section were read. Source files were read in part: enough to confirm what each contract says about them, not line by line.

### Apple platform statements that were looked up

These were found by web search in December 2026. Several are developer forum threads, not official documentation, and are marked as such in the text.

- App size limit: [App Store Connect Help, Maximum build file sizes](https://developer.apple.com/help/app-store-connect/reference/maximum-build-file-sizes/)
- Apple-hosted assets: [Overview of Apple-hosted asset packs](https://developer.apple.com/help/app-store-connect/manage-asset-packs/overview-of-apple-hosted-asset-packs), [forum thread on maximum pack size](https://developer.apple.com/forums/thread/855058)
- Disclose download size and ask first: [App Review Guidelines](https://developer.apple.com/app-store/review/guidelines/), cited in [forum thread on asset packs in App Review](https://developer.apple.com/forums/thread/815174) and [forum thread on guideline 4.2.3](https://developer.apple.com/forums/thread/106749)
- Background recording and interruptions: forum threads [674632](https://developer.apple.com/forums/thread/674632), [120038](https://developer.apple.com/forums/thread/120038), [813278](https://developer.apple.com/forums/thread/813278)
- No background graphics-processor access on iPhone: forum threads [816774](https://developer.apple.com/forums/thread/816774), [802789](https://developer.apple.com/forums/thread/802789); [whisper.cpp issue 3531](https://github.com/ggml-org/whisper.cpp/issues/3531)
- Memory limit: [increased memory limit entitlement](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.developer.kernel.increased-memory-limit), [forum thread on a 6 GB ceiling](https://developer.apple.com/forums/thread/834805)
- Screen-broadcast extension limits: [forum thread 131210](https://developer.apple.com/forums/thread/131210), [Twilio ReplayKit example](https://github.com/twilio/video-quickstart-ios/blob/master/ReplayKitExample)
- Parakeet v3 on Apple devices in Swift: [FluidAudio](https://github.com/FluidInference/FluidAudio)

### Not checked

Every statement marked **(not checked)** in this note. The most important ones to confirm first are: that the Speakrs crate and its Core ML files work on iOS; that ONNX Runtime for iOS runs the `int8` Parakeet files correctly; that the system SQLite has FTS5; and how the system handles Opus files.
