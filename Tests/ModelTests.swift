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

    func testEncryptedBackupRoundTripsWithoutExposingCredentials() throws {
        var state = PersistentState()
        state.gateway.enabled = false
        let account = ProviderAccount(id: "acct", secretRef: "secret-ref")
        state.providers = [Provider(id: "provider", name: "Fixture", endpoint: "https://example.invalid/v1", models: ["m"], accounts: [account])]
        let payload = EncryptedBackupPayload(state: state, gatewayKey: "GATEWAY-KEY-DO-NOT-LEAK-0123456789", secrets: ["secret-ref": "PROVIDER-SECRET-DO-NOT-LEAK"])
        let first = try EncryptedBackup.seal(payload, passphrase: "correct horse battery")
        let second = try EncryptedBackup.seal(payload, passphrase: "correct horse battery")
        XCTAssertNotEqual(first, second, "each backup must use a fresh random salt and nonce")
        let serialized = String(decoding: first, as: UTF8.self)
        XCTAssertFalse(serialized.contains("PROVIDER-SECRET-DO-NOT-LEAK"))
        XCTAssertFalse(serialized.contains("GATEWAY-KEY-DO-NOT-LEAK"))
        let opened = try EncryptedBackup.open(first, passphrase: "correct horse battery")
        XCTAssertEqual(opened.gatewayKey, payload.gatewayKey)
        XCTAssertEqual(opened.secrets, payload.secrets)
        XCTAssertEqual(opened.state.providers, payload.state.providers)
        XCTAssertFalse(opened.state.gateway.enabled)
    }

    func testEncryptedBackupRejectsWrongPasswordAndTampering() throws {
        let payload = EncryptedBackupPayload(state: PersistentState(), gatewayKey: "GATEWAY-KEY-DO-NOT-LEAK-0123456789", secrets: [:])
        let sealed = try EncryptedBackup.seal(payload, passphrase: "correct horse battery")
        XCTAssertThrowsError(try EncryptedBackup.open(sealed, passphrase: "incorrect horse battery"))
        var envelope = try XCTUnwrap(JSONSerialization.jsonObject(with: sealed) as? [String: Any])
        envelope["ciphertext"] = Data([0, 1, 2, 3]).base64EncodedString()
        let tampered = try JSONSerialization.data(withJSONObject: envelope)
        XCTAssertThrowsError(try EncryptedBackup.open(tampered, passphrase: "correct horse battery"))
        XCTAssertThrowsError(try EncryptedBackup.seal(payload, passphrase: "short"))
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

    func testPrivacyRulesMaskAndRestoreNationalIDsBankCardsAndLandlines() throws {
        var settings = PrivacySettings()
        settings.maskNationalIDs = true
        settings.maskBankCards = true
        settings.maskLandlines = true
        let input = "身份证 11010519491231002X，银行卡 6222021234567890123，座机 010-12345678，手机 13812345678"
        var session = PrivacySession(settings: settings)
        let masked = try session.redactText(input)
        XCTAssertFalse(masked.contains("11010519491231002X"))
        XCTAssertFalse(masked.contains("6222021234567890123"))
        XCTAssertFalse(masked.contains("010-12345678"))
        XCTAssertFalse(masked.contains("13812345678"))
        XCTAssertGreaterThanOrEqual(session.hitCount, 4)
        XCTAssertEqual(session.restoreText(masked), input)

        settings.maskNationalIDs = false
        settings.maskBankCards = false
        settings.maskLandlines = false
        var disabled = PrivacySession(settings: settings)
        XCTAssertEqual(try disabled.redactText(input), "身份证 11010519491231002X，银行卡 6222021234567890123，座机 010-12345678，手机 13812345678")
    }

    func testPrivacySettingsDecodeLegacySchemaWithNewRulesEnabled() throws {
        let legacy = Data(#"{"enabled":true,"maskKeys":true,"maskEmails":false,"maskPhones":true,"customPatterns":[]}"#.utf8)
        let decoded = try JSONDecoder.allIn.decode(PrivacySettings.self, from: legacy)
        XCTAssertFalse(decoded.maskNationalIDs)
        XCTAssertFalse(decoded.maskBankCards)
        XCTAssertFalse(decoded.maskLandlines)
        XCTAssertFalse(decoded.maskEmails)
    }

    func testInvalidPrivacyRuleFailsClosed() throws {
        var settings = PrivacySettings()
        settings.customPatterns = ["["]
        XCTAssertThrowsError(try PrivacySession.validate(settings))
    }
}
