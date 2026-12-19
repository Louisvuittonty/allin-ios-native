import XCTest
import Foundation
import Combine
@testable import AllInIOS

// Synthetic fixtures only. Every API has an injected sender; no URLSession, Keychain or store writes.
private enum CIFixture {
    static let epoch: TimeInterval = 1_700_000_000
    static let oauth = "github-oauth-offline-fixture-0001"
    static let access = "copilot-access-offline-fixture-0001"
    static let identity = CopilotIdentity(id: "42", login: "offline-user")
    static let exchangePath = "/copilot_internal/v2/token"
    static let pollPath = "/login/oauth/access_token"
}

private func ciReply(_ object: [String: Any], status: Int = 200) throws -> CopilotHTTPReply {
    CopilotHTTPReply(status: status, contentType: "application/json",
                     body: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]))
}

private func ciAccessReply(expiresAt: TimeInterval = CIFixture.epoch + 3600) throws -> CopilotHTTPReply {
    try ciReply(["token": CIFixture.access, "expires_at": expiresAt])
}

private func ciDeviceReply() throws -> CopilotHTTPReply {
    try ciReply(["device_code": "offline-device-code-0001", "user_code": "ABCD-EFGH",
                 "verification_uri": "https://github.com/login/device", "expires_in": 900, "interval": 5])
}

private func ciCredential(identity: CopilotIdentity = CIFixture.identity) -> CopilotCredential {
    CopilotCredential(githubToken: CIFixture.oauth, identity: identity)
}

private func ciProvider() -> Provider {
    var account = ProviderAccount(id: "offline-account", name: "Offline fixture")
    account.copilotIdentity = CIFixture.identity
    var provider = Provider(id: "offline-copilot", name: "GitHub Copilot",
                            endpoint: "https://api.githubcopilot.com", models: ["fixture-model"], accounts: [account])
    provider.serviceKind = .githubCopilot
    return provider
}

private func ciTextBody() throws -> Data {
    try JSONSerialization.data(withJSONObject: ["model": "fixture-model", "messages": [
        ["role": "user", "content": "offline text"]
    ]], options: [.sortedKeys])
}

private actor CIGate {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if opened { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func release() {
        opened = true
        let pending = waiters; waiters.removeAll()
        for waiter in pending { waiter.resume() }
    }
}

private struct CIStep {
    let path: String
    let reply: CopilotHTTPReply
    var gate: CIGate? = nil
    var entered: XCTestExpectation? = nil
    var returned: XCTestExpectation? = nil
}

private actor CISender {
    private let steps: [CIStep]
    private(set) var paths: [String] = []
    init(_ steps: [CIStep]) { self.steps = steps }
    func send(_ request: URLRequest, limit: Int) async throws -> CopilotHTTPReply {
        let index = paths.count
        paths.append(request.url?.path ?? "")
        guard index < steps.count else {
            XCTFail("Unexpected extra offline API operation")
            throw CopilotAuthError.unavailable
        }
        let step = steps[index]
        guard request.url?.path == step.path else {
            XCTFail("Offline API operations occurred out of order")
            throw CopilotAuthError.unavailable
        }
        XCTAssertGreaterThan(limit, 0)
        step.entered?.fulfill()
        if let gate = step.gate { await gate.wait() }
        step.returned?.fulfill()
        return step.reply
    }
}

private final class CIClock: @unchecked Sendable {
    private let lock = NSLock()
    private var date: Date
    private var reads = 0
    private var intervals: [TimeInterval] = []
    private let observeFirst: Int
    private let onRead: (() -> Void)?
    init(observeFirst: Int = 0, onRead: (() -> Void)? = nil) {
        date = Date(timeIntervalSince1970: CIFixture.epoch)
        self.observeFirst = observeFirst; self.onRead = onRead
    }
    func now() -> Date {
        lock.lock()
        reads += 1
        let notify = reads <= observeFirst
        let result = date
        lock.unlock()
        if notify { onRead?() }
        return result
    }
    func advance(_ seconds: TimeInterval) {
        lock.lock(); defer { lock.unlock() }
        date = date.addingTimeInterval(seconds)
    }
    func advanceForSleep(_ seconds: TimeInterval) {
        lock.lock(); defer { lock.unlock() }
        intervals.append(seconds); date = date.addingTimeInterval(seconds)
    }
    var sleepIntervals: [TimeInterval] {
        lock.lock(); defer { lock.unlock() }
        return intervals
    }
}

final class CopilotIntegrationTests: XCTestCase {
    func testCredentialSerializationRoundTripRejectsMalformedBundlesAndRedactsDescriptions() throws {
        let credential = ciCredential()
        let serialized = try credential.serialized()
        let decoded = try XCTUnwrap(CopilotCredential.decode(serialized))
        XCTAssertEqual(decoded.version, 1)
        XCTAssertEqual(decoded.identity, CIFixture.identity)
        XCTAssertTrue(decoded.githubToken == CIFixture.oauth, "Credential round-trip changed the fixture")
        XCTAssertTrue(try decoded.serialized() == serialized, "Serialization must be canonical")
        XCTAssertEqual(String(describing: credential), "CopilotCredential(redacted)")
        XCTAssertEqual(String(reflecting: credential), "CopilotCredential(redacted)")

        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(serialized.utf8)) as? [String: Any])
        let invalidPatches: [[String: Any]] = [
            ["version": 2], ["githubToken": "short"], ["githubToken": CIFixture.oauth + "\n"],
            ["identity": ["id": "not-numeric", "login": "offline-user"]],
            ["identity": ["id": "42", "login": "invalid/login"]]
        ]
        for patch in invalidPatches {
            let invalid = object.merging(patch) { _, new in new }
            let data = try JSONSerialization.data(withJSONObject: invalid)
            XCTAssertTrue(CopilotCredential.decode(String(decoding: data, as: UTF8.self)) == nil,
                          "Malformed credential must not decode")
        }
        XCTAssertTrue(CopilotCredential.decode("not-json") == nil)
        XCTAssertTrue(CopilotCredential.decode(String(repeating: "x", count: 16_385)) == nil)
        XCTAssertThrowsError(try CopilotCredential(githubToken: "short", identity: CIFixture.identity).serialized())
    }

    func testDedicatedProviderPinsEndpointProtocolHeadersAndVerifiedIdentity() throws {
        let provider = ciProvider()
        XCTAssertTrue(provider.hasValidServiceConfiguration)
        for endpoint in ["http://api.githubcopilot.com", "https://api.githubcopilot.com/",
                         "https://api.githubcopilot.com/v1", "https://api.githubcopilot.com:443",
                         "https://api.githubcopilot.com.attacker.invalid", "https://api.githubcopilot.com?x=1"] {
            var changed = provider; changed.endpoint = endpoint
            XCTAssertFalse(changed.hasValidServiceConfiguration, "Dedicated endpoint must be pinned exactly")
        }
        for kind in [ProviderProtocol.anthropic, .responses] {
            var changed = provider; changed.protocolKind = kind
            XCTAssertFalse(changed.hasValidServiceConfiguration)
        }
        var changed = provider
        changed.defaultHeaders = ["X-Fixture": "not-permitted"]
        XCTAssertFalse(changed.hasValidServiceConfiguration)
        changed = provider; changed.accounts[0].copilotIdentity = nil
        XCTAssertFalse(changed.hasValidServiceConfiguration)
        changed.accounts[0].copilotIdentity = CopilotIdentity(id: "bad", login: "offline-user")
        XCTAssertFalse(changed.hasValidServiceConfiguration)
        changed = provider; changed.serviceKind = nil
        XCTAssertFalse(changed.hasValidServiceConfiguration, "Generic API providers cannot carry Copilot identity")
        changed.accounts[0].copilotIdentity = nil
        XCTAssertTrue(changed.hasValidServiceConfiguration)
        let publicJSON = String(decoding: try JSONEncoder().encode(provider), as: UTF8.self)
        XCTAssertTrue(publicJSON.contains("githubCopilot"))
        XCTAssertFalse(publicJSON.contains("githubToken"))
        XCTAssertFalse(publicJSON.contains(CIFixture.oauth), "Public provider JSON must not contain a credential")
    }

    func testCredentialPolicyRequiresMatchingIdentityAndSerializedCredential() throws {
        let provider = ciProvider()
        let account = provider.accounts[0]
        let serialized = try ciCredential().serialized()
        XCTAssertTrue(ProviderCredentialPolicy.valid(provider: provider, account: account, secret: serialized))
        let invalidSecrets: [String?] = [nil, "", CIFixture.oauth, "{}"]
        for secret in invalidSecrets {
            XCTAssertFalse(ProviderCredentialPolicy.valid(provider: provider, account: account, secret: secret))
        }
        for identity in [CopilotIdentity(id: "43", login: "offline-user"),
                         CopilotIdentity(id: "42", login: "another-user")] {
            let mismatch = try ciCredential(identity: identity).serialized()
            XCTAssertFalse(ProviderCredentialPolicy.valid(provider: provider, account: account, secret: mismatch))
        }
        var missing = account; missing.copilotIdentity = nil
        XCTAssertFalse(ProviderCredentialPolicy.valid(provider: provider, account: missing, secret: serialized))
        var invalid = provider; invalid.defaultHeaders = ["X-Fixture": "forbidden"]
        XCTAssertFalse(ProviderCredentialPolicy.valid(provider: invalid, account: account, secret: serialized))
        var generic = provider; generic.serviceKind = nil; generic.accounts = [missing]
        XCTAssertTrue(ProviderCredentialPolicy.valid(provider: generic, account: missing, secret: "fixture-api-key"))
        XCTAssertFalse(ProviderCredentialPolicy.valid(provider: generic, account: missing, secret: serialized))
        XCTAssertFalse(ProviderCredentialPolicy.valid(provider: generic, account: account, secret: "fixture-api-key"))
    }

    func testOutboundPolicyRejectsOAuthBundleAndUnpinnedDedicatedRoutes() throws {
        let provider = ciProvider()
        let body = try ciTextBody()
        let serialized = try ciCredential().serialized()
        XCTAssertThrowsError(try outbound(provider, secret: serialized, body: body))
        let generic = Provider(id: "generic", name: "Generic", endpoint: "https://example.invalid/v1")
        XCTAssertThrowsError(try outbound(generic, secret: serialized, body: body),
                             "A serialized OAuth bundle must never become a generic Bearer token")
        for endpoint in ["https://example.invalid", "http://127.0.0.1:8123", "https://api.githubcopilot.com/v1"] {
            var changed = provider; changed.endpoint = endpoint
            XCTAssertThrowsError(try outbound(changed, secret: CIFixture.access, body: body))
        }
        for kind in [GatewayProtocol.responses, .messages] {
            XCTAssertThrowsError(try outbound(provider, secret: CIFixture.access, body: body, kind: kind))
        }
        var changed = provider; changed.protocolKind = .responses
        XCTAssertThrowsError(try outbound(changed, secret: CIFixture.access, body: body))
        changed = provider; changed.defaultHeaders = ["X-Fixture": "forbidden"]
        XCTAssertThrowsError(try outbound(changed, secret: CIFixture.access, body: body))
    }

    func testNativeTextPolicyRejectsToolsMediaAndStatefulFields() throws {
        let base: [String: Any] = ["model": "fixture-model", "messages": [["role": "user", "content": "text"]]]
        let forbiddenFields: [String: Any] = [
            "tools": [Any](), "tool_choice": "auto", "functions": [Any](), "function_call": "auto",
            "previous_response_id": "fixture-previous", "conversation": "fixture-conversation",
            "store": false, "input": "stateful input", "instructions": "responses-only",
            "response_format": ["type": "json_object"]
        ]
        for (key, value) in forbiddenFields {
            var object = base; object[key] = value
            let data = try JSONSerialization.data(withJSONObject: object)
            XCTAssertThrowsError(try CopilotRequestPolicy.validate(data), "Unsupported field: \(key)")
        }
        let invalidMessages: [Any] = [
            [Any](), [["role": "system", "content": "no user"]], "not-an-array",
            [["role": "tool", "content": "tool result"]],
            [["role": "user", "content": NSNull()]],
            [["role": "user", "content": "text", "name": "named-user"]],
            [["role": "user", "content": "text", "tool_call_id": "fixture-call"]],
            [["role": "user", "content": [["type": "image_url", "image_url": ["url": "data:image/png;base64,AAAA"]]]]],
            [["role": "user", "content": [["type": "input_audio", "input_audio": ["data": "AAAA", "format": "wav"]]]]],
            [["role": "user", "content": [["type": "text", "text": "text", "extra": true]]]],
            [["role": "user", "content": "text"], ["role": "assistant", "content": "text", "tool_calls": [Any]()]]
        ]
        for messages in invalidMessages {
            var object = base; object["messages"] = messages
            let data = try JSONSerialization.data(withJSONObject: object)
            XCTAssertThrowsError(try CopilotRequestPolicy.validate(data), "Only native plain-text messages are supported")
        }
    }

    func testAllowedTextIsBytePreservedAndHeadersUseOnlyExchangedAccessToken() async throws {
        let sender = CISender([CIStep(path: CIFixture.exchangePath, reply: try ciAccessReply())])
        let clock = CIClock()
        let broker = CopilotTokenBroker(api: CopilotAPI(send: { try await sender.send($0, limit: $1) }), now: clock.now)
        let serialized = try ciCredential().serialized()
        let access = try await broker.access(for: serialized)
        var object: [String: Any] = [
            "model": "fixture-model", "stream": false, "max_tokens": 32, "temperature": 0.25,
            "top_p": 0.9, "stop": ["STOP"], "presence_penalty": 0, "frequency_penalty": 0,
            "seed": 7, "reasoning_effort": "low", "messages": [
                ["role": "system", "content": "Keep literal text."],
                ["role": "developer", "content": [["type": "text", "text": "Do not rewrite."]]],
                ["role": "assistant", "content": "Earlier answer"],
                ["role": "user", "content": [["type": "text", "text": "原文 \\\"quotes\\\"\nsecond line"]]]
            ]
        ]
        let body = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        XCTAssertNoThrow(try CopilotRequestPolicy.validate(body))
        let request = try outbound(ciProvider(), secret: access.token, body: body,
                                   incoming: ["authorization": "Bearer incoming-fixture", "cookie": "fixture-cookie",
                                              "x-api-key": "incoming-api-key", "proxy-authorization": "fixture-proxy"])
        XCTAssertEqual(request.url?.absoluteString, "https://api.githubcopilot.com/chat/completions")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.httpBody, body)
        XCTAssertTrue(request.value(forHTTPHeaderField: "Authorization") == "Bearer " + CIFixture.access,
                      "Inference must use only the short-lived exchanged credential")
        let headers = request.allHTTPHeaderFields ?? [:]
        XCTAssertFalse(headers.values.contains { $0.contains(CIFixture.oauth) || $0.contains(serialized) })
        XCTAssertEqual(headers.values.filter { $0.contains(CIFixture.access) }.count, 1)
        for name in ["Cookie", "X-Api-Key", "Proxy-Authorization", "Anthropic-Version"] {
            XCTAssertNil(request.value(forHTTPHeaderField: name))
        }
        let expectedHeaders = ["User-Agent": "GitHubCopilotChat/0.68.0", "Editor-Version": "vscode/1.140.0",
                               "Editor-Plugin-Version": "copilot-chat/0.68.0", "Copilot-Integration-Id": "vscode-chat",
                               "Openai-Intent": "conversation-edits", "X-Initiator": "user"]
        for (name, value) in expectedHeaders { XCTAssertEqual(request.value(forHTTPHeaderField: name), value) }
        var messages = try XCTUnwrap(object["messages"] as? [[String: Any]])
        messages.append(["role": "assistant", "content": "Continue literal text"])
        object["messages"] = messages; object.removeValue(forKey: "max_tokens"); object["max_completion_tokens"] = 48
        let continuationBody = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        let continuationRequest = try outbound(ciProvider(), secret: access.token, body: continuationBody)
        XCTAssertEqual(continuationRequest.value(forHTTPHeaderField: "X-Initiator"), "agent")
        XCTAssertEqual(continuationRequest.httpBody, continuationBody)
        let paths = await sender.paths
        XCTAssertEqual(paths, [CIFixture.exchangePath], "Request construction must not perform inference")
    }

    func testTokenBrokerSingleFlightsConcurrentExchangeAndReusesFreshAccess() async throws {
        let callers = 12
        let reachedBroker = expectation(description: "Every caller entered the broker before exchange completes")
        reachedBroker.expectedFulfillmentCount = callers
        let enteredExchange = expectation(description: "Exchange is held in the offline sender")
        let gate = CIGate()
        let clock = CIClock(observeFirst: callers, onRead: { reachedBroker.fulfill() })
        let sender = CISender([CIStep(path: CIFixture.exchangePath, reply: try ciAccessReply(),
                                      gate: gate, entered: enteredExchange)])
        let broker = CopilotTokenBroker(api: CopilotAPI(send: { try await sender.send($0, limit: $1) }), now: clock.now)
        let serialized = try ciCredential().serialized()
        let tasks = (0..<callers).map { _ in Task { try await broker.access(for: serialized) } }
        await fulfillment(of: [reachedBroker, enteredExchange], timeout: 3)
        let pendingPaths = await sender.paths
        XCTAssertEqual(pendingPaths, [CIFixture.exchangePath], "Concurrent misses must share one exchange")
        await gate.release()
        for task in tasks {
            let access = try await task.value
            XCTAssertTrue(access.token == CIFixture.access, "All waiters must receive exchanged access")
            XCTAssertEqual(access.expiresAt, Date(timeIntervalSince1970: CIFixture.epoch + 3600))
        }
        clock.advance(29)
        let reused = try await broker.access(for: serialized)
        XCTAssertTrue(reused.token == CIFixture.access, "A fresh access token must be reused")
        let finalPaths = await sender.paths
        XCTAssertEqual(finalPaths, [CIFixture.exchangePath])
    }

    func testExpiredAccessNeverFallsBackAfterExchangeFailure() async throws {
        let clock = CIClock()
        let sender = CISender([
            CIStep(path: CIFixture.exchangePath, reply: try ciAccessReply(expiresAt: CIFixture.epoch + 60)),
            CIStep(path: CIFixture.exchangePath, reply: try ciReply([:], status: 503))
        ])
        let broker = CopilotTokenBroker(api: CopilotAPI(send: { try await sender.send($0, limit: $1) }), now: clock.now)
        let serialized = try ciCredential().serialized()
        let initial = try await broker.access(for: serialized)
        XCTAssertTrue(initial.token == CIFixture.access)
        clock.advance(61)
        await assertAuthFailure(.unavailable) { _ = try await broker.access(for: serialized) }
        await assertAuthFailure(.unavailable) { _ = try await broker.access(for: serialized) }
        let paths = await sender.paths
        XCTAssertEqual(paths, [CIFixture.exchangePath, CIFixture.exchangePath],
                       "Failure must neither return expired access nor bypass the failure cooldown")
    }

    func testTokenBrokerCooldownBlocksRepeatedExchangeUntilExactBoundary() async throws {
        let cases: [(Int, CopilotAuthError, TimeInterval)] = [
            (429, .rateLimited, 120), (401, .invalidCredential, 300),
            (403, .denied, 300), (503, .unavailable, 30)
        ]
        for (status, error, cooldown) in cases {
            let clock = CIClock()
            let sender = CISender([
                CIStep(path: CIFixture.exchangePath, reply: try ciReply([:], status: status)),
                CIStep(path: CIFixture.exchangePath, reply: try ciAccessReply())
            ])
            let broker = CopilotTokenBroker(api: CopilotAPI(send: { try await sender.send($0, limit: $1) }), now: clock.now)
            let serialized = try ciCredential().serialized()
            await assertAuthFailure(error) { _ = try await broker.access(for: serialized) }
            await assertAuthFailure(error) { _ = try await broker.access(for: serialized) }
            clock.advance(cooldown - 1)
            await assertAuthFailure(error) { _ = try await broker.access(for: serialized) }
            let blockedPaths = await sender.paths
            XCTAssertEqual(blockedPaths.count, 1, "Cooldown must suppress repeated token exchange")
            clock.advance(1)
            let access = try await broker.access(for: serialized)
            XCTAssertTrue(access.token == CIFixture.access)
            let paths = await sender.paths
            XCTAssertEqual(paths, [CIFixture.exchangePath, CIFixture.exchangePath])
        }
    }

    @MainActor
    func testLoginSlowDownExtendsDeterministicPollingIntervalsBeforeIdentityAndExchange() async throws {
        let clock = CIClock()
        let sender = CISender([
            CIStep(path: "/login/device/code", reply: try ciDeviceReply()),
            CIStep(path: CIFixture.pollPath, reply: try ciReply(["error": "slow_down"])),
            CIStep(path: CIFixture.pollPath, reply: try ciReply(["error": "authorization_pending"])),
            CIStep(path: CIFixture.pollPath, reply: try ciReply(["access_token": CIFixture.oauth, "token_type": "bearer"])),
            CIStep(path: "/user", reply: try ciReply(["id": 42, "login": "offline-user"])),
            CIStep(path: CIFixture.exchangePath, reply: try ciAccessReply())
        ])
        let model = CopilotLoginModel(api: CopilotAPI(send: { try await sender.send($0, limit: $1) }),
                                      now: clock.now, sleep: { clock.advanceForSleep($0) })
        defer { model.cancel() }
        XCTAssertEqual(model.phase, .idle)
        XCTAssertNil(model.credentialForCommit())
        model.start()
        XCTAssertEqual(model.phase, .requesting)
        await waitForPhase(.ready, model: model)
        XCTAssertEqual(clock.sleepIntervals, [5, 10, 10], "slow_down adds five seconds to subsequent poll intervals")
        XCTAssertEqual(model.identity, CIFixture.identity)
        XCTAssertTrue(model.credentialForCommit()?.githubToken == CIFixture.oauth)
        XCTAssertTrue(model.userCode.isEmpty)
        XCTAssertNil(model.verificationURL)
        let paths = await sender.paths
        XCTAssertEqual(paths, ["/login/device/code", CIFixture.pollPath, CIFixture.pollPath,
                               CIFixture.pollPath, "/user", CIFixture.exchangePath],
                       "Identity and access checks must occur only after OAuth authorization")
    }

    @MainActor
    func testLoginCancelDiscardsLateSuccessfulExchangeWithoutPublishingCredential() async throws {
        let clock = CIClock()
        let gate = CIGate()
        let entered = expectation(description: "Authorized access check is held before its response")
        let returned = expectation(description: "Late access response leaves the offline sender")
        let sender = CISender([
            CIStep(path: "/login/device/code", reply: try ciDeviceReply()),
            CIStep(path: CIFixture.pollPath, reply: try ciReply(["access_token": CIFixture.oauth])),
            CIStep(path: "/user", reply: try ciReply(["id": 42, "login": "offline-user"])),
            CIStep(path: CIFixture.exchangePath, reply: try ciAccessReply(), gate: gate,
                   entered: entered, returned: returned)
        ])
        let model = CopilotLoginModel(api: CopilotAPI(send: { try await sender.send($0, limit: $1) }),
                                      now: clock.now, sleep: { clock.advanceForSleep($0) })
        defer { model.cancel() }
        model.start()
        await fulfillment(of: [entered], timeout: 3)
        XCTAssertEqual(model.phase, .checking)
        model.cancel()
        XCTAssertEqual(model.phase, .cancelled)
        let unexpectedPhase = expectation(description: "Cancelled transaction must never publish a late phase")
        unexpectedPhase.isInverted = true
        let observation = model.$phase.sink { phase in
            if phase != .cancelled { unexpectedPhase.fulfill() }
        }
        await gate.release()
        await fulfillment(of: [returned], timeout: 3)
        await fulfillment(of: [unexpectedPhase], timeout: 0.1)
        withExtendedLifetime(observation) {}
        XCTAssertEqual(model.phase, .cancelled)
        XCTAssertNil(model.identity)
        XCTAssertNil(model.credentialForCommit())
        XCTAssertTrue(model.userCode.isEmpty)
        XCTAssertNil(model.verificationURL)
        let paths = await sender.paths
        XCTAssertEqual(paths, ["/login/device/code", CIFixture.pollPath, "/user", CIFixture.exchangePath])
    }

    @MainActor
    func testAuthorizedExchangeFailureRetriesOnlyChecksAndNeverRepollsOAuth() async throws {
        let clock = CIClock()
        let sender = CISender([
            CIStep(path: "/login/device/code", reply: try ciDeviceReply()),
            CIStep(path: CIFixture.pollPath, reply: try ciReply(["access_token": CIFixture.oauth])),
            CIStep(path: "/user", reply: try ciReply(["id": 42, "login": "offline-user"])),
            CIStep(path: CIFixture.exchangePath, reply: try ciReply([:], status: 503)),
            CIStep(path: "/user", reply: try ciReply(["id": 42, "login": "offline-user"])),
            CIStep(path: CIFixture.exchangePath, reply: try ciAccessReply())
        ])
        let model = CopilotLoginModel(api: CopilotAPI(send: { try await sender.send($0, limit: $1) }),
                                      now: clock.now, sleep: { clock.advanceForSleep($0) })
        defer { model.cancel() }
        model.start()
        await waitForPhase(.retryCheck, model: model)
        XCTAssertNil(model.credentialForCommit())
        XCTAssertNil(model.identity)
        XCTAssertTrue(model.userCode.isEmpty)
        XCTAssertNil(model.verificationURL)
        model.retryCheck()
        XCTAssertEqual(model.phase, .checking)
        model.retryCheck() // Repeated taps during checking must not start another check.
        await waitForPhase(.ready, model: model)
        let credential = try XCTUnwrap(model.credentialForCommit())
        XCTAssertTrue(credential.isValid)
        XCTAssertTrue(credential.githubToken == CIFixture.oauth)
        XCTAssertEqual(credential.identity, CIFixture.identity)
        XCTAssertEqual(clock.sleepIntervals, [5], "Completed device authorization must never restart polling")
        let paths = await sender.paths
        XCTAssertEqual(paths, ["/login/device/code", CIFixture.pollPath, "/user", CIFixture.exchangePath,
                               "/user", CIFixture.exchangePath])
    }

    func testNativeResponsesOutboundUsesPinnedResponsesEndpointAndBoundToken() throws {
        let provider = ciProvider()
        let body = try JSONSerialization.data(withJSONObject: ["model": "model-a", "input": "offline text"])
        let request = try outbound(provider, secret: CIFixture.access, body: body, kind: .responses, routedModel: "model-a")
        XCTAssertEqual(request.url?.absoluteString, "https://api.githubcopilot.com/responses")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer " + CIFixture.access)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/json")
        XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"), "GitHubCopilotChat/0.68.0")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Editor-Version"), "vscode/1.140.0")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Editor-Plugin-Version"), "copilot-chat/0.68.0")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Copilot-Integration-Id"), "vscode-chat")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Openai-Intent"), "conversation-edits")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Initiator"), "user")
        let sent = try XCTUnwrap(request.httpBody)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: sent) as? [String: Any])
        XCTAssertEqual(object["model"] as? String, "model-a")
        XCTAssertEqual(object["input"] as? String, "offline text")
        XCTAssertEqual(object["store"] as? Bool, false)
        XCTAssertNil(object["messages"])
        XCTAssertNil(request.value(forHTTPHeaderField: "Copilot-Vision-Request"))
    }

    func testResponsesRouteModelMustMatchResolvedProviderModel() throws {
        let body = try JSONSerialization.data(withJSONObject: ["model": "model-a", "input": "offline text"])
        XCTAssertThrowsError(try outbound(ciProvider(), secret: CIFixture.access, body: body,
            kind: .responses, routedModel: "model-b"))
        var changed = ciProvider(); changed.defaultHeaders = ["X-Unsafe": "blocked"]
        XCTAssertThrowsError(try outbound(changed, secret: CIFixture.access, body: body, kind: .responses, routedModel: "model-a"))
        let streaming = try outbound(ciProvider(), secret: CIFixture.access,
            body: try JSONSerialization.data(withJSONObject: ["model": "model-a", "input": "offline text", "stream": true]),
            kind: .responses, streaming: true, routedModel: "model-a")
        XCTAssertEqual(streaming.value(forHTTPHeaderField: "Accept"), "text/event-stream")
    }

    func testCopilotResponsesNativeTextPolicyRejectsToolsImagesStateAndReasoning() throws {
        for key in ["tools", "tool_choice", "parallel_tool_calls", "previous_response_id", "conversation",
                    "include", "reasoning", "store"] {
            var object: [String: Any] = ["model": "model-a", "input": "offline"]
            object[key] = key == "store" ? true as Any : NSNull()
            let data = try JSONSerialization.data(withJSONObject: object)
            XCTAssertThrowsError(try CopilotResponsesPolicy.prepare(data, streaming: false), "Must reject \(key)")
        }
        let image = try JSONSerialization.data(withJSONObject: ["model": "model-a", "input": [["role": "user",
            "content": [["type": "input_image", "image_url": "data:image/png;base64,AAAA"]]]]])
        XCTAssertThrowsError(try CopilotResponsesPolicy.prepare(image, streaming: false))
    }

    private func outbound(_ provider: Provider, secret: String, body: Data, kind: GatewayProtocol = .chat,
                          incoming: [String: String] = [:], streaming: Bool = false, routedModel: String? = nil) throws -> URLRequest {
        try GatewayOutboundPolicy.request(provider: provider, secret: secret, protocolKind: kind, body: body,
                                          streaming: streaming, incomingHeaders: incoming, ownPort: 18765, timeout: 15,
                                          routedModel: routedModel)
    }

    private func assertAuthFailure(_ expected: CopilotAuthError,
                                   operation: () async throws -> Void,
                                   file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await operation()
            XCTFail("Expected a safe authorization failure, not cached access", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? CopilotAuthError, expected, file: file, line: line)
        }
    }

    @MainActor
    private func waitForPhase(_ phase: CopilotLoginModel.Phase, model: CopilotLoginModel,
                              file: StaticString = #filePath, line: UInt = #line) async {
        if model.phase == phase { return }
        let reached = expectation(description: "Login reached expected phase")
        reached.assertForOverFulfill = false
        let observation = model.$phase.sink { if $0 == phase { reached.fulfill() } }
        await fulfillment(of: [reached], timeout: 3)
        withExtendedLifetime(observation) {}
        XCTAssertEqual(model.phase, phase, file: file, line: line)
    }
}
