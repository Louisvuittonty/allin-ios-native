import XCTest
import Foundation
import Network
import Darwin
@testable import AllInIOS

private final class UsageCapture {
    private let lock = NSLock()
    private var rows: [UsageRecord] = []
    func append(_ row: UsageRecord) { lock.lock(); defer { lock.unlock() }; rows.append(row) }
    var snapshot: [UsageRecord] { lock.lock(); defer { lock.unlock() }; return rows }
}

private final class ListenerStartupProbe {
    private let lock = NSLock()
    private let semaphore = DispatchSemaphore(value: 0)
    private var result: (Bool, String?)?

    func complete(running: Bool, message: String?) {
        lock.lock(); defer { lock.unlock() }
        guard result == nil else { return }
        result = (running, message)
        semaphore.signal()
    }

    func wait(seconds: TimeInterval) -> (Bool, String?)? {
        guard semaphore.wait(timeout: .now() + seconds) == .success else { return nil }
        lock.lock(); defer { lock.unlock() }
        return result
    }
}

final class GatewayTests: XCTestCase {
    func testLoopbackWordGuardMasksTextAcrossNativeProtocols() async throws {
        let upstream = try LoopbackUpstream(mode: .json); try await upstream.start(); defer { upstream.stop() }
        let routes: [(ProviderProtocol, String, [String: Any])] = [
            (.openAI, "/v1/chat/completions", ["messages": [["role": "user", "content": "my Secret value"]]]),
            (.anthropic, "/v1/messages", ["max_tokens": 16, "messages": [["role": "user", "content": "my Secret value"]]]),
            (.responses, "/v1/responses", ["input": "my Secret value"])
        ]
        for (kind, path, extra) in routes {
            var provider = makeProvider("word-guard-\(kind)", port: upstream.port); provider.protocolKind = kind
            var config = makeConfig([provider])
            config.state.gateway.wordGuard = WordGuardPolicy(enabled: true, mode: .mask,
                words: ["secret"], patterns: [], maskWith: "[masked]")
            let capture = UsageCapture()
            let server = try await gateway(config) { capture.append($0) }; defer { server.stop() }
            var body = extra; body["model"] = "word-guard-\(kind)/m"
            var request = URLRequest(url: try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.boundPort!)\(path)")), timeoutInterval: 5)
            request.httpMethod = "POST"; request.setValue("Bearer fixture-gateway", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            let session = URLSession(configuration: .ephemeral); defer { session.invalidateAndCancel() }
            let (_, response) = try await session.data(for: request)
            let http = try XCTUnwrap(response as? HTTPURLResponse)
            XCTAssertEqual(http.statusCode, 200)
            XCTAssertEqual(http.value(forHTTPHeaderField: "X-AllIn-Middleware"), "word-guard")
            let sent = try XCTUnwrap(upstream.requests.last)
            let raw = String(decoding: sent.body, as: UTF8.self)
            XCTAssertTrue(raw.contains("[masked]")); XCTAssertFalse(raw.localizedCaseInsensitiveContains("secret"))
            XCTAssertEqual(capture.snapshot.last?.wordGuardApplied, true)
        }
    }

    func testLoopbackWordGuardBlockRejectsBeforeDispatch() async throws {
        let upstream = try LoopbackUpstream(mode: .json); try await upstream.start(); defer { upstream.stop() }
        var config = makeConfig([makeProvider("word-block", port: upstream.port)])
        config.state.gateway.wordGuard = WordGuardPolicy(enabled: true, mode: .block,
            words: ["forbidden"], patterns: [], maskWith: "***")
        let capture = UsageCapture()
        let server = try await gateway(config) { capture.append($0) }; defer { server.stop() }
        let (data, status) = try await call(try XCTUnwrap(server.boundPort), "/v1/chat/completions", body: [
            "model": "word-block/m", "messages": [["role": "user", "content": "forbidden text"]]
        ])
        XCTAssertEqual(status, 422); XCTAssertEqual(upstream.requestCount, 0); XCTAssertTrue(capture.snapshot.isEmpty)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("forbidden"))
    }

    func testLoopbackParameterOverridesRunBeforeCapsAndPrivacyForAllProtocols() async throws {
        let upstream = try LoopbackUpstream(mode: .json); try await upstream.start(); defer { upstream.stop() }
        let cases: [(ProviderProtocol, ParameterProtocol, String, String)] = [
            (.openAI, .chat, "/v1/chat/completions", "max_tokens"),
            (.anthropic, .messages, "/v1/messages", "max_tokens"),
            (.responses, .responses, "/v1/responses", "max_output_tokens")
        ]
        for (kind, ruleKind, path, outputKey) in cases {
            var provider = makeProvider("parameters", port: upstream.port); provider.protocolKind = kind
            var config = makeConfig([provider])
            config.state.privacy.enabled = true
            config.state.gateway.systemPrompt = SystemPromptPolicy(enabled: true, text: "global-fixture-rule")
            config.state.gateway.parameterOverrides = ParameterOverridePolicy(enabled: true, rules: [
                ParameterRule(protocolKind: ruleKind, path: outputKey, action: .set, value: .number(4096)),
                ParameterRule(protocolKind: ruleKind, path: "temperature", action: .set, value: .number(0.25))
            ])
            config.state.gateway.maxOutputTokens = 64
            config.state.gateway.maxContextTokens = 2048
            config.state.gateway.reserveOutputTokens = 64
            let capture = UsageCapture()
            let server = try await gateway(config) { capture.append($0) }; defer { server.stop() }
            let port = try XCTUnwrap(server.boundPort)
            var body: [String: Any] = ["model": "parameters/m", outputKey: 8]
            if kind == .responses { body["input"] = "Contact private@example.com" }
            else { body["messages"] = [["role": "user", "content": "Contact private@example.com"]] }
            var request = URLRequest(url: try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)" + path)), timeoutInterval: 5)
            request.httpMethod = "POST"
            request.setValue("Bearer fixture-gateway", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            let session = URLSession(configuration: .ephemeral); defer { session.invalidateAndCancel() }
            let (_, response) = try await session.data(for: request)
            let http = try XCTUnwrap(response as? HTTPURLResponse)
            XCTAssertEqual(http.statusCode, 200)
            XCTAssertEqual(http.value(forHTTPHeaderField: "X-AllIn-Middleware"), "system-prompt, param-override")
            let sent = try XCTUnwrap(upstream.requests.last)
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: sent.body) as? [String: Any])
            XCTAssertEqual(object["model"] as? String, "m")
            XCTAssertEqual(object[outputKey] as? Int, 64, "The middleware cannot raise the enforced output cap")
            XCTAssertEqual(object["temperature"] as? Double, 0.25)
            let raw = String(decoding: sent.body, as: UTF8.self)
            XCTAssertTrue(raw.contains("global-fixture-rule"))
            XCTAssertFalse(raw.contains("private@example.com"))
            XCTAssertTrue(raw.contains("_PRIVATE"))
            XCTAssertEqual(capture.snapshot.last?.systemPromptApplied, true)
            XCTAssertEqual(capture.snapshot.last?.parameterOverrideApplied, true)
            XCTAssertFalse(String(describing: capture.snapshot).contains("global-fixture-rule"))
        }
    }

    func testLoopbackConflictingParameterParentNeverDispatchesOrLeaksRuleValues() async throws {
        let upstream = try LoopbackUpstream(mode: .json); try await upstream.start(); defer { upstream.stop() }
        var provider = makeProvider("parameters-invalid", port: upstream.port); provider.protocolKind = .responses
        var config = makeConfig([provider])
        config.state.gateway.parameterOverrides = ParameterOverridePolicy(enabled: true, rules: [
            ParameterRule(protocolKind: .responses, path: "reasoning.effort", action: .set, value: .string("high"))
        ])
        let capture = UsageCapture()
        let server = try await gateway(config) { capture.append($0) }; defer { server.stop() }
        let (data, status) = try await call(try XCTUnwrap(server.boundPort), "/v1/responses", body: [
            "model": "parameters-invalid/m", "reasoning": "private-parent-sentinel", "input": "private-input-sentinel"
        ])
        XCTAssertEqual(status, 422)
        XCTAssertEqual(upstream.requestCount, 0)
        XCTAssertTrue(capture.snapshot.isEmpty)
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(text.contains("private-parent-sentinel"))
        XCTAssertFalse(text.contains("private-input-sentinel"))
    }

    func testLoopbackParameterApplicationFlagSurvivesExplicitRejectionAndUnknownOutcome() async throws {
        for mode: LoopbackUpstream.Mode in [.reject(429), .closeWithoutHeaders] {
            let upstream = try LoopbackUpstream(mode: mode); try await upstream.start(); defer { upstream.stop() }
            var config = makeConfig([makeProvider("parameters-error", port: upstream.port)])
            config.state.gateway.parameterOverrides = ParameterOverridePolicy(enabled: true, rules: [
                ParameterRule(protocolKind: .chat, path: "temperature", action: .set, value: .number(0.25))
            ])
            let capture = UsageCapture()
            let server = try await gateway(config) { capture.append($0) }; defer { server.stop() }
            let (_, status) = try await call(try XCTUnwrap(server.boundPort), "/v1/chat/completions", body: [
                "model": "parameters-error/m", "messages": [["role": "user", "content": "fixture"]]
            ])
            XCTAssertTrue([429, 502].contains(status))
            XCTAssertEqual(upstream.requestCount, 1, "An unknown request is never replayed")
            XCTAssertEqual(capture.snapshot.last?.parameterOverrideApplied, true)
            XCTAssertEqual(capture.snapshot.last?.ledgerSafe.parameterOverrideApplied, true)
        }
    }

    func testLoopbackSystemPromptAllNativeProtocolsExposeOnlyApplicationMarker() async throws {
        let upstream = try LoopbackUpstream(mode: .json); try await upstream.start(); defer { upstream.stop() }
        let routes: [(ProviderProtocol, String)] = [(.openAI, "/v1/chat/completions"), (.anthropic, "/v1/messages"), (.responses, "/v1/responses")]
        for (kind, path) in routes {
            var provider = makeProvider("prompt", port: upstream.port); provider.protocolKind = kind
            var config = makeConfig([provider])
            config.state.gateway.systemPrompt = SystemPromptPolicy(enabled: true, text: "injected-fixture-policy", mode: .prepend)
            let capture = UsageCapture()
            let server = try await gateway(config) { capture.append($0) }; defer { server.stop() }
            let port = try XCTUnwrap(server.boundPort)
            var body: [String: Any] = ["model": "prompt/m"]
            if kind == .responses { body["input"] = "fixture"; body["instructions"] = "original" }
            else {
                body["messages"] = [["role": "user", "content": "fixture"]]
                if kind == .anthropic { body["system"] = "original"; body["max_tokens"] = 16 }
            }
            var request = URLRequest(url: try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)" + path)), timeoutInterval: 5)
            request.httpMethod = "POST"
            request.setValue("Bearer fixture-gateway", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            let session = URLSession(configuration: .ephemeral); defer { session.invalidateAndCancel() }
            let (_, response) = try await session.data(for: request)
            let http = try XCTUnwrap(response as? HTTPURLResponse)
            XCTAssertEqual(http.statusCode, 200)
            XCTAssertEqual(http.value(forHTTPHeaderField: "X-AllIn-Middleware"), "system-prompt")
            let sent = try XCTUnwrap(upstream.requests.last)
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: sent.body) as? [String: Any])
            if kind == .responses { XCTAssertEqual(object["instructions"] as? String, "injected-fixture-policy\n\noriginal") }
            else if kind == .anthropic { XCTAssertEqual(object["system"] as? String, "injected-fixture-policy\n\noriginal") }
            else {
                let messages = try XCTUnwrap(object["messages"] as? [[String: Any]])
                XCTAssertEqual(messages.first?["role"] as? String, "system")
                XCTAssertEqual(messages.first?["content"] as? String, "injected-fixture-policy")
            }
            XCTAssertEqual(capture.snapshot.last?.systemPromptApplied, true)
            XCTAssertFalse(String(describing: capture.snapshot).contains("injected-fixture-policy"))
        }
    }

    func testLoopbackSystemPromptCannotBypassContextBudgetOrPrivacyStreamingGuard() async throws {
        let upstream = try LoopbackUpstream(mode: .json); try await upstream.start(); defer { upstream.stop() }
        var config = makeConfig([makeProvider("prompt-guard", port: upstream.port)])
        config.state.gateway.systemPrompt = SystemPromptPolicy(enabled: true, text: String(repeating: "instruction ", count: 100))
        config.state.gateway.maxContextTokens = 64
        config.state.gateway.reserveOutputTokens = 0
        let budgetServer = try await gateway(config); defer { budgetServer.stop() }
        let (_, budgetStatus) = try await call(try XCTUnwrap(budgetServer.boundPort), "/v1/chat/completions", body: [
            "model": "prompt-guard/m", "messages": [["role": "user", "content": "fixture"]]
        ])
        XCTAssertEqual(budgetStatus, 413)
        XCTAssertEqual(upstream.requestCount, 0, "Injected instructions must count before dispatch")

        config.state.gateway.maxContextTokens = 0
        config.state.gateway.systemPrompt = SystemPromptPolicy(enabled: true, text: "Contact private@example.com")
        config.state.privacy.enabled = true
        let privacyServer = try await gateway(config); defer { privacyServer.stop() }
        let port = try XCTUnwrap(privacyServer.boundPort)
        let (_, streamStatus) = try await call(port, "/v1/chat/completions", body: [
            "model": "prompt-guard/m", "stream": true, "messages": [["role": "user", "content": "fixture"]]
        ])
        XCTAssertEqual(streamStatus, 422)
        XCTAssertEqual(upstream.requestCount, 0, "Injected private content keeps the existing streaming fail-closed guard")
        let (_, status) = try await call(port, "/v1/chat/completions", body: [
            "model": "prompt-guard/m", "messages": [["role": "user", "content": "fixture"]]
        ])
        XCTAssertEqual(status, 200)
        let sent = try XCTUnwrap(upstream.requests.last)
        let text = String(decoding: sent.body, as: UTF8.self)
        XCTAssertFalse(text.contains("private@example.com"), "Injected instructions must pass through privacy redaction")
        XCTAssertTrue(text.contains("_PRIVATE"))
    }

    func testLoopbackUnsupportedSystemPromptShapeNeverDispatchesOrRecordsBody() async throws {
        let upstream = try LoopbackUpstream(mode: .json); try await upstream.start(); defer { upstream.stop() }
        var config = makeConfig([makeProvider("prompt-invalid", port: upstream.port)])
        config.state.gateway.systemPrompt = SystemPromptPolicy(enabled: true, text: "private-policy-marker")
        let capture = UsageCapture()
        let server = try await gateway(config) { capture.append($0) }; defer { server.stop() }
        let (data, status) = try await call(try XCTUnwrap(server.boundPort), "/v1/chat/completions", body: [
            "model": "prompt-invalid/m", "messages": [["role": "system", "content": 17], ["role": "user", "content": "private-body-marker"]]
        ])
        XCTAssertEqual(status, 422)
        XCTAssertEqual(upstream.requestCount, 0)
        XCTAssertTrue(capture.snapshot.isEmpty)
        let errorText = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(errorText.contains("private-policy-marker"))
        XCTAssertFalse(errorText.contains("private-body-marker"))
    }

    func testSSECompletionMarkersAreProtocolSpecificAndHandleChunkBoundaries() {
        var chat = SSECompletionTracker(protocolKind: .chat)
        chat.consume(Data("data: {\"choices\":[]}\r\n\r\n".utf8))
        XCTAssertFalse(chat.completed)
        chat.consume(Data("data: [DO".utf8)); chat.consume(Data("NE]\r\n".utf8))
        XCTAssertFalse(chat.completed)
        chat.consume(Data("\r\n".utf8))
        XCTAssertTrue(chat.completed)

        var responses = SSECompletionTracker(protocolKind: .responses)
        responses.consume(Data("data: {\"output_text\":\"event: response.completed\"}\r\n\r\n".utf8))
        XCTAssertFalse(responses.completed)
        responses.consume(Data("event: response.completed\ndata: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\"}}\n\n".utf8))
        XCTAssertTrue(responses.completed)

        var messages = SSECompletionTracker(protocolKind: .messages)
        messages.consume(Data("event: content_block_stop\ndata: {\"type\":\"content_block_stop\"}\n\n".utf8))
        XCTAssertFalse(messages.completed)
        messages.consume(Data("event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n".utf8))
        XCTAssertTrue(messages.completed)
    }

    func testRawSSEStreamCannotBeAssumedComplete() {
        let samples: [(GatewayProtocol, String)] = [(.chat, "data: [DONE]"), (.responses, "event: response.completed"), (.messages, "event: message_stop")]
        for (protocolKind, marker) in samples {
            var tracker = SSECompletionTracker(protocolKind: protocolKind)
            let raw = Data((marker + "\r\n").utf8)
            tracker.consume(Data(raw.dropLast(2)))
            XCTAssertFalse(tracker.completed)
        }
    }

    func testSSECompletionRequiresTypedCompleteEventAndRejectsOverflow() {
        var tracker = SSECompletionTracker(protocolKind: .responses)
        tracker.consume(Data("event: response.completed\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\"response.completed\"}\n\n".utf8))
        XCTAssertFalse(tracker.completed)

        var overflow = SSECompletionTracker(protocolKind: .chat)
        let huge = "data: " + String(repeating: "x", count: 5000) + " [DONE]"
        overflow.consume(Data((huge + "\n\n").utf8))
        XCTAssertFalse(overflow.completed)
    }

    func testUsageParsingMarksOnlyRealUpstreamTokenObservation() {
        let observed = Data(#"{"usage":{"prompt_tokens":0,"completion_tokens":0}}"#.utf8)
        XCTAssertTrue(GatewayRouter.tokenUsageObserved(observed))
        XCTAssertEqual(GatewayRouter.usage(observed).0, 0)
        let absent = Data(#"{"usage":{}}"#.utf8)
        XCTAssertFalse(GatewayRouter.tokenUsageObserved(absent))
        let invalid = Data(#"{"usage":{"prompt_tokens":-1,"completion_tokens":2}}"#.utf8)
        XCTAssertFalse(GatewayRouter.tokenUsageObserved(invalid))
    }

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
        let completionVariant = try ProtocolBridge.request(["model": "m", "messages": [["role": "user", "content": "hello"]], "max_tokens": 64, "max_completion_tokens": 32], from: .chat, to: .messages)
        XCTAssertEqual(completionVariant["max_tokens"] as? Int, 32)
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
    func testLoopbackPerAccountRequestRateLimitMovesTrafficToUncappedKey() async throws {
        let upstream = try LoopbackUpstream(mode: .json); try await upstream.start(); defer { upstream.stop() }
        var provider = makeProvider("rpm", port: upstream.port)
        provider.accounts = [
            ProviderAccount(id: "capped", name: "Capped", secretRef: "secret-capped", requestLimitPerMinute: 1),
            ProviderAccount(id: "uncapped", name: "Uncapped", secretRef: "secret-uncapped")
        ]
        var state = makeConfig([provider]).state
        state.providers = [provider]
        let config = GatewayRuntimeConfig(state: state, gatewayKey: "fixture-gateway", secrets: [
            "secret-capped": "key-capped", "secret-uncapped": "key-uncapped"
        ])
        let server = try await gateway(config); defer { server.stop() }
        for _ in 0..<3 {
            let (_, status) = try await call(try XCTUnwrap(server.boundPort), "/v1/chat/completions", body: [
                "model": "rpm/m", "messages": [["role": "user", "content": "fixture"]]
            ])
            XCTAssertEqual(status, 200)
        }
        XCTAssertEqual(upstream.requests.compactMap { $0.headers["authorization"] }, [
            "Bearer key-capped", "Bearer key-uncapped", "Bearer key-uncapped"
        ])
    }

    func testLoopbackPerAccountConcurrencyCapMovesTrafficToOtherCredential() async throws {
        let upstream = try LoopbackUpstream(mode: .json, holdResponseOpen: true); try await upstream.start(); defer { upstream.stop() }
        var provider = makeProvider("concurrent", port: upstream.port)
        provider.accounts = [
            ProviderAccount(id: "capped", name: "Capped", secretRef: "secret-capped", maxConcurrentRequests: 1),
            ProviderAccount(id: "backup", name: "Backup", secretRef: "secret-backup")
        ]
        var state = makeConfig([provider]).state
        state.providers = [provider]
        let config = GatewayRuntimeConfig(state: state, gatewayKey: "fixture-gateway", secrets: [
            "secret-capped": "key-capped", "secret-backup": "key-backup"
        ])
        let server = try await gateway(config); defer { server.stop() }
        let port = try XCTUnwrap(server.boundPort)
        let body: [String: Any] = ["model": "concurrent/m", "messages": [["role": "user", "content": "fixture"]]]
        let first = Task { try await call(port, "/v1/chat/completions", body: body) }
        let deadline = Date().addingTimeInterval(3)
        while upstream.requestCount < 1 && Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(upstream.requestCount, 1, "First upstream request should occupy the capped credential")
        let second = Task { try await call(port, "/v1/chat/completions", body: body) }
        let secondDeadline = Date().addingTimeInterval(3)
        while upstream.requestCount < 2 && Date() < secondDeadline { try await Task.sleep(nanoseconds: 10_000_000) }
        upstream.releaseResponse()
        let firstResult = try await first.value
        let secondResult = try await second.value
        XCTAssertEqual(firstResult.1, 200)
        XCTAssertEqual(secondResult.1, 200, "A full account should hand off to another usable account")
        XCTAssertEqual(Set(upstream.requests.compactMap { $0.headers["authorization"] }),
                       ["Bearer key-capped", "Bearer key-backup"])
        XCTAssertEqual(upstream.requestCount, 2)
    }

    func testLoopbackPerAccountConcurrencyCapReturns429WhenOnlyCredentialIsBusy() async throws {
        let upstream = try LoopbackUpstream(mode: .json, holdResponseOpen: true); try await upstream.start(); defer { upstream.stop() }
        var provider = makeProvider("single-concurrent", port: upstream.port)
        provider.accounts = [ProviderAccount(id: "only", name: "Only", secretRef: "secret-only", maxConcurrentRequests: 1)]
        var state = makeConfig([provider]).state
        state.providers = [provider]
        let config = GatewayRuntimeConfig(state: state, gatewayKey: "fixture-gateway", secrets: ["secret-only": "key-only"])
        let server = try await gateway(config); defer { server.stop() }
        let port = try XCTUnwrap(server.boundPort)
        let body: [String: Any] = ["model": "single-concurrent/m", "messages": [["role": "user", "content": "fixture"]]]
        let first = Task { try await call(port, "/v1/chat/completions", body: body) }
        let deadline = Date().addingTimeInterval(3)
        while upstream.requestCount < 1 && Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(upstream.requestCount, 1)
        let (_, limitedStatus) = try await call(port, "/v1/chat/completions", body: body)
        XCTAssertEqual(limitedStatus, 429)
        XCTAssertEqual(upstream.requestCount, 1, "The rejected request must not reach upstream")
        upstream.releaseResponse()
        let firstResult = try await first.value
        XCTAssertEqual(firstResult.1, 200)
    }

    func testLoopbackPerAccountRequestRateLimitReturns429WhenAllKeysAreAtCapacity() async throws {
        let upstream = try LoopbackUpstream(mode: .json); try await upstream.start(); defer { upstream.stop() }
        var provider = makeProvider("full", port: upstream.port)
        provider.accounts = [
            ProviderAccount(id: "one", name: "One", secretRef: "secret-one", requestLimitPerMinute: 1),
            ProviderAccount(id: "two", name: "Two", secretRef: "secret-two", requestLimitPerMinute: 1)
        ]
        var state = makeConfig([provider]).state
        state.providers = [provider]
        let config = GatewayRuntimeConfig(state: state, gatewayKey: "fixture-gateway", secrets: [
            "secret-one": "key-one", "secret-two": "key-two"
        ])
        let server = try await gateway(config); defer { server.stop() }
        let port = try XCTUnwrap(server.boundPort)
        for _ in 0..<2 {
            let (_, status) = try await call(port, "/v1/chat/completions", body: [
                "model": "full/m", "messages": [["role": "user", "content": "fixture"]]
            ])
            XCTAssertEqual(status, 200)
        }
        let (_, limitedStatus) = try await call(port, "/v1/chat/completions", body: [
            "model": "full/m", "messages": [["role": "user", "content": "fixture"]]
        ])
        XCTAssertEqual(limitedStatus, 429)
        let (catalogBody, catalogStatus) = try await call(port, "/v1/models")
        XCTAssertEqual(catalogStatus, 200)
        let catalog = try XCTUnwrap(JSONSerialization.jsonObject(with: catalogBody) as? [String: Any])
        XCTAssertTrue((catalog["data"] as? [[String: Any]] ?? []).isEmpty,
                      "Models with no rate-eligible account are not advertised as callable")
        XCTAssertEqual(upstream.requests.count, 2, "Local RPM guard blocks before dispatch when all keys are full")
    }

    func testLoopbackCooldownSkipsOnlyThrottledAccount() async throws {
        let upstream = try LoopbackUpstream(mode: .json); try await upstream.start(); defer { upstream.stop() }
        var provider = makeProvider("cooldown", port: upstream.port)
        provider.accounts = [
            ProviderAccount(id: "throttled", name: "Throttled", secretRef: "credential-throttled",
                            coolDownUntil: Date().addingTimeInterval(300)),
            ProviderAccount(id: "available", name: "Available", secretRef: "credential-available")
        ]
        let state = makeConfig([provider]).state
        let config = GatewayRuntimeConfig(state: state, gatewayKey: "fixture-gateway", secrets: [
            "credential-throttled": "key-throttled", "credential-available": "key-available"
        ])
        let server = try await gateway(config); defer { server.stop() }
        let (_, status) = try await call(try XCTUnwrap(server.boundPort), "/v1/chat/completions", body: [
            "model": "cooldown/m", "messages": [["role": "user", "content": "fixture"]]
        ])
        XCTAssertEqual(status, 200)
        XCTAssertEqual(upstream.requests.compactMap { $0.headers["authorization"] }, ["Bearer key-available"],
                       "A cooled account is excluded without blocking other credentials in its pool")
    }

    func testGatewayUsageEventsAreAttributedToCredentialReferenceWithoutExposingSecret() async throws {
        let upstream = try LoopbackUpstream(mode: .reject(429)); try await upstream.start(); defer { upstream.stop() }
        var provider = makeProvider("usage", port: upstream.port)
        provider.accounts = [
            ProviderAccount(id: "usage-account-one", name: "One", secretRef: "usage-secret-one"),
            ProviderAccount(id: "usage-account-two", name: "Two", secretRef: "usage-secret-two")
        ]
        var state = makeConfig([provider]).state
        state.groups = [RouteGroup(id: "duplicate", name: "Duplicate", strategy: .failover, members: [
            RouteMember(providerID: "usage", model: "m"), RouteMember(providerID: "usage", model: "m")
        ])]
        let config = GatewayRuntimeConfig(state: state, gatewayKey: "fixture-gateway", secrets: [
            "usage-secret-one": "fixture-upstream-one", "usage-secret-two": "fixture-upstream-two"
        ])
        let capture = UsageCapture()
        let server = try await gateway(config) { capture.append($0) }; defer { server.stop() }
        let (_, status) = try await call(try XCTUnwrap(server.boundPort), "/v1/chat/completions", body: [
            "model": "group/duplicate", "messages": [["role": "user", "content": "fixture"]]
        ])
        XCTAssertEqual(status, 429)
        XCTAssertEqual(upstream.requests.compactMap { $0.headers["authorization"] }, [
            "Bearer fixture-upstream-one", "Bearer fixture-upstream-two"
        ], "An explicit 429 skips the rejected key and may try the next key in the same pool")
        let rows = capture.snapshot
        XCTAssertEqual(rows.map(\.providerID), ["usage", "usage"])
        XCTAssertEqual(rows.map(\.accountID), ["usage-account-one", "usage-account-two"])
        XCTAssertEqual(rows.map(\.accountCredentialRef), ["usage-secret-one", "usage-secret-two"])
        XCTAssertFalse(String(describing: rows).contains("fixture-upstream"), "Usage attribution never contains API keys")
        XCTAssertEqual(rows.map(\.statusCode), [429, 429])
        XCTAssertEqual(rows.map(\.executionState), [.responseObserved, .responseObserved])
        XCTAssertEqual(rows.map(\.responsePhase), [.headersObserved, .headersObserved])
        XCTAssertEqual(rows.map(\.failureKind), [.rateLimit, .rateLimit])
    }

    func testLoopbackSuccessfulResponseDiagnosticIsCompletedButNotBillingClaim() async throws {
        let upstream = try LoopbackUpstream(mode: .json); try await upstream.start(); defer { upstream.stop() }
        let capture = UsageCapture()
        let server = try await gateway(makeConfig([makeProvider("diagnostic-ok", port: upstream.port)])) {
            capture.append($0)
        }
        defer { server.stop() }
        let (_, status) = try await call(try XCTUnwrap(server.boundPort), "/v1/chat/completions", body: [
            "model": "diagnostic-ok/m", "messages": [["role": "user", "content": "fixture"]]
        ])
        XCTAssertEqual(status, 200)
        let record = try XCTUnwrap(capture.snapshot.last)
        XCTAssertEqual(record.executionState, .responseObserved)
        XCTAssertEqual(record.responsePhase, .responseCompleted)
        XCTAssertNil(record.failureKind)
        XCTAssertNil(record.ledgerSafe.accountCredentialRef, "Persisted diagnostic records must be credential-free")
    }

    func testLoopbackProviderModelAliasCatalogRoutesToExactAllowedUpstreamModel() async throws {
        let upstream = try LoopbackUpstream(mode: .json); try await upstream.start(); defer { upstream.stop() }
        var aliased = makeProvider("alias-provider", port: upstream.port)
        aliased.models = ["actual-model"]
        aliased.modelAliases = ["fast": "actual-model"]
        aliased.accounts = [ProviderAccount(id: "allowed", name: "Allowed", secretRef: "alias-secret",
            allowedModels: ["actual-model"])]
        var denied = makeProvider("denied-alias", port: upstream.port)
        denied.models = ["actual-model"]
        denied.modelAliases = ["fast": "actual-model"]
        denied.accounts = [ProviderAccount(id: "blocked", name: "Blocked", secretRef: "denied-secret",
            allowedModels: ["other-model"])]
        var state = makeConfig([aliased, denied]).state
        state.gateway.allowBareModelNames = true
        state.groups = [RouteGroup(id: "alias-group", name: "Alias group", strategy: .failover,
            members: [RouteMember(providerID: "alias-provider", model: "fast")])]
        let config = GatewayRuntimeConfig(state: state, gatewayKey: "fixture-gateway", secrets: [
            "alias-secret": "fixture-alias-key", "denied-secret": "fixture-denied-key"
        ])
        let server = try await gateway(config); defer { server.stop() }
        let port = try XCTUnwrap(server.boundPort)
        let (catalogBody, catalogStatus) = try await call(port, "/v1/models")
        XCTAssertEqual(catalogStatus, 200)
        let catalog = try XCTUnwrap(JSONSerialization.jsonObject(with: catalogBody) as? [String: Any])
        let ids = try XCTUnwrap((catalog["data"] as? [[String: Any]])?.compactMap { $0["id"] as? String })
        XCTAssertTrue(ids.contains("alias-provider/fast"))
        XCTAssertFalse(ids.contains("denied-alias/fast"), "Aliases are not advertised when no account permits their upstream model")

        for requested in ["alias-provider/fast", "group/alias-group", "fast"] {
            let (_, status) = try await call(port, "/v1/chat/completions", body: [
                "model": requested, "messages": [["role": "user", "content": "fixture"]]
            ])
            XCTAssertEqual(status, 200)
            let upstreamRequest = try XCTUnwrap(upstream.requests.last)
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: upstreamRequest.body) as? [String: Any])
            XCTAssertEqual(body["model"] as? String, "actual-model", "Only the exact configured upstream ID is sent")
        }
        let (_, deniedStatus) = try await call(port, "/v1/chat/completions", body: [
            "model": "denied-alias/fast", "messages": [["role": "user", "content": "fixture"]]
        ])
        XCTAssertEqual(deniedStatus, 404)
        XCTAssertEqual(upstream.requestCount, 3, "A denied alias never reaches upstream")
    }

    func testLoopbackPerAccountModelAllowlistControlsCatalogAndEveryRouteShape() async throws {
        let upstream = try LoopbackUpstream(mode: .json); try await upstream.start(); defer { upstream.stop() }
        var provider = makeProvider("pool", port: upstream.port)
        provider.models = ["m", "premium", "blocked"]
        provider.accounts = [
            ProviderAccount(id: "general", name: "General", secretRef: "secret-general", allowedModels: ["m"]),
            ProviderAccount(id: "premium", name: "Premium", secretRef: "secret-premium", allowedModels: ["premium"]),
            ProviderAccount(id: "none", name: "No access", secretRef: "secret-none", allowedModels: [])
        ]
        var state = makeConfig([provider]).state
        state.gateway.allowBareModelNames = true
        state.groups = [
            RouteGroup(id: "fallback", name: "Fallback", strategy: .failover, members: [
                RouteMember(providerID: "pool", model: "blocked"),
                RouteMember(providerID: "pool", model: "premium")
            ]),
            RouteGroup(id: "denied", name: "Denied", strategy: .failover,
                members: [RouteMember(providerID: "pool", model: "blocked")]),
            RouteGroup(id: "manual-denied", name: "Manual denied", strategy: .manual, members: [
                RouteMember(providerID: "pool", model: "blocked"),
                RouteMember(providerID: "pool", model: "premium")
            ])
        ]
        let config = GatewayRuntimeConfig(state: state, gatewayKey: "fixture-gateway", secrets: [
            "secret-general": "key-general", "secret-premium": "key-premium", "secret-none": "key-none"
        ])
        let server = try await gateway(config); defer { server.stop() }
        let port = try XCTUnwrap(server.boundPort)

        let (catalogBody, catalogStatus) = try await call(port, "/v1/models")
        XCTAssertEqual(catalogStatus, 200)
        let catalog = try XCTUnwrap(JSONSerialization.jsonObject(with: catalogBody) as? [String: Any])
        let entries = try XCTUnwrap(catalog["data"] as? [[String: Any]])
        XCTAssertEqual(entries.compactMap { $0["id"] as? String }, ["pool/m", "pool/premium", "group/fallback"])

        for model in ["pool/m", "pool/premium", "group/fallback", "m"] {
            let (_, status) = try await call(port, "/v1/chat/completions", body: [
                "model": model, "messages": [["role": "user", "content": "fixture"]]
            ])
            XCTAssertEqual(status, 200, "model route should resolve through an account explicitly permitted for \(model)")
        }
        let (_, deniedModelStatus) = try await call(port, "/v1/chat/completions", body: [
            "model": "pool/blocked", "messages": [["role": "user", "content": "fixture"]]
        ])
        let (_, deniedGroupStatus) = try await call(port, "/v1/chat/completions", body: [
            "model": "group/denied", "messages": [["role": "user", "content": "fixture"]]
        ])
        let (_, deniedManualGroupStatus) = try await call(port, "/v1/chat/completions", body: [
            "model": "group/manual-denied", "messages": [["role": "user", "content": "fixture"]]
        ])
        XCTAssertEqual(deniedModelStatus, 404)
        XCTAssertEqual(deniedGroupStatus, 404)
        XCTAssertEqual(deniedManualGroupStatus, 404, "A manual group with an unauthorized first target must not fall through")
        XCTAssertEqual(upstream.requests.count, 4, "Denied models must never reach upstream")
        XCTAssertEqual(upstream.requests.compactMap { $0.headers["authorization"] }, [
            "Bearer key-general", "Bearer key-premium", "Bearer key-premium", "Bearer key-general"
        ], "Every route shape must select an account whose exact model allowlist includes the resolved model")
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

    func testLoopbackAuthenticatedStatusReportsEffectiveListenerWithoutSecrets() async throws {
        let server = try await gateway(makeConfig([makeProvider("p", port: 9)])); defer { server.stop() }
        let port = try XCTUnwrap(server.boundPort)
        let denied = try await call(port, "/api/status", key: nil)
        XCTAssertEqual(denied.1, 401)
        let (body, status) = try await call(port, "/api/status")
        XCTAssertEqual(status, 200)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(object["ok"] as? Bool, true)
        XCTAssertNil(object["gatewayKey"])
        let gateway = try XCTUnwrap(object["gateway"] as? [String: Any])
        XCTAssertEqual(gateway["running"] as? Bool, true)
        XCTAssertEqual(gateway["port"] as? Int, Int(port))
        XCTAssertEqual(gateway["foregroundOnly"] as? Bool, true)
        XCTAssertEqual(object["configuredProviders"] as? Int, 1)
        XCTAssertEqual(object["usableProviders"] as? Int, 1)
        XCTAssertEqual(object["availableModels"] as? Int, 1)
    }

    func testLoopbackSessionAffinityReusesOnlyExplicitSessionAccount() async throws {
        let upstream = try LoopbackUpstream(mode: .json, holdResponseOpen: true); try await upstream.start(); defer { upstream.stop() }
        var provider = makeProvider("pool", port: upstream.port)
        provider.accounts = [
            ProviderAccount(id: "a", name: "A", secretRef: "secret-a"),
            ProviderAccount(id: "b", name: "B", secretRef: "secret-b")
        ]
        var state = makeConfig([provider]).state
        state.gateway.sessionAffinityEnabled = true
        let config = GatewayRuntimeConfig(state: state, gatewayKey: "fixture-gateway",
            secrets: ["secret-a": "upstream-a", "secret-b": "upstream-b"])
        let server = try await gateway(config); defer { server.stop() }
        let port = try XCTUnwrap(server.boundPort)
        let body: [String: Any] = ["model": "pool/m", "metadata": ["thread_id": "body-session", "keep": "provider-data"], "messages": [["role": "user", "content": "fixture"]]]
        let first = Task { try await call(port, "/v1/chat/completions", body: body, sessionID: "conversation-A") }
        let concurrent = Task { try await call(port, "/v1/chat/completions", body: body, sessionID: "conversation-A") }
        for _ in 0..<100 where upstream.requestCount < 2 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(upstream.requestCount, 2, "Both concurrent first-turn calls must reach their selected upstream")
        upstream.releaseResponse()
        let firstResult = try await first.value
        let concurrentResult = try await concurrent.value
        XCTAssertEqual(firstResult.1, 200)
        XCTAssertEqual(concurrentResult.1, 200)
        let (differentBody, differentStatus) = try await call(port, "/v1/chat/completions", body: body, sessionID: "conversation-B")
        XCTAssertEqual(differentStatus, 200)
        XCTAssertFalse(differentBody.isEmpty)
        let (sameBody, sameStatus) = try await call(port, "/v1/chat/completions", body: body, sessionID: "conversation-A")
        XCTAssertEqual(sameStatus, 200)
        XCTAssertFalse(sameBody.isEmpty)
        let authorization = upstream.requests.compactMap { $0.headers["authorization"] }
        XCTAssertEqual(authorization.count, 4)
        XCTAssertEqual(authorization[0], authorization[1], "Concurrent first-turn requests for one session must share one account")
        XCTAssertEqual(authorization[2], "Bearer upstream-b", "A different session must retain normal weighted account rotation")
        XCTAssertEqual(authorization[3], authorization[0], "Committed session affinity must reuse its original account")
        XCTAssertTrue(upstream.requests.allSatisfy { request in
            guard let object = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any] else { return false }
            guard let metadata = object["metadata"] as? [String: Any] else { return true }
            return metadata["thread_id"] == nil && metadata["keep"] as? String == "provider-data"
        }, "Session IDs are used only for local routing and never forwarded upstream")
    }

    func testLoopbackSessionAffinityDisabledPreservesExistingWeightedRotation() async throws {
        let upstream = try LoopbackUpstream(mode: .json); try await upstream.start(); defer { upstream.stop() }
        var provider = makeProvider("pool", port: upstream.port)
        provider.accounts = [
            ProviderAccount(id: "a", name: "A", secretRef: "secret-a"),
            ProviderAccount(id: "b", name: "B", secretRef: "secret-b")
        ]
        let state = makeConfig([provider]).state // Default-off remains exactly the old per-request behavior.
        let config = GatewayRuntimeConfig(state: state, gatewayKey: "fixture-gateway",
            secrets: ["secret-a": "upstream-a", "secret-b": "upstream-b"])
        let server = try await gateway(config); defer { server.stop() }
        let port = try XCTUnwrap(server.boundPort)
        let body: [String: Any] = ["model": "pool/m", "messages": [["role": "user", "content": "fixture"]]]
        for _ in 0..<2 {
            let (_, status) = try await call(port, "/v1/chat/completions", body: body, sessionID: "same-session")
            XCTAssertEqual(status, 200)
        }
        XCTAssertEqual(upstream.requests.compactMap { $0.headers["authorization"] }, ["Bearer upstream-a", "Bearer upstream-b"])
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
            let capture = UsageCapture()
            let server = try await gateway(config) { capture.append($0) }; defer { server.stop() }
            let response = try await call(try XCTUnwrap(server.boundPort), "/v1/chat/completions",
                body: ["model": "group/g", "messages": [["role": "user", "content": "fixture"]]])
            XCTAssertTrue([500, 502].contains(response.1))
            XCTAssertEqual(first.requestCount, 1); XCTAssertEqual(second.requestCount, 0)
            let diagnostic = try XCTUnwrap(capture.snapshot.first)
            if response.1 == 500 {
                XCTAssertEqual(diagnostic.executionState, .responseObserved)
                XCTAssertEqual(diagnostic.responsePhase, .headersObserved)
                XCTAssertEqual(diagnostic.failureKind, .upstreamServerError)
            } else {
                XCTAssertEqual(diagnostic.executionState, .unknownAfterDispatch)
                XCTAssertEqual(diagnostic.responsePhase, .unknown)
                XCTAssertEqual(diagnostic.failureKind, .transportOrProtocol)
            }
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
        let disconnected = expectation(description: "upstream cancelled on downstream RST")
        upstream.onDisconnect = { disconnected.fulfill() }
        let socket = try openStreamingSocket(port: port, model: "p/m")
        let limited = try await call(port, "/v1/chat/completions", body: ["model": "p/m", "messages": []])
        XCTAssertEqual(limited.1, 429)
        var reset = linger(l_onoff: 1, l_linger: 0)
        _ = withUnsafePointer(to: &reset) { setsockopt(socket, SOL_SOCKET, SO_LINGER, $0, socklen_t(MemoryLayout<linger>.size)) }
        Darwin.close(socket) // force an unambiguous downstream TCP RST, not a legal upload half-close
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
        var state = PersistentState()
        state.gateway.enabled = true // Loopback server tests explicitly opt in to listener behavior.
        state.providers = providers; state.privacy.enabled = false
        return GatewayRuntimeConfig(state: state, gatewayKey: "fixture-gateway",
            secrets: Dictionary(uniqueKeysWithValues: providers.map { ($0.accounts[0].secretRef, "fixture-upstream") }))
    }
    private func gateway(_ config: GatewayRuntimeConfig,
                         usage: @escaping (UsageRecord) async -> Void = { _ in }) async throws -> GatewayHTTPServer {
        let probe = ListenerStartupProbe()
        let server = try GatewayHTTPServer(port: 0, configuration: { config }, usage: usage, status: { running, message in
            if running || message != nil { probe.complete(running: running, message: message) }
        })
        try server.start()
        guard let result = probe.wait(seconds: 3) else {
            server.stop()
            throw GatewayFailure(500, "timed out waiting for gateway listener startup")
        }
        guard result.0 else {
            server.stop()
            throw GatewayFailure(500, "gateway listener failed: \(result.1 ?? "unknown listener error")")
        }
        guard let port = server.boundPort, port > 0 else {
            server.stop()
            throw GatewayFailure(500, "listener reported ready without a bound port")
        }
        return server
    }
    private func openStreamingSocket(port: UInt16, model: String) throws -> Int32 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw GatewayFailure(500, "test socket open failed") }
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        _ = withUnsafePointer(to: &timeout) { setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, $0, socklen_t(MemoryLayout<timeval>.size)) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        _ = "127.0.0.1".withCString { inet_pton(AF_INET, $0, &address.sin_addr) }
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard connected == 0 else { Darwin.close(fd); throw GatewayFailure(500, "test socket connect failed") }
        let body = try JSONSerialization.data(withJSONObject: ["model": model, "stream": true,
            "messages": [["role": "user", "content": "fixture"]]])
        let header = "POST /v1/chat/completions HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nAuthorization: Bearer fixture-gateway\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\n\r\n"
        var request = Data(header.utf8); request.append(body)
        var sentTotal = 0
        try request.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { throw GatewayFailure(500, "test socket request was empty") }
            while sentTotal < raw.count {
                let count = Darwin.send(fd, base.advanced(by: sentTotal), raw.count - sentTotal, 0)
                guard count > 0 else { throw GatewayFailure(500, "test socket send failed") }
                sentTotal += count
            }
        }
        let expected = Data("data: {\"text\":\"first\"}\r\n\r\n".utf8)
        var received = Data(); var buffer = [UInt8](repeating: 0, count: 4096)
        while received.range(of: expected) == nil {
            let count = buffer.withUnsafeMutableBytes { raw in
                Darwin.recv(fd, raw.baseAddress, raw.count, 0)
            }
            guard count > 0 else { Darwin.close(fd); throw GatewayFailure(500, "test SSE did not arrive") }
            received.append(contentsOf: buffer.prefix(count))
            guard received.count < 64 * 1024 else { Darwin.close(fd); throw GatewayFailure(500, "test SSE response too large") }
        }
        return fd
    }

    private func inferenceRequest(_ port: UInt16, model: String, stream: Bool) throws -> URLRequest {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/chat/completions")!, timeoutInterval: 5)
        request.httpMethod = "POST"; request.setValue("Bearer fixture-gateway", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["model": model, "stream": stream, "messages": [["role": "user", "content": "fixture"]]])
        return request
    }
    private func call(_ port: UInt16, _ path: String, body: [String: Any]? = nil,
                      key: String? = "fixture-gateway", sessionID: String? = nil) async throws -> (Data, Int) {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)" + path)!, timeoutInterval: 5)
        if let key { request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization") }
        if let sessionID { request.setValue(sessionID, forHTTPHeaderField: "X-Session-ID") }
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
    private let holdResponseOpen: Bool
    private let queue = DispatchQueue(label: "gateway.test.upstream")
    private let lock = NSLock()
    private var captured: [IncomingRequest] = []
    private var sockets: [NWConnection] = []
    private var streams: [NWConnection] = []
    private var released = false
    private var responseReleased = false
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
    init(mode: Mode, holdStreamOpen: Bool = false, holdResponseOpen: Bool = false) throws {
        self.mode = mode; self.holdStreamOpen = holdStreamOpen; self.holdResponseOpen = holdResponseOpen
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
    func releaseResponse() {
        lock.lock(); responseReleased = true; let current = Array(sockets); lock.unlock()
        for connection in current { sendJSONResponse(connection) }
    }
    private func sendJSONResponse(_ connection: NWConnection) {
        let body = Data(#"{"id":"fixture","model":"m","object":"chat.completion","choices":[{"index":0,"message":{"role":"assistant","content":"hello"},"finish_reason":"stop"}],"usage":{"prompt_tokens":2,"completion_tokens":1,"total_tokens":3}}"#.utf8)
        respondFixed(connection, status: 200, body: body)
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
            lock.lock(); let wait = holdResponseOpen && !responseReleased
            lock.unlock()
            if !wait { sendJSONResponse(connection) }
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
