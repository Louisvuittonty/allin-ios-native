import XCTest
import Foundation
import Network
@testable import AllInIOS

final class GatewayTests: XCTestCase {
    func testIncrementalParserAndExactLength() throws {
        var parser = HTTPParser(maximumBodyBytes: 8)
        XCTAssertNil(try parser.append(Data("POST /v1/messages HTTP/1.1\r\nHost: 127.0.0.1:3425\r\nContent-Length: 2\r\n".utf8)))
        XCTAssertNil(try parser.append(Data("\r\n{".utf8)))
        XCTAssertEqual(parser.parsedHead?.path, "/v1/messages")
        XCTAssertEqual(try parser.append(Data("}".utf8))?.body, Data("{}".utf8))
        XCTAssertThrowsError(try parser.append(Data("GET / HTTP/1.1\r\n\r\n".utf8)))
    }
    func testParserRejectsSmugglingAndAmbiguousHeaders() {
        let cases = [
            "Content-Length: 1\r\nContent-Length: 1", "Content-Length: 1\r\ncontent-length: 2",
            "Content-Length: 1\r\nTransfer-Encoding: chunked", "Transfer-Encoding: chunked",
            "Content-Length: +1", "Content-Length: -1", "Content-Length: 1, 1",
            "Content-Length: 0\r\nAuthorization: a\r\nauthorization: b", "Content-Length : 0",
            "Content-Length: 0\r\n folded: value", "Content-Length: 0\r\nExpect: 100-continue"
        ]
        for headers in cases {
            var parser = HTTPParser()
            XCTAssertThrowsError(try parser.append(Data(("POST /v1/messages HTTP/1.1\r\nHost: 127.0.0.1:3425\r\n" + headers + "\r\n\r\n").utf8)), headers)
        }
        var parser = HTTPParser()
        XCTAssertThrowsError(try parser.append(Data("POST /v1/messages HTTP/1.1\r\nHost: 127.0.0.1:3425\r\nContent-Length: 0\r\n\r\nx".utf8)))
    }
    func testHeaderAndBodyLimitsAndTruncation() {
        var parser = HTTPParser(maximumBodyBytes: 4)
        XCTAssertThrowsError(try parser.append(Data("POST /v1/messages HTTP/1.1\r\nHost: localhost:3425\r\nContent-Length: 5\r\n\r\n".utf8)))
        parser = HTTPParser()
        XCTAssertThrowsError(try parser.append(Data(("GET /api/health HTTP/1.1\r\nX: " + String(repeating: "a", count: 16_384)).utf8)))
        parser = HTTPParser()
        XCTAssertThrowsError(try parser.append(Data("GET /api/health HTTP/1.1\r\nHost: localhost:3425\r\n".utf8), endOfStream: true))
    }
    func testHeaderAuthorizationRunsBeforeBodyAndSizeAdmission() throws {
        let config = makeConfig([])
        var parser = HTTPParser(maximumBodyBytes: 4)
        let head = "POST /v1/chat/completions HTTP/1.1\r\nHost: 127.0.0.1:3425\r\nContent-Length: 8000000\r\nContent-Type: application/json\r\n\r\n"
        XCTAssertThrowsError(try parser.append(Data(head.utf8), validateHead: {
            try GatewayIngressPolicy.authorize($0, config: config, port: 3425)
        })) { XCTAssertEqual(($0 as? GatewayFailure)?.status, 401) }
    }
    func testConstantTimeLengthDoesNotAliasModulo256() {
        XCTAssertTrue(GatewayAccessPolicy.constantTimeEqual("valid-key", "valid-key"))
        XCTAssertFalse(GatewayAccessPolicy.constantTimeEqual("", ""))
        XCTAssertFalse(GatewayAccessPolicy.constantTimeEqual("x" + String(repeating: "\0", count: 256), "x"))
        XCTAssertFalse(GatewayAccessPolicy.authenticated(["authorization": "Basic test"], key: "test"))
        XCTAssertFalse(GatewayAccessPolicy.authenticated(["authorization": "Bearer test", "x-api-key": "other"], key: "test"))
    }
    func testOnlySameOriginCanUseCORS() throws {
        XCTAssertEqual(try GatewayAccessPolicy.cors(["host": "127.0.0.1:3425", "origin": "http://127.0.0.1:3425"], port: 3425)["Access-Control-Allow-Origin"], "http://127.0.0.1:3425")
        for origin in ["null", "https://127.0.0.1:3425", "http://evil.example", "http://127.0.0.1:3426"] {
            XCTAssertThrowsError(try GatewayAccessPolicy.cors(["host": "127.0.0.1:3425", "origin": origin], port: 3425))
        }
        XCTAssertThrowsError(try GatewayAccessPolicy.cors(["host": "rebinding.example:3425"], port: 3425))
    }
    func testJSONRejectsDuplicateKeysDepthAndPreservesNativeBytes() throws {
        let raw = Data(#"{ "model" : "local/m", "messages":[{"role":"user","content":[{"type":"image_url","image_url":{"url":"data:image/png;base64,AA=="}}]}], "tools":[{"signature":"exact\\n"}], "thinking":{"signature":"opaque"} }"#.utf8)
        let document = try GatewayJSONDocument(raw)
        let replaced = try document.replacingModel("m")
        XCTAssertEqual(String(data: replaced, encoding: .utf8), String(data: raw, encoding: .utf8)?.replacingOccurrences(of: "\"local/m\"", with: "\"m\""))
        for invalid in [#"{"model":"a","model":"b"}"#, #"{"model":"a","m\u006fdel":"b"}"#,
                        "{\"model\":\"a\",\"input\":" + String(repeating: "[", count: 66) + "0" + String(repeating: "]", count: 66) + "}"] {
            XCTAssertThrowsError(try GatewayJSONDocument(Data(invalid.utf8)))
        }
    }
    func testBasicThreeProtocolTextRequestsAndStrictUnsupportedFields() throws {
        let chat: [String: Any] = ["model": "m", "messages": [["role": "system", "content": "system"], ["role": "user", "content": "hello"]], "max_tokens": 64]
        let messages = try ProtocolBridge.request(chat, from: .chat, to: .messages)
        XCTAssertEqual(messages["system"] as? String, "system")
        let responses = try ProtocolBridge.request(messages, from: .messages, to: .responses)
        XCTAssertEqual(responses["max_output_tokens"] as? Int, 64)
        let roundtrip = try ProtocolBridge.request(responses, from: .responses, to: .chat)
        XCTAssertEqual((roundtrip["messages"] as? [[String: String]])?.last?["content"], "hello")
        for (key, value) in [("tools", [] as Any), ("thinking", ["type": "enabled"] as Any), ("unknown", true as Any), ("stream", true as Any)] {
            var unsupported = chat; unsupported[key] = value
            XCTAssertThrowsError(try ProtocolBridge.request(unsupported, from: .chat, to: .messages), key)
            XCTAssertNoThrow(try ProtocolBridge.request(unsupported, from: .chat, to: .chat))
        }
        XCTAssertThrowsError(try ProtocolBridge.stream(["stream": 1]))
    }
    func testResponseConversionAndNativeFidelity() throws {
        let native = Data(#"{"id":"x","model":"m","object":"chat.completion","choices":[{"index":0,"message":{"role":"assistant","content":"hello"},"finish_reason":"length"}],"usage":{"prompt_tokens":2,"completion_tokens":3,"total_tokens":5}}"#.utf8)
        XCTAssertEqual(try ProtocolBridge.response(native, from: .chat, to: .chat), native)
        let converted = try ProtocolBridge.response(native, from: .chat, to: .messages)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: converted) as? [String: Any])
        XCTAssertEqual(object["stop_reason"] as? String, "max_tokens")
        let tools = Data(#"{"choices":[{"message":{"role":"assistant","content":null,"tool_calls":[]},"finish_reason":"tool_calls"}]}"#.utf8)
        XCTAssertThrowsError(try ProtocolBridge.response(tools, from: .chat, to: .messages))
    }
    func testOutboundEndpointAndCredentialBoundaries() throws {
        var provider = makeProvider("p", port: 4000)
        for endpoint in ["http://evil.example/v1", "https://user:pass@example.invalid/v1", "https://example.invalid:3425/v1", "https://example.invalid/v1?key=x"] {
            provider.endpoint = endpoint
            XCTAssertThrowsError(try GatewayOutboundPolicy.request(provider: provider, secret: "fixture-upstream", protocolKind: .chat, body: Data(), streaming: false, incomingHeaders: [:], ownPort: 3425, timeout: 10))
        }
        provider.endpoint = "http://127.0.0.1:4000/v1"
        provider.defaultHeaders = ["Cookie": "session=fixture"]
        XCTAssertThrowsError(try GatewayOutboundPolicy.request(provider: provider, secret: "fixture-upstream", protocolKind: .chat, body: Data(), streaming: false, incomingHeaders: [:], ownPort: 3425, timeout: 10))
        provider.defaultHeaders = ["X-Title": "fixture app"]
        let custom = try GatewayOutboundPolicy.request(provider: provider, secret: "fixture-upstream", protocolKind: .chat, body: Data(), streaming: false,
            incomingHeaders: [:], ownPort: 3425, timeout: 10)
        XCTAssertEqual(custom.value(forHTTPHeaderField: "X-Title"), "fixture app")
        XCTAssertEqual(custom.value(forHTTPHeaderField: "Authorization"), "Bearer fixture-upstream")
        for forbidden in ["Authorization", "X-API-Key", "anthropic-version", "anthropic-beta", "Cookie", "Host", "Accept", "Connection"] {
            XCTAssertThrowsError(try GatewayOutboundPolicy.validateDefaultHeaders([forbidden: "attacker-controlled"]))
        }
        provider.defaultHeaders = [:]
        let request = try GatewayOutboundPolicy.request(provider: provider, secret: "fixture-upstream", protocolKind: .chat, body: Data(), streaming: false,
            incomingHeaders: ["authorization": "Bearer gateway-secret", "cookie": "session=client"], ownPort: 3425, timeout: 10)
        XCTAssertEqual(request.url?.path, "/v1/chat/completions")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture-upstream")
        XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
    }
    func testManualHasNoFallbackAndCatalogRequiresUsableAccount() async throws {
        var first = makeProvider("a", port: 4000); first.accounts[0].enabled = false
        let second = makeProvider("b", port: 4001)
        var config = makeConfig([first, second])
        config.state.groups = [RouteGroup(id: "manual", name: "Manual", strategy: .manual,
            members: [RouteMember(providerID: "a", model: "m"), RouteMember(providerID: "b", model: "m")])]
        let router = GatewayRouter()
        let selected = await router.resolve("group/manual", config: config)
        XCTAssertTrue(selected.isEmpty)
        let catalog = await router.models(config)
        XCTAssertEqual(catalog.compactMap { $0["id"] as? String }, ["b/m"])
        XCTAssertFalse(GatewayRouter.mayFailover(status: 503, request: [:]))
        XCTAssertFalse(GatewayRouter.mayFailover(status: 429, request: ["tools": []]))
        XCTAssertTrue(GatewayRouter.mayFailover(status: 429, request: ["messages": []]))
    }

    func testLoopbackAuthManagementAndModelAllowlistNeverHitUpstream() async throws {
        let upstream = try LoopbackUpstream(mode: .json); try await upstream.start(); defer { upstream.stop() }
        let provider = makeProvider("p", port: upstream.port)
        let server = try await gateway(makeConfig([provider])); defer { server.stop() }
        let port = try XCTUnwrap(server.boundPort)
        let unauth = try await call(port, "/v1/models", key: nil)
        XCTAssertEqual(unauth.1, 401)
        let management = try await call(port, "/api/config")
        XCTAssertEqual(management.1, 404)
        let models = try await call(port, "/v1/models")
        XCTAssertEqual(models.1, 200)
        let catalog = try XCTUnwrap(try JSONSerialization.jsonObject(with: models.0) as? [String: Any],
                                    "models response must be valid JSON: \(String(decoding: models.0, as: UTF8.self))")
        XCTAssertEqual(catalog["object"] as? String, "list")
        let entries = try XCTUnwrap(catalog["data"] as? [[String: Any]], "catalog data array missing")
        XCTAssertEqual(entries.compactMap { $0["id"] as? String }, ["p/m"], "only the usable model should be exposed")
        let denied = try await call(port, "/v1/chat/completions", body: ["model": "p/not-allowed", "messages": []])
        XCTAssertEqual(denied.1, 404)
        XCTAssertEqual(upstream.requestCount, 0)
    }
    func testLoopbackRejectsUnauthorizedBodyWithoutDraining() async throws {
        let server = try await gateway(makeConfig([])); defer { server.stop() }
        let port = try XCTUnwrap(server.boundPort)
        let socket = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        socket.start(queue: DispatchQueue(label: "gateway.test.unauth")); defer { socket.cancel() }
        // Deliberately send NO body. A body-first implementation waits until timeout instead of returning 401.
        let header = "POST /v1/chat/completions HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nContent-Length: 8000000\r\nContent-Type: application/json\r\n\r\n"
        try await send(socket, Data(header.utf8))
        let response = try await receive(socket)
        XCTAssertTrue(String(decoding: response, as: UTF8.self).hasPrefix("HTTP/1.1 401"))
    }
    func testLoopbackUnknownOutcomeAnd500NeverReplay() async throws {
        for mode in [LoopbackUpstream.Mode.closeWithoutHeaders, .reject(500)] {
            let first = try LoopbackUpstream(mode: mode); try await first.start(); defer { first.stop() }
            let second = try LoopbackUpstream(mode: .json); try await second.start(); defer { second.stop() }
            var config = makeConfig([makeProvider("a", port: first.port), makeProvider("b", port: second.port)])
            config.state.groups = [RouteGroup(id: "g", name: "Failover", strategy: .failover,
                members: [RouteMember(providerID: "a", model: "m"), RouteMember(providerID: "b", model: "m")])]
            let server = try await gateway(config); defer { server.stop() }
            let response = try await call(try XCTUnwrap(server.boundPort), "/v1/chat/completions",
                body: ["model": "group/g", "messages": [["role": "user", "content": "fixture"]]])
            XCTAssertTrue([500, 502].contains(response.1))
            XCTAssertEqual(first.requestCount, 1); XCTAssertEqual(second.requestCount, 0)
        }
    }
    func testLoopbackNativeSSEArrivesBeforeCompletionAndPreservesExactBytes() async throws {
        let upstream = try LoopbackUpstream(mode: .stream); try await upstream.start(); defer { upstream.stop() }
        let server = try await gateway(makeConfig([makeProvider("p", port: upstream.port)])); defer { server.stop() }
        let session = URLSession(configuration: .ephemeral); defer { session.invalidateAndCancel() }
        let request = try inferenceRequest(try XCTUnwrap(server.boundPort), model: "p/m", stream: true)
        let (bytes, response) = try await session.bytes(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        let first = expectation(description: "first SSE event before upstream completion")
        let consumer = Task { () throws -> Data in
            var result = Data(); var announced = false
            for try await byte in bytes {
                result.append(byte)
                if !announced && result.count >= LoopbackUpstream.firstEvent.count { announced = true; first.fulfill() }
            }
            return result
        }
        await fulfillment(of: [first], timeout: 3)
        XCTAssertFalse(upstream.streamReleased)
        XCTAssertEqual(upstream.requestCount, 1)
        upstream.releaseStream()
        let result = try await consumer.value
        XCTAssertEqual(result, LoopbackUpstream.firstEvent + LoopbackUpstream.lastEvents)
        XCTAssertEqual(upstream.requests.first?.headers["authorization"], "Bearer fixture-upstream")
    }
    func testLoopbackDisconnectCancelsUpstreamAndConcurrencyIsLimited() async throws {
        let upstream = try LoopbackUpstream(mode: .stream, holdStreamOpen: true); try await upstream.start(); defer { upstream.stop() }
        var state = makeConfig([makeProvider("p", port: upstream.port)]).state
        state.gateway.maxConcurrentRequests = 1
        let config = GatewayRuntimeConfig(state: state, gatewayKey: "fixture-gateway", secrets: ["p-secret": "fixture-upstream"])
        let server = try await gateway(config); defer { server.stop() }
        let port = try XCTUnwrap(server.boundPort)
        let session = URLSession(configuration: .ephemeral)
        let (bytes, _) = try await session.bytes(for: inferenceRequest(port, model: "p/m", stream: true))
        let arrived = expectation(description: "first byte")
        let disconnected = expectation(description: "upstream cancelled on downstream disconnect")
        upstream.onDisconnect = { disconnected.fulfill() }
        let consumer = Task {
            var first = true
            do { for try await _ in bytes { if first { first = false; arrived.fulfill() } } } catch { }
        }
        await fulfillment(of: [arrived], timeout: 3)
        let limited = try await call(port, "/v1/chat/completions", body: ["model": "p/m", "messages": []])
        XCTAssertEqual(limited.1, 429)
        consumer.cancel(); session.invalidateAndCancel()
        // Keep the upstream socket open until the gateway tries to deliver another event. This
        // makes downstream write failure (and upstream cancellation) observable without treating
        // a legal request-side half-close as a client disconnect.
        upstream.releaseStream()
        await fulfillment(of: [disconnected], timeout: 3)
        XCTAssertEqual(upstream.requestCount, 1)
    }
    func testLoopbackPrivacyStreamFailsBeforeExecutionAndRateLimitsModels() async throws {
        let upstream = try LoopbackUpstream(mode: .json); try await upstream.start(); defer { upstream.stop() }
        var state = makeConfig([makeProvider("p", port: upstream.port)]).state
        state.privacy.enabled = true
        let config = GatewayRuntimeConfig(state: state, gatewayKey: "fixture-gateway", secrets: ["p-secret": "fixture-upstream"])
        let server = try await gateway(config); defer { server.stop() }
        let response = try await call(try XCTUnwrap(server.boundPort), "/v1/chat/completions",
            body: ["model": "p/m", "stream": true, "messages": [["role": "user", "content": "private@example.invalid"]]])
        XCTAssertEqual(response.1, 422); XCTAssertEqual(upstream.requestCount, 0)
        state.gateway.requestsPerMinute = 1
        let limited = try await gateway(GatewayRuntimeConfig(state: state, gatewayKey: "fixture-gateway", secrets: config.secrets)); defer { limited.stop() }
        let port = try XCTUnwrap(limited.boundPort)
        let first = try await call(port, "/v1/models"); let second = try await call(port, "/v1/models")
        XCTAssertEqual(first.1, 200); XCTAssertEqual(second.1, 429)
    }
    func testLoopbackRedirectDoesNotForwardCredentialsOrCookies() async throws {
        let sink = try LoopbackUpstream(mode: .json); try await sink.start(); defer { sink.stop() }
        let redirect = try LoopbackUpstream(mode: .redirect(sink.port)); try await redirect.start(); defer { redirect.stop() }
        let server = try await gateway(makeConfig([makeProvider("p", port: redirect.port)])); defer { server.stop() }
        let response = try await call(try XCTUnwrap(server.boundPort), "/v1/chat/completions", body: ["model": "p/m", "messages": []])
        XCTAssertEqual(response.1, 502)
        XCTAssertEqual(redirect.requestCount, 1); XCTAssertEqual(sink.requestCount, 0)
    }

    private func makeProvider(_ id: String, port: UInt16) -> Provider {
        Provider(id: id, name: id, endpoint: "http://127.0.0.1:\(port)/v1", models: ["m"],
                 accounts: [ProviderAccount(id: id + "-account", secretRef: id + "-secret")])
    }
    private func makeConfig(_ providers: [Provider]) -> GatewayRuntimeConfig {
        var state = PersistentState(); state.providers = providers; state.privacy.enabled = false
        return GatewayRuntimeConfig(state: state, gatewayKey: "fixture-gateway",
            secrets: Dictionary(uniqueKeysWithValues: providers.map { ($0.accounts[0].secretRef, "fixture-upstream") }))
    }
    private func gateway(_ config: GatewayRuntimeConfig) async throws -> GatewayHTTPServer {
        let ready = expectation(description: "gateway listener ready")
        let server = try GatewayHTTPServer(port: 0, configuration: { config }, usage: { _ in }, status: { running, _ in if running { ready.fulfill() } })
        try server.start(); await fulfillment(of: [ready], timeout: 3)
        _ = try XCTUnwrap(server.boundPort); return server
    }
    private func inferenceRequest(_ port: UInt16, model: String, stream: Bool) throws -> URLRequest {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/chat/completions")!, timeoutInterval: 5)
        request.httpMethod = "POST"; request.setValue("Bearer fixture-gateway", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["model": model, "stream": stream, "messages": [["role": "user", "content": "fixture"]]])
        return request
    }
    private func call(_ port: UInt16, _ path: String, body: [String: Any]? = nil, key: String? = "fixture-gateway") async throws -> (Data, Int) {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)" + path)!, timeoutInterval: 5)
        if let key { request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization") }
        if let body { request.httpMethod = "POST"; request.httpBody = try JSONSerialization.data(withJSONObject: body); request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        let session = URLSession(configuration: .ephemeral); defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(for: request)
        return (data, try XCTUnwrap(response as? HTTPURLResponse).statusCode)
    }
    private func send(_ connection: NWConnection, _ data: Data) async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { if let error = $0 { c.resume(throwing: error) } else { c.resume() } })
        }
    }
    private func receive(_ connection: NWConnection) async throws -> Data {
        try await withCheckedThrowingContinuation { c in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { data, _, _, error in
                if let error { c.resume(throwing: error) } else { c.resume(returning: data ?? Data()) }
            }
        }
    }
}

/// A real HTTP server bound exclusively to 127.0.0.1; no URLProtocol interception or paid traffic.
final class LoopbackUpstream {
    enum Mode { case json, stream, closeWithoutHeaders, reject(Int), redirect(UInt16) }
    static let firstEvent = Data(": keepalive\r\n\r\ndata: {\"text\":\"first\"}\r\n\r\n".utf8)
    static let lastEvents = Data("data: {\"text\":\"你🙂\"}\n\ndata: [DONE]\n\n".utf8)
    private let listener: NWListener
    private let mode: Mode
    private let holdStreamOpen: Bool
    private let queue = DispatchQueue(label: "gateway.test.upstream")
    private let lock = NSLock()
    private var captured: [IncomingRequest] = []
    private var sockets: [NWConnection] = []
    private var streams: [NWConnection] = []
    private var released = false
    private var disconnectHandler: (() -> Void)?
    private var disconnectReported = false
    var port: UInt16 { listener.port!.rawValue }
    var requestCount: Int { lock.lock(); defer { lock.unlock() }; return captured.count }
    var requests: [IncomingRequest] { lock.lock(); defer { lock.unlock() }; return captured }
    var streamReleased: Bool { lock.lock(); defer { lock.unlock() }; return released }
    var onDisconnect: (() -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return disconnectHandler }
        set { lock.lock(); disconnectHandler = newValue; lock.unlock() }
    }
    init(mode: Mode, holdStreamOpen: Bool = false) throws {
        self.mode = mode; self.holdStreamOpen = holdStreamOpen
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }
    func start() async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            listener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready: self?.listener.stateUpdateHandler = nil; c.resume()
                case .failed(let error): self?.listener.stateUpdateHandler = nil; c.resume(throwing: error)
                default: break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
            listener.start(queue: queue)
        }
    }
    func stop() {
        listener.cancel()
        lock.lock(); let current = sockets; sockets.removeAll(); lock.unlock()
        current.forEach { $0.cancel() }
    }
    func releaseStream() {
        lock.lock(); released = true; let current = streams; lock.unlock()
        let shouldClose = !holdStreamOpen
        for connection in current {
            // Deliberately fragment a multibyte UTF-8 SSE event across network writes.
            let data = Self.lastEvents
            let split = data.count / 2
            connection.send(content: data.subdata(in: 0..<split), completion: .contentProcessed { _ in
                connection.send(content: data.subdata(in: split..<data.count), completion: .contentProcessed { [shouldClose] _ in
                    if shouldClose { connection.cancel() }
                })
            })
        }
    }
    private func accept(_ connection: NWConnection) {
        lock.lock(); sockets.append(connection); lock.unlock()
        connection.start(queue: queue)
        read(connection, parser: HTTPParser())
    }
    private func read(_ connection: NWConnection, parser: HTTPParser) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, end, error in
            guard let self else { connection.cancel(); return }
            guard error == nil else { connection.cancel(); return }
            var parser = parser
            do {
                if let request = try parser.append(data ?? Data(), endOfStream: end) {
                    self.lock.lock(); self.captured.append(request); self.lock.unlock()
                    self.respond(connection)
                } else { self.read(connection, parser: parser) }
            } catch { connection.cancel() }
        }
    }
    private func respond(_ connection: NWConnection) {
        switch mode {
        case .closeWithoutHeaders: connection.cancel()
        case .json:
            let body = Data(#"{"id":"fixture","model":"m","object":"chat.completion","choices":[{"index":0,"message":{"role":"assistant","content":"hello"},"finish_reason":"stop"}],"usage":{"prompt_tokens":2,"completion_tokens":1,"total_tokens":3}}"#.utf8)
            respondFixed(connection, status: 200, body: body)
        case .reject(let status): respondFixed(connection, status: status, body: Data("{}".utf8))
        case .redirect(let port):
            let response = "HTTP/1.1 307 Temporary Redirect\r\nLocation: http://127.0.0.1:\(port)/v1/chat/completions\r\nSet-Cookie: session=fixture; Path=/\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
        case .stream:
            lock.lock(); streams.append(connection); lock.unlock()
            var data = Data("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n".utf8)
            data.append(Self.firstEvent)
            connection.send(content: data, completion: .contentProcessed { _ in })
            connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak self] _, _, end, error in
                guard let self, end || error != nil else { return }
                self.lock.lock()
                let callback = self.disconnectReported ? nil : self.disconnectHandler
                self.disconnectReported = true; self.lock.unlock(); callback?()
            }
        }
    }
    private func respondFixed(_ connection: NWConnection, status: Int, body: Data) {
        var data = Data("HTTP/1.1 \(status) Fixture\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8)
        data.append(body)
        connection.send(content: data, completion: .contentProcessed { _ in connection.cancel() })
    }
}
