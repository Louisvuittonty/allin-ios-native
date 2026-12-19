import Foundation
import XCTest
@testable import AllInIOS

final class WordGuardMiddlewareTests: XCTestCase {
    private func config(_ policy: WordGuardPolicy) -> GatewayConfig {
        var value = GatewayConfig(); value.wordGuard = policy; return value
    }

    func testDisabledAndNoMatchPreserveOriginalBytes() throws {
        let data = Data(#"{"model":"m","messages":[{"role":"user","content":"ordinary"}]}"#.utf8)
        let disabled = try WordGuardMiddleware.apply(data, protocolKind: .chat, config: config(WordGuardPolicy()))
        XCTAssertEqual(disabled.body, data); XCTAssertFalse(disabled.applied)
        let enabled = WordGuardPolicy(enabled: true, mode: .mask, words: ["secret"], patterns: [], maskWith: "***")
        let result = try WordGuardMiddleware.apply(data, protocolKind: .chat, config: config(enabled))
        XCTAssertEqual(result.body, data); XCTAssertFalse(result.applied)
    }

    func testMaskChangesOnlyUserAndSystemTextBlocks() throws {
        let body: [String: Any] = ["model": "m", "messages": [
            ["role": "system", "content": "Secret policy"],
            ["role": "user", "content": [["type": "text", "text": "my SECRET value"]]],
            ["role": "assistant", "content": "assistant secret stays unchanged"]
        ]]
        let data = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        let policy = WordGuardPolicy(enabled: true, mode: .mask, words: ["secret"], patterns: [], maskWith: "[x]")
        let result = try WordGuardMiddleware.apply(data, protocolKind: .chat, config: config(policy))
        XCTAssertTrue(result.applied)
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: result.body) as? [String: Any])
        let messages = try XCTUnwrap(root["messages"] as? [[String: Any]])
        XCTAssertEqual(messages[0]["content"] as? String, "[x] policy")
        let blocks = try XCTUnwrap(messages[1]["content"] as? [[String: Any]])
        XCTAssertEqual(blocks[0]["text"] as? String, "my [x] value")
        XCTAssertEqual(messages[2]["content"] as? String, "assistant secret stays unchanged")
    }

    func testBlockRejectsResponsesInstructionsAndInputBeforeDispatch() throws {
        let data = try JSONSerialization.data(withJSONObject: [
            "model": "m", "instructions": "safe", "input": [["role": "user", "content": "contains forbidden"]]
        ])
        let policy = WordGuardPolicy(enabled: true, mode: .block, words: ["forbidden"], patterns: [], maskWith: "***")
        XCTAssertThrowsError(try WordGuardMiddleware.apply(data, protocolKind: .responses, config: config(policy))) { error in
            XCTAssertEqual((error as? GatewayFailure)?.status, 422)
        }
    }

    func testRegexMaskAndInvalidPatternFailClosed() throws {
        let data = Data(#"{"model":"m","messages":[{"role":"user","content":"ticket A-123"}]}"#.utf8)
        let policy = WordGuardPolicy(enabled: true, mode: .mask, words: [],
            patterns: [WordGuardPattern(pattern: #"A-\d+"#, label: "ticket")], maskWith: "[redacted]")
        let result = try WordGuardMiddleware.apply(data, protocolKind: .chat, config: config(policy))
        XCTAssertTrue(String(decoding: result.body, as: UTF8.self).contains("[redacted]"))
        let invalid = WordGuardPolicy(enabled: true, mode: .mask, words: [],
            patterns: [WordGuardPattern(pattern: "(", label: "bad")], maskWith: "***")
        XCTAssertFalse(invalid.isValid)
        XCTAssertThrowsError(try WordGuardMiddleware.apply(data, protocolKind: .chat, config: config(invalid)))
    }

    func testStreamingIsRejectedToAvoidCrossChunkResponseLeakage() throws {
        let data = Data(#"{"model":"m","messages":[{"role":"user","content":"secret"}],"stream":true}"#.utf8)
        let policy = WordGuardPolicy(enabled: true, mode: .mask, words: ["secret"], patterns: [], maskWith: "***")
        XCTAssertThrowsError(try WordGuardMiddleware.apply(data, protocolKind: .chat, config: config(policy), streaming: true)) { error in
            XCTAssertEqual((error as? GatewayFailure)?.status, 422)
        }
    }

    func testResponsesStringInputAndConfigurationRoundTrip() throws {
        let policy = WordGuardPolicy(enabled: true, mode: .mask, words: ["token"], patterns: [], maskWith: "###")
        let data = Data(#"{"model":"m","input":"token value"}"#.utf8)
        let result = try WordGuardMiddleware.apply(data, protocolKind: .responses, config: config(policy))
        XCTAssertTrue(result.applied)
        XCTAssertTrue(String(decoding: result.body, as: UTF8.self).contains("### value"))
        let encoded = try JSONEncoder.allIn.encode(policy)
        let decoded = try JSONDecoder.allIn.decode(WordGuardPolicy.self, from: encoded)
        XCTAssertEqual(decoded, policy)
    }
}
