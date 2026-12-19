import Foundation
import XCTest
@testable import AllInIOS

final class CopilotResponsesDiagnosticsTests: XCTestCase {
    private let terminals: [UsageResponseTerminal] = [.completed, .incomplete, .failed]

    private func terminalRecord(_ terminal: UsageResponseTerminal) -> UsageRecord {
        UsageRecord(time: Date(timeIntervalSince1970: 2_000), model: "m", provider: "P", statusCode: 200,
            providerID: "provider", accountID: "account", accountCredentialRef: "credential-v1",
            tokenUsageObserved: false, streamCompleted: true,
            executionState: .responseObserved, responsePhase: .responseCompleted,
            failureKind: terminal == .failed ? .upstreamServerError : nil, responseTerminal: terminal)
    }

    private func stateWithAccount() -> PersistentState {
        var state = PersistentState()
        state.providers = [Provider(id: "provider", name: "P", endpoint: "https://example.invalid/v1",
            models: ["m"], accounts: [ProviderAccount(id: "account", secretRef: "credential-v1")])]
        return state
    }

    func testAllTerminalsRequireCompleteObserved2xxSSEWithMatchingFailureKind() {
        let executions: [UsageExecutionState?] = [nil, .responseObserved, .unknownAfterDispatch]
        let phases: [UsageResponsePhase?] = [nil, .headersObserved, .responseCompleted, .unknown]
        let failures: [UsageFailureKind?] = [nil, .authorization, .rateLimit, .upstreamRejected,
            .upstreamServerError, .transportOrProtocol, .cancelled]
        let streams: [Bool?] = [nil, false, true]
        for terminal in terminals {
            for execution in executions {
                for phase in phases {
                    for status in [199, 200, 204, 299, 300, 429, 502] {
                        for failure in failures {
                            for stream in streams {
                                var row = terminalRecord(terminal)
                                row.executionState = execution
                                row.responsePhase = phase
                                row.statusCode = status
                                row.failureKind = failure
                                row.streamCompleted = stream
                                let expectedFailure: UsageFailureKind? = terminal == .failed ? .upstreamServerError : nil
                                let expected = execution == .responseObserved && phase == .responseCompleted &&
                                    (200..<300).contains(status) && stream == true && failure == expectedFailure
                                XCTAssertEqual(row.hasValidDiagnosticFacts, expected,
                                    "Invalid terminal combination: \(terminal.rawValue), \(String(describing: execution)), \(String(describing: phase)), HTTP \(status), \(String(describing: failure)), stream \(String(describing: stream))")
                            }
                        }
                    }
                }
            }
        }
    }

    func testLegacyNonTerminalConstraintsAndUnknownOutcomeAreNotReinterpreted() {
        var legacy = UsageRecord(model: "m", provider: "P", statusCode: 200)
        XCTAssertNil(legacy.responseTerminal)
        XCTAssertTrue(legacy.hasValidDiagnosticFacts)
        legacy.executionState = .responseObserved
        legacy.responsePhase = .responseCompleted
        XCTAssertTrue(legacy.hasValidDiagnosticFacts, "Non-SSE legacy records need no new stream fact")
        legacy.failureKind = .upstreamServerError
        XCTAssertFalse(legacy.hasValidDiagnosticFacts, "Without a terminal, HTTP 200 must not claim known failure")
        legacy.statusCode = 502
        legacy.responsePhase = .headersObserved
        XCTAssertTrue(legacy.hasValidDiagnosticFacts)
        legacy.executionState = .unknownAfterDispatch
        legacy.responsePhase = .unknown
        legacy.failureKind = .transportOrProtocol
        legacy.streamCompleted = false
        XCTAssertTrue(legacy.hasValidDiagnosticFacts)
        XCTAssertNil(legacy.responseTerminal, "Transport failure must not fabricate response.failed")
        legacy.failureKind = .cancelled
        XCTAssertTrue(legacy.hasValidDiagnosticFacts)
    }

    func testTerminalJSONRoundTripsWithoutChangingHTTPOrProtocolFacts() throws {
        for terminal in terminals {
            let row = terminalRecord(terminal)
            let encoded = try JSONEncoder.allIn.encode(row)
            let decoded = try JSONDecoder.allIn.decode(UsageRecord.self, from: encoded)
            XCTAssertEqual(decoded.responseTerminal, terminal)
            XCTAssertEqual(decoded.statusCode, 200)
            XCTAssertEqual(decoded.streamCompleted, true, "Protocol completion is independent of generation terminal")
            XCTAssertEqual(decoded.executionState, .responseObserved)
            XCTAssertEqual(decoded.responsePhase, .responseCompleted)
            XCTAssertEqual(decoded.failureKind, row.failureKind)
            XCTAssertFalse(decoded.tokenUsageObserved == true, "A terminal cannot fabricate token usage")
            XCTAssertTrue(decoded.hasValidDiagnosticFacts)
        }
    }

    func testMissingAndNullTerminalRemainNilAndUnknownEnumValuesFailClosed() throws {
        var legacy = terminalRecord(.completed)
        legacy.responseTerminal = nil
        let encoded = try JSONEncoder.allIn.encode(legacy)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertNil(object["responseTerminal"])
        XCTAssertNil(try JSONDecoder.allIn.decode(UsageRecord.self, from: encoded).responseTerminal)
        object["responseTerminal"] = NSNull()
        let explicitNull = try JSONSerialization.data(withJSONObject: object)
        XCTAssertNil(try JSONDecoder.allIn.decode(UsageRecord.self, from: explicitNull).responseTerminal)
        for unknown in ["unknown", "cancelled", "response.failed", "provider error text"] {
            object["responseTerminal"] = unknown
            let malformed = try JSONSerialization.data(withJSONObject: object)
            XCTAssertThrowsError(try JSONDecoder.allIn.decode(UsageRecord.self, from: malformed),
                "Only the three bounded non-sensitive terminal values are accepted")
        }
    }

    func testLedgerSafePreservesTerminalButRemovesCredentialReference() throws {
        for terminal in terminals {
            let safe = terminalRecord(terminal).ledgerSafe
            XCTAssertEqual(safe.responseTerminal, terminal)
            XCTAssertEqual(safe.statusCode, 200)
            XCTAssertEqual(safe.providerID, "provider")
            XCTAssertEqual(safe.accountID, "account")
            XCTAssertNil(safe.accountCredentialRef)
            XCTAssertTrue(safe.hasValidDiagnosticFacts)
            let json = try JSONEncoder.allIn.encode(safe)
            XCTAssertFalse(String(decoding: json, as: UTF8.self).contains("credential-v1"))
            XCTAssertEqual(try JSONDecoder.allIn.decode(UsageRecord.self, from: json).responseTerminal, terminal)
        }
    }

    func testFailedTerminalCountsAs502HealthFailureWithoutRewritingHTTP200() throws {
        var state = stateWithAccount()
        for terminal in terminals { state.appendUsage(terminalRecord(terminal)) }
        XCTAssertEqual(state.providers[0].accounts[0].requestCount, 3)
        XCTAssertEqual(state.providers[0].accounts[0].failureCount, 1)
        XCTAssertNil(state.providers[0].accounts[0].coolDownUntil, "Semantic failure is not authentication or rate limiting")
        XCTAssertEqual(state.usage.map(\.statusCode), [200, 200, 200])
        XCTAssertEqual(state.usage.compactMap(\.responseTerminal), terminals)
        XCTAssertTrue(state.usage.allSatisfy { $0.accountCredentialRef == nil })
        let decoded = try JSONDecoder.allIn.decode(PersistentState.self, from: JSONEncoder.allIn.encode(state))
        XCTAssertEqual(decoded.providers[0].accounts[0].requestCount, 3)
        XCTAssertEqual(decoded.providers[0].accounts[0].failureCount, 1, "Loading a ledger must not recount attempts")
        XCTAssertEqual(decoded.usage.compactMap(\.responseTerminal), terminals)
        XCTAssertTrue(decoded.usage.allSatisfy(\.hasValidDiagnosticFacts))
    }

    func testUnknownOutcomeRemainsUnknownAndLateFailedTerminalCannotAffectRotatedCredential() {
        var state = stateWithAccount()
        var unknown = terminalRecord(.completed)
        unknown.responseTerminal = nil
        unknown.statusCode = 502
        unknown.streamCompleted = false
        unknown.executionState = .unknownAfterDispatch
        unknown.responsePhase = .unknown
        unknown.failureKind = .transportOrProtocol
        state.appendUsage(unknown)
        XCTAssertEqual(state.providers[0].accounts[0].failureCount, 1)
        XCTAssertEqual(state.usage.last?.executionState, .unknownAfterDispatch)
        XCTAssertNil(state.usage.last?.responseTerminal)
        state.providers[0].accounts[0].secretRef = "credential-v2"
        state.appendUsage(terminalRecord(.failed))
        XCTAssertEqual(state.providers[0].accounts[0].requestCount, 1)
        XCTAssertEqual(state.providers[0].accounts[0].failureCount, 1)
        XCTAssertEqual(state.usage.last?.statusCode, 200)
        XCTAssertEqual(state.usage.last?.responseTerminal, .failed)
        XCTAssertNil(state.usage.last?.accountCredentialRef)
    }
}
