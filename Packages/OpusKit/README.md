# OpusKit

The C libraries that write and read Ogg Opus files, vendored so that the app builds from source with SwiftPM alone. iOS has an Opus codec but no Ogg file type.

| Library | Version | Commit | Source | Folder |
|---|---|---|---|---|
| libopus | 1.6.1 | `22244de5a79bd1d6d623c32e72bf1954b56235be` | https://github.com/xiph/opus | `Vendor/opus` |
| libogg | 1.3.6 | `be05b13e98b048f0b5a0f5fa8ce514d56db5f822` | https://github.com/xiph/ogg | `Vendor/ogg` |
| libopusenc | 0.3 | `0dba1bea736ab8bb811409dce80c994a00a2ced9` | https://github.com/xiph/libopusenc | `Vendor/libopusenc` |
| opusfile | 0.12 | `a55c164e9891a9326188b7d4d216ec9a88373739` | https://github.com/xiph/opusfile | `Vendor/opusfile` |

All are BSD-licensed. `VENDORED.json` lists the same pins with every copied file and its SHA-256. A test in `AVEncodingTests` checks the files against it.

## What is ours

Every file listed in `VENDORED.json` is an unmodified upstream file at its upstream path. Ours are:

- `Package.swift`, with all build configuration.
- `Vendor/*/include/module.modulemap`, one per library.
- `Sources/COpusKit`: the header Swift imports and one shim, because Swift cannot call C functions with a variable argument list.
- `Sources/OpusKitNotices`: the licence texts as resources. Each is the library's `COPYING`. For libopusenc the notices of other authors found in its source files follow it.

## Build configuration

- Floating point, plain C. The NEON and SSE code paths are left out, so the device, both simulator architectures and the Mac compile the same files. If encoding costs too much battery on a device, NEON is the first thing to add.
- libopus: `OPUS_BUILD`, `VAR_ARRAYS`, `HAVE_LRINT`, `HAVE_LRINTF`, `FLOAT_APPROX` and `ENABLE_HARDENING` (both the defaults of upstream's own configure script on these processors), `PACKAGE_VERSION`.
- libopusenc: `OPE_BUILD`, `OUTSIDE_SPEEX`, `RANDOM_PREFIX`, `RESAMPLE_FULL_SINC_TABLE`, `PACKAGE_NAME`, `PACKAGE_VERSION`. The last two end up in the files the app writes.
- opusfile: `OP_HAVE_LRINTF`.
- libogg: nothing. Its generated `config_types.h` is not needed: `os_types.h` has its own branch for Apple systems.
- `-O2` also in debug builds, because the codec is very slow without it, and `-w` to keep warnings in upstream code out of our build. SwiftPM accepts such flags only in a package used by path, as this one is.

## What was left out

- libopus: `dnn` (the deep-learning extras), `silk/fixed`, the `arm`, `x86`, `mips` and `xtensa` folders, the custom-mode and demo programs, tests, tools, documentation and build systems.
- libogg: documentation, tests and build systems.
- libopusenc: examples, `win32`, documentation and build systems.
- opusfile: `http.c`, `wincerts.c` and `winerrno.h`, which make up `opusurl`. The app has no networking code for audio. Also examples, `win32`, `mingw`, documentation and build systems.

Only the `.c` files upstream's build lists name for this configuration were copied, and only the headers those files include.

## Updating a library

1. Check out the new commit outside this repository and confirm that `HEAD` is the pinned commit.
2. Copy the same set of files, plus any new ones upstream's source lists name (`celt_sources.mk`, `silk_sources.mk` and `opus_sources.mk` for libopus).
3. Update this table, `VENDORED.json`, the version defines in `Package.swift`, the list in `VendoredLibraryNotice.swift` and the notice texts.
4. Run `scripts/test.sh host AVEncodingTests` and `scripts/test.sh sim`.
