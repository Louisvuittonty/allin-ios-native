import XCTest
import Foundation
@testable import AllInIOS

private enum SafetyFixture {
    static let identity = CopilotIdentity(id: "42", login: "offline-user")
    static let alternateIdentity = CopilotIdentity(id: "43", login: "other-user")
    static let date = Date(timeIntervalSince1970: 1_700_000_000)
}

private func safetyGenericProvider(id: String = "generic-provider",
                                  account: ProviderAccount? = nil) -> Provider {
    let account = account ?? ProviderAccount(id: "generic-account", name: "Generic account",
                                             secretRef: "generic-secret")
    return Provider(id: id, name: "Generic provider", endpoint: "https://provider.invalid/v1",
                    models: ["fixture-model"], accounts: [account])
}

private func safetyCopilotProvider(id: String = "copilot-provider",
                                  account: ProviderAccount? = nil) -> Provider {
    var account = account ?? ProviderAccount(id: "copilot-account", name: "Copilot account",
                                             secretRef: "copilot-secret")
    account.copilotIdentity = account.copilotIdentity ?? SafetyFixture.identity
    var provider = Provider(id: id, name: "GitHub Copilot",
                            endpoint: ProviderCredentialPolicy.copilotBase,
                            models: ["fixture-model"], accounts: [account])
    provider.serviceKind = .githubCopilot
    return provider
}

private func safetyRuntime(state: PersistentState,
                           gatewayKey: String = "fixture-gateway",
                           secrets: [String: String] = [
                               "primary-secret": "primary-key",
                               "fallback-secret": "fallback-key"
                           ]) -> GatewayRuntimeConfig {
    GatewayRuntimeConfig(state: state, gatewayKey: gatewayKey, secrets: secrets)
}

private func safetyBaseRuntime() -> GatewayRuntimeConfig {
    let primary = safetyGenericProvider(id: "primary-provider", account: ProviderAccount(
        id: "primary-account", name: "Primary", secretRef: "primary-secret"))
    let fallback = safetyGenericProvider(id: "fallback-provider", account: ProviderAccount(
        id: "fallback-account", name: "Fallback", secretRef: "fallback-secret"))
    var state = PersistentState()
    state.gateway.enabled = true
    state.providers = [primary, fallback]
    state.groups = [RouteGroup(id: "fixture-route", name: "Primary then fallback",
                               strategy: .failover,
                               members: [
                                   RouteMember(id: "primary-member", providerID: primary.id,
                                               model: "fixture-model"),
                                   RouteMember(id: "fallback-member", providerID: fallback.id,
                                               model: "fixture-model")
                               ])]
    return safetyRuntime(state: state)
}

private func assertFenceRejects(_ expected: GatewayRuntimeConfig,
                                current: GatewayRuntimeConfig?,
                                file: StaticString = #filePath,
                                line: UInt = #line) {
    do {
        try GatewayAuthorizationFence.validate(expected: expected, current: current)
        XCTFail("authorization fence should reject the changed configuration", file: file, line: line)
    } catch let failure as GatewayFailure {
        XCTAssertEqual(failure.status, 409, file: file, line: line)
    } catch {
        XCTFail("expected GatewayFailure(409), got \(error)", file: file, line: line)
    }
}

private func assertStale(_ operation: () throws -> Void,
                         file: StaticString = #filePath,
                         line: UInt = #line) {
    do {
        try operation()
        XCTFail("stale login target should not be applied", file: file, line: line)
    } catch let error as CopilotAuthError {
        guard case .staleAccount = error else {
            XCTFail("expected staleAccount, got \(error)", file: file, line: line)
            return
        }
    } catch {
        XCTFail("expected CopilotAuthError.staleAccount, got \(error)", file: file, line: line)
    }
}

final class CopilotSafetyTests: XCTestCase {
    func testValidAPIKeyBoundariesAndPrintableCharacters() {
        XCTAssertFalse(ProviderCredentialPolicy.validAPIKey(""))
        XCTAssertTrue(ProviderCredentialPolicy.validAPIKey("fixture-api-key"))
        XCTAssertTrue(ProviderCredentialPolicy.validAPIKey(String(repeating: "a", count: 16_384)))
        XCTAssertFalse(ProviderCredentialPolicy.validAPIKey(String(repeating: "a", count: 16_385)))
        XCTAssertFalse(ProviderCredentialPolicy.validAPIKey("contains\nnewline"))
        XCTAssertFalse(ProviderCredentialPolicy.validAPIKey("contains\ttab"))
        XCTAssertFalse(ProviderCredentialPolicy.validAPIKey("密钥"))
        XCTAssertFalse(ProviderCredentialPolicy.validAPIKey("{looks-like-json}"))
        XCTAssertFalse(ProviderCredentialPolicy.validAPIKey("[looks-like-json]"))
    }

    func testGenericCredentialRejectsMalformedAndUnsupportedStructuredOAuthJSON() throws {
        let provider = safetyGenericProvider()
        let account = try XCTUnwrap(provider.accounts.first)
        XCTAssertTrue(ProviderCredentialPolicy.valid(provider: provider, account: account,
                                                     secret: "fixture-api-key"))

        let serializedCopilot = try CopilotCredential(
            githubToken: "github-oauth-offline-fixture-0001",
            identity: SafetyFixture.identity
        ).serialized()
        let structuredSecrets = [
            "{malformed-oauth-bundle",
            "[malformed-oauth-bundle]",
            #"{"access_token":"fixture","token_type":"bearer"}"#,
            #"["fixture",{"access_token":"fixture"}]"#,
            serializedCopilot
        ]
        for secret in structuredSecrets {
            XCTAssertFalse(ProviderCredentialPolicy.valid(provider: provider, account: account,
                                                          secret: secret),
                           "generic providers must not treat structured OAuth data as API keys")
        }
    }

    func testLoginTargetReplacementRetainsLatestAccountControls() throws {
        let original = safetyCopilotProvider()
        let captured = try XCTUnwrap(original.accounts.first)
        let target = CopilotLoginTarget(providerID: original.id, replacing: captured)

        var latest = captured
        latest.enabled = false
        latest.allowedModels = ["fixture-model"]
        latest.requestLimitPerMinute = 7
        latest.maxConcurrentRequests = 2
        latest.requestCount = 4
        latest.failureCount = 1
        latest.coolDownUntil = SafetyFixture.date
        var current = original
        current.accounts = [latest]

        let result = try target.replacement(in: current, identity: SafetyFixture.identity)
        let replacement = try XCTUnwrap(result)
        XCTAssertEqual(replacement, latest)
        XCTAssertFalse(replacement.enabled)
        XCTAssertEqual(replacement.allowedModels, ["fixture-model"])
        XCTAssertEqual(replacement.requestLimitPerMinute, 7)
        XCTAssertEqual(replacement.maxConcurrentRequests, 2)
        XCTAssertEqual(replacement.coolDownUntil, SafetyFixture.date)
    }

    func testLoginTargetRejectsChangedProviderRemovedAccountRotatedSecretAndIdentity() throws {
        let original = safetyCopilotProvider()
        let captured = try XCTUnwrap(original.accounts.first)
        let target = CopilotLoginTarget(providerID: original.id, replacing: captured)

        var changedProvider = original
        changedProvider.id = "different-provider"
        assertStale {
            _ = try target.replacement(in: changedProvider, identity: SafetyFixture.identity)
        }

        var removedAccount = original
        removedAccount.accounts = []
        assertStale {
            _ = try target.replacement(in: removedAccount, identity: SafetyFixture.identity)
        }

        var rotatedSecret = original
        rotatedSecret.accounts[0].secretRef = "rotated-secret"
        assertStale {
            _ = try target.replacement(in: rotatedSecret, identity: SafetyFixture.identity)
        }

        var differentIdentity = original
        differentIdentity.accounts[0].copilotIdentity = SafetyFixture.alternateIdentity
        assertStale {
            _ = try target.replacement(in: differentIdentity, identity: SafetyFixture.identity)
        }
    }

    func testAuthorizationFenceIgnoresStatisticsUsageAndLogs() {
        var expected = safetyBaseRuntime()
        expected.state.providers[0].accounts[0].requestCount = 10
        expected.state.providers[0].accounts[0].failureCount = 3
        expected.state.usage = [UsageRecord(time: SafetyFixture.date, model: "fixture-model",
                                             provider: "primary", statusCode: 200)]
        expected.state.logLines = ["expected-only-runtime-log"]

        var currentState = expected.state
        currentState.providers[0].accounts[0].requestCount = 2
        currentState.providers[0].accounts[0].failureCount = 1
        currentState.usage = []
        currentState.logLines = ["current-only-runtime-log"]
        let current = safetyRuntime(state: currentState)

        XCTAssertNoThrow(try GatewayAuthorizationFence.validate(expected: expected, current: current))
    }

    func testAuthorizationFenceRejectsUnavailableDisabledAndSecretMaterialChanges() {
        let expected = safetyBaseRuntime()
        assertFenceRejects(expected, current: nil)

        var disabledState = expected.state
        disabledState.gateway.enabled = false
        assertFenceRejects(expected, current: safetyRuntime(state: disabledState))

        assertFenceRejects(expected, current: safetyRuntime(state: expected.state,
                                                            gatewayKey: "rotated-gateway"))
        assertFenceRejects(expected, current: safetyRuntime(
            state: expected.state,
            secrets: ["primary-secret": "rotated-primary-key", "fallback-secret": "fallback-key"]))
    }

    func testAuthorizationFenceRejectsGatewayPrivacyRoutingAndFallbackProviderChanges() {
        let expected = safetyBaseRuntime()

        var gatewayChanged = expected.state
        gatewayChanged.gateway.timeoutSeconds += 1
        assertFenceRejects(expected, current: safetyRuntime(state: gatewayChanged))

        var privacyChanged = expected.state
        privacyChanged.privacy.maskEmails.toggle()
        assertFenceRejects(expected, current: safetyRuntime(state: privacyChanged))

        var routingChanged = expected.state
        routingChanged.groups[0].strategy = .roundRobin
        assertFenceRejects(expected, current: safetyRuntime(state: routingChanged))

        var fallbackChanged = expected.state
        fallbackChanged.providers[1].endpoint = "https://changed-fallback.invalid/v1"
        assertFenceRejects(expected, current: safetyRuntime(state: fallbackChanged))
    }

    func testAuthorizationFenceRejectsCredentialGenerationPermissionsAndCooldownChanges() {
        let expected = safetyBaseRuntime()

        var rotatedCredential = expected.state
        rotatedCredential.providers[0].accounts[0].secretRef = "new-primary-secret"
        assertFenceRejects(expected, current: safetyRuntime(state: rotatedCredential))

        var permissionChanged = expected.state
        permissionChanged.providers[0].accounts[0].allowedModels = ["other-model"]
        assertFenceRejects(expected, current: safetyRuntime(state: permissionChanged))

        var enabledChanged = expected.state
        enabledChanged.providers[0].accounts[0].enabled = false
        assertFenceRejects(expected, current: safetyRuntime(state: enabledChanged))

        var limitChanged = expected.state
        limitChanged.providers[0].accounts[0].requestLimitPerMinute = 3
        assertFenceRejects(expected, current: safetyRuntime(state: limitChanged))

        var cooldownChanged = expected.state
        cooldownChanged.providers[0].accounts[0].coolDownUntil = SafetyFixture.date
        assertFenceRejects(expected, current: safetyRuntime(state: cooldownChanged))
    }
}
