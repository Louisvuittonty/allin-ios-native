import XCTest
@testable import AllInIOS

final class ModelTests: XCTestCase {
    func testEmptyStateDoesNotInventProvidersOrUsage() throws {
        let state = PersistentState()
        XCTAssertTrue(state.providers.isEmpty)
        XCTAssertTrue(state.groups.isEmpty)
        XCTAssertTrue(state.usage.isEmpty)
        XCTAssertFalse(state.gateway.allowBareModelNames)
        XCTAssertEqual(state.gateway.port, 3425)
    }

    func testConfigurationRoundTripContainsReferencesNotSecrets() throws {
        var state = PersistentState()
        state.providers = [Provider(name: "Mock", endpoint: "https://example.invalid/v1", models: ["example"], accounts: [ProviderAccount(name: "Synthetic")])]
        let data = try JSONEncoder.allIn.encode(state)
        let restored = try JSONDecoder.allIn.decode(PersistentState.self, from: data)
        XCTAssertEqual(restored.providers, state.providers)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("provider-secret-"))
    }

    func testPrivacyRestoreEscapesJSONAndKeepsRoutingIdentity() throws {
        var settings = PrivacySettings()
        settings.customPatterns = [#"test\"value"#]
        var session = PrivacySession(settings: settings)
        let input: [String: Any] = ["model": "id/person@example.com", "messages": [["role": "user", "content": "Contact person@example.com or 13812345678"]]]
        let redacted = try session.redactRequest(input)
        XCTAssertEqual(redacted["model"] as? String, "id/person@example.com")
        XCTAssertEqual(session.hitCount, 2)
        let data = try JSONSerialization.data(withJSONObject: redacted)
        let restored = try session.restoreJSON(data)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: restored) as? [String: Any])
        let messages = try XCTUnwrap(object["messages"] as? [[String: Any]])
        XCTAssertEqual(messages[0]["content"] as? String, "Contact person@example.com or 13812345678")
    }

    func testInvalidPrivacyRuleFailsClosed() throws {
        var settings = PrivacySettings()
        settings.customPatterns = ["["]
        XCTAssertThrowsError(try PrivacySession.validate(settings))
    }
}
