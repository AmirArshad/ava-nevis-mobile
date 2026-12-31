# Contributing

Thanks for helping. For a fault, open an issue that says what you did, what happened, and which iPhone, iOS and app version you use. For anything larger than a small fix, please open an issue before you write code.

**Issues are public.** Never attach a real recording, transcript or summary, and check screenshots for names and titles. Security and privacy problems go to [SECURITY.md](SECURITY.md) instead.

## Before a pull request

1. Build and test as the [README](README.md#build-and-test) says. `scripts/test.sh` must pass.
2. Give new logic a test that checks behaviour and runs without a device.
3. Say what you tried on a real iPhone and what you did not. The simulator proves nothing about audio, models, memory or background work.

## What will not be accepted

- Anything that sends recordings, text or usage data anywhere: no cloud processing, telemetry, analytics or crash reporting, also not inside a dependency.
- A download that starts without being asked for, or one without a pinned source, size and SHA-256.
- Ways of recording that can lose sound already captured: it is written to disk as it arrives, and removed only after the saved file is safe.
- Code under the GPL or another licence that does not fit MIT, and model files.

Contributions are under the [MIT licence](LICENSE).
