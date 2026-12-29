# LlamaKit

Runs a language model from a GGUF file on the device, with the official build of [llama.cpp](https://github.com/ggml-org/llama.cpp).

| | |
|---|---|
| Release | `b13368` |
| Commit | `7b923e60af99239b876f33c192b736623ab573cf` |
| File | `llama-b13368-xcframework.zip`, 80,475,881 bytes |
| SHA-256 | `00ecc2c07b9f3c8fbbc428015e11757b431eec126ef8761b5f67dc18fa40fef6` |

The library is not in Git. `scripts/llama.sh` gets the file, checks its size and SHA-256, and puts the result into `Frameworks`. The build and test scripts call it. Run it once by hand before you open the project in Xcode for the first time.

## What is ours

- `Sources/LlamaKit`: the only code that calls the library. One model, one text at a time, on a queue of its own.
- `Simulator/stub.c`: the official package has no part for the iOS simulator. `scripts/llama.sh` builds one from this file. It has every function that `Sources/LlamaKit` calls, and loads no model. The parts for the iPhone and the Mac stay as they are.
- `Sources/LlamaKitNotices`: the licence texts of llama.cpp and of the parts inside it, taken from its source at the commit above. The package itself has none.

## What it does not do

It opens no connection: the package has no RPC backend, and nothing here loads a plug-in. What the library wants to log is counted when it is an error and otherwise dropped, because it could hold what somebody said.

## Updating

1. Change `VERSION`, `SIZE` and `SHA256` in `scripts/llama.sh`, and the table above.
2. Compare the licence texts with `LICENSE`, `licenses` and `vendor` of the new source.
3. Run `scripts/test.sh host AVSummariesTests`, `scripts/build.sh` and the trial with the real models (`RealSummaryModelTrial` in `AVSummariesTests`).
