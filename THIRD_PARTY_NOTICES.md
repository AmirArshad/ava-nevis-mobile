# Third-party notices

The code of AvaNevis is under the [MIT licence](LICENSE). The parts below keep their own. The app shows the same under Licences and credits in Settings.

## In this repository

| Part | Licence | Text |
|---|---|---|
| [libopus](https://github.com/xiph/opus), [libogg](https://github.com/xiph/ogg), [libopusenc](https://github.com/xiph/libopusenc) (with two small [patches](Packages/OpusKit/README.md#local-patches)), [opusfile](https://github.com/xiph/opusfile) | BSD | [OpusKit notices](Packages/OpusKit/Sources/OpusKitNotices/Resources) |
| [Cascadia Mono](https://github.com/microsoft/cascadia-code) | SIL Open Font License 1.1 | [Text](App/AvaNevis/Settings/Licences/licence-cascadiamono.txt) |
| [Vazirmatn](https://github.com/rastikerdar/vazirmatn) | SIL Open Font License 1.1 | [Text](App/AvaNevis/Settings/Licences/licence-vazirmatn.txt) |

## Fetched when the app is built

| Part | Licence | Text |
|---|---|---|
| [llama.cpp](https://github.com/ggml-org/llama.cpp) and the parts inside it | MIT and others | [LlamaKit notices](Packages/LlamaKit/Sources/LlamaKitNotices/Resources) |
| [TinyASR](https://github.com/dkaraush/tinyasr), with Rust's standard library | Apache-2.0; MIT and others | [TinyASRKit notices](Packages/TinyASRKit/Sources/TinyASRKitNotices/Resources) |
| [FluidAudio](https://github.com/FluidInference/FluidAudio) | Apache-2.0 | [Text](App/AvaNevis/Settings/Licences/licence-fluidaudio.txt) |
| fastcluster and [VBx](https://github.com/BUTSpeechFIT/VBx), parts of FluidAudio | BSD-2-Clause; Apache-2.0 | [fastcluster](App/AvaNevis/Settings/Licences/licence-fastcluster.txt), [VBx](App/AvaNevis/Settings/Licences/licence-vbx.txt) |

## Models the app downloads when you ask for them

No model is in this repository. Each comes from Hugging Face, from the project's own copy first and then from the original. The full credits, sources and pinned files are in the [lock files](Packages/AvaNevisKit/Sources/AVModels/Resources).

| Model | For | Licence |
|---|---|---|
| Parakeet v3 (NVIDIA; Core ML by FluidInference) | Transcription | CC BY 4.0, Apache-2.0 |
| TinyASR models, with Silero VAD | Transcription | Apache-2.0, MIT |
| Community-1 (pyannote, with WeSpeaker and BUT Speech@FIT; Core ML by FluidInference) | Speakers | CC BY 4.0 |
| Nemotron 3 Diarization (NVIDIA; Core ML by FluidInference) | Speakers | OpenMDW-1.1 |
| Gemma 4 E4B (Google; GGUF by ggml-org) | Summaries | Apache-2.0 |
| Ternary Bonsai 2 9B (Prism ML, from Qwen3.5-9B by Alibaba Cloud) | Summaries | Apache-2.0 |
