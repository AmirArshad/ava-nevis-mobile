# TinyASRKit

Speech to text with [TinyASR](https://github.com/dkaraush/tinyasr), a Rust library without other packages, on the device's processor.

| | |
|---|---|
| Commit | `c2e03f26442ab2e4b9e14c3919a85eede2f86d84` |
| Source | 24 files, each with its SHA-256 in `source.sha256` |
| Licence | Apache-2.0. Commits before `ded454fb88` are GPL-3.0: never go back to one |

The library is not in Git. `scripts/tinyasr.sh` gets the source, checks every file, builds it for the iPhone, the simulator and the Mac (Apple's processors only) and puts the result into `Frameworks`. The build and test scripts call it. Run it once by hand before you open the project in Xcode for the first time.

It needs [Rust](https://rustup.rs) and once:

```sh
rustup target add aarch64-apple-ios aarch64-apple-ios-sim aarch64-apple-darwin
```

## What is ours

- `Sources/TinyASRKit`: the only code that calls the library. One model, one piece of sound at a time, on a queue of its own.
- `Sources/TinyASRKitNotices`: the licence texts of TinyASR, of Rust's standard library, which is built into it, and of Silero VAD, whose model is downloaded with every language.

## What it does not do

It opens no connection and starts no process. It never guesses a language: a call without one of the model's own is refused. A damaged model file is refused with a reason or gives wrong text. An error inside the library ends the app, because Rust's `panic` is built as `abort`: 180 damaged model files and eleven kinds of odd sound did not cause one.

## Updating

1. Change `REVISION` in `scripts/tinyasr.sh`, `source.sha256` and the table above. Read the licence at the new commit.
2. If the library then contains other parts (`ar t` on the result names them), change `rust.txt` in the notices.
3. The models are pinned apart from it, in `AVModels/Resources/tinyasr.lock.json`. A new library must still read them.
4. Run `scripts/test.sh host TinyASR`, `scripts/build.sh` and the trial with real models (`RealTinyASRTrial`).
