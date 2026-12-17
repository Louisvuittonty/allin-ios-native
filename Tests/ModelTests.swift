import XCTest
@testable import AllInIOS

final class ModelTests: XCTestCase {
    func testAndroidCompatibleAPIKeyTransferRoundTripsSelectedProviderOnly() throws {
        let original = try APIKeyAccountTransfer.export(providerID: "openai", providerName: "OpenAI",
            keys: [("primary", "sk-test-primary-123", true), ("backup", "sk-test-backup-456", false)])
        XCTAssertTrue(String(decoding: original, as: UTF8.self).contains("all-in-accounts"))
        let parsed = try APIKeyAccountTransfer.parse(original, expectedProviderID: "openai")
        XCTAssertEqual(parsed.map(\.label), ["primary", "backup"])
        XCTAssertEqual(parsed.map(\.secret), ["sk-test-primary-123", "sk-test-backup-456"])
        XCTAssertEqual(parsed.map(\.enabled), [true, false])
        XCTAssertThrowsError(try APIKeyAccountTransfer.parse(original, expectedProviderID: "anthropic"))
    }

    func testTransferRejectsDuplicateJSONFieldsAndOAuthOnlyAccounts() throws {
        let duplicate = Data(#"{"format":"all-in-accounts","format":"all-in-accounts","version":1,"providers":[]}"#.utf8)
        XCTAssertThrowsError(try APIKeyAccountTransfer.parse(duplicate, expectedProviderID: "openai"))
        let oauth = Data(#"{"format":"all-in-accounts","version":1,"providers":[{"id":"openai","accounts":[{"type":"oauth","refresh":"secret"}],"keys":[]}]}"#.utf8)
        XCTAssertThrowsError(try APIKeyAccountTransfer.parse(oauth, expectedProviderID: "openai"))
    }

    func testUsageTokenTotalSaturatesInsteadOfOverflowing() {
        var row = UsageRecord(model: "m", provider: "p", statusCode: 200, inputTokens: Int.max, outputTokens: 1)
        XCTAssertEqual(row.safeTokenTotal, Int.max)
        row.inputTokens = -10; row.outputTokens = 4
        XCTAssertEqual(row.safeTokenTotal, 4)
        XCTAssertEqual(UsageRecord.saturatedAdd(Int.max, 1), Int.max)
    }

    func testGatewayConfigClampsOutputBudgetsBelowContextWindow() throws {
        let data = Data(#"{"maxContextTokens":1000,"reserveOutputTokens":2000,"maxOutputTokens":3000}"#.utf8)
        let config = try JSONDecoder.allIn.decode(GatewayConfig.self, from: data)
        XCTAssertEqual(config.reserveOutputTokens, 999)
        XCTAssertEqual(config.maxOutputTokens, 999)
    }

    func testEmptyStateDoesNotInventProvidersOrUsage() throws {
        let state = PersistentState()
        XCTAssertTrue(state.providers.isEmpty)
        XCTAssertTrue(state.groups.isEmpty)
        XCTAssertTrue(state.usage.isEmpty)
        XCTAssertFalse(state.gateway.allowBareModelNames)
        XCTAssertFalse(state.gateway.enabled, "A fresh install must not expose a listener until the user enables it")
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
        var phoneOnly = PrivacySession(settings: settings)
        let phoneMasked = try phoneOnly.redactText(input)
        XCTAssertTrue(phoneMasked.contains("11010519491231002X"))
        XCTAssertTrue(phoneMasked.contains("6222021234567890123"))
        XCTAssertTrue(phoneMasked.contains("010-12345678"))
        XCTAssertFalse(phoneMasked.contains("13812345678"), "disabling the extra rules must not disable phone masking")
        XCTAssertEqual(phoneOnly.hitCount, 1)
        XCTAssertEqual(phoneOnly.restoreText(phoneMasked), input)

        settings.maskPhones = false
        var disabled = PrivacySession(settings: settings)
        XCTAssertEqual(try disabled.redactText(input), input)
        XCTAssertEqual(disabled.hitCount, 0)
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

    func testSessionAffinityUsesOnlyExplicitBoundedIDsAndScopesDigest() throws {
        var store = SessionAffinityStore()
        let headers = ["X-Session-ID": "  conversation-secret-123  "]
        let chat = try XCTUnwrap(store.key(headers: headers, body: [:], protocolKind: .chat, model: "p/m"))
        XCTAssertEqual(chat.count, 64)
        XCTAssertFalse(chat.contains("conversation-secret-123"))
        XCTAssertEqual(store.key(headers: ["x-session-id": "conversation-secret-123"], body: [:], protocolKind: .chat, model: "p/m"), chat)
        XCTAssertNotEqual(store.key(headers: headers, body: [:], protocolKind: .messages, model: "p/m"), chat)
        XCTAssertNotEqual(store.key(headers: headers, body: [:], protocolKind: .chat, model: "p/other"), chat)
        let bodyIdentity = SessionAffinityStore.sessionID(headers: [:], body: ["metadata": ["thread_id": "thread-7"]])
        XCTAssertEqual(bodyIdentity, "thread-7")
        let sanitized = SessionAffinityStore.removingSessionIdentifiers(from: ["model": "m", "conversation_id": "thread-7", "metadata": ["thread_id": "thread-7", "keep": "yes"]])
        XCTAssertTrue(sanitized.changed)
        XCTAssertNil(sanitized.body["conversation_id"])
        XCTAssertNil((sanitized.body["metadata"] as? [String: Any])?["thread_id"])
        XCTAssertEqual((sanitized.body["metadata"] as? [String: Any])?["keep"] as? String, "yes")
        XCTAssertNil(store.key(headers: [:], body: ["messages": [["content": "prompt-session-999"]]], protocolKind: .chat, model: "m"))
        XCTAssertNil(store.key(headers: ["x-session-id": String(repeating: "a", count: 513)], body: [:], protocolKind: .chat, model: "m"))
        XCTAssertNil(store.key(headers: ["x-session-id": "bad\nvalue"], body: [:], protocolKind: .chat, model: "m"))
    }

    func testSessionAffinityExpiresAndClearsOnRoutingConfigurationChange() throws {
        var store = SessionAffinityStore()
        let account = ProviderAccount(id: "a", name: "A", secretRef: "secret-a")
        let provider = Provider(id: "p", name: "P", endpoint: "https://example.invalid/v1", models: ["m"], accounts: [account])
        let fingerprint = store.observeConfiguration(enabled: true, providers: [provider], groups: [])
        let key = try XCTUnwrap(store.key(headers: ["x-session-id": "s"], body: [:], protocolKind: .chat, model: "p/m"))
        let target = SessionAffinityTarget(providerID: "p", endpoint: provider.endpoint, protocolKind: .openAI,
            model: "m", accountID: "a", secretRef: "secret-a")
        let reservation = try XCTUnwrap(store.reserve(key, configuration: fingerprint, now: 10, proposedTarget: { target }).0)
        store.bind(reservation, target: target, configuration: fingerprint, now: 10)
        XCTAssertEqual(store.target(for: key, now: 20), target)
        XCTAssertNil(store.target(for: key, now: 1821), "A mapping must expire after 30 minutes of inactivity")
        let renewed = try XCTUnwrap(store.reserve(key, configuration: fingerprint, now: 2000, proposedTarget: { target }).0)
        store.bind(renewed, target: target, configuration: fingerprint, now: 2000)
        var changed = provider; changed.accounts[0].enabled = false
        let next = store.observeConfiguration(enabled: true, providers: [changed], groups: [])
        XCTAssertNotEqual(next, fingerprint)
        XCTAssertNil(store.target(for: key, now: 2001), "Configuration edits must retire old session targets")
        let pendingKey = try XCTUnwrap(store.key(headers: ["x-session-id": "pending"], body: [:], protocolKind: .chat, model: "p/m"))
        let owner = try XCTUnwrap(store.reserve(pendingKey, configuration: next, now: 2100, proposedTarget: { target }).0)
        let joined = try XCTUnwrap(store.reserve(pendingKey, configuration: next, now: 2101).0)
        XCTAssertEqual(store.target(for: pendingKey, now: 2102), nil, "Pending reservations are not committed mappings")
        store.release(owner)
        let nextRequest = store.reserve(pendingKey, configuration: next, now: 2103)
        XCTAssertEqual(nextRequest.1, target, "Another in-flight request keeps the selected target reserved")
        let third = try XCTUnwrap(nextRequest.0)
        store.release(joined)
        store.release(third)
        XCTAssertNil(store.target(for: pendingKey, now: 2104), "All failed first requests release uncommitted affinity")
    }

    func testLegacyGatewayConfigWithoutEnabledFieldPreservesExistingDefault() throws {
        let config = try JSONDecoder.allIn.decode(GatewayConfig.self, from: Data("{}".utf8))
        XCTAssertTrue(config.enabled, "Persisted legacy configs retain their pre-existing activation behavior")
        XCTAssertFalse(config.sessionAffinityEnabled, "Session affinity must be opt-in when decoding existing configs")
    }
}
