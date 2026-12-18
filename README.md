# All In iOS Native — fresh implementation

A new native iOS client and local AI gateway inspired by [`xunianooo/All-in`](https://github.com/xunianooo/All-in), audited from Android commit `144169bdcbc3a1654a8fd96632ae944e43ee24b0`. This is a clean SwiftUI project; it does not embed the Android APK, Android UI, or KernelSU module. Upstream is MIT licensed; attribution is preserved in `THIRD_PARTY_NOTICES.md`.

## Current status — early port, **not feature parity**

This remains a feature-incomplete native port, not a 1:1 replica. Implemented surfaces include native iOS 26+ Liquid Glass navigation; six primary tabs; Keychain-backed gateway and upstream keys; explicit-on foreground `NWListener`; generic API-Key providers; manual model discovery and one-shot probes; OpenAI Chat / Responses / Anthropic Messages text paths; route groups; request limits; usage charts/CSV; reversible privacy rules; device/LAN onboarding; encrypted backup/restore with fault-injected transaction recovery; and authenticated `GET /api/status` exposing only runtime state and counts. Cross-protocol conversion rejects unsupported semantics rather than silently dropping them.

CI run `49987830689` passed Xcode 27.1 Simulator build, **61 unit tests**, six-page/settings UI smoke (including signed-Simulator Keychain CRUD and explicit listener start/stop), and the unsigned device-target build at snapshot `26efa73d18c70e5639f043b6fc5aea35a2f20483`. No IPA/archive was created, and this does not establish physical-device operation, live vendor compatibility, or Android feature parity.

Still missing or incomplete versus Android: provider-specific OAuth/device sessions, refresh and vendor service adapters; WorkBuddy tasks, check-in and quota; Codex/Copilot native compatibility; full Responses/streaming tool-image-reasoning fidelity; image/audio/video; complete model capability/governance parity; and guaranteed background service. Account affinity is an optional process-local subset, not full Android vendor session state. **No IPA has been produced or approved.** See [`PARITY.md`](PARITY.md). No real subscription, paid API, live provider login, or physical device has been verified.

Latest verified code snapshot `9b205b5f1560a52d9d983bbe683c844c08b4d092` passed CI `50277134774` attempt 2: **113 unit tests, 0 failures**, six-page iOS 27 UI smoke including system-prompt save/reopen/process-relaunch, Simulator build, and unsigned device-target build. This includes the optional global system-prompt middleware, credential-bounded account controls and local `rotate`/`usage`/`pace` ordering, provider-scoped model aliases, and bounded request diagnostics. No IPA/archive or live physical-device/provider verification was performed. Earlier CI attempts exposed a real toggle hit-target problem and separate listener-startup/runner-result-bundle failures; only the final passing run validates this snapshot.

The UI deliberately does not expose fake sign-in or reward-claim buttons. A generic API Key entry is not equivalent to the Android provider OAuth integrations.

## Model aliases and diagnostic limits

In the provider editor, model aliases are a JSON object such as `{"fast":"actual-model-id"}`. The target must be in that provider's selected models. The default public name is `provider-id/fast`; route-group members can resolve aliases, and bare aliases follow the existing opt-in bare-model setting. At most 128 aliases are allowed per provider, with no alias chains, slashes or shadowing of real model IDs. Account model allowlists always apply to the target, not the alias. Changing mappings invalidates old session affinity. This is not global middleware or model capability discovery.

Usage diagnostics record only finite states: observed response versus unknown-after-dispatch, response phase, and a coarse failure kind. They do not contain request/response bodies, upstream error text or credentials. A completed response is not proof of billing or final client receipt; old rows without diagnostic fields remain readable. Unknown transport outcomes retain the existing no-replay behavior.

## Optional system-prompt middleware

Settings → Request Middleware → Global System Prompt provides a default-off global policy. Prepend/append merges into Chat's first `system` message (or inserts one), Messages' top-level `system` string/text-block array, or Responses' `instructions` string. It preserves other fields and existing text-block metadata; it does not replace all instructions or guarantee instruction priority. Text is bounded to 16,384 UTF-8 bytes. Unrepresentable instruction shapes fail before dispatch rather than silently losing fields, an intentional stricter subset of Android's fail-open middleware.

Injection runs before context budgeting and privacy redaction, including the existing streaming-redaction rejection. Response headers (`X-AllIn-Middleware: system-prompt`), usage details and CSV record only whether injection applied, never the policy text. Policy changes invalidate session affinity. Text is stored in local app configuration and included in full encrypted backups; ordinary local configuration is **not** a secret vault, so do not enter API keys or credentials. Unsupported parameter overrides, provider-specific prompt policies, think-tag conversion and word-guard middleware remain unimplemented.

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
