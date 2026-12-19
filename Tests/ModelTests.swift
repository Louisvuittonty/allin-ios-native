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

    func testPlainAPIKeyMigrationRejectsSerializedOrMalformedCredentialObjects() throws {
        let payloads = ["{not-json", #"{"version":1,"githubToken":"fixture","identity":{}}"#, " [\"session-token\"]"]
        for payload in payloads {
            let escaped = try XCTUnwrap(String(data: JSONEncoder().encode(payload), encoding: .utf8))
            let legacy = Data("{\"provider\":\"openai\",\"key\":\(escaped)}".utf8)
            XCTAssertThrowsError(try APIKeyAccountTransfer.parse(legacy, expectedProviderID: "openai"))
            XCTAssertThrowsError(try APIKeyAccountTransfer.export(providerID: "openai", providerName: "OpenAI",
                keys: [("fixture", payload, true)]))
        }
        let ordinary = try APIKeyAccountTransfer.parse(Data(#"{"provider":"openai","key":"sk-safe-fixture-123"}"#.utf8),
                                                       expectedProviderID: "openai")
        XCTAssertEqual(ordinary.map(\.secret), ["sk-safe-fixture-123"])
    }

    func testAccountModelAllowlistIsExactAndLegacyAccountsRemainUnrestricted() throws {
        let legacy = Data(#"{"id":"legacy","name":"Legacy","enabled":true,"weight":1,"secretRef":"legacy-ref","requestCount":0,"failureCount":0}"#.utf8)
        let decoded = try JSONDecoder().decode(ProviderAccount.self, from: legacy)
        XCTAssertNil(decoded.allowedModels, "Missing allowlist preserves legacy unrestricted behavior")
        XCTAssertNil(decoded.requestLimitPerMinute, "Missing per-account RPM preserves legacy unlimited behavior")
        XCTAssertNil(decoded.maxConcurrentRequests, "Missing concurrency cap preserves legacy unlimited behavior")
        XCTAssertTrue(decoded.allows(model: "any-model"))

        var restricted = ProviderAccount(id: "restricted", name: "Restricted")
        restricted.allowedModels = ["model-A", "model/B"]
        XCTAssertTrue(restricted.allows(model: "model-A"))
        XCTAssertTrue(restricted.allows(model: "model/B"))
        XCTAssertFalse(restricted.allows(model: "model-a"), "Matching is exact and case-sensitive")
        XCTAssertFalse(restricted.allows(model: "model-A-preview"), "Prefix matching must not broaden access")
        restricted.allowedModels = []
        XCTAssertFalse(restricted.allows(model: "model-A"), "An explicit empty list denies all models")
        restricted.allowedModels = ["model-A", "model-A"]
        XCTAssertFalse(restricted.hasValidModelAllowlist, "Duplicate model IDs are rejected on save/restore")
        XCTAssertFalse(restricted.allows(model: "model-A"), "Invalid permissions fail closed at runtime")

        XCTAssertTrue(restricted.hasValidRateLimit)
        restricted.requestLimitPerMinute = 1
        XCTAssertTrue(restricted.hasValidRateLimit)
        restricted.requestLimitPerMinute = 0
        XCTAssertFalse(restricted.hasValidRateLimit, "Zero is represented by nil/unlimited, not a saved numeric cap")
        restricted.requestLimitPerMinute = 10_001
        XCTAssertFalse(restricted.hasValidRateLimit)
        XCTAssertTrue(restricted.hasValidConcurrencyLimit)
        restricted.maxConcurrentRequests = 1
        XCTAssertTrue(restricted.hasValidConcurrencyLimit)
        restricted.maxConcurrentRequests = 0
        XCTAssertFalse(restricted.hasValidConcurrencyLimit, "Zero is represented by nil/unlimited")
        restricted.maxConcurrentRequests = 33
        XCTAssertFalse(restricted.hasValidConcurrencyLimit)
        XCTAssertFalse(restricted.allows(model: "model-A"), "Invalid allowlists remain fail-closed")
    }

    func testAccountRoutingStrategyDefaultsLegacyProviderToRotationAndOrdersObservedUsageSafely() throws {
        let legacy = Data(#"{"id":"provider","name":"P","endpoint":"https://example.invalid/v1","protocolKind":"OpenAI-compatible","models":[],"enabled":true,"accounts":[],"defaultHeaders":{}}"#.utf8)
        let decoded = try JSONDecoder().decode(Provider.self, from: legacy)
        XCTAssertNil(decoded.accountRouting, "Old providers preserve weighted rotation")

        let accounts = [
            ProviderAccount(id: "unknown", name: "Unknown", secretRef: "unknown-secret"),
            ProviderAccount(id: "busy", name: "Busy", secretRef: "busy-secret"),
            ProviderAccount(id: "light", name: "Light", secretRef: "light-secret")
        ]
        let now = Date(timeIntervalSince1970: 20_000)
        let usage = [
            UsageRecord(time: now.addingTimeInterval(-60), model: "m", provider: "P", statusCode: 200,
                inputTokens: 100, outputTokens: 0, providerID: "provider", accountID: "busy", tokenUsageObserved: true),
            UsageRecord(time: now.addingTimeInterval(-30), model: "m", provider: "P", statusCode: 200,
                inputTokens: 0, outputTokens: 0, providerID: "provider", accountID: "light", tokenUsageObserved: true),
            UsageRecord(time: now.addingTimeInterval(-20), model: "m", provider: "P", statusCode: 200,
                inputTokens: 10_000, outputTokens: 0, providerID: "provider", accountID: "unknown", tokenUsageObserved: false)
        ]
        let usageOrder = AccountRoutingPolicy.order(accounts: accounts, providerID: "provider", strategy: .usage,
            usage: usage, activeLoad: [:], now: now)
        XCTAssertEqual(usageOrder.map(\.id), ["light", "busy", "unknown"],
                       "Explicitly observed zero is preferred; unknown usage is not treated as zero")

        let paceOrder = AccountRoutingPolicy.order(accounts: accounts, providerID: "provider", strategy: .pace,
            usage: usage, activeLoad: ["busy": 2, "light": 1], now: now)
        XCTAssertEqual(paceOrder.map(\.id), ["unknown", "light", "busy"],
                       "Pace uses in-flight load before observed usage")
    }

    func testLegacyUsageRecordsDecodeWithoutDiagnosticFactsAndFailureKindsAreBounded() throws {
        let legacy = Data(#"{"id":"legacy-usage","time":"2026-12-17T10:00:00Z","model":"m","provider":"P","statusCode":200,"inputTokens":12,"outputTokens":3,"durationMs":42,"note":""}"#.utf8)
        let decoded = try JSONDecoder.allIn.decode(UsageRecord.self, from: legacy)
        XCTAssertEqual(decoded.id, "legacy-usage")
        XCTAssertEqual(decoded.safeTokenTotal, 15)
        XCTAssertTrue(decoded.hasValidDiagnosticFacts)
        XCTAssertNil(decoded.executionState)
        XCTAssertNil(decoded.responsePhase)
        XCTAssertNil(decoded.failureKind)
        XCTAssertNil(decoded.systemPromptApplied)
        XCTAssertNil(decoded.parameterOverrideApplied)
        XCTAssertNil(decoded.responseTerminal, "Legacy rows must not infer a Responses terminal from HTTP 200")
        XCTAssertEqual(UsageFailureKind.classifyHTTPStatus(401), .authorization)
        XCTAssertEqual(UsageFailureKind.classifyHTTPStatus(403), .authorization)
        XCTAssertEqual(UsageFailureKind.classifyHTTPStatus(429), .rateLimit)
        XCTAssertEqual(UsageFailureKind.classifyHTTPStatus(503), .upstreamServerError)
        XCTAssertEqual(UsageFailureKind.classifyHTTPStatus(418), .upstreamRejected)
        var malformed = UsageRecord(model: "m", provider: "P", statusCode: 200,
            executionState: .responseObserved, responsePhase: .headersObserved)
        XCTAssertFalse(malformed.hasValidDiagnosticFacts, "An incomplete 2xx response cannot be recorded as fully completed")
        malformed.statusCode = 429
        XCTAssertFalse(malformed.hasValidDiagnosticFacts, "A new diagnostic rejection must include a failure classification")
        malformed.failureKind = .rateLimit
        XCTAssertTrue(malformed.hasValidDiagnosticFacts)
        malformed.failureKind = .authorization
        XCTAssertFalse(malformed.hasValidDiagnosticFacts, "Failure classification must agree with the recorded status")
        malformed.failureKind = .rateLimit
        malformed.executionState = .unknownAfterDispatch
        malformed.responsePhase = .unknown
        malformed.failureKind = .transportOrProtocol
        XCTAssertTrue(malformed.hasValidDiagnosticFacts)
    }

    func testProviderModelAliasesAreExplicitValidatedAndLegacyCompatible() throws {
        let legacy = Data(#"{"id":"provider","name":"P","endpoint":"https://example.invalid/v1","protocolKind":"OpenAI-compatible","models":["actual"],"enabled":true,"accounts":[],"defaultHeaders":{}}"#.utf8)
        let decoded = try JSONDecoder.allIn.decode(Provider.self, from: legacy)
        XCTAssertNil(decoded.modelAliases)
        XCTAssertEqual(decoded.upstreamModel(for: "actual"), "actual")
        XCTAssertNil(decoded.upstreamModel(for: "public-name"))

        var provider = decoded
        provider.modelAliases = ["fast": "actual"]
        XCTAssertTrue(provider.hasValidModelAliases)
        XCTAssertEqual(provider.upstreamModel(for: "fast"), "actual")
        provider.modelAliases = ["fast/model": "actual"]
        XCTAssertFalse(provider.hasValidModelAliases, "Aliases cannot collide with provider/model routing syntax")
        XCTAssertNil(provider.upstreamModel(for: "fast/model"))
        provider.modelAliases = ["actual": "actual"]
        XCTAssertFalse(provider.hasValidModelAliases, "An alias cannot shadow a real model ID")
        provider.modelAliases = ["fast": "missing"]
        XCTAssertFalse(provider.hasValidModelAliases, "Aliases only target configured upstream models")
    }

    func testAccountRequestWindowUsesRollingMonotonicSixtySeconds() {
        var window = AccountRequestWindow()
        XCTAssertTrue(window.reserve(limit: 1, now: 10))
        XCTAssertFalse(window.hasCapacity(limit: 1, now: 69.999))
        XCTAssertTrue(window.hasCapacity(limit: 1, now: 70), "An event exactly 60 seconds old has left the rolling window")
        XCTAssertTrue(window.reserve(limit: 1, now: 70))
        XCTAssertEqual(window.arrivals, [70])
    }

    func testAccountAttemptStatisticsUseCredentialBoundedCooldowns() throws {
        var account = ProviderAccount(id: "account", secretRef: "credential-v1")
        let start = Date(timeIntervalSince1970: 1_000)
        account.recordAttempt(status: 200, credentialRef: "credential-v1", at: start)
        XCTAssertEqual(account.requestCount, 1)
        XCTAssertEqual(account.failureCount, 0)
        XCTAssertNil(account.coolDownUntil)

        account.recordAttempt(status: 429, credentialRef: "credential-v1", at: start)
        XCTAssertEqual(account.requestCount, 2)
        XCTAssertEqual(account.failureCount, 1)
        XCTAssertEqual(account.coolDownUntil, start.addingTimeInterval(60))

        account.recordAttempt(status: 403, credentialRef: "credential-v1", at: start.addingTimeInterval(10))
        XCTAssertEqual(account.failureCount, 2)
        XCTAssertEqual(account.coolDownUntil, start.addingTimeInterval(310), "Auth rejection uses a bounded five-minute cooldown")

        account.recordAttempt(status: 502, credentialRef: "credential-v1", at: start.addingTimeInterval(20))
        XCTAssertEqual(account.requestCount, 4)
        XCTAssertEqual(account.failureCount, 3)
        XCTAssertEqual(account.coolDownUntil, start.addingTimeInterval(310), "Unknown network outcomes count as failures but are not throttled")

        account.recordAttempt(status: 429, credentialRef: "credential-v0", at: start.addingTimeInterval(30))
        XCTAssertEqual(account.requestCount, 4, "Late responses for a replaced credential cannot mutate current counters")
        XCTAssertEqual(account.failureCount, 3)
        XCTAssertEqual(account.coolDownUntil, start.addingTimeInterval(310))
        XCTAssertTrue(account.hasValidRuntimeStats)

        account.requestCount = Int.max
        account.failureCount = Int.max
        account.recordAttempt(status: 429, credentialRef: "credential-v1", at: start)
        XCTAssertEqual(account.requestCount, Int.max, "Long-lived counters saturate without overflow")
        XCTAssertEqual(account.failureCount, Int.max)
    }

    func testPersistentUsageUpdatesMatchingAccountAndRedactsCredentialReference() {
        var account = ProviderAccount(id: "account", name: "A", secretRef: "credential-v1")
        let provider = Provider(id: "provider", name: "P", endpoint: "https://example.invalid/v1",
                                models: ["m"], accounts: [account])
        var state = PersistentState()
        state.providers = [provider]
        let at = Date(timeIntervalSince1970: 2_000)
        state.appendUsage(UsageRecord(time: at, model: "m", provider: "P", statusCode: 429,
            note: "explicit throttle", attemptNumber: 1, providerID: "provider", accountID: "account",
            accountCredentialRef: "credential-v1"))
        account = state.providers[0].accounts[0]
        XCTAssertEqual(account.requestCount, 1)
        XCTAssertEqual(account.failureCount, 1)
        XCTAssertEqual(account.coolDownUntil, at.addingTimeInterval(60))
        XCTAssertEqual(state.usage.last?.accountID, "account")
        XCTAssertNil(state.usage.last?.accountCredentialRef, "Credential references must not enter the durable usage ledger")

        state.providers[0].accounts[0].secretRef = "credential-v2"
        state.appendUsage(UsageRecord(time: at.addingTimeInterval(1), model: "m", provider: "P", statusCode: 401,
            attemptNumber: 2, providerID: "provider", accountID: "account", accountCredentialRef: "credential-v1"))
        XCTAssertEqual(state.providers[0].accounts[0].requestCount, 1, "Late usage for a rotated key cannot alter its successor")
        XCTAssertEqual(state.providers[0].accounts[0].secretRef, "credential-v2")
        XCTAssertNil(state.usage.last?.accountCredentialRef)
    }

    func testUsageLedgerDropsCredentialReferenceButRetainsAccountAttribution() {
        let event = UsageRecord(model: "m", provider: "P", statusCode: 429,
            attemptNumber: 1, providerID: "provider-id", accountID: "account-id", accountCredentialRef: "credential-ref",
            executionState: .responseObserved, responsePhase: .headersObserved, failureKind: .rateLimit)
        let safe = event.ledgerSafe
        XCTAssertEqual(safe.providerID, "provider-id")
        XCTAssertEqual(safe.accountID, "account-id")
        XCTAssertNil(safe.accountCredentialRef, "Credentials are not persisted in usage diagnostics")
        XCTAssertEqual(safe.executionState, .responseObserved)
        XCTAssertEqual(safe.responsePhase, .headersObserved)
        XCTAssertEqual(safe.failureKind, .rateLimit)
    }

    func testPlainTransferExportCannotDropAccountModelRestrictions() throws {
        XCTAssertNoThrow(try APIKeyAccountTransfer.validatePlainExport(allowlists: [nil, nil], requestLimits: [nil, nil], concurrencyLimits: [nil, nil]))
        XCTAssertThrowsError(try APIKeyAccountTransfer.validatePlainExport(allowlists: [nil], requestLimits: [60]))
        XCTAssertThrowsError(try APIKeyAccountTransfer.validatePlainExport(allowlists: [nil], concurrencyLimits: [2]))
        XCTAssertNoThrow(try APIKeyAccountTransfer.validateImportCompatibility(existingAllowlists: [nil, nil], requestLimits: [nil], concurrencyLimits: [nil]))
        XCTAssertThrowsError(try APIKeyAccountTransfer.validateImportCompatibility(existingAllowlists: [nil], requestLimits: [60]))
        XCTAssertThrowsError(try APIKeyAccountTransfer.validateImportCompatibility(existingAllowlists: [nil], concurrencyLimits: [2]))
        XCTAssertThrowsError(try APIKeyAccountTransfer.validatePlainExport(allowlists: [nil, []])) { error in
            XCTAssertTrue((error as? GatewayFailure)?.message.contains("无法保留该权限") == true)
        }
        XCTAssertNoThrow(try APIKeyAccountTransfer.validateImportCompatibility(existingAllowlists: [nil, nil]))
        XCTAssertThrowsError(try APIKeyAccountTransfer.validateImportCompatibility(existingAllowlists: [nil, ["m"]])) { error in
            XCTAssertTrue((error as? GatewayFailure)?.message.contains("账户级模型") == true)
        }
    }

    func testLegacyAndroidProviderBlocksImportOnlyAPIKeys() throws {
        let legacy = Data(#"{"providers":[{"id":"openai","accounts":[],"keys":["sk-old-string-123",{"key":"sk-old-object-456","name":"disabled","off":true}]},{"id":"anthropic","accounts":[],"keys":["sk-other-provider-789"]}]}"#.utf8)
        let parsed = try APIKeyAccountTransfer.parse(legacy, expectedProviderID: "openai")
        XCTAssertEqual(parsed.map(\.secret), ["sk-old-string-123", "sk-old-object-456"])
        XCTAssertEqual(parsed.map(\.label), ["API Key 1", "disabled"])
        XCTAssertEqual(parsed.map(\.enabled), [true, false])
        let otherProvider = try APIKeyAccountTransfer.parse(legacy, expectedProviderID: "anthropic")
        XCTAssertEqual(otherProvider.map(\.secret), ["sk-other-provider-789"], "A different selection imports only that provider's block")
        XCTAssertEqual(otherProvider.map(\.enabled), [true])
    }

    func testAndroidV1TransferImportsOnlySelectedProvidersExplicitAPIKeys() throws {
        let androidExport = Data(#"{"format":"all-in-accounts","version":1,"exportedAt":"2026-12-17T00:00:00Z","notice":"credentials","providers":[{"id":"openai","accounts":[{"type":"api","key":"sk-legacy-account-123","name":"legacy account"}],"keys":[{"key":"sk-v1-key-456","label":"legacy key","enabled":false}],"checkinRecords":{"ignored":{"lastSuccess":1}}},{"id":"zcode","accounts":[{"type":"oauth","jwt":"oauth-session"}],"keys":[],"displayName":"ZCode"}]}"#.utf8)
        let parsed = try APIKeyAccountTransfer.parse(androidExport, expectedProviderID: "openai")
        XCTAssertEqual(parsed.map(\.secret), ["sk-legacy-account-123", "sk-v1-key-456"])
        XCTAssertEqual(parsed.map(\.label), ["legacy account", "legacy key"])
        XCTAssertEqual(parsed.map(\.enabled), [true, false])
    }

    func testLegacyTransferSupportsAndroidJSONByteOrderMarks() throws {
        let json = Data(#"{"provider":"openai","key":"sk-bom-test-123","label":"bom-key"}"#.utf8)
        var utf8 = Data([0xEF, 0xBB, 0xBF])
        utf8.append(json)
        let text = try XCTUnwrap(String(data: json, encoding: .utf8))
        let utf16LEBody = try XCTUnwrap(text.data(using: .utf16LittleEndian))
        let utf16BEBody = try XCTUnwrap(text.data(using: .utf16BigEndian))
        var utf16LE = Data([0xFF, 0xFE])
        utf16LE.append(utf16LEBody)
        var utf16BE = Data([0xFE, 0xFF])
        utf16BE.append(utf16BEBody)
        XCTAssertEqual(try APIKeyAccountTransfer.parse(utf8, expectedProviderID: "openai").map(\.secret), ["sk-bom-test-123"])
        XCTAssertEqual(try APIKeyAccountTransfer.parse(utf16LE, expectedProviderID: "openai").map(\.secret), ["sk-bom-test-123"])
        XCTAssertEqual(try APIKeyAccountTransfer.parse(utf16BE, expectedProviderID: "openai").map(\.secret), ["sk-bom-test-123"])
    }

    func testLegacyAccountListAndOpenCodeProviderAliases() throws {
        let accountList = Data(#"{"provider":"openrouter","accounts":[{"credentials":{"api_key":"sk-nested-123"},"name":"nested"},{"auth":{"type":"api","token":"sk-token-456"}}]}"#.utf8)
        let list = try APIKeyAccountTransfer.parse(accountList, expectedProviderID: "openrouter")
        XCTAssertEqual(list.map(\.secret), ["sk-nested-123", "sk-token-456"])
        XCTAssertEqual(list.map(\.label), ["nested", "API Key 2"])

        let authMap = Data(#"{"@magpie-community/openai":{"type":"api","key":"sk-opencode-789"}}"#.utf8)
        let mapped = try APIKeyAccountTransfer.parse(authMap, expectedProviderID: "openai")
        XCTAssertEqual(mapped.map(\.secret), ["sk-opencode-789"])
        let keyMap = Data(#"{"openai":{"keys":["sk-opencode-key-012"]}}"#.utf8)
        let mappedKeys = try APIKeyAccountTransfer.parse(keyMap, expectedProviderID: "openai")
        XCTAssertEqual(mappedKeys.map(\.secret), ["sk-opencode-key-012"])
        XCTAssertEqual(APIKeyAccountTransfer.providerID(for: "plugin:@magpie-community/Open AI#stable"), "openai")
        XCTAssertEqual(APIKeyAccountTransfer.providerID(for: "Tencent Hunyuan"), "tencent")
        XCTAssertNil(APIKeyAccountTransfer.providerID(for: "qoder-cn"), "OAuth-only providers must not appear as API-key imports")
    }

    func testLegacyRootArrayImportsSelectedProviderAPIKeys() throws {
        let legacy = Data(#"[{"provider":"openai","key":"sk-array-123","label":"array-key","enabled":true},{"provider":"anthropic","key":"sk-other-456"}]"#.utf8)
        let parsed = try APIKeyAccountTransfer.parse(legacy, expectedProviderID: "openai")
        XCTAssertEqual(parsed.map(\.secret), ["sk-array-123"])
        let otherProvider = try APIKeyAccountTransfer.parse(legacy, expectedProviderID: "anthropic")
        XCTAssertEqual(otherProvider.map(\.secret), ["sk-other-456"])
    }

    func testLegacyImportRejectsOAuthCookiesAndAmbiguousSecrets() {
        let unsafeFixtures = [
            #"{"provider":"openai","key":"sk-test-123","type":"oauth","refresh":"refresh-secret"}"#,
            #"{"provider":"openai","key":"sk-test-123","cookie":"session-cookie"}"#,
            #"{"provider":"openai","key":"sk-test-123","token":"session-token"}"#,
            #"{"provider":"openai","key":"sk-test-123","model_access":["gpt-restricted"]}"#,
            #"{"provider":"openai","key":"sk-test-123","request_limit_per_minute":60}"#,
            #"{"provider":"openai","key":"sk-test-123","accountRpm":60}"#,
            #"{"provider":"openai","key":"sk-test-123","maxConcurrentRequests":2}"#,
            #"{"provider":"openai","key":"sk-test-123","account_concurrency_limit":2}"#,
            #"{"providers":[{"id":"openai","accounts":[{"key":"sk-test-123"}],"allowedModels":{"account":["gpt-restricted"]}}]}"#,
            #"{"provider":"openai","key":"allin-secret-ref:masked123"}"#,
            #"{"provider":"openai","key":"sk-one-123","apiKey":"sk-two-456"}"#,
            #"{"provider":"openai","type":"api","token":"sk-test-123","enabled":1}"#
        ]
        for fixture in unsafeFixtures {
            XCTAssertThrowsError(try APIKeyAccountTransfer.parse(Data(fixture.utf8), expectedProviderID: "openai"))
        }
    }

    func testLegacyImportRedactsAPIKeysFromUntrustedLabels() throws {
        let secret = "sk-sensitive-label-123"
        let json = Data(#"{"provider":"openai","key":"sk-sensitive-label-123","label":"sk-sensitive-label-123"}"#.utf8)
        let entries = try APIKeyAccountTransfer.parse(json, expectedProviderID: "openai")
        XCTAssertEqual(entries.count, 1)
        XCTAssertFalse(entries[0].label.contains(secret))
        XCTAssertTrue(entries[0].label.contains("[已隐藏凭据]"))
        let explicitToken = Data(#"{"provider":"openai","type":"api","token":"sk-token-label-123","label":"sk-token-label-123"}"#.utf8)
        let tokenEntry = try APIKeyAccountTransfer.parse(explicitToken, expectedProviderID: "openai")[0]
        XCTAssertFalse(tokenEntry.label.contains("sk-token-label-123"))
        let passwordLabel = Data(#"{"provider":"openai","key":"sk-password-test-123","password":"hidden-password-value","label":"hidden-password-value"}"#.utf8)
        let passwordEntry = try APIKeyAccountTransfer.parse(passwordLabel, expectedProviderID: "openai")[0]
        XCTAssertFalse(passwordEntry.label.contains("hidden-password-value"))

        let exported = try APIKeyAccountTransfer.export(providerID: "openai", providerName: secret,
            keys: [(secret, secret, true)])
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: exported) as? [String: Any])
        let providers = try XCTUnwrap(root["providers"] as? [[String: Any]])
        let displayName = try XCTUnwrap(providers.first?["displayName"] as? String)
        XCTAssertFalse(displayName.contains(secret))
        let exportedKeys = try XCTUnwrap(providers.first?["keys"] as? [[String: Any]])
        let exportedLabel = try XCTUnwrap(exportedKeys.first?["label"] as? String)
        XCTAssertFalse(exportedLabel.contains(secret))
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
        state.gateway.systemPrompt = SystemPromptPolicy(enabled: true, text: "BACKUP-PROMPT-FIXTURE", mode: .append)
        state.gateway.parameterOverrides = ParameterOverridePolicy(enabled: true, rules: [
            ParameterRule(protocolKind: .chat, path: "temperature", action: .set, value: .number(0.25)),
            ParameterRule(protocolKind: .responses, path: "text.verbosity", action: .set, value: .string("low"))
        ])
        let account = ProviderAccount(id: "acct", secretRef: "secret-ref", allowedModels: ["m"], requestLimitPerMinute: 17, maxConcurrentRequests: 2)
        var provider = Provider(id: "provider", name: "Fixture", endpoint: "https://example.invalid/v1", models: ["m"], accounts: [account])
        provider.modelAliases = ["fast": "m"]
        state.providers = [provider]
        state.usage = [UsageRecord(model: "m", provider: "Fixture", statusCode: 429,
            executionState: .responseObserved, responsePhase: .headersObserved, failureKind: .rateLimit, systemPromptApplied: true, parameterOverrideApplied: true)]
        let payload = EncryptedBackupPayload(state: state, gatewayKey: "GATEWAY-KEY-DO-NOT-LEAK-0123456789", secrets: ["secret-ref": "PROVIDER-SECRET-DO-NOT-LEAK"])
        let first = try EncryptedBackup.seal(payload, passphrase: "correct horse battery")
        let second = try EncryptedBackup.seal(payload, passphrase: "correct horse battery")
        XCTAssertNotEqual(first, second, "each backup must use a fresh random salt and nonce")
        let serialized = String(decoding: first, as: UTF8.self)
        XCTAssertFalse(serialized.contains("PROVIDER-SECRET-DO-NOT-LEAK"))
        XCTAssertFalse(serialized.contains("GATEWAY-KEY-DO-NOT-LEAK"))
        XCTAssertFalse(serialized.contains("BACKUP-PROMPT-FIXTURE"))
        let opened = try EncryptedBackup.open(first, passphrase: "correct horse battery")
        XCTAssertEqual(opened.gatewayKey, payload.gatewayKey)
        XCTAssertEqual(opened.secrets, payload.secrets)
        XCTAssertEqual(opened.state.providers, payload.state.providers)
        XCTAssertEqual(opened.state.providers.first?.accounts.first?.allowedModels, ["m"])
        XCTAssertEqual(opened.state.providers.first?.accounts.first?.requestLimitPerMinute, 17)
        XCTAssertEqual(opened.state.providers.first?.accounts.first?.maxConcurrentRequests, 2)
        XCTAssertEqual(opened.state.providers.first?.modelAliases, ["fast": "m"])
        XCTAssertEqual(opened.state.usage.first?.executionState, .responseObserved)
        XCTAssertEqual(opened.state.usage.first?.responsePhase, .headersObserved)
        XCTAssertEqual(opened.state.usage.first?.failureKind, .rateLimit)
        XCTAssertEqual(opened.state.usage.first?.systemPromptApplied, true)
        XCTAssertEqual(opened.state.usage.first?.parameterOverrideApplied, true)
        XCTAssertEqual(opened.state.gateway.systemPrompt, state.gateway.systemPrompt)
        XCTAssertEqual(opened.state.gateway.parameterOverrides, state.gateway.parameterOverrides)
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
        var changed = provider; changed.accounts[0].allowedModels = ["other"]
        let next = store.observeConfiguration(enabled: true, providers: [changed], groups: [])
        XCTAssertNotEqual(next, fingerprint)
        XCTAssertNil(store.target(for: key, now: 2001), "Changing account model permissions must retire old session targets")
        var limited = provider; limited.accounts[0].requestLimitPerMinute = 20
        let limitedConfiguration = store.observeConfiguration(enabled: true, providers: [limited], groups: [])
        let rateKey = try XCTUnwrap(store.key(headers: ["x-session-id": "rate-change"], body: [:], protocolKind: .chat, model: "p/m"))
        let rateReservation = try XCTUnwrap(store.reserve(rateKey, configuration: limitedConfiguration, now: 2050, proposedTarget: { target }).0)
        store.bind(rateReservation, target: target, configuration: limitedConfiguration, now: 2050)
        var changedLimit = limited; changedLimit.accounts[0].requestLimitPerMinute = 30
        let changedLimitConfiguration = store.observeConfiguration(enabled: true, providers: [changedLimit], groups: [])
        XCTAssertNotEqual(changedLimitConfiguration, limitedConfiguration)
        XCTAssertNil(store.target(for: rateKey, now: 2051), "Changing account RPM must retire old session targets")
        var concurrencyStore = SessionAffinityStore()
        var cappedProvider = provider; cappedProvider.accounts[0].maxConcurrentRequests = 1
        let cappedConfiguration = concurrencyStore.observeConfiguration(enabled: true, providers: [cappedProvider], groups: [])
        let cappedKey = try XCTUnwrap(concurrencyStore.key(headers: ["x-session-id": "concurrency-change"], body: [:], protocolKind: .chat, model: "p/m"))
        let cappedReservation = try XCTUnwrap(concurrencyStore.reserve(cappedKey, configuration: cappedConfiguration, now: 2060, proposedTarget: { target }).0)
        concurrencyStore.bind(cappedReservation, target: target, configuration: cappedConfiguration, now: 2060)
        var changedConcurrency = cappedProvider; changedConcurrency.accounts[0].maxConcurrentRequests = 2
        let changedConcurrencyConfiguration = concurrencyStore.observeConfiguration(enabled: true, providers: [changedConcurrency], groups: [])
        XCTAssertNotEqual(changedConcurrencyConfiguration, cappedConfiguration)
        XCTAssertNil(concurrencyStore.target(for: cappedKey, now: 2061), "Changing account concurrency cap retires old session targets")
        var aliasStore = SessionAffinityStore()
        let baseAliasConfiguration = aliasStore.observeConfiguration(enabled: true, providers: [provider], groups: [])
        let aliasKey = try XCTUnwrap(aliasStore.key(headers: ["x-session-id": "alias-change"], body: [:], protocolKind: .chat, model: "p/m"))
        let aliasReservation = try XCTUnwrap(aliasStore.reserve(aliasKey, configuration: baseAliasConfiguration, now: 2065, proposedTarget: { target }).0)
        aliasStore.bind(aliasReservation, target: target, configuration: baseAliasConfiguration, now: 2065)
        var aliasedProvider = provider; aliasedProvider.modelAliases = ["fast": "m"]
        let aliasedConfiguration = aliasStore.observeConfiguration(enabled: true, providers: [aliasedProvider], groups: [])
        XCTAssertNotEqual(aliasedConfiguration, baseAliasConfiguration)
        XCTAssertNil(aliasStore.target(for: aliasKey, now: 2066), "Changing model aliases retires old session targets")
        var strategyStore = SessionAffinityStore()
        var usageProvider = provider; usageProvider.accountRouting = .usage
        let usageConfiguration = strategyStore.observeConfiguration(enabled: true, providers: [usageProvider], groups: [])
        let strategyKey = try XCTUnwrap(strategyStore.key(headers: ["x-session-id": "strategy-change"], body: [:], protocolKind: .chat, model: "p/m"))
        let strategyReservation = try XCTUnwrap(strategyStore.reserve(strategyKey, configuration: usageConfiguration, now: 2070, proposedTarget: { target }).0)
        strategyStore.bind(strategyReservation, target: target, configuration: usageConfiguration, now: 2070)
        var paceProvider = usageProvider; paceProvider.accountRouting = .pace
        let paceConfiguration = strategyStore.observeConfiguration(enabled: true, providers: [paceProvider], groups: [])
        XCTAssertNotEqual(paceConfiguration, usageConfiguration)
        XCTAssertNil(strategyStore.target(for: strategyKey, now: 2071), "Changing account strategy retires old session targets")
        let pendingKey = try XCTUnwrap(store.key(headers: ["x-session-id": "pending"], body: [:], protocolKind: .chat, model: "p/m"))
        let owner = try XCTUnwrap(store.reserve(pendingKey, configuration: changedLimitConfiguration, now: 2100, proposedTarget: { target }).0)
        let joined = try XCTUnwrap(store.reserve(pendingKey, configuration: changedLimitConfiguration, now: 2101).0)
        XCTAssertEqual(store.target(for: pendingKey, now: 2102), nil, "Pending reservations are not committed mappings")
        store.release(owner)
        let nextRequest = store.reserve(pendingKey, configuration: changedLimitConfiguration, now: 2103)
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
