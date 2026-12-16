# All In iOS Native — fresh implementation

A new native iOS client and local AI gateway inspired by [`xunianooo/All-in`](https://github.com/xunianooo/All-in), audited from Android commit `144169bdcbc3a1654a8fd96632ae944e43ee24b0`. This is a clean SwiftUI project; it does not embed the Android APK, Android UI, or KernelSU module. Upstream is MIT licensed; attribution is preserved in `THIRD_PARTY_NOTICES.md`.

## Current status — early port, **not feature parity**

The current build is a first native milestone, not a 1:1 replica. Implemented/being validated: native iOS 26+ Liquid Glass shell, six primary tabs, local configuration, Keychain-backed gateway and upstream keys, foreground `NWListener`, API-Key provider CRUD, model catalog fetch/manual selection, basic model listing and OpenAI/Anthropic text relay, basic account round-robin, route groups, usage CSV, and privacy masking. Verify the project CI before relying on any behavior.

Still missing or incomplete versus Android: nearly all provider-specific OAuth/refresh/device flows and service adapters; WorkBuddy tasks, check-in and quota; Codex/Copilot native compatibility; full Responses bridge and streaming tool/image/reasoning fidelity; **incremental** SSE/backpressure and safe cancellation; images/video; comprehensive usage/diagnostics; encrypted config+credential backup import/export; proxy/network policy; allowlists, account routing/refresh races, and many advanced governance controls. Read [`PARITY.md`](PARITY.md); it tracks Android requirements and platform exclusions separately. No real subscription, paid API, live provider login, or physical device has been verified.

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
