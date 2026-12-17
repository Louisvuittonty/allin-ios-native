# All In iOS Native — fresh implementation

A new native iOS client and local AI gateway inspired by [`xunianooo/All-in`](https://github.com/xunianooo/All-in), audited from Android commit `144169bdcbc3a1654a8fd96632ae944e43ee24b0`. This is a clean SwiftUI project; it does not embed the Android APK, Android UI, or KernelSU module. Upstream is MIT licensed; attribution is preserved in `THIRD_PARTY_NOTICES.md`.

## Current status — early port, **not feature parity**

This remains an early native milestone, not a 1:1 replica. Implemented surfaces include native iOS 26+ Liquid Glass navigation, six primary tabs, local configuration, Keychain-backed gateway and upstream keys, foreground `NWListener`, generic API-Key providers, safely filtered custom headers, manually selected model discovery, explicit one-shot model generation probes, OpenAI Chat / Responses / Anthropic Messages text paths, route groups, request limits, usage charts/CSV, reversible configurable privacy rules, device/LAN address onboarding, and a PBKDF2-HMAC-SHA256 + AES-256-GCM encrypted full-config backup/restore. Cross-protocol conversion rejects unsupported semantics rather than silently dropping them. CI run `49980665761` passed Xcode 27.1 Simulator build, all 60 unit tests (including 12 restore failure-injection cases and signed-Simulator Keychain access), the six-page UI test with explicit local gateway start/stop, and an unsigned device-target build at snapshot `6160f666a52e106fdead7ad2a5e261906b807679`. The archive/IPA path was not run. This is not evidence of physical-device install, full Android feature parity, or live provider compatibility.

Still missing or incomplete versus Android: provider-specific OAuth/device sessions, refresh and vendor service adapters; WorkBuddy tasks, check-in and quota; Codex/Copilot native compatibility; full Responses/streaming tool-image-reasoning fidelity; image/audio/video; complete model capability/account-affinity/governance parity. All 22 gateway regressions and all 12 context-budget tests passed in that run; this is not proof of end-to-end vendor compatibility or crash-recovery completeness. **No IPA has been produced or approved.** See [`PARITY.md`](PARITY.md). No real subscription, paid API, live provider login, or physical device has been verified.

The preceding snapshot `4bce4998...` passed 59 tests, the navigation smoke and device build. In CI `49978208592`, the 12 restore-transaction tests and new legacy-default test passed, but the gateway suite failed because its helper did not explicitly enable the listener. The exact URL assertion had passed in prior UI runs; the new explicit activation UI test did not run after the unit-test gate stopped. These are test-fixture updates, not a relaxation of the production 503 guard. Provider parity and real-account verification remain incomplete.

The UI deliberately does not expose fake sign-in or reward-claim buttons. A generic API Key entry is not equivalent to the Android provider OAuth integrations.

## iOS runtime boundary

The gateway listener operates while the app process is active. iOS may suspend an ordinary app after it enters the background; there is no Android-style persistent foreground service, root access, boot receiver, KernelSU module, cross-app accessibility service, or guaranteed keep-alive. The UI discloses this. Local-network use is subject to the iOS Local Network permission prompt. Do not treat an enabled toggle as proof the listener has bound successfully.

## Build

Requires macOS/Xcode and XcodeGen. The project uses SwiftUI, Network.framework and iOS 26+ native `.glassEffect` APIs, with iOS 26 deployment target and iOS 27 SDK when available.

```sh
brew install xcodegen
xcodegen generate --spec project.yml
xcodebuild -project AllInIOS.xcodeproj -scheme AllInIOS \
  -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO build
```

CI builds and tests on GitHub-hosted macOS without signing credentials. Its unsigned `.ipa` artifact, if the run passes, is a development artifact and requires signing before installation.

## Privacy/security notes

- API keys are stored in the iOS Keychain; public configuration JSON stores only references. The inference key is separate from provider credentials.
- The native HTTP parser and security policy are under active review; do **not** expose this early build to the public internet or untrusted LANs.
- Do not add live account secrets, signing materials or paid API keys to source, test fixtures, logs, CI or issues.

## Source attribution

The audited Android app source is MIT licensed. This repository is a clean-room native iOS implementation based on its public behavior/contracts; no Android runtime is bundled. See [`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md) and [`LICENSE`](LICENSE).
