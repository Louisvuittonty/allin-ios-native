import Foundation
import XCTest
@testable import AllInIOS

private actor CopilotAllowanceSender {
    private(set) var calls: [(URLRequest, Int)] = []
    private let reply: CopilotHTTPReply
    init(_ reply: CopilotHTTPReply) { self.reply = reply }
    func send(_ request: URLRequest, limit: Int) -> CopilotHTTPReply {
        calls.append((request, limit)); return reply
    }
}

final class CopilotAllowanceTests: XCTestCase {
    private let observed = Date(timeIntervalSince1970: 1_700_000_000)
    private func apiReply(_ body: Any, status: Int = 200) throws -> CopilotHTTPReply {
        CopilotHTTPReply(status: status, contentType: "application/json",
                         body: try JSONSerialization.data(withJSONObject: body))
    }

    func testSnapshotSchemaUsesKnownWindowsClampsPercentAndKeepsResetFallback() throws {
        let raw: [String: Any] = [
            "token_based_billing": true,
            "quota_reset_date_utc": "2027-01-01T00:00:00Z",
            "quota_snapshots": [
                "premium_interactions": ["entitlement": 1000, "quota_remaining": "250.5", "percent_remaining": 25],
                "chat": ["unlimited": true, "percent_remaining": 99],
                "completions": ["entitlement": 10, "remaining": 20, "quota_reset_at": ""]
            ]
        ]
        let result = try XCTUnwrap(CopilotAllowance.parse(raw, observedAt: observed))
        XCTAssertEqual(result.observedAt, observed)
        XCTAssertEqual(result.unit, .credits)
        XCTAssertEqual(result.remaining, 250.5)
        XCTAssertEqual(result.windows.map(\.name), ["premium_interactions", "completions"])
        XCTAssertEqual(result.windows.map(\.remainingPercent), [25.05, 100])
        XCTAssertEqual(result.windows.map(\.resetAt), ["2027-01-01T00:00:00Z", "2027-01-01T00:00:00Z"])
    }

    func testRemainingIsUnknownUnlessExplicitZeroOrKnownPercentExists() throws {
        XCTAssertNil(CopilotAllowance.parse([:]))
        XCTAssertNil(CopilotAllowance.parse(["quota_snapshots": ["premium_interactions": [
            "entitlement": 0, "quota_remaining": 0, "percent_remaining": 0
        ]]]), "Zero entitlement must not be presented as a reported balance")
        XCTAssertNil(CopilotAllowance.parse(["quota_snapshots": ["premium_interactions": [
            "entitlement": 0, "quota_remaining": 50
        ], "chat": ["entitlement": 4, "quota_remaining": 2]]])?.remaining,
            "A valid chat window must not inherit a premium balance from zero entitlement")
        XCTAssertNil(CopilotAllowance.parse(["quota_snapshots": ["chat": ["entitlement": 0, "percent_remaining": 80]]]),
                     "A known zero entitlement must not reuse stale percent data")
        XCTAssertNil(CopilotAllowance.parse(["quota_snapshots": [
            "premium_interactions": ["unlimited": true, "has_quota": true],
            "chat": ["unlimited": true], "completions": ["unlimited": true]
        ]]))
        let zero = try XCTUnwrap(CopilotAllowance.parse(["quota_snapshots": [
            "premium_interactions": ["entitlement": 100, "quota_remaining": 0]
        ]], observedAt: observed))
        XCTAssertEqual(zero.remaining, 0)
        XCTAssertEqual(zero.windows.first?.remainingPercent, 0)
        let explicitNoQuota = try XCTUnwrap(CopilotAllowance.parse(["quota_snapshots": [
            "premium_interactions": ["unlimited": true, "has_quota": false]
        ]]))
        XCTAssertNil(explicitNoQuota.remaining)
        XCTAssertEqual(explicitNoQuota.windows.first?.remainingPercent, 0)
    }

    func testPremiumUnitFallsBackToRequestsAndOnlyPremiumProducesBalance() throws {
        let result = try XCTUnwrap(CopilotAllowance.parse(["quota_snapshots": [
            "premium_interactions": ["quota_remaining": 5],
            "chat": ["entitlement": 20, "quota_remaining": 10],
            "completions": ["percent_remaining": 33]
        ]]))
        XCTAssertEqual(result.unit, .requests)
        XCTAssertEqual(result.remaining, 5)
        XCTAssertEqual(result.windows.map(\.name), ["chat", "completions"])
        XCTAssertEqual(result.windows.map(\.remainingPercent), [50, 33])
        let onlyChat = try XCTUnwrap(CopilotAllowance.parse(["quota_snapshots": [
            "chat": ["entitlement": 20, "quota_remaining": 10]
        ]]))
        XCTAssertNil(onlyChat.remaining)
        XCTAssertEqual(onlyChat.unit, .percent)
    }

    func testUnlimitedStringBooleansMatchReferenceWithoutInventingQuota() throws {
        let raw: [String: Any] = ["quota_snapshots": [
            "premium_interactions": ["unlimited": "true", "has_quota": "false"],
            "chat": ["unlimited": "TRUE", "percent_remaining": 88],
            "completions": ["unlimited": "false", "percent_remaining": 25]
        ]]
        let result = try XCTUnwrap(CopilotAllowance.parse(raw))
        XCTAssertEqual(result.remaining, nil)
        XCTAssertEqual(result.windows.map(\.name), ["premium_interactions", "completions"])
        XCTAssertEqual(result.windows.map(\.remainingPercent), [0, 25])
    }

    func testLegacyShapeOnlyUsedWhenSnapshotObjectAbsent() throws {
        let legacy: [String: Any] = ["monthly_quotas": ["chat": 100, "completions": 4000],
                                     "limited_user_quotas": ["chat": "25", "completions": 5000],
                                     "quota_reset_date": "legacy-reset"]
        let result = try XCTUnwrap(CopilotAllowance.parse(legacy))
        XCTAssertEqual(result.unit, .percent)
        XCTAssertNil(result.remaining)
        XCTAssertEqual(result.windows.map(\.remainingPercent), [25, 100])
        XCTAssertEqual(result.windows.map(\.resetAt), ["legacy-reset", "legacy-reset"])
        XCTAssertNil(CopilotAllowance.parse(legacy.merging(["quota_snapshots": [:]]) { _, new in new }))
    }

    func testMalformedValuesCannotInventZeroOrAcceptInvalidPercent() throws {
        let raw: [String: Any] = ["quota_snapshots": [
            "premium_interactions": ["entitlement": 0, "quota_remaining": -1, "percent_remaining": true],
            "chat": ["percent_remaining": 101],
            "completions": ["entitlement": "NaN", "remaining": "not-a-number", "percent_remaining": -1]
        ]]
        XCTAssertNil(CopilotAllowance.parse(raw))
        let boolIsNotAQuotaCount = try XCTUnwrap(CopilotAllowance.parse(["quota_snapshots": [
            "premium_interactions": ["entitlement": 10, "quota_remaining": true, "percent_remaining": 40]
        ]]))
        XCTAssertNil(boolIsNotAQuotaCount.remaining)
        XCTAssertEqual(boolIsNotAQuotaCount.windows.first?.remainingPercent, 40)
    }

    func testResetMetadataIsBoundedAndControlCharactersAreDropped() throws {
        let result = try XCTUnwrap(CopilotAllowance.parse([
            "quota_reset_date_utc": "bad\nreset", "quota_reset_date": String(repeating: "x", count: 65),
            "limited_user_reset_date": "fallback",
            "quota_snapshots": ["chat": ["percent_remaining": 10, "quota_reset_at": "\t"]]
        ]))
        XCTAssertEqual(result.windows.first?.resetAt, "fallback")
    }

    func testAllowanceEndpointUsesGitHubTokenAndBoundedHeadersWithoutRetry() async throws {
        let body: [String: Any] = ["quota_snapshots": ["chat": ["percent_remaining": 50]]]
        let sender = CopilotAllowanceSender(try apiReply(body))
        let token = "github-oauth-allowance-offline-fixture-0001"
        let time = observed
        let value = try await CopilotAPI(send: { request, limit in
            await sender.send(request, limit: limit)
        }).allowance(githubToken: token, observedAt: time)
        XCTAssertEqual(value?.observedAt, time)
        let calls = await sender.calls
        XCTAssertEqual(calls.count, 1)
        let (request, limit) = try XCTUnwrap(calls.first)
        XCTAssertEqual(request.url?.absoluteString, "https://api.github.com/copilot_internal/user")
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.timeoutInterval, 10)
        XCTAssertEqual(limit, 256 * 1024)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "token " + token)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/json")
        XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"), "GitHubCopilotChat/0.68.0")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Editor-Version"), "vscode/1.140.0")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Editor-Plugin-Version"), "copilot-chat/0.68.0")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Copilot-Integration-Id"), "vscode-chat")
        XCTAssertNil(request.httpBody)
    }

    func testAllowanceFailuresAndUnsafeRedirectAreTypedWithoutRetries() async throws {
        let token = "github-oauth-allowance-offline-fixture-0001"
        for (status, expected) in [(401, CopilotAuthError.invalidCredential),
                                   (403, CopilotAuthError.denied),
                                   (429, CopilotAuthError.rateLimited)] {
            let sender = CopilotAllowanceSender(try apiReply(["message": token], status: status))
            do { _ = try await CopilotAPI(send: { request, limit in await sender.send(request, limit: limit) })
                .allowance(githubToken: token); XCTFail("expected typed HTTP failure") }
            catch { XCTAssertEqual(error as? CopilotAuthError, expected) }
            let calls = await sender.calls
            XCTAssertEqual(calls.count, 1)
        }
        let redirect = CopilotAllowanceSender(try apiReply([:], status: 302))
        do { _ = try await CopilotAPI(send: { request, limit in await redirect.send(request, limit: limit) })
            .allowance(githubToken: token); XCTFail("redirect must be rejected") }
        catch { XCTAssertEqual(error as? CopilotAuthError, .invalidResponse) }
    }
}
