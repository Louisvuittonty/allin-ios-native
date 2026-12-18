import Foundation
import XCTest
@testable import AllInIOS

final class SystemPromptMiddlewareTests: XCTestCase {
    private let prompt = "Global rules"
    private let modes: [SystemPromptMode] = [.prepend, .append]

    private func makeConfig(_ mode: SystemPromptMode = .prepend, text: String? = nil) -> GatewayConfig {
        var config = GatewayConfig()
        config.systemPrompt = SystemPromptPolicy(enabled: true, text: text ?? prompt, mode: mode)
        return config
    }

    private func request(_ object: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: object)
    }

    private func object(_ data: Data) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func assertApplied(_ result: SystemPromptResult, equals expected: [String: Any],
                               file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertTrue(result.applied, file: file, line: line)
        XCTAssertEqual(result.responseHeaders, ["X-AllIn-Middleware": "system-prompt"], file: file, line: line)
        // Compare JSON values, not Foundation's serialization order or whitespace.
        XCTAssertTrue(NSDictionary(dictionary: try object(result.body)).isEqual(to: expected), file: file, line: line)
    }

    private func assertRejected(_ data: Data, kind: GatewayProtocol, config: GatewayConfig,
                                status: Int, secrets: [String] = [],
                                file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try SystemPromptMiddleware.apply(data, protocolKind: kind, config: config), file: file, line: line) { error in
            guard let failure = error as? GatewayFailure else {
                XCTFail("Expected GatewayFailure", file: file, line: line)
                return
            }
            XCTAssertEqual(failure.status, status, file: file, line: line)
            let descriptions = [failure.message, String(describing: error), error.localizedDescription].joined(separator: " ")
            for secret in secrets {
                XCTAssertFalse(descriptions.contains(secret), "Error must not disclose request or policy text", file: file, line: line)
            }
        }
    }

    func testDisabledAndLegacyPoliciesPreserveExactBytesWithoutMarker() throws {
        let data = Data(" { \"model\" : \"m\", \"messages\" : [], \"input\" : \"hello\", \"vendor_option\" : 1.00 }\n".utf8)
        let policies: [SystemPromptPolicy?] = [nil, SystemPromptPolicy(),
            SystemPromptPolicy(enabled: false, text: prompt, mode: .append)]
        for policy in policies {
            var config = GatewayConfig()
            config.systemPrompt = policy
            for kind: GatewayProtocol in [.chat, .messages, .responses] {
                let result = try SystemPromptMiddleware.apply(data, protocolKind: kind, config: config)
                XCTAssertEqual(result.body, data)
                XCTAssertFalse(result.applied)
                XCTAssertTrue(result.responseHeaders.isEmpty)
            }
        }
    }

    func testChatMergesOnlyFirstSystemStringInBothModesAndPreservesOtherFields() throws {
        for mode in modes {
            for current in ["Client rules", ""] {
                let messages: [[String: Any]] = [
                    ["role": "developer", "content": "Developer rules", "name": "owner"],
                    ["role": "system", "content": current, "name": "first", "metadata": ["keep": true]],
                    ["role": "system", "content": "Later rules"],
                    ["role": "assistant", "content": NSNull(), "tool_calls": [["id": "call-1", "type": "function", "function": ["name": "lookup", "arguments": "{\"q\":1}"]]]],
                    ["role": "tool", "tool_call_id": "call-1", "content": "Tool result"],
                    ["role": "user", "content": [["type": "image_url", "image_url": ["url": "https://example.invalid/image"]]]]
                ]
                let body: [String: Any] = ["model": "m", "messages": messages, "stream": true, "vendor": ["keep": [1, 2]]]
                var expectedMessages = messages
                expectedMessages[1]["content"] = current.isEmpty ? prompt :
                    (mode == .prepend ? prompt + "\n\n" + current : current + "\n\n" + prompt)
                var expected = body
                expected["messages"] = expectedMessages
                let result = try SystemPromptMiddleware.apply(request(body), protocolKind: .chat, config: makeConfig(mode))
                try assertApplied(result, equals: expected)
            }
        }
    }

    func testChatInsertsSystemAtIndexZeroWithoutReplacingDeveloperOrEmptyArray() throws {
        let conversation: [[String: Any]] = [
            ["role": "developer", "content": "Keep developer", "metadata": ["tag": "original"]],
            ["role": "user", "content": "Hello"]
        ]
        for messages in [conversation, []] {
            for mode in modes {
                let body: [String: Any] = ["model": "m", "messages": messages, "temperature": 0.25]
                var expected = body
                expected["messages"] = [["role": "system", "content": prompt]] + messages
                let result = try SystemPromptMiddleware.apply(request(body), protocolKind: .chat, config: makeConfig(mode))
                try assertApplied(result, equals: expected)
            }
        }
    }

    func testAnthropicSystemStringsMergeInBothModesIncludingMissingAndEmpty() throws {
        for mode in modes {
            for current: String? in [nil, "", "Client rules"] {
                var body: [String: Any] = ["model": "m", "messages": [["role": "user", "content": "Hello"]],
                    "max_tokens": 128, "tools": [["name": "lookup", "input_schema": ["type": "object"]]]]
                body["system"] = current
                var expected = body
                expected["system"] = current.map { text in
                    text.isEmpty ? prompt : (mode == .prepend ? prompt + "\n\n" + text : text + "\n\n" + prompt)
                } ?? prompt
                let result = try SystemPromptMiddleware.apply(request(body), protocolKind: .messages, config: makeConfig(mode))
                try assertApplied(result, equals: expected)
            }
        }
    }

    func testResponsesInstructionsMergeInBothModesWithoutChangingInputOrTools() throws {
        for mode in modes {
            for current: String? in [nil, "", "Client rules"] {
                var body: [String: Any] = ["model": "m", "previous_response_id": "resp-1",
                    "input": [["type": "function_call_output", "call_id": "call-1", "output": "Keep output"],
                              ["role": "user", "content": [["type": "input_text", "text": "Hello"]]]],
                    "tools": [["type": "function", "name": "lookup", "parameters": ["type": "object"]]],
                    "metadata": ["keep": "unchanged"]]
                body["instructions"] = current
                var expected = body
                expected["instructions"] = current.map { text in
                    text.isEmpty ? prompt : (mode == .prepend ? prompt + "\n\n" + text : text + "\n\n" + prompt)
                } ?? prompt
                let result = try SystemPromptMiddleware.apply(request(body), protocolKind: .responses, config: makeConfig(mode))
                try assertApplied(result, equals: expected)
            }
        }
    }

    func testAnthropicTextBlocksRetainCacheControlAndAllMetadataInBothModes() throws {
        let blocks: [[String: Any]] = [
            ["type": "text", "text": "Cached rules", "cache_control": ["type": "ephemeral", "ttl": "1h"],
             "metadata": ["nested": ["keep": true]], "citations": [["start": 1, "end": 3]]],
            ["type": "text", "text": "More rules", "vendor_flag": 17]
        ]
        for mode in modes {
            for existing in [blocks, []] {
                let body: [String: Any] = ["model": "m", "system": existing, "max_tokens": 128,
                    "messages": [["role": "user", "content": "Hello"]]]
                let injected: [String: Any] = ["type": "text", "text": prompt]
                var expected = body
                expected["system"] = mode == .prepend ? [injected] + existing : existing + [injected]
                let result = try SystemPromptMiddleware.apply(request(body), protocolKind: .messages, config: makeConfig(mode))
                try assertApplied(result, equals: expected)
            }
        }
    }

    func testMalformedAndUnsupportedContentIsRejectedWithoutDisclosingSecrets() throws {
        let policySecret = "PRIVATE_POLICY_SENTINEL_73"
        let bodySecret = "PRIVATE_BODY_SENTINEL_42"
        let config = makeConfig(text: policySecret)
        let unsupported: [Any] = [NSNull(), 42, true,
            [["type": "image", "source": ["data": bodySecret]]],
            [["type": "text", "text": 42]], ["unexpected": bodySecret]]
        for value in unsupported {
            let cases: [(GatewayProtocol, [String: Any])] = [
                (.chat, ["model": "m", "messages": [["role": "system", "content": value]], "secret": bodySecret]),
                (.messages, ["model": "m", "system": value, "messages": [], "secret": bodySecret]),
                (.responses, ["model": "m", "instructions": value, "input": bodySecret])
            ]
            for (kind, body) in cases {
                assertRejected(try request(body), kind: kind, config: config, status: 422,
                               secrets: [policySecret, bodySecret])
            }
        }
        let invalidChatBodies: [[String: Any]] = [
            ["model": "m"], ["model": "m", "messages": NSNull()],
            ["model": "m", "messages": "not an array"],
            ["model": "m", "messages": [["role": "system"]]]
        ]
        for body in invalidChatBodies {
            assertRejected(try request(body), kind: .chat, config: config, status: 422, secrets: [policySecret])
        }
        // This is intentionally truncated JSON, with private text before the syntax error.
        let malformed = Data(("{\"model\":\"m\",\"secret\":\"" + bodySecret + "\",\"messages\":[").utf8)
        assertRejected(malformed, kind: .chat, config: config, status: 400, secrets: [policySecret, bodySecret])
    }

    func testPolicyValidationUsesUTF8LimitAndRejectsBlankOrForbiddenControls() throws {
        let defaults = SystemPromptPolicy()
        XCTAssertFalse(defaults.enabled)
        XCTAssertEqual(defaults.text, "")
        XCTAssertEqual(defaults.mode, .prepend)
        XCTAssertTrue(defaults.isValid)
        let atLimit = String(repeating: "😀", count: 4_096)
        XCTAssertEqual(atLimit.utf8.count, 16_384)
        XCTAssertTrue(SystemPromptPolicy(enabled: true, text: atLimit).isValid)
        XCTAssertFalse(SystemPromptPolicy(enabled: true, text: atLimit + "a").isValid)
        XCTAssertTrue(SystemPromptPolicy(enabled: true, text: String(repeating: "a", count: 16_384)).isValid)
        XCTAssertFalse(SystemPromptPolicy(enabled: false, text: String(repeating: "a", count: 16_385)).isValid)
        XCTAssertTrue(SystemPromptPolicy(enabled: true, text: "a\tb\rc\nd").isValid)
        let data = try request(["model": "m", "messages": [["role": "user", "content": "Hello"]]])
        for text in ["", " ", "\t\r\n", " \u{2003} "] {
            XCTAssertFalse(SystemPromptPolicy(enabled: true, text: text).isValid)
            XCTAssertTrue(SystemPromptPolicy(enabled: false, text: text).isValid)
            assertRejected(data, kind: .chat, config: makeConfig(text: text), status: 422)
        }
        for control in ["\u{0}", "\u{1}", "\u{B}", "\u{C}", "\u{1F}", "\u{7F}"] {
            for enabled in [false, true] {
                let policy = SystemPromptPolicy(enabled: enabled, text: "a" + control + "b")
                XCTAssertFalse(policy.isValid)
                var invalidConfig = GatewayConfig()
                invalidConfig.systemPrompt = policy
                assertRejected(data, kind: .chat, config: invalidConfig, status: 422)
            }
        }
        assertRejected(data, kind: .chat, config: makeConfig(text: atLimit + "a"), status: 422)
    }

    func testInputAndRewrittenOutputAreBothBoundedByRequestBytes() throws {
        let cases: [(GatewayProtocol, [String: Any])] = [
            (.chat, ["model": "m", "messages": [["role": "user", "content": "Hello"]]]),
            (.messages, ["model": "m", "messages": [["role": "user", "content": "Hello"]], "max_tokens": 128]),
            (.responses, ["model": "m", "input": "Hello"])
        ]
        for (kind, body) in cases {
            let data = try request(body)
            var config = makeConfig(text: String(repeating: "界", count: 256))
            let rewritten = try SystemPromptMiddleware.apply(data, protocolKind: kind, config: config)
            config.maxRequestBytes = data.count - 1
            assertRejected(data, kind: kind, config: config, status: 413)
            config.maxRequestBytes = rewritten.body.count - 1
            XCTAssertGreaterThanOrEqual(config.maxRequestBytes, data.count)
            assertRejected(data, kind: kind, config: config, status: 413)
            config.maxRequestBytes = rewritten.body.count
            let exactLimit = try SystemPromptMiddleware.apply(data, protocolKind: kind, config: config)
            XCTAssertTrue(exactLimit.applied)
            XCTAssertEqual(exactLimit.body.count, config.maxRequestBytes)
        }
    }

    func testDuplicateKeysAreRejectedBeforeAnyRewriteCanCollapseThem() {
        let cases: [(GatewayProtocol, String)] = [
            (.chat, #"{"model":"m","model":"other","messages":[]}"#),
            (.chat, #"{"model":"m","messages":[{"role":"system","content":"first","content":"second"}]}"#),
            (.messages, #"{"model":"m","system":"first","system":"second","messages":[]}"#),
            (.responses, #"{"model":"m","input":"Hello","instructions":"first","instruct\u0069ons":"second"}"#),
            (.responses, #"{"model":"m","input":"Hello","metadata":{"keep":1,"keep":2}}"#)
        ]
        for (kind, json) in cases {
            assertRejected(Data(json.utf8), kind: kind, config: makeConfig(), status: 400)
        }
    }

    func testBudgetCountsInjectedSystemAndFailsRatherThanTrimmingIt() throws {
        var config = makeConfig(text: String(repeating: "Protected instruction ", count: 200))
        config.maxContextTokens = 200
        config.reserveOutputTokens = 0
        config.keepRecentMessages = 1
        let data = try request(["model": "m", "messages": [
            ["role": "user", "content": String(repeating: "old history ", count: 200)],
            ["role": "assistant", "content": "Old answer"],
            ["role": "user", "content": "Latest question"]
        ]])
        let baseline = try ContextBudget.apply(data, protocolKind: .chat, config: config)
        XCTAssertEqual(baseline.droppedMessages, 2)
        XCTAssertLessThanOrEqual(baseline.inputTokenEstimate, config.maxContextTokens)
        // Explicitly model middleware-before-budget; no gateway, network or privacy dependencies.
        let injected = try SystemPromptMiddleware.apply(data, protocolKind: .chat, config: config)
        let messages = try XCTUnwrap(try object(injected.body)["messages"] as? [[String: Any]])
        XCTAssertEqual(messages.first?["role"] as? String, "system")
        XCTAssertEqual(messages.first?["content"] as? String, config.systemPrompt?.text)
        XCTAssertGreaterThan(ContextBudget.estimateTokens(try XCTUnwrap(config.systemPrompt?.text)), config.maxContextTokens)
        XCTAssertThrowsError(try ContextBudget.apply(injected.body, protocolKind: .chat, config: config)) { error in
            XCTAssertEqual((error as? GatewayFailure)?.status, 413)
        }
    }

    func testPromptPolicyChangesRetireOldSessionAffinity() throws {
        var store = SessionAffinityStore()
        let account = ProviderAccount(id: "a", secretRef: "s")
        let provider = Provider(id: "p", name: "P", endpoint: "https://example.invalid/v1", models: ["m"], accounts: [account])
        let target = SessionAffinityTarget(providerID: "p", endpoint: provider.endpoint, protocolKind: .openAI, model: "m", accountID: "a", secretRef: "s")
        let policies: [SystemPromptPolicy?] = [nil, SystemPromptPolicy(enabled: true, text: "First"),
            SystemPromptPolicy(enabled: true, text: "Second"), SystemPromptPolicy(enabled: true, text: "Second", mode: .append),
            SystemPromptPolicy(enabled: false, text: "Second", mode: .append)]
        var previous: Data?
        for (index, policy) in policies.enumerated() {
            let fingerprint = store.observeConfiguration(enabled: true, providers: [provider], groups: [], systemPrompt: policy)
            if let previous { XCTAssertNotEqual(fingerprint, previous) }
            let key = try XCTUnwrap(store.key(headers: ["x-session-id": "policy-session"], body: [:], protocolKind: .chat, model: "p/m"))
            let time = TimeInterval(100 + index)
            XCTAssertNil(store.target(for: key, now: time), "Changed text, mode or enabled state must retire previous preference")
            let reservation = try XCTUnwrap(store.reserve(key, configuration: fingerprint, now: time, proposedTarget: { target }).0)
            store.bind(reservation, target: target, configuration: fingerprint, now: time)
            XCTAssertEqual(store.target(for: key, now: time), target)
            previous = fingerprint
        }
    }

    func testInvalidPromptPolicyDoesNotDecodeAsEnabledConfig() throws {
        let cases = [SystemPromptPolicy(enabled: true, text: ""), SystemPromptPolicy(enabled: true, text: "forbidden\u{0}text")]
        for policy in cases {
            var config = GatewayConfig(); config.systemPrompt = policy
            let encoded = try JSONEncoder.allIn.encode(config)
            XCTAssertThrowsError(try JSONDecoder.allIn.decode(GatewayConfig.self, from: encoded))
        }
    }

    func testPolicyAndGatewayJSONRoundTripAndLegacyDecodeRemainCompatible() throws {
        let legacy = Data(#"{"port":3425,"enabled":false,"maxRequestBytes":8388608,"timeoutSeconds":120,"requestsPerMinute":0,"maxConcurrentRequests":16,"allowBareModelNames":false}"#.utf8)
        let oldConfig = try JSONDecoder.allIn.decode(GatewayConfig.self, from: legacy)
        XCTAssertNil(oldConfig.systemPrompt)
        XCTAssertNil(try JSONDecoder.allIn.decode(GatewayConfig.self, from: JSONEncoder.allIn.encode(oldConfig)).systemPrompt)
        for mode in modes {
            let config = makeConfig(mode, text: "Unicode 规则\twith\nlines")
            let policy = try XCTUnwrap(config.systemPrompt)
            let decodedPolicy = try JSONDecoder.allIn.decode(SystemPromptPolicy.self, from: JSONEncoder.allIn.encode(policy))
            XCTAssertEqual(decodedPolicy, policy)
            XCTAssertEqual(Set([policy, decodedPolicy]).count, 1)
            let restored = try JSONDecoder.allIn.decode(GatewayConfig.self, from: JSONEncoder.allIn.encode(config))
            XCTAssertEqual(restored.systemPrompt, policy)
            XCTAssertEqual(restored.maxRequestBytes, config.maxRequestBytes)
        }
    }
}
