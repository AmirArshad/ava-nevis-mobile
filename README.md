# AvaNevis mobile research

This repository holds research only. It asks what it would take to ship AvaNevis for iPhone and iPad with the same product rules as the desktop app.

It contains no app, no Xcode project, no Swift package, no copied desktop source and no models.

## What is here

- [docs/ios-ipados-research.md](docs/ios-ipados-research.md) is the research note. It classifies each area of the desktop app as reuse, adapt or rewrite, lists the Apple rules that force a different design, and ends with a sequenced plan.

## What it is based on

- A static reading of the public desktop repository `AmirArshad/ava-nevis` at commit `d64bf9bc` (release `v0.5.4`).
- Apple platform rules, taken from Apple's documentation and developer forums in December 2026. The note marks which of these were looked up and which were not checked.

Nothing was run. The desktop app was not started, no model was downloaded, and no transcription was performed. The reading was done on headless CPU-only Linux, which cannot build or test an iOS app, audio hardware or local models. Every statement about how the software behaves at run time comes from its source and its contract documents, not from observation.

## Product rules the mobile app must keep

These come from the desktop repository's agent guide and its local AI contract.

- Recording and transcription happen on the device.
- No cloud processing, no telemetry and no background uploads.
- No hidden downloads. Setting up a model or an add-on is always an explicit step that shows its size first.
- Summaries are started by the user, never automatically.

## Status

Research, December 2026. No decision in the note has been made yet. The last section of the note lists what has to be decided before any code is written.
