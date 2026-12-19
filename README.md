# All In iOS Native — fresh implementation

A new native iOS client and local AI gateway inspired by [`xunianooo/All-in`](https://github.com/xunianooo/All-in), audited from Android commit `144169bdcbc3a1654a8fd96632ae944e43ee24b0`. This is a clean SwiftUI project; it does not embed the Android APK, Android UI, or KernelSU module. Upstream is MIT licensed; attribution is preserved in `THIRD_PARTY_NOTICES.md`.

## Current status — early port, **not feature parity**

This remains a feature-incomplete native port, not a 1:1 replica. Implemented surfaces include native iOS 26+ Liquid Glass navigation; six primary tabs; Keychain-backed gateway and upstream keys; explicit-on foreground `NWListener`; generic API-Key providers; manual model discovery and one-shot probes; OpenAI Chat / Responses / Anthropic Messages text paths; route groups; request limits; usage charts/CSV; reversible privacy rules; device/LAN onboarding; encrypted backup/restore with fault-injected transaction recovery; authenticated `GET /api/status` exposing only runtime state and counts; bounded request middleware (system prompt, parameter overrides, word guard); and an inference-only outbound network policy with direct/system-default/unauthenticated HTTP CONNECT proxy modes. Cross-protocol conversion rejects unsupported semantics rather than silently dropping them.

CI run `49987830689` passed Xcode 27.1 Simulator build, **61 unit tests**, six-page/settings UI smoke (including signed-Simulator Keychain CRUD and explicit listener start/stop), and the unsigned device-target build at snapshot `26efa73d18c70e5639f043b6fc5aea35a2f20483`. No IPA/archive was created, and this does not establish physical-device operation, live vendor compatibility, or Android feature parity.

Still missing or incomplete versus Android: most provider-specific OAuth/device sessions and vendor service adapters; WorkBuddy tasks, check-in and quota; full Codex/Copilot subscription compatibility and Responses/tool/image behavior; full Responses/streaming tool-image-reasoning fidelity; image/audio/video; complete model capability/governance parity; and guaranteed background service. The Copilot feature branch includes device login, text Chat/SSE, manual per-account read-only allowance, and a bounded stateless plain-text Responses subset for both non-streaming JSON and SSE with explicit terminal validation. It has not had real-account acceptance. Account affinity is an optional process-local subset, not full Android vendor session state. **No IPA has been produced or approved.** See [`PARITY.md`](PARITY.md). No real subscription, paid API, live provider login, or physical device has been verified.

Latest verified native-main snapshot `9dd46800ced872750300cc387953ea9508021b07` passed CI `50297023158` attempt 1: **132 unit tests, 0 failures**, six-page/settings iOS 27 UI smoke including both middleware policies' save/reopen/process-relaunch, Simulator build, and unsigned device-target build. This adds bounded protocol-scoped parameter overrides to the global system-prompt middleware, account controls/routing, model aliases and bounded request diagnostics. Parameter changes remain subject to output/context limits, privacy and protocol-conversion restrictions. Archive/IPA steps were skipped; no live physical-device/provider verification was performed.

On the unmerged `feature/copilot-device-auth` branch, [CI 50471244675](https://github.com/Louisvuittonty/allin-ios-native/actions/runs/50471244675) verified [`36b3b9c`](https://github.com/Louisvuittonty/allin-ios-native/commit/36b3b9cfeeb196795393a4f3225c2a2caa5007de): **212 unit tests, 0 failures**, Simulator build, six-page/settings UI smoke, and unsigned iOS device-target build. The run specifically covers native non-streaming, stateless Copilot text Responses and confirms generic Responses routes remain unaffected. Archive/IPA were skipped. The UI smoke does not exercise Copilot allowance or Responses controls.

The UI deliberately does not expose fake sign-in or reward-claim buttons. A generic API Key entry is not equivalent to the Android provider OAuth integrations.

## Experimental GitHub Copilot subset (feature branch)

The branch supports GitHub device authorization, a Keychain-held GitHub credential, and short-lived inference tokens cached in memory. Concurrent token requests share a single exchange. The adapter lists candidate models and supports plain-text Chat with JSON or SSE. Incomplete streams and other unknown inference outcomes are never replayed to a fallback provider. Generic API-key import and export exclude the OAuth credential bundle.

The branch now moves the allowance control into each Copilot account row. A tap is bound to that account's ID, verified identity and Keychain secret reference; same-name accounts remain independent. It calls the reference client's `api.github.com/copilot_internal/user` endpoint with the stored GitHub OAuth token—not the inference token—using a 10-second timeout, no redirects, a 256 KiB body cap and no automatic retry. Results are held in memory per account and are not used for routing or billing. The original nine offline allowance parser/transport tests and 12 checker tests all pass in CI `50440701981` (193 total unit tests, zero failures), covering known snapshot/legacy shapes, account isolation, cooldown boundaries, ineligible configuration and stale-result fences. Repeated taps are locally cooled down (60 seconds after a readable result or unreported response, 120 after 429, 300 after 401/403, and a short retry delay for transient failures); the countdown performs no network request. Configuration, account replacement, removal, disablement, secret rotation and late responses are fenced. The UI smoke test did not click these allowance buttons, and no live allowance request was made.

At verified snapshot `403053e`, [CI 50515173758](https://github.com/Louisvuittonty/allin-ios-native/actions/runs/50515173758) passed **247 unit tests**, Simulator build, UI navigation smoke, and unsigned device-target build. This includes bounded Copilot Responses SSE, the `final_answer` phase fix, production transport-loop injection tests, default-off word-guard request middleware, and an inference-only outbound policy with direct/system-default/unauthenticated HTTP CONNECT proxy modes. The network policy is fail-closed, uses an immutable per-request snapshot, keeps loopback upstreams direct, and does not apply to login/catalog/quota sessions.

## Model aliases and diagnostic limits

In the provider editor, model aliases are a JSON object such as `{"fast":"actual-model-id"}`. The target must be in that provider's selected models. The default public name is `provider-id/fast`; route-group members can resolve aliases, and bare aliases follow the existing opt-in bare-model setting. At most 128 aliases are allowed per provider, with no alias chains, slashes or shadowing of real model IDs. Account model allowlists always apply to the target, not the alias. Changing mappings invalidates old session affinity. This is not global middleware or model capability discovery.

Usage diagnostics record only finite states: observed response versus unknown-after-dispatch, response phase, and a coarse failure kind. They do not contain request/response bodies, upstream error text or credentials. A completed response is not proof of billing or final client receipt; old rows without diagnostic fields remain readable. Unknown transport outcomes retain the existing no-replay behavior.

## Optional system-prompt middleware

Settings → Request Middleware → Global System Prompt provides a default-off global policy. Prepend/append merges into Chat's first `system` message (or inserts one), Messages' top-level `system` string/text-block array, or Responses' `instructions` string. It preserves other fields and existing text-block metadata; it does not replace all instructions or guarantee instruction priority. Text is bounded to 16,384 UTF-8 bytes. Unrepresentable instruction shapes fail before dispatch rather than silently losing fields, an intentional stricter subset of Android's fail-open middleware.

Injection runs before context budgeting and privacy redaction, including the existing streaming-redaction rejection. Response headers (`X-AllIn-Middleware: system-prompt`), usage details and CSV record only whether injection applied, never the policy text. Policy changes invalidate session affinity. Text is stored in local app configuration and included in full encrypted backups; ordinary local configuration is **not** a secret vault, so do not enter API keys or credentials. Arbitrary-path parameter overrides, provider-specific policies and think-tag conversion remain unimplemented. A bounded default-off word-guard now supports request-side literal/regex mask or block for text in Chat, Messages and Responses; it deliberately rejects streaming while enabled because response filtering across SSE chunk boundaries is not yet implemented.

## Bounded parameter overrides

Settings → Request Middleware → Request Parameter Overrides provides a separate default-off global policy. Rules match the **incoming** protocol, not a provider; each sets or deletes one allowlisted field. For example:

```json
[{"protocol":"chat","path":"temperature","action":"set","value":0.25},
 {"protocol":"responses","path":"temperature","action":"delete"}]
```

Rules are limited to 64 entries and 32,768 encoded bytes, with no duplicate protocol/path pairs. Chat supports `temperature`, `top_p`, penalties, `seed`, output limits, `stop` and `reasoning_effort`; Messages supports `temperature`, `top_p`, `top_k`, `max_tokens` and `stop_sequences`; Responses supports `temperature`, `top_p`, `max_output_tokens`, `reasoning.effort` and `text.verbosity`. Values are finite, range-checked numbers or bounded text/enums. Delete rules have no `value`. Unknown paths, whole-object replacement, model/message/tool/stream/session/auth/header changes and conflicting non-object parents are rejected, not silently erased. This is deliberately narrower than Android's arbitrary path rewriting.

Processing order is system prompt → parameter override → output cap/context budget → privacy → protocol conversion/dispatch. Native fast paths use the rewritten, budgeted body. A rule cannot raise the enforced gateway output cap; vendor/model restrictions can still reject otherwise valid tuning, and unsupported cross-protocol semantics remain fail-closed. Nested rules retain siblings; stop sequences use exact UTF-8 comparisons, not Unicode canonical equality. Semantic no-ops preserve original bytes. Headers and usage/CSV contain only fixed application facts, not rule values. Rules persist in ordinary local configuration and encrypted full backups; they are not a credential vault. Changing rules invalidates session affinity.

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
