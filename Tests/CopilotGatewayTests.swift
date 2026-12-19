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

private final class CopilotGatewayTransportStub: @unchecked Sendable, GatewayTransporting {
    let headers: UpstreamHeaders
    let chunks: [Data]
    private var index = 0
    private(set) var request: URLRequest?
    private(set) var cancelled = false
    init(headers: UpstreamHeaders, chunks: [Data]) { self.headers = headers; self.chunks = chunks }
    func open(_ request: URLRequest) async throws -> UpstreamHeaders {
        self.request = request
        return headers
    }
    func next() async throws -> Data? {
        guard index < chunks.count else { return nil }
        defer { index += 1 }
        return chunks[index]
    }
    func cancel() { cancelled = true }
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

    private func nativeResponse(status: String, output: [[String: Any]]) throws -> CopilotDispatchReply {
        let body = try JSONSerialization.data(withJSONObject: ["id": "offline-response", "object": "response",
            "status": status, "error": NSNull(), "output": output])
        return CopilotDispatchReply(status: 200, contentType: "application/json", body: body)
    }

    private func streamBody(completed: Bool) -> Data {
        var value = Data("data: {\"id\":\"offline-stream\",\"choices\":[]}\n\n".utf8)
        if completed { value.append(Data("data: [DONE]\n\n".utf8)) }
        return value
    }

    private func responsesStream(status: String? = "completed") throws -> Data {
        func frame(_ type: String, _ values: [String: Any]) throws -> Data {
            var object = values; object["type"] = type
            let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
            return Data(("event: \(type)\ndata: " + String(decoding: data, as: UTF8.self) + "\n\n").utf8)
        }
        var stream = Data()
        stream.append(Data(": keepalive\n\n".utf8))
        stream.append(try frame("response.created", ["sequence_number": 0, "response": [
            "id": "r-stream", "object": "response", "status": "in_progress", "store": false, "output": []]]))
        if status == "completed" {
            let item: [String: Any] = ["id": "msg-stream", "type": "message", "role": "assistant", "status": "completed",
                "content": [["type": "output_text", "text": "offline streamed text", "annotations": [Any]()]]]
            stream.append(try frame("response.output_item.added", ["sequence_number": 1, "output_index": 0,
                "item": ["id": "msg-stream", "type": "message", "role": "assistant", "status": "in_progress", "content": [Any]()]]))
            stream.append(try frame("response.output_text.delta", ["sequence_number": 2, "item_id": "msg-stream", "output_index": 0,
                "content_index": 0, "delta": "offline streamed text"]))
            stream.append(try frame("response.completed", ["sequence_number": 3, "response": ["id": "r-stream", "object": "response",
                "status": "completed", "output": [item]]]))
        } else if status == "incomplete" {
            stream.append(try frame("response.incomplete", ["sequence_number": 1, "response": ["id": "r-stream",
                "object": "response", "status": "incomplete", "output": []]]))
        } else if status == "failed" {
            stream.append(try frame("response.failed", ["sequence_number": 1, "response": ["id": "r-stream", "object": "response",
                "status": "failed", "error": ["code": "server_error", "message": "offline fixture"]]]))
        }
        return stream
    }

    private func startServer(config: @escaping () async -> GatewayRuntimeConfig,
                             broker: CopilotTokenBroker,
                             inference: CopilotGatewayInferenceStub,
                             usage: @escaping (UsageRecord) async -> Void = { _ in },
                             injectCopilotDispatcher: Bool = true,
                             transportFactory: @escaping GatewayTransportFactory = { GatewayTransport(networkPolicy: $0) }) async throws -> (GatewayHTTPServer, UInt16) {
        let ready = CopilotGatewayReady()
        let dispatcher: (@Sendable (URLRequest) async throws -> CopilotDispatchReply)?
        if injectCopilotDispatcher {
            dispatcher = { request in try await inference.send(request) }
        } else {
            dispatcher = nil
        }
        let server = try GatewayHTTPServer(port: 0, configuration: { await config() }, usage: usage,
            status: { running, _ in if running { ready.expectation.fulfill() } }, copilotTokens: broker,
            copilotDispatcher: dispatcher, transportFactory: transportFactory)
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

    private func responsesRequest(_ port: UInt16, model: String = "copilot/model-a", input: Any = "offline plain text",
                                  stream: Bool? = nil, extra: [String: Any] = [:]) throws -> URLRequest {
        var request = URLRequest(url: try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/v1/responses")), timeoutInterval: 8)
        request.httpMethod = "POST"
        request.setValue("Bearer offline-gateway-key", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var body: [String: Any] = ["model": model, "input": input]
        if let stream { body["stream"] = stream }
        extra.forEach { body[$0.key] = $0.value }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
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

    func testNativeCopilotResponsesIsPostedToResponsesAndPreservedWithoutChatProjection() async throws {
        let (config, credential) = try setup()
        let answer: [[String: Any]] = [["type": "message", "role": "assistant", "status": "completed",
            "content": [["type": "output_text", "text": "offline Responses answer", "annotations": [Any]()]]]]
        let auth = try apiStub()
        let broker = CopilotTokenBroker(api: CopilotAPI(send: { try await auth.send($0, limit: $1) }))
        let inference = CopilotGatewayInferenceStub(.reply(try nativeResponse(status: "completed", output: answer)))
        let (server, port) = try await startServer(config: { config }, broker: broker, inference: inference)
        defer { server.stop() }

        let (data, rawResponse) = try await URLSession(configuration: .ephemeral).data(for: responsesRequest(port))
        XCTAssertEqual(try XCTUnwrap(rawResponse as? HTTPURLResponse).statusCode, 200)
        let result = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(result["status"] as? String, "completed")
        XCTAssertEqual(result["object"] as? String, "response")
        let authCalls = await auth.requests
        XCTAssertEqual(authCalls.count, 1)
        let inferenceCalls = await inference.requests
        XCTAssertEqual(inferenceCalls.count, 1)
        let upstream = try XCTUnwrap(inferenceCalls.first)
        XCTAssertEqual(upstream.url?.absoluteString, "https://api.githubcopilot.com/responses")
        XCTAssertEqual(upstream.value(forHTTPHeaderField: "Authorization"), "Bearer " + access)
        XCTAssertEqual(upstream.value(forHTTPHeaderField: "Accept"), "application/json")
        XCTAssertEqual(upstream.value(forHTTPHeaderField: "X-Initiator"), "user")
        XCTAssertFalse(String(describing: upstream.allHTTPHeaderFields ?? [:]).contains(oauth))
        XCTAssertFalse(String(describing: upstream.allHTTPHeaderFields ?? [:]).contains(credential))
        let sent = try XCTUnwrap(upstream.httpBody)
        let sentObject = try XCTUnwrap(JSONSerialization.jsonObject(with: sent) as? [String: Any])
        XCTAssertEqual(sentObject["model"] as? String, "model-a")
        XCTAssertEqual(sentObject["input"] as? String, "offline plain text")
        XCTAssertEqual(sentObject["store"] as? Bool, false)
        XCTAssertNil(sentObject["messages"])
    }

    func testUnsupportedCopilotToolRequestFallsBackBeforeDispatchToNativeResponsesProvider() async throws {
        let (base, _) = try setup()
        let loopback = try LoopbackUpstream(mode: .json); try await loopback.start(); defer { loopback.stop() }
        var generic = Provider(id: "generic", name: "Generic Responses", endpoint: "http://127.0.0.1:\(loopback.port)/v1",
            models: ["model-b"], accounts: [ProviderAccount(id: "generic-account", name: "generic", secretRef: "generic-secret")])
        generic.enabled = true; generic.protocolKind = .responses
        var state = base.state; state.providers.append(generic)
        let groupID = "copilot-tool-rejected-first"
        state.groups = [RouteGroup(id: groupID, name: "Copilot first", strategy: .failover, members: [
            RouteMember(providerID: "copilot", model: "model-a"), RouteMember(providerID: "generic", model: "model-b")
        ])]
        let config = GatewayRuntimeConfig(state: state, gatewayKey: base.gatewayKey,
            secrets: ["copilot-secret": base.secrets["copilot-secret"]!, "generic-secret": "ordinary-api-key-fixture"])
        let auth = try apiStub()
        let broker = CopilotTokenBroker(api: CopilotAPI(send: { try await auth.send($0, limit: $1) }))
        let inference = CopilotGatewayInferenceStub(.reply(try response()))
        let (server, port) = try await startServer(config: { config }, broker: broker, inference: inference)
        defer { server.stop() }

        let (_, rawResponse) = try await URLSession(configuration: .ephemeral).data(for: responsesRequest(port,
            model: "group/\(groupID)", extra: ["tools": [["type": "function", "name": "offline"]]]))
        XCTAssertEqual(try XCTUnwrap(rawResponse as? HTTPURLResponse).statusCode, 200)
        let authCalls = await auth.requests
        let inferenceCalls = await inference.requests
        XCTAssertTrue(authCalls.isEmpty, "Unsupported Copilot tools are rejected before token exchange")
        XCTAssertTrue(inferenceCalls.isEmpty, "Copilot candidate must not receive an unsupported tool request")
        XCTAssertEqual(loopback.requestCount, 1, "Safe pre-dispatch rejection may continue to generic Responses")
    }

    func testCopilotResponsesIncompleteIsReturnedWithoutRetry() async throws {
        let (base, _) = try setup()
        let loopback = try LoopbackUpstream(mode: .json); try await loopback.start(); defer { loopback.stop() }
        var generic = Provider(id: "generic", name: "Generic", endpoint: "http://127.0.0.1:\(loopback.port)/v1",
                              models: ["model-b"], accounts: [ProviderAccount(id: "generic-account", name: "generic", secretRef: "generic-secret")])
        generic.enabled = true
        var state = base.state; state.providers.append(generic)
        let groupID = "responses-copilot-first"
        state.groups = [RouteGroup(id: groupID, name: "Copilot first", strategy: .failover, members: [
            RouteMember(providerID: "copilot", model: "model-a"), RouteMember(providerID: "generic", model: "model-b")
        ])]
        let config = GatewayRuntimeConfig(state: state, gatewayKey: base.gatewayKey,
            secrets: ["copilot-secret": base.secrets["copilot-secret"]!, "generic-secret": "ordinary-api-key-fixture"])
        let auth = try apiStub()
        let broker = CopilotTokenBroker(api: CopilotAPI(send: { try await auth.send($0, limit: $1) }))
        let inference = CopilotGatewayInferenceStub(.reply(try nativeResponse(status: "incomplete", output: [])))
        let (server, port) = try await startServer(config: { config }, broker: broker, inference: inference)
        defer { server.stop() }

        let (_, rawResponse) = try await URLSession(configuration: .ephemeral).data(for:
            responsesRequest(port, model: "group/\(groupID)"))
        XCTAssertEqual(try XCTUnwrap(rawResponse as? HTTPURLResponse).statusCode, 200)
        let inferenceCalls = await inference.requests
        XCTAssertEqual(inferenceCalls.count, 1)
        XCTAssertEqual(inferenceCalls.first?.url?.path, "/responses")
        XCTAssertEqual(loopback.requestCount, 0, "Incomplete is a terminal response, not a reason to replay")
    }

    func testNativeCopilotResponsesSSEPreservesBytesAndRequiresNativeTerminal() async throws {
        let (config, _) = try setup()
        let auth = try apiStub()
        let broker = CopilotTokenBroker(api: CopilotAPI(send: { try await auth.send($0, limit: $1) }))
        let expected = try responsesStream()
        let inference = CopilotGatewayInferenceStub(.reply(CopilotDispatchReply(status: 200,
            contentType: "text/event-stream; charset=utf-8", body: expected)))
        let (server, port) = try await startServer(config: { config }, broker: broker, inference: inference)
        defer { server.stop() }
        let session = URLSession(configuration: .ephemeral); defer { session.invalidateAndCancel() }
        let (received, rawResponse) = try await session.data(for: responsesRequest(port, stream: true))
        XCTAssertEqual(try XCTUnwrap(rawResponse as? HTTPURLResponse).statusCode, 200)
        XCTAssertEqual(try XCTUnwrap(rawResponse as? HTTPURLResponse).value(forHTTPHeaderField: "Content-Type"), "text/event-stream")
        XCTAssertEqual(received, expected, "Native Responses SSE bytes must be preserved")
        let requests = await inference.requests
        let upstream = try XCTUnwrap(requests.first)
        XCTAssertEqual(upstream.url?.absoluteString, "https://api.githubcopilot.com/responses")
        XCTAssertEqual(upstream.value(forHTTPHeaderField: "Accept"), "text/event-stream")
        let body = try XCTUnwrap(upstream.httpBody)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(object["stream"] as? Bool, true)
        XCTAssertEqual(object["store"] as? Bool, false)
    }

    private func fragmented(_ data: Data) -> [Data] {
        var result: [Data] = []; var offset = 0
        let sizes = [1, 2, 7, 3, 19, 5, 41]
        var index = 0
        while offset < data.count {
            let end = min(data.count, offset + sizes[index % sizes.count])
            result.append(data.subdata(in: offset..<end)); offset = end; index += 1
        }
        return result
    }

    func testProductionCopilotResponsesSSELoopPreservesBytesAcrossChunks() async throws {
        let (config, _) = try setup()
        let auth = try apiStub()
        let broker = CopilotTokenBroker(api: CopilotAPI(send: { try await auth.send($0, limit: $1) }))
        let expected = Data(String(decoding: try responsesStream(), as: UTF8.self)
            .replacingOccurrences(of: "\n", with: "\r\n").utf8)
        let transport = CopilotGatewayTransportStub(
            headers: UpstreamHeaders(status: 200, contentType: "text/event-stream"), chunks: fragmented(expected))
        let inference = CopilotGatewayInferenceStub(.reply(try response()))
        let (server, port) = try await startServer(config: { config }, broker: broker, inference: inference,
            injectCopilotDispatcher: false, transportFactory: { _ in transport })
        defer { server.stop() }
        let session = URLSession(configuration: .ephemeral); defer { session.invalidateAndCancel() }
        let (received, rawResponse) = try await session.data(for: responsesRequest(port, stream: true))
        XCTAssertEqual(try XCTUnwrap(rawResponse as? HTTPURLResponse).statusCode, 200)
        XCTAssertEqual(received, expected, "Production GatewayTransport loop must preserve every SSE byte")
        let upstream = try XCTUnwrap(transport.request)
        XCTAssertEqual(upstream.url?.path, "/responses")
        XCTAssertEqual(upstream.value(forHTTPHeaderField: "Accept"), "text/event-stream")
        let inferenceRequests = await inference.requests
        XCTAssertTrue(inferenceRequests.isEmpty)
    }

    func testProductionCopilotResponsesTruncatedSSEIsUnknownAndNeverFallsBack() async throws {
        let (base, _) = try setup()
        let loopback = try LoopbackUpstream(mode: .json); try await loopback.start(); defer { loopback.stop() }
        var generic = Provider(id: "generic", name: "Generic Responses", endpoint: "http://127.0.0.1:\(loopback.port)/v1",
            models: ["model-b"], accounts: [ProviderAccount(id: "generic-account", name: "generic", secretRef: "generic-secret")])
        generic.enabled = true; generic.protocolKind = .responses
        var state = base.state; state.providers.append(generic)
        let groupID = "copilot-production-truncated"
        state.groups = [RouteGroup(id: groupID, name: "Copilot first", strategy: .failover, members: [
            RouteMember(providerID: "copilot", model: "model-a"), RouteMember(providerID: "generic", model: "model-b")
        ])]
        let config = GatewayRuntimeConfig(state: state, gatewayKey: base.gatewayKey,
            secrets: ["copilot-secret": base.secrets["copilot-secret"]!, "generic-secret": "ordinary-api-key-fixture"])
        let auth = try apiStub()
        let broker = CopilotTokenBroker(api: CopilotAPI(send: { try await auth.send($0, limit: $1) }))
        let expected = try responsesStream(status: nil)
        let transport = CopilotGatewayTransportStub(
            headers: UpstreamHeaders(status: 200, contentType: "text/event-stream"), chunks: fragmented(expected))
        let inference = CopilotGatewayInferenceStub(.reply(try response()))
        let usage = CopilotGatewayUsageStub()
        let (server, port) = try await startServer(config: { config }, broker: broker, inference: inference,
            usage: { await usage.append($0) }, injectCopilotDispatcher: false, transportFactory: { _ in transport })
        defer { server.stop() }
        let session = URLSession(configuration: .ephemeral); defer { session.invalidateAndCancel() }
        do { _ = try await session.data(for: responsesRequest(port, model: "group/\(groupID)", stream: true)) }
        catch { /* The production loop closes a started chunked response on unknown EOF. */ }
        XCTAssertEqual(loopback.requestCount, 0, "Production unknown SSE outcome must not replay to fallback")
        let records = await usage.records
        XCTAssertEqual(records.last?.executionState, .unknownAfterDispatch)
        XCTAssertEqual(records.last?.streamCompleted, false)
        XCTAssertNil(records.last?.responseTerminal)
    }

    func testIncompleteAndFailedCopilotResponsesSSEAreTerminalAndNeverFallBack() async throws {
        try await assertCopilotResponsesSSETerminal("incomplete")
        try await assertCopilotResponsesSSETerminal("failed")
    }

    private func assertCopilotResponsesSSETerminal(_ terminal: String) async throws {
        let (base, _) = try setup()
        let loopback = try LoopbackUpstream(mode: .json); try await loopback.start(); defer { loopback.stop() }
        var generic = Provider(id: "generic", name: "Generic Responses", endpoint: "http://127.0.0.1:\(loopback.port)/v1",
            models: ["model-b"], accounts: [ProviderAccount(id: "generic-account", name: "generic", secretRef: "generic-secret")])
        generic.enabled = true; generic.protocolKind = .responses
        var state = base.state; state.providers.append(generic)
        let groupID = "copilot-incomplete-stream"
        state.groups = [RouteGroup(id: groupID, name: "Copilot first", strategy: .failover, members: [
            RouteMember(providerID: "copilot", model: "model-a"), RouteMember(providerID: "generic", model: "model-b")
        ])]
        let config = GatewayRuntimeConfig(state: state, gatewayKey: base.gatewayKey,
            secrets: ["copilot-secret": base.secrets["copilot-secret"]!, "generic-secret": "ordinary-api-key-fixture"])
        let auth = try apiStub()
        let broker = CopilotTokenBroker(api: CopilotAPI(send: { try await auth.send($0, limit: $1) }))
        let inference = CopilotGatewayInferenceStub(.reply(CopilotDispatchReply(status: 200,
            contentType: "text/event-stream", body: try responsesStream(status: terminal))))
        let usage = CopilotGatewayUsageStub()
        let (server, port) = try await startServer(config: { config }, broker: broker, inference: inference,
            usage: { await usage.append($0) })
        defer { server.stop() }
        let session = URLSession(configuration: .ephemeral); defer { session.invalidateAndCancel() }
        let (_, rawResponse) = try await session.data(for: responsesRequest(port, model: "group/\(groupID)", stream: true))
        XCTAssertEqual(try XCTUnwrap(rawResponse as? HTTPURLResponse).statusCode, 200)
        XCTAssertEqual(loopback.requestCount, 0, "A valid \(terminal) terminal is not a replay permission")
        let inferenceRequests = await inference.requests
        XCTAssertEqual(inferenceRequests.count, 1)
        let records = await usage.records
        XCTAssertEqual(records.last?.responseTerminal, UsageResponseTerminal(rawValue: terminal))
        let expectedFailure: UsageFailureKind? = terminal == "failed" ? .upstreamServerError : nil
        XCTAssertEqual(records.last?.failureKind, expectedFailure)
        XCTAssertTrue(records.last?.hasValidDiagnosticFacts == true)
    }

    func testTruncatedCopilotResponsesSSEIsUnknownAndNeverFallsBack() async throws {
        let (base, _) = try setup()
        let loopback = try LoopbackUpstream(mode: .json); try await loopback.start(); defer { loopback.stop() }
        var generic = Provider(id: "generic", name: "Generic Responses", endpoint: "http://127.0.0.1:\(loopback.port)/v1",
            models: ["model-b"], accounts: [ProviderAccount(id: "generic-account", name: "generic", secretRef: "generic-secret")])
        generic.enabled = true; generic.protocolKind = .responses
        var state = base.state; state.providers.append(generic)
        let groupID = "copilot-truncated-stream"
        state.groups = [RouteGroup(id: groupID, name: "Copilot first", strategy: .failover, members: [
            RouteMember(providerID: "copilot", model: "model-a"), RouteMember(providerID: "generic", model: "model-b")
        ])]
        let config = GatewayRuntimeConfig(state: state, gatewayKey: base.gatewayKey,
            secrets: ["copilot-secret": base.secrets["copilot-secret"]!, "generic-secret": "ordinary-api-key-fixture"])
        let auth = try apiStub()
        let broker = CopilotTokenBroker(api: CopilotAPI(send: { try await auth.send($0, limit: $1) }))
        let inference = CopilotGatewayInferenceStub(.reply(CopilotDispatchReply(status: 200,
            contentType: "text/event-stream", body: try responsesStream(status: nil))))
        let usage = CopilotGatewayUsageStub()
        let (server, port) = try await startServer(config: { config }, broker: broker, inference: inference,
            usage: { await usage.append($0) })
        defer { server.stop() }
        let (_, rawResponse) = try await URLSession(configuration: .ephemeral).data(for:
            responsesRequest(port, model: "group/\(groupID)", stream: true))
        XCTAssertEqual(try XCTUnwrap(rawResponse as? HTTPURLResponse).statusCode, 502)
        XCTAssertEqual(loopback.requestCount, 0, "An unknown streamed outcome must not dispatch to fallback")
        let records = await usage.records
        XCTAssertEqual(records.last?.executionState, .unknownAfterDispatch)
        XCTAssertEqual(records.last?.streamCompleted, false)
    }

    func testStatefulCopilotResponsesStreamingRejectedBeforeTokenExchange() async throws {
        let (config, _) = try setup()
        let auth = CopilotGatewayAPIStub(reply: CopilotHTTPReply(status: 200, contentType: "application/json", body: Data("{}".utf8)))
        let broker = CopilotTokenBroker(api: CopilotAPI(send: { try await auth.send($0, limit: $1) }))
        let inference = CopilotGatewayInferenceStub(.reply(try response()))
        let (server, port) = try await startServer(config: { config }, broker: broker, inference: inference)
        defer { server.stop() }
        let (_, rawResponse) = try await URLSession(configuration: .ephemeral).data(for:
            responsesRequest(port, stream: true, extra: ["previous_response_id": "stateful"]))
        XCTAssertEqual(try XCTUnwrap(rawResponse as? HTTPURLResponse).statusCode, 422)
        let authCalls = await auth.requests
        let inferenceCalls = await inference.requests
        XCTAssertTrue(authCalls.isEmpty, "Unsupported streaming is rejected before obtaining an inference token")
        XCTAssertTrue(inferenceCalls.isEmpty, "Unsupported stream does not dispatch an upstream request")
    }

    func testInvalidCopilotResponsesTerminalIsUnknownAndNotReplayed() async throws {
        let (base, _) = try setup()
        let loopback = try LoopbackUpstream(mode: .json); try await loopback.start(); defer { loopback.stop() }
        var generic = Provider(id: "generic", name: "Generic", endpoint: "http://127.0.0.1:\(loopback.port)/v1",
                              models: ["model-b"], accounts: [ProviderAccount(id: "generic-account", name: "generic", secretRef: "generic-secret")])
        generic.enabled = true
        var state = base.state; state.providers.append(generic)
        let groupID = "invalid-responses-no-retry"
        state.groups = [RouteGroup(id: groupID, name: "Invalid response", strategy: .failover, members: [
            RouteMember(providerID: "copilot", model: "model-a"), RouteMember(providerID: "generic", model: "model-b")
        ])]
        let config = GatewayRuntimeConfig(state: state, gatewayKey: base.gatewayKey,
            secrets: ["copilot-secret": base.secrets["copilot-secret"]!, "generic-secret": "ordinary-api-key-fixture"])
        let auth = try apiStub()
        let broker = CopilotTokenBroker(api: CopilotAPI(send: { try await auth.send($0, limit: $1) }))
        let malformed = try CopilotDispatchReply(status: 200, contentType: "application/json",
            body: Data(#"{"status":"in_progress","output":[]}"#.utf8))
        let inference = CopilotGatewayInferenceStub(.reply(malformed))
        let usage = CopilotGatewayUsageStub()
        let (server, port) = try await startServer(config: { config }, broker: broker, inference: inference,
            usage: { await usage.append($0) })
        defer { server.stop() }
        let (_, rawResponse) = try await URLSession(configuration: .ephemeral).data(for:
            responsesRequest(port, model: "group/\(groupID)"))
        XCTAssertEqual(try XCTUnwrap(rawResponse as? HTTPURLResponse).statusCode, 502)
        XCTAssertEqual(loopback.requestCount, 0, "A dispatched invalid terminal cannot replay to fallback")
        let records = await usage.records
        XCTAssertEqual(records.last?.executionState, .unknownAfterDispatch)
        XCTAssertEqual(records.last?.failureKind, .transportOrProtocol)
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
