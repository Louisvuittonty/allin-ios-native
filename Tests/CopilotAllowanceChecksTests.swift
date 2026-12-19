import Foundation
import XCTest
@testable import AllInIOS

private func balance(_ value: Double) -> CopilotAllowance {
    CopilotAllowance(observedAt: Date(timeIntervalSince1970: 1_700_000_000),
                     unit: .requests, remaining: value, windows: [])
}

private func bundle(_ identity: CopilotIdentity, generation: Int = 1) throws -> String {
    try CopilotCredential(githubToken: "offline-fixture-\(identity.id)-\(generation)",
                          identity: identity).serialized()
}

@MainActor
private final class AllowanceFixture {
    let a: CopilotAllowanceTarget
    let b: CopilotAllowanceTarget
    var provider: Provider
    var stored: [String: String]
    var instant = ContinuousClock().now
    var reads: [String] = []
    var fetches: [String] = []
    var reply: Result<CopilotAllowance?, CopilotAuthError> = .success(balance(10))
    var pauseNext: (() async -> Void)?

    lazy var checks = CopilotAllowanceChecks(read: { [unowned self] ref in
        self.reads.append(ref)
        return self.stored[ref]
    }, fetch: { [unowned self] credential in
        try await self.fetch(credential)
    }, now: { [unowned self] in self.instant })

    init() throws {
        let alice = CopilotIdentity(id: "101", login: "fixture-a")
        let bob = CopilotIdentity(id: "202", login: "fixture-b")
        let first = ProviderAccount(id: "a", name: "Same", secretRef: "raw-a", copilotIdentity: alice)
        let second = ProviderAccount(id: "b", name: "Same", secretRef: "raw-b", copilotIdentity: bob)
        provider = Provider(id: "p", name: "Offline", endpoint: ProviderCredentialPolicy.copilotBase,
                            models: ["test"], accounts: [first, second], serviceKind: .githubCopilot)
        a = try XCTUnwrap(CopilotAllowanceTarget(providerID: "p", account: first))
        b = try XCTUnwrap(CopilotAllowanceTarget(providerID: "p", account: second))
        stored = ["raw-a": try bundle(alice), "raw-b": try bundle(bob)]
    }

    private func fetch(_ credential: CopilotCredential) async throws -> CopilotAllowance? {
        fetches.append(credential.identity.id)
        let result = reply
        let pause = pauseNext
        pauseNext = nil
        await pause?()
        return try result.get()
    }

    func tap(_ target: CopilotAllowanceTarget) async {
        await checks.refresh(target) { [self.provider] }
    }

    func expect(_ target: CopilotAllowanceTarget, _ phase: CopilotAllowanceChecks.Phase,
                _ snapshot: CopilotAllowance?, _ seconds: Int, file: StaticString = #filePath, line: UInt = #line) {
        let status = checks.status(for: target)
        XCTAssertEqual(status.phase, phase, file: file, line: line)
        XCTAssertEqual(status.snapshot, snapshot, file: file, line: line)
        XCTAssertEqual(checks.secondsRemaining(for: target), seconds, file: file, line: line)
    }

    // The caller sets the next reply. Expiry alone must not read or fetch anything.
    func retryAtBoundary(_ seconds: Int) async {
        let previous = checks.status(for: a)
        let priorReads = reads, priorFetches = fetches
        instant = instant.advanced(by: .seconds(seconds) - .milliseconds(1))
        XCTAssertEqual(checks.secondsRemaining(for: a), 1)
        await tap(a)
        XCTAssertEqual(checks.status(for: a), previous)
        instant = instant.advanced(by: .milliseconds(1))
        checks.reconcile(with: [provider])
        XCTAssertEqual(checks.secondsRemaining(for: a), 0)
        XCTAssertEqual(reads, priorReads)
        XCTAssertEqual(fetches, priorFetches)
        await tap(a)
        XCTAssertEqual(fetches, priorFetches + ["101"])
    }
}

final class CopilotAllowanceChecksTests: XCTestCase {
    private let lateReplies: [Result<CopilotAllowance?, CopilotAuthError>] = [.success(balance(10)), .failure(.denied)]

    // Only the first fetch pauses. All waits are bounded, including the fetch's own release.
    @MainActor
    private func duringFetch(_ f: AllowanceFixture, _ body: @MainActor () async -> Void) async {
        let entered = XCTestExpectation(description: "A entered fetch")
        let release = XCTestExpectation(description: "Release A")
        let finished = XCTestExpectation(description: "A finished refresh")
        f.pauseNext = {
            entered.fulfill()
            let result = await XCTWaiter.fulfillment(of: [release], timeout: 5)
            XCTAssertEqual(result, .completed)
        }
        let task = Task { @MainActor in
            await f.tap(f.a)
            finished.fulfill()
        }
        defer { task.cancel() }
        do {
            defer { release.fulfill() }
            let result = await XCTWaiter.fulfillment(of: [entered], timeout: 2)
            guard result == .completed else { return XCTFail("A never entered fetch") }
            XCTAssertEqual(f.checks.status(for: f.a).phase, .loading)
            await body()
        }
        await fulfillment(of: [finished], timeout: 2)
    }

    @MainActor
    func testSameNameAccountsReadOnlyTappedRawReferenceAndKeepSeparateResults() async throws {
        let f = try AllowanceFixture()
        f.checks.reconcile(with: [f.provider])
        f.expect(f.b, .idle, nil, 0)
        XCTAssertTrue(f.reads.isEmpty && f.fetches.isEmpty)
        await f.tap(f.b)
        XCTAssertEqual(f.reads, ["raw-b", "raw-b"]) // Initial read and pre-publication check.
        XCTAssertEqual(f.fetches, ["202"])
        f.expect(f.a, .idle, nil, 0)
        f.instant = f.instant.advanced(by: .seconds(8))
        f.reply = .success(balance(20))
        await f.tap(f.a)
        f.expect(f.a, .loaded, balance(20), 60)
        f.expect(f.b, .loaded, balance(10), 52)
        XCTAssertEqual(f.fetches, ["202", "101"])
    }

    @MainActor
    func testConcurrentDuplicateIsIgnoredWhileAnotherAccountCompletes() async throws {
        let f = try AllowanceFixture()
        await duringFetch(f) {
            f.reply = .success(balance(20))
            await f.tap(f.a)
            XCTAssertEqual(f.reads, ["raw-a"])
            await f.tap(f.b)
            f.expect(f.a, .loading, nil, 0)
            f.expect(f.b, .loaded, balance(20), 60)
            XCTAssertEqual(f.fetches, ["101", "202"])
        }
        f.expect(f.a, .loaded, balance(10), 60)
        f.expect(f.b, .loaded, balance(20), 60)
        XCTAssertEqual(f.fetches, ["101", "202"])
    }

    @MainActor
    func testLoadedAndUnreportedWaitForManualRetryAtSixtySeconds() async throws {
        let f = try AllowanceFixture()
        await f.tap(f.a)
        f.expect(f.a, .loaded, balance(10), 60)
        f.reply = .success(nil)
        await f.retryAtBoundary(60)
        f.expect(f.a, .unreported, nil, 60)
        f.reply = .success(balance(0))
        await f.retryAtBoundary(60)
        f.expect(f.a, .loaded, balance(0), 60)
    }

    @MainActor
    func test401And403ClearPriorBalanceForFiveMinutes() async throws {
        let cases: [(CopilotAuthError, CopilotAllowanceChecks.Phase)] = [
            (.invalidCredential, .unauthorized), (.denied, .denied)
        ]
        for (error, phase) in cases {
            let f = try AllowanceFixture()
            await f.tap(f.a)
            f.expect(f.a, .loaded, balance(10), 60)
            f.reply = .failure(error)
            await f.retryAtBoundary(60)
            f.expect(f.a, phase, nil, 300)
            f.reply = .success(balance(20))
            await f.retryAtBoundary(300)
            f.expect(f.a, .loaded, balance(20), 60)
        }
    }

    @MainActor
    func testTransientErrorsRetainSnapshotWithLongerWaitFor429() async throws {
        let cases: [(CopilotAuthError, CopilotAllowanceChecks.Phase, Int)] = [
            (.unavailable, .unavailable, 30), (.invalidResponse, .invalidResponse, 30),
            (.cancelled, .cancelled, 30), (.rateLimited, .rateLimited, 120)
        ]
        for (error, phase, seconds) in cases {
            let f = try AllowanceFixture()
            await f.tap(f.a)
            f.reply = .failure(error)
            await f.retryAtBoundary(60)
            f.expect(f.a, phase, balance(10), seconds)
            f.reply = .success(balance(20))
            await f.retryAtBoundary(seconds)
            f.expect(f.a, .loaded, balance(20), 60)
        }
    }

    @MainActor
    func testMissingMalformedOrMismatchedCredentialNeverFetchesOrFallsBack() async throws {
        let invalid: [String?] = [nil, "not-json", try bundle(.init(id: "202", login: "fixture-b")),
                                 try bundle(.init(id: "101", login: "different-login"))]
        for value in invalid {
            let f = try AllowanceFixture()
            f.stored["raw-a"] = value
            await f.tap(f.a)
            f.expect(f.a, .credentialUnavailable, nil, 30)
            await f.tap(f.a)
            XCTAssertEqual(f.reads, ["raw-a"])
            XCTAssertTrue(f.fetches.isEmpty)
            f.expect(f.b, .idle, nil, 0)
        }
    }

    @MainActor
    func testIneligibleConfigurationsSkipBothReadAndFetch() async throws {
        let changes: [(inout Provider) -> Void] = [
            { $0.enabled = false }, { $0.accounts[0].enabled = false },
            { $0.accounts[0].weight = 0 }, { $0.accounts[0].allowedModels = [] },
            { $0.accounts[0].allowedModels = ["test", "test"] },
            { $0.serviceKind = nil }, { $0.endpoint = "https://offline.invalid" },
            { $0.protocolKind = .anthropic }, { $0.defaultHeaders = ["X-Test": "1"] }
        ]
        for change in changes {
            let f = try AllowanceFixture()
            change(&f.provider)
            await f.tap(f.a)
            f.expect(f.a, .idle, nil, 0)
            XCTAssertTrue(f.reads.isEmpty && f.fetches.isEmpty)
        }
    }

    @MainActor
    func testLateSuccessAndErrorObserveRemovalWithoutExplicitReconciliation() async throws {
        for reply in lateReplies {
            let f = try AllowanceFixture()
            await f.tap(f.b)
            f.reply = reply
            await duringFetch(f) { f.provider.accounts.removeFirst() }
            f.expect(f.a, .idle, nil, 0)
            f.expect(f.b, .loaded, balance(10), 60)
            XCTAssertEqual(f.fetches, ["202", "101"])
        }
    }

    @MainActor
    func testLateSuccessAndErrorCannotAffectReauthorizedAccount() async throws {
        for reply in lateReplies {
            let f = try AllowanceFixture()
            var replacement = f.provider.accounts[0]
            replacement.secretRef = "raw-new"
            let target = try XCTUnwrap(CopilotAllowanceTarget(providerID: f.provider.id, account: replacement))
            f.stored["raw-new"] = try bundle(f.a.identity, generation: 2)
            f.reply = reply
            await duringFetch(f) {
                f.provider.accounts[0] = replacement
                f.checks.reconcile(with: [f.provider])
                f.expect(f.a, .idle, nil, 0)
                f.reply = .success(balance(20))
                await f.tap(target)
            }
            f.expect(f.a, .idle, nil, 0)
            f.expect(target, .loaded, balance(20), 60)
            XCTAssertEqual(f.reads, ["raw-a", "raw-new", "raw-new"])
        }
    }

    @MainActor
    func testLateSuccessAndErrorDiscardedWhenOnlyStoredContentChanges() async throws {
        for reply in lateReplies {
            let f = try AllowanceFixture()
            let rotated = try bundle(f.a.identity, generation: 2)
            f.reply = reply
            await duringFetch(f) { f.stored["raw-a"] = rotated }
            f.expect(f.a, .idle, nil, 0)
            XCTAssertEqual(f.reads, ["raw-a", "raw-a"])
            f.reply = .success(balance(20))
            await f.tap(f.a)
            f.expect(f.a, .loaded, balance(20), 60)
        }
    }

    @MainActor
    func testReconciledRemovalProtectsNewRequestEvenWhenSameTargetReturns() async throws {
        for reply in lateReplies {
            let f = try AllowanceFixture()
            f.reply = reply
            await duringFetch(f) {
                let removed = f.provider.accounts.removeFirst()
                f.checks.reconcile(with: [f.provider])
                f.expect(f.a, .idle, nil, 0)
                f.provider.accounts.append(removed)
                f.checks.reconcile(with: [f.provider])
                f.reply = .success(balance(20))
                await f.tap(f.a)
            }
            f.expect(f.a, .loaded, balance(20), 60)
            XCTAssertEqual(f.fetches, ["101", "101"])
        }
    }

    @MainActor
    func testCounterChangesAndDisablingSiblingDoNotInvalidatePendingCheck() async throws {
        let f = try AllowanceFixture()
        await f.tap(f.b)
        f.instant = f.instant.advanced(by: .seconds(5))
        await duringFetch(f) {
            f.provider.accounts[0].requestCount = 17
            f.provider.accounts[0].failureCount = 2
            f.provider.accounts[1].enabled = false
            f.checks.reconcile(with: [f.provider])
            f.expect(f.a, .loading, nil, 0)
            f.expect(f.b, .idle, nil, 55)
            f.provider.accounts[1].enabled = true
            f.checks.reconcile(with: [f.provider])
            await f.tap(f.b)
        }
        f.expect(f.a, .loaded, balance(10), 60)
        f.expect(f.b, .idle, nil, 55)
        XCTAssertEqual(f.fetches, ["202", "101"])
        XCTAssertEqual(f.provider.accounts.map(\.requestCount), [17, 0])
        XCTAssertEqual(f.provider.accounts.map(\.failureCount), [2, 0])
    }
}
