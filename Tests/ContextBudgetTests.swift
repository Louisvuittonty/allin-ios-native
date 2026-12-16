import XCTest
@testable import AllInIOS

final class ContextBudgetTests: XCTestCase {
    private func request(_ object: [String: Any]) throws -> Data { try JSONSerialization.data(withJSONObject: object) }
    private func object(_ result: ContextBudgetResult) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: result.body) as? [String: Any])
    }

    func testEstimateIsAConservativeTextHeuristic() {
        XCTAssertEqual(ContextBudget.estimateTokens("你好"), 4)
        XCTAssertEqual(ContextBudget.estimateTokens("abcd"), 2)
        XCTAssertEqual(ContextBudget.estimateTokens("abcde"), 3)
        XCTAssertEqual(ContextBudget.estimateTokens(""), 0)
    }

    func testOldGatewayConfigurationDecodesWithBudgetDisabled() throws {
        let legacy = Data(#"{"port":3425,"enabled":false,"maxRequestBytes":8388608,"timeoutSeconds":120,"requestsPerMinute":0,"maxConcurrentRequests":16,"allowBareModelNames":false}"#.utf8)
        let config = try JSONDecoder.allIn.decode(GatewayConfig.self, from: legacy)
        XCTAssertEqual(config.maxContextTokens, 0)
        XCTAssertEqual(config.maxOutputTokens, 0)
        XCTAssertEqual(config.reserveOutputTokens, 4096)
        XCTAssertEqual(config.keepRecentMessages, 12)
    }

    func testDuplicateKeysFailBeforeBudgetCanNormalizeThem() throws {
        var config = GatewayConfig(); config.maxOutputTokens = 256
        let duplicate = Data(#"{"model":"safe","model":"attacker","messages":[],"max_tokens":1024}"#.utf8)
        XCTAssertThrowsError(try ContextBudget.apply(duplicate, protocolKind: .chat, config: config))
    }

    func testTrimmingRetainsSystemAndNewestUserAndReportsOnlyCounts() throws {
        var config = GatewayConfig()
        config.maxContextTokens = 200
        config.reserveOutputTokens = 0
        config.keepRecentMessages = 1
        let data = try request(["model": "m", "messages": [
            ["role": "system", "content": "always keep rules"],
            ["role": "user", "content": String(repeating: "old", count: 500)],
            ["role": "assistant", "content": String(repeating: "answer", count: 500)],
            ["role": "user", "content": "latest question"]
        ]])
        let result = try ContextBudget.apply(data, protocolKind: .chat, config: config)
        XCTAssertGreaterThan(result.droppedMessages, 0)
        XCTAssertTrue(result.responseHeaders["X-AllIn-Context-Trimmed"] == "true")
        let body = try object(result)
        let messages = try XCTUnwrap(body["messages"] as? [[String: Any]])
        XCTAssertEqual(messages.first?["role"] as? String, "system")
        XCTAssertEqual(messages.last?["content"] as? String, "latest question")
        XCTAssertEqual(result.droppedMessages, 2)
        XCTAssertLessThanOrEqual(result.inputTokenEstimate, 200)
    }

    func testToolContextIsNeverTrimmedLossily() throws {
        var config = GatewayConfig(); config.maxContextTokens = 120; config.reserveOutputTokens = 0
        let data = try request(["model": "m", "messages": [
            ["role": "user", "content": String(repeating: "history", count: 500)],
            ["role": "assistant", "content": "", "tool_calls": [["id": "call-1"]]],
            ["role": "tool", "tool_call_id": "call-1", "content": "result"],
            ["role": "user", "content": "latest"]
        ]])
        XCTAssertThrowsError(try ContextBudget.apply(data, protocolKind: .chat, config: config)) { error in
            XCTAssertEqual((error as? GatewayFailure)?.status, 413)
        }
    }

    func testOutputCapsUseProtocolSpecificFields() throws {
        var config = GatewayConfig(); config.maxOutputTokens = 256
        let chat = try ContextBudget.apply(request(["model": "m", "messages": [], "max_tokens": 2048]), protocolKind: .chat, config: config)
        XCTAssertEqual((try object(chat)["max_tokens"] as? Int), 256)
        let responses = try ContextBudget.apply(request(["model": "m", "input": "hello"]), protocolKind: .responses, config: config)
        XCTAssertEqual((try object(responses)["max_output_tokens"] as? Int), 256)
        let messages = try ContextBudget.apply(request(["model": "m", "messages": [], "max_tokens": 2048]), protocolKind: .messages, config: config)
        XCTAssertEqual((try object(messages)["max_tokens"] as? Int), 256)
    }

    func testProtectedRecentHistoryCannotBeSilentlyDropped() throws {
        var config = GatewayConfig()
        config.maxContextTokens = 200; config.reserveOutputTokens = 0; config.keepRecentMessages = 3
        let data = try request(["model": "m", "messages": [
            ["role": "user", "content": String(repeating: "old", count: 500)],
            ["role": "assistant", "content": "answer"],
            ["role": "user", "content": "latest"]
        ]])
        XCTAssertThrowsError(try ContextBudget.apply(data, protocolKind: .chat, config: config)) { error in
            XCTAssertEqual((error as? GatewayFailure)?.status, 413)
        }
    }

    func testDeclaredOutputIsReservedEvenWithoutGlobalOutputCap() throws {
        var config = GatewayConfig(); config.maxContextTokens = 200; config.reserveOutputTokens = 0
        let data = try request(["model": "m", "messages": [["role": "user", "content": "hello"]], "max_tokens": 201])
        XCTAssertThrowsError(try ContextBudget.apply(data, protocolKind: .chat, config: config))
    }

    func testOutputCapAndHistoryTrimmingBothSurviveRewrite() throws {
        var config = GatewayConfig()
        config.maxContextTokens = 400; config.maxOutputTokens = 64
        config.reserveOutputTokens = 64; config.keepRecentMessages = 1
        let data = try request(["model": "m", "messages": [
            ["role": "user", "content": String(repeating: "old", count: 500)],
            ["role": "assistant", "content": "answer"],
            ["role": "user", "content": "latest"]
        ], "max_tokens": 2048, "max_completion_tokens": 1024])
        let result = try ContextBudget.apply(data, protocolKind: .chat, config: config)
        let body = try object(result)
        XCTAssertEqual(result.droppedMessages, 2)
        XCTAssertEqual(body["max_tokens"] as? Int, 64)
        XCTAssertEqual(body["max_completion_tokens"] as? Int, 64)
    }

    func testInvalidOutputLimitsAreNotNormalizedIntoValidRequests() throws {
        var config = GatewayConfig(); config.maxOutputTokens = 256
        for value: Any in [true, -1, 0, 1.5, "1024"] {
            let data = try request(["model": "m", "messages": [], "max_tokens": value])
            XCTAssertThrowsError(try ContextBudget.apply(data, protocolKind: .chat, config: config))
        }
    }

    func testDisabledBudgetPreservesNativeRequestBytes() throws {
        let data = Data("{ \"model\" : \"m\", \"messages\" : [], \"vendor_option\": true }".utf8)
        let result = try ContextBudget.apply(data, protocolKind: .chat, config: GatewayConfig())
        XCTAssertEqual(result.body, data)
        XCTAssertTrue(result.responseHeaders.isEmpty)
    }

    func testUnchangedMultimodalRequestIsNotRejectedWhenUnderBudget() throws {
        var config = GatewayConfig(); config.maxContextTokens = 10_000; config.reserveOutputTokens = 0
        let data = try request(["model": "m", "messages": [["role": "user", "content": [["type": "image_url", "image_url": ["url": "https://example.invalid/i"]]]]]])
        let result = try ContextBudget.apply(data, protocolKind: .chat, config: config)
        XCTAssertEqual(result.droppedMessages, 0)
    }
}
