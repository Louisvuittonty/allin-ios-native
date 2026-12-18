import XCTest
import Foundation
import Network
@testable import AllInIOS

private actor CopilotGatewayAPIStub {
    let reply: CopilotHTTPReply
    let entered: XCTestExpectation?
    let gate: CopilotGatewayGate?
    private(set) var requests: [URLRequest] = []
    init(reply: CopilotHTTPReply, entered: XCTestExpectation? = nil, gate: CopilotGatewayGate? = nil) {
        self.reply = reply; self.entered = entered; self.gate = gate
    }
    func send(_ request: URLRequest, limit: Int) async throws -> CopilotHTTPReply {
        requests.append(request); entered?.fulfill()
        if let gate { await gate.wait() }
        return reply
    }
}

private actor CopilotGatewayGate {
    private var open = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if open { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func release() {
        open = true; let current = waiters; waiters.removeAll()
        current.forEach { $0.resume() }
    }
}

private actor CopilotGatewayConfigBox {
    private var value: GatewayRuntimeConfig
    init(_ value: GatewayRuntimeConfig) { self.value = value }
    func read() -> GatewayRuntimeConfig { value }
    func set(_ newValue: GatewayRuntimeConfig) { value = newValue }
}

private actor CopilotGatewayInferenceStub {
    enum Result { case reply(CopilotDispatchReply), unknown }
    private let result: Result
    private(set) var requests: [URLRequest] = []
    init(_ result: Result) { self.result = result }
    func send(_ request: URLRequest) throws -> CopilotDispatchReply {
        requests.append(request)
        switch result {
        case .reply(let reply): return reply
        case .unknown: throw URLError(.networkConnectionLost)
        }
    }
}

private actor CopilotGatewayUsageStub {
    private(set) var records: [UsageRecord] = []
    func append(_ record: UsageRecord) { records.append(record) }
}
private final class CopilotGatewayReady: @unchecked Sendable {
    let expectation = XCTestExpectation(description: "Copilot test listener ready")
}

final class CopilotGatewayTests: XCTestCase {
    private let oauth = "github-oauth-e2e-offline-fixture-0001"
    private let access = "copilot-short-access-e2e-fixture-0001"

    private func setup() throws -> (GatewayRuntimeConfig, String) {
        let identity = CopilotIdentity(id: "42001", login: "offline-user")
        let credential = try CopilotCredential(githubToken: oauth, identity: identity).serialized()
        var account = ProviderAccount(id: "copilot-account", name: identity.login, secretRef: "copilot-secret")
        account.copilotIdentity = identity
        var provider = Provider(id: "copilot", name: "GitHub Copilot", endpoint: ProviderCredentialPolicy.copilotBase,
                                models: ["model-a"], accounts: [account])
        provider.serviceKind = .githubCopilot
        var state = PersistentState(); state.gateway.enabled = true; state.privacy.enabled = false
        state.providers = [provider]
        let config = GatewayRuntimeConfig(state: state, gatewayKey: "offline-gateway-key", secrets: ["copilot-secret": credential])
        return (config, credential)
    }

    private func apiStub(_ gate: CopilotGatewayGate? = nil, entered: XCTestExpectation? = nil) throws -> CopilotGatewayAPIStub {
        // The API requires whole Unix seconds; a fractional Date would fail before mock inference.
        let body = try JSONSerialization.data(withJSONObject: ["token": access,
            "expires_at": Int(Date().timeIntervalSince1970) + 3600])
        return CopilotGatewayAPIStub(reply: CopilotHTTPReply(status: 200, contentType: "application/json", body: body),
                                     entered: entered, gate: gate)
    }

    private func response() throws -> CopilotDispatchReply {
        let body = try JSONSerialization.data(withJSONObject: ["id": "offline-completion", "choices": [[
            "index": 0, "message": ["role": "assistant", "content": "offline answer"], "finish_reason": "stop"
        ]]])
        return CopilotDispatchReply(status: 200, contentType: "application/json", body: body)
    }

    private func streamBody(completed: Bool) -> Data {
        var value = Data("data: {\"id\":\"offline-stream\",\"choices\":[]}\n\n".utf8)
        if completed { value.append(Data("data: [DONE]\n\n".utf8)) }
        return value
    }

    private func startServer(config: @escaping () async -> GatewayRuntimeConfig,
                             broker: CopilotTokenBroker,
                             inference: CopilotGatewayInferenceStub,
                             usage: @escaping (UsageRecord) async -> Void = { _ in }) async throws -> (GatewayHTTPServer, UInt16) {
        let ready = CopilotGatewayReady()
        let server = try GatewayHTTPServer(port: 0, configuration: { await config() }, usage: usage,
            status: { running, _ in if running { ready.expectation.fulfill() } }, copilotTokens: broker,
            copilotDispatcher: { request in try await inference.send(request) })
        try server.start()
        await fulfillment(of: [ready.expectation], timeout: 3)
        return (server, try XCTUnwrap(server.boundPort))
    }

    private func request(_ port: UInt16, model: String = "copilot/model-a", streaming: Bool = false) throws -> URLRequest {
        var request = URLRequest(url: try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/v1/chat/completions")), timeoutInterval: 8)
        request.httpMethod = "POST"
        request.setValue("Bearer offline-gateway-key", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["model": model, "stream": streaming,
            "messages": [["role": "user", "content": "offline plain text"]]])
        return request
    }

    func testNativeTextGatewayUsesExchangedTokenAndNeverExposesGitHubCredential() async throws {
        let (config, credential) = try setup()
        let auth = try apiStub()
        let broker = CopilotTokenBroker(api: CopilotAPI(send: { try await auth.send($0, limit: $1) }))
        let inference = CopilotGatewayInferenceStub(.reply(try response()))
        let (server, port) = try await startServer(config: { config }, broker: broker, inference: inference)
        defer { server.stop() }
        let (data, rawResponse) = try await URLSession(configuration: .ephemeral).data(for: request(port))
        let http = try XCTUnwrap(rawResponse as? HTTPURLResponse)
        XCTAssertEqual(http.statusCode, 200)
        let decoded = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(decoded["id"] as? String, "offline-completion")
        let authCalls = await auth.requests
        XCTAssertEqual(authCalls.count, 1)
        XCTAssertEqual(authCalls.first?.url?.absoluteString, "https://api.github.com/copilot_internal/v2/token")
        XCTAssertEqual(authCalls.first?.value(forHTTPHeaderField: "Authorization"), "Bearer " + oauth)
        let inferenceCalls = await inference.requests
        XCTAssertEqual(inferenceCalls.count, 1)
        let upstream = try XCTUnwrap(inferenceCalls.first)
        XCTAssertEqual(upstream.url?.absoluteString, "https://api.githubcopilot.com/chat/completions")
        XCTAssertEqual(upstream.value(forHTTPHeaderField: "Authorization"), "Bearer " + access)
        XCTAssertNil(upstream.value(forHTTPHeaderField: "Cookie"))
        XCTAssertEqual(upstream.value(forHTTPHeaderField: "Copilot-Integration-Id"), "vscode-chat")
        XCTAssertEqual(upstream.value(forHTTPHeaderField: "X-Initiator"), "user")
        XCTAssertFalse(String(describing: upstream.allHTTPHeaderFields ?? [:]).contains(oauth))
        XCTAssertFalse(String(describing: upstream.allHTTPHeaderFields ?? [:]).contains(credential))
        let sent = try XCTUnwrap(upstream.httpBody)
        XCTAssertEqual((try JSONSerialization.jsonObject(with: sent) as? [String: Any])?["model"] as? String, "model-a")
    }

    func testUnknownCopilotInferenceOutcomeIsNotReplayedToFailoverProvider() async throws {
        let (base, _) = try setup()
        let loopback = try LoopbackUpstream(mode: .json); try await loopback.start(); defer { loopback.stop() }
        var generic = Provider(id: "generic", name: "Generic", endpoint: "http://127.0.0.1:\(loopback.port)/v1",
                              models: ["model-b"], accounts: [ProviderAccount(id: "generic-account", name: "generic", secretRef: "generic-secret")])
        generic.enabled = true
        var state = base.state; state.providers.append(generic)
        let groupID = "copilot-first-fallback"
        state.groups = [RouteGroup(id: groupID, name: "Copilot first", strategy: .failover, members: [
            RouteMember(providerID: "copilot", model: "model-a"), RouteMember(providerID: "generic", model: "model-b")
        ])]
        let config = GatewayRuntimeConfig(state: state, gatewayKey: base.gatewayKey,
            secrets: ["copilot-secret": base.secrets["copilot-secret"]!, "generic-secret": "ordinary-api-key-fixture"])
        let auth = try apiStub()
        let broker = CopilotTokenBroker(api: CopilotAPI(send: { try await auth.send($0, limit: $1) }))
        let inference = CopilotGatewayInferenceStub(.unknown)
        let (server, port) = try await startServer(config: { config }, broker: broker, inference: inference)
        defer { server.stop() }
        let (_, rawResponse) = try await URLSession(configuration: .ephemeral).data(for: request(port, model: "group/\(groupID)"))
        XCTAssertEqual(try XCTUnwrap(rawResponse as? HTTPURLResponse).statusCode, 502)
        let copilotCalls = await inference.requests
        XCTAssertEqual(copilotCalls.count, 1)
        XCTAssertEqual(loopback.requestCount, 0, "Unknown inference completion must never trigger another provider dispatch")
        let authCalls = await auth.requests
        XCTAssertEqual(authCalls.count, 1, "Only token exchange is safe to single-flight; no hidden retry")
    }

    func testCopilotNativeSSEPreservesBytesAndRequiresDoneMarker() async throws {
        let (config, _) = try setup()
        let auth = try apiStub()
        let broker = CopilotTokenBroker(api: CopilotAPI(send: { try await auth.send($0, limit: $1) }))
        let expected = streamBody(completed: true)
        let inference = CopilotGatewayInferenceStub(.reply(CopilotDispatchReply(status: 200,
            contentType: "text/event-stream; charset=utf-8", body: expected)))
        let (server, port) = try await startServer(config: { config }, broker: broker, inference: inference)
        defer { server.stop() }
        let session = URLSession(configuration: .ephemeral); defer { session.invalidateAndCancel() }
        let (received, rawResponse) = try await session.data(for: request(port, streaming: true))
        let response = try XCTUnwrap(rawResponse as? HTTPURLResponse)
        XCTAssertEqual(response.statusCode, 200)
        XCTAssertEqual(response.value(forHTTPHeaderField: "Content-Type"), "text/event-stream")
        XCTAssertEqual(received, expected, "Copilot SSE must be relayed byte-for-byte")
        let sent = await inference.requests
        XCTAssertEqual(sent.count, 1)
        XCTAssertEqual(sent.first?.value(forHTTPHeaderField: "Accept"), "text/event-stream")
        let body = try XCTUnwrap(sent.first?.httpBody)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(json["stream"] as? Bool, true)
    }

    func testIncompleteCopilotSSEIsUnknownAndNeverFallsBack() async throws {
        let (base, _) = try setup()
        let loopback = try LoopbackUpstream(mode: .json); try await loopback.start(); defer { loopback.stop() }
        let generic = Provider(id: "generic", name: "Generic", endpoint: "http://127.0.0.1:\(loopback.port)/v1",
            models: ["model-b"], accounts: [ProviderAccount(id: "generic-account", name: "generic", secretRef: "generic-secret")])
        var state = base.state; state.providers.append(generic)
        let groupID = "copilot-stream-fallback"
        state.groups = [RouteGroup(id: groupID, name: "Copilot stream first", strategy: .failover, members: [
            RouteMember(providerID: "copilot", model: "model-a"), RouteMember(providerID: "generic", model: "model-b")
        ])]
        let config = GatewayRuntimeConfig(state: state, gatewayKey: base.gatewayKey,
            secrets: ["copilot-secret": base.secrets["copilot-secret"]!, "generic-secret": "ordinary-api-key-fixture"])
        let auth = try apiStub()
        let broker = CopilotTokenBroker(api: CopilotAPI(send: { try await auth.send($0, limit: $1) }))
        let inference = CopilotGatewayInferenceStub(.reply(CopilotDispatchReply(status: 200,
            contentType: "text/event-stream", body: streamBody(completed: false))))
        let usage = CopilotGatewayUsageStub()
        let (server, port) = try await startServer(config: { config }, broker: broker, inference: inference,
            usage: { await usage.append($0) })
        defer { server.stop() }
        let session = URLSession(configuration: .ephemeral); defer { session.invalidateAndCancel() }
        do { _ = try await session.data(for: request(port, model: "group/\(groupID)", streaming: true)) }
        catch { /* The gateway intentionally closes an incomplete chunked stream. */ }
        let sent = await inference.requests
        XCTAssertEqual(sent.count, 1)
        XCTAssertEqual(loopback.requestCount, 0, "An incomplete stream must not replay on a fallback route")
        let records = await usage.records
        XCTAssertEqual(records.last?.executionState, .unknownAfterDispatch)
        XCTAssertEqual(records.last?.streamCompleted, false)
    }

    func testConfigurationChangeDuringTokenExchangePreventsAnyInferenceDispatch() async throws {
        let (initial, _) = try setup()
        let box = CopilotGatewayConfigBox(initial)
        let entered = expectation(description: "Token exchange held before authorization completes")
        let gate = CopilotGatewayGate()
        let auth = try apiStub(gate, entered: entered)
        let broker = CopilotTokenBroker(api: CopilotAPI(send: { try await auth.send($0, limit: $1) }))
        let inference = CopilotGatewayInferenceStub(.reply(try response()))
        let (server, port) = try await startServer(config: { await box.read() }, broker: broker, inference: inference)
        defer { server.stop() }
        let session = URLSession(configuration: .ephemeral)
        let task = Task { try await session.data(for: request(port)) }
        await fulfillment(of: [entered], timeout: 3)
        var changed = initial; changed.state.privacy.maskEmails.toggle()
        await box.set(changed)
        await gate.release()
        let (_, rawResponse) = try await task.value
        XCTAssertEqual(try XCTUnwrap(rawResponse as? HTTPURLResponse).statusCode, 409)
        let inferenceCalls = await inference.requests
        XCTAssertTrue(inferenceCalls.isEmpty, "Stale privacy policy must fail closed before inference")
    }
}
