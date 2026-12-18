import XCTest
import Foundation
@testable import AllInIOS

/// All replies are local fixtures. An unexpected operation fails instead of using live transport.
private actor CopilotSenderMock {
    struct Call { let request: URLRequest; let limit: Int }
    private var replies: [CopilotHTTPReply]
    private(set) var calls: [Call] = []
    init(_ replies: [CopilotHTTPReply]) { self.replies = replies }
    func send(_ request: URLRequest, limit: Int) throws -> CopilotHTTPReply {
        calls.append(Call(request: request, limit: limit))
        guard !replies.isEmpty else { throw CopilotAuthError.unavailable }
        return replies.removeFirst()
    }
}

final class CopilotAPITests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_700_000_000)
    private let github = "gho_fixture_0123456789abcdef"
    private let access = "copilot_fixture_0123456789abcdef"

    private func api(_ mock: CopilotSenderMock) -> CopilotAPI {
        CopilotAPI(send: { request, limit in try await mock.send(request, limit: limit) })
    }
    private func reply(_ value: Any, status: Int = 200, type: String = "application/json") throws -> CopilotHTTPReply {
        CopilotHTTPReply(status: status, contentType: type, body: try JSONSerialization.data(withJSONObject: value))
    }
    private func device(_ changes: [String: Any] = [:], removing: [String] = []) -> [String: Any] {
        var value: [String: Any] = ["device_code": "device-fixture", "user_code": "ABCD-EFGH",
            "verification_uri": "https://github.com/login/device", "expires_in": 600, "interval": 7]
        changes.forEach { value[$0.key] = $0.value }
        removing.forEach { value.removeValue(forKey: $0) }
        return value
    }
    private func expectError<T>(_ expected: CopilotAuthError, file: StaticString = #filePath, line: UInt = #line,
                                _ operation: () async throws -> T) async {
        do { _ = try await operation(); XCTFail("Expected fixed Copilot error", file: file, line: line) }
        catch { XCTAssertEqual(error as? CopilotAuthError, expected, file: file, line: line) }
    }
    private func jsonBody(_ request: URLRequest) throws -> [String: Any] {
        let data = try XCTUnwrap(request.httpBody)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func testDeviceRequestIsPinnedAndParsesServerDeadline() async throws {
        let mock = CopilotSenderMock([try reply(device(), type: "Application/JSON; charset=utf-8")])
        let flow = try await api(mock).startDevice(now: now)
        XCTAssertEqual(flow.deviceCode, "device-fixture")
        XCTAssertEqual(flow.userCode, "ABCD-EFGH")
        XCTAssertEqual(flow.verificationURL.absoluteString, "https://github.com/login/device")
        XCTAssertEqual(flow.expiresAt, now.addingTimeInterval(600))
        XCTAssertEqual(flow.interval, 7)
        let calls = await mock.calls
        XCTAssertEqual(calls.count, 1)
        let call = try XCTUnwrap(calls.first)
        XCTAssertEqual(call.limit, 128 * 1024)
        XCTAssertEqual(call.request.url?.absoluteString, "https://github.com/login/device/code")
        XCTAssertEqual(call.request.httpMethod, "POST")
        XCTAssertFalse(call.request.httpShouldHandleCookies)
        XCTAssertEqual(call.request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertEqual(call.request.value(forHTTPHeaderField: "Accept"), "application/json")
        XCTAssertEqual(call.request.value(forHTTPHeaderField: "User-Agent"), "GitHubCopilotChat/0.68.0")
        XCTAssertNil(call.request.value(forHTTPHeaderField: "Authorization"))
        XCTAssertEqual(try jsonBody(call.request) as? [String: String], [
            "client_id": "Iv1.b507a08c87ecfe98", "scope": "read:user"])
    }

    func testDeviceDefaultsOnlyForMissingFieldsAndRejectsInvalidNumbers() async throws {
        let mock = CopilotSenderMock([try reply(device(removing: ["expires_in", "interval"]))])
        let flow = try await api(mock).startDevice(now: now)
        XCTAssertEqual(flow.expiresAt, now.addingTimeInterval(900))
        XCTAssertEqual(flow.interval, 5)
        for (key, bad) in [
            ("expires_in", [true, false, 0, -1, 1801, 1.5, "900", NSNull()] as [Any]),
            ("interval", [true, false, 0, 4, 61, 5.5, "5", NSNull()] as [Any])
        ] {
            for value in bad {
                let invalid = CopilotSenderMock([try reply(device([key: value]))])
                await expectError(.invalidResponse) { try await self.api(invalid).startDevice(now: self.now) }
            }
        }
        let boundary = CopilotSenderMock([try reply(device(["expires_in": 1800, "interval": 60]))])
        let maximum = try await api(boundary).startDevice(now: now)
        XCTAssertEqual(maximum.expiresAt, now.addingTimeInterval(1800))
        XCTAssertEqual(maximum.interval, 60)
    }

    func testDeviceRejectsUntrustedVerificationURLsAndUnboundedCodes() async throws {
        for address in ["http://github.com/login/device", "https://github.com.evil.test/login/device",
                        "https://github.com:443/login/device", "https://u@github.com/login/device",
                        "https://github.com/login/device?code=x", "https://github.com/login/device#x",
                        "https://github.com/login/device/", "https://github.com/other"] {
            let mock = CopilotSenderMock([try reply(device(["verification_uri": address]))])
            await expectError(.invalidResponse) { try await self.api(mock).startDevice(now: self.now) }
        }
        let badCodes: [[String: Any]] = [["device_code": ""], ["device_code": "a\nb"],
            ["device_code": String(repeating: "d", count: 4097)], ["user_code": ""],
            ["user_code": String(repeating: "A", count: 65)], ["user_code": "ABCD\tEFGH"]]
        for changes in badCodes {
            let mock = CopilotSenderMock([try reply(device(changes))])
            await expectError(.invalidResponse) { try await self.api(mock).startDevice(now: self.now) }
        }
    }

    func testPollOAuthStatesAndPinnedAuthorizationRequest() async throws {
        var fixtures = try ["authorization_pending", "slow_down", "access_denied", "expired_token"]
            .map { try reply(["error": $0], status: 400) }
        fixtures.append(try reply(["access_token": github, "token_type": "bearer"]))
        let mock = CopilotSenderMock(fixtures)
        let service = api(mock)
        if case .pending = try await service.poll(deviceCode: "device-fixture") {} else { XCTFail("Expected pending") }
        if case .slowDown = try await service.poll(deviceCode: "device-fixture") {} else { XCTFail("Expected slow down") }
        if case .denied = try await service.poll(deviceCode: "device-fixture") {} else { XCTFail("Expected denied") }
        if case .expired = try await service.poll(deviceCode: "device-fixture") {} else { XCTFail("Expected expired") }
        if case .authorized(let token) = try await service.poll(deviceCode: "device-fixture") { XCTAssertEqual(token, github) }
        else { XCTFail("Expected authorized") }
        let calls = await mock.calls
        XCTAssertEqual(calls.count, 5)
        for call in calls {
            XCTAssertEqual(call.limit, 128 * 1024)
            XCTAssertEqual(call.request.url?.absoluteString, "https://github.com/login/oauth/access_token")
            XCTAssertEqual(call.request.httpMethod, "POST")
            XCTAssertNil(call.request.value(forHTTPHeaderField: "Authorization"))
            XCTAssertEqual(try jsonBody(call.request) as? [String: String], ["client_id": "Iv1.b507a08c87ecfe98",
                "device_code": "device-fixture", "grant_type": "urn:ietf:params:oauth:grant-type:device_code"])
        }
        let unknown = CopilotSenderMock([try reply(["error": "sensitive-upstream-error"])])
        await expectError(.unavailable) { try await self.api(unknown).poll(deviceCode: "device-fixture") }
        let invalidPolls: [[String: Any]] = [["error": true], ["access_token": "short"],
            ["access_token": github, "token_type": "basic"],
            ["access_token": github, "error": "authorization_pending"], [:]]
        for body in invalidPolls {
            let invalid = CopilotSenderMock([try reply(body)])
            await expectError(.invalidResponse) { try await self.api(invalid).poll(deviceCode: "device-fixture") }
        }
    }

    func testIdentityRequiresPositiveNumericIDAndValidLogin() async throws {
        let mock = CopilotSenderMock([try reply(["id": 123456789, "login": "octo-cat"])])
        let identity = try await api(mock).identity(githubToken: github)
        XCTAssertEqual(identity, CopilotIdentity(id: "123456789", login: "octo-cat"))
        let calls = await mock.calls
        let call = try XCTUnwrap(calls.first)
        XCTAssertEqual(call.request.url?.absoluteString, "https://api.github.com/user")
        XCTAssertEqual(call.request.httpMethod, "GET")
        XCTAssertEqual(call.request.value(forHTTPHeaderField: "Authorization"), "Bearer " + github)
        XCTAssertEqual(call.limit, 128 * 1024)
        for id in [true, false, 0, -1, 1.5, "123", NSNull()] as [Any] {
            let invalid = CopilotSenderMock([try reply(["id": id, "login": "octocat"])])
            await expectError(.invalidResponse) { try await self.api(invalid).identity(githubToken: self.github) }
        }
        for login in ["", "invalid_login", "bad\nlogin", String(repeating: "x", count: 65)] {
            let invalid = CopilotSenderMock([try reply(["id": 123, "login": login])])
            await expectError(.invalidResponse) { try await self.api(invalid).identity(githubToken: self.github) }
        }
    }

    func testExchangeUsesGitHubBearerAndReferenceEditorHeaders() async throws {
        let mock = CopilotSenderMock([try reply(["token": access, "expires_at": now.timeIntervalSince1970 + 1800,
                                               "endpoints": ["api": "https://api.githubcopilot.com/"]])])
        let minted = try await api(mock).exchange(githubToken: github, now: now)
        XCTAssertEqual(minted.token, access)
        XCTAssertNotEqual(minted.token, github)
        XCTAssertEqual(minted.expiresAt, now.addingTimeInterval(1800))
        let calls = await mock.calls
        XCTAssertEqual(calls.count, 1)
        let request = try XCTUnwrap(calls.first?.request)
        XCTAssertEqual(request.url?.absoluteString, "https://api.github.com/copilot_internal/v2/token")
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer " + github)
        XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"), "GitHubCopilotChat/0.68.0")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Editor-Version"), "vscode/1.140.0")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Editor-Plugin-Version"), "copilot-chat/0.68.0")
        XCTAssertNil(request.value(forHTTPHeaderField: "Copilot-Integration-Id"))
        XCTAssertNil(request.httpBody)
    }

    func testExchangeRequiresBoundedExpiryAndNeverFallsBackToGitHubToken() async throws {
        for invalidExpiry in [true, NSNull(), "1700001800", 0, now.timeIntervalSince1970,
                              now.timeIntervalSince1970 + 29, now.timeIntervalSince1970 + 86401,
                              now.timeIntervalSince1970 + 30.5] as [Any] {
            let mock = CopilotSenderMock([try reply(["token": access, "expires_at": invalidExpiry])])
            await expectError(.invalidResponse) { try await self.api(mock).exchange(githubToken: self.github, now: self.now) }
        }
        let invalidExchanges: [[String: Any]] = [["token": access], ["expires_at": now.timeIntervalSince1970 + 1800],
            ["token": github, "expires_at": now.timeIntervalSince1970 + 1800],
            ["token": "invalid\r\ntoken", "expires_at": now.timeIntervalSince1970 + 1800]]
        for object in invalidExchanges {
            let mock = CopilotSenderMock([try reply(object)])
            await expectError(.invalidResponse) { try await self.api(mock).exchange(githubToken: self.github, now: self.now) }
        }
        for seconds in [30.0, 86400.0] {
            let mock = CopilotSenderMock([try reply(["token": access, "expires_at": now.timeIntervalSince1970 + seconds])])
            let minted = try await api(mock).exchange(githubToken: github, now: now)
            XCTAssertEqual(minted.expiresAt, now.addingTimeInterval(seconds))
        }
    }

    func testExchangeRejectsUnapprovedReturnedAPIEndpoints() async throws {
        for endpoint in ["http://api.githubcopilot.com", "https://api.githubcopilot.com.evil.test",
                         "https://api.githubcopilot.com:443", "https://u@api.githubcopilot.com",
                         "https://api.githubcopilot.com/v1", "https://api.githubcopilot.com?x=y",
                         "https://api.githubcopilot.com/#fragment", "https://api.business.githubcopilot.com"] {
            let mock = CopilotSenderMock([try reply(["token": access, "expires_at": now.timeIntervalSince1970 + 600,
                                                   "endpoints": ["api": endpoint]])])
            await expectError(.invalidResponse) { try await self.api(mock).exchange(githubToken: self.github, now: self.now) }
        }
        for endpoints in [NSNull(), "https://api.githubcopilot.com", ["api": NSNull()], ["api": 1]] as [Any] {
            let mock = CopilotSenderMock([try reply(["token": access, "expires_at": now.timeIntervalSince1970 + 600,
                                                   "endpoints": endpoints])])
            await expectError(.invalidResponse) { try await self.api(mock).exchange(githubToken: self.github, now: self.now) }
        }
    }

    func testModelsUseInferenceBearerFingerprintAndUniqueIDs() async throws {
        let mock = CopilotSenderMock([try reply(["data": [["id": "model-b"], ["id": "model-a"], ["id": "model-b"]]]),
                                     try reply(["models": [["id": "model-c"]]]), try reply(["data": []])])
        let service = api(mock)
        let first = try await service.models(accessToken: access)
        let second = try await service.models(accessToken: access)
        let empty = try await service.models(accessToken: access)
        XCTAssertEqual(first, ["model-b", "model-a"])
        XCTAssertEqual(second, ["model-c"])
        XCTAssertTrue(empty.isEmpty, "No invented offline catalog")
        let calls = await mock.calls
        for call in calls {
            XCTAssertEqual(call.limit, 1024 * 1024)
            XCTAssertEqual(call.request.url?.absoluteString, "https://api.githubcopilot.com/models")
            XCTAssertEqual(call.request.httpMethod, "GET")
            XCTAssertEqual(call.request.value(forHTTPHeaderField: "Authorization"), "Bearer " + access)
            XCTAssertEqual(call.request.value(forHTTPHeaderField: "User-Agent"), "GitHubCopilotChat/0.68.0")
            XCTAssertEqual(call.request.value(forHTTPHeaderField: "Editor-Version"), "vscode/1.140.0")
            XCTAssertEqual(call.request.value(forHTTPHeaderField: "Editor-Plugin-Version"), "copilot-chat/0.68.0")
            XCTAssertEqual(call.request.value(forHTTPHeaderField: "Copilot-Integration-Id"), "vscode-chat")
            XCTAssertEqual(call.request.value(forHTTPHeaderField: "Openai-Intent"), "conversation-edits")
        }
    }

    func testModelsRejectMalformedCatalogAndEnforceUTF8Bounds() async throws {
        let badCatalogs: [[String: Any]] = [[:], ["data": "not-an-array"], ["data": [["name": "missing-id"]]],
            ["data": [["id": true]]], ["data": [["id": ""]]], ["data": [["id": " padded "]]],
            ["data": [["id": "bad\nmodel"]]], ["data": [["id": String(repeating: "m", count: 513)]]],
            ["data": [["id": String(repeating: "模", count: 171)]]],
            ["data": Array(repeating: ["id": "duplicate"], count: 1001)],
            ["data": NSNull(), "models": [["id": "do-not-mask-bad-data"]]]]
        for body in badCatalogs {
            let mock = CopilotSenderMock([try reply(body)])
            await expectError(.invalidResponse) { try await self.api(mock).models(accessToken: self.access) }
        }
        let boundary = String(repeating: "m", count: 512)
        let rows = (0..<999).map { ["id": "model-\($0)"] } + [["id": boundary]]
        let mock = CopilotSenderMock([try reply(["data": rows])])
        let models = try await api(mock).models(accessToken: access)
        XCTAssertEqual(models.count, 1000)
        XCTAssertEqual(models.last, boundary)
    }

    func testInjectedRepliesCannotBypassRedirectJSONOrBodyCaps() async throws {
        var invalid = [try reply(device(), status: 302), try reply(device(), status: 307),
                       try reply(device(), type: "text/html"), try reply(device(), type: ""),
                       try reply(["not": "an array root"], type: "text/json"), try reply([])]
        invalid.append(CopilotHTTPReply(status: 200, contentType: "application/json", body: Data("{broken".utf8)))
        invalid.append(try reply(device(["padding": String(repeating: "x", count: 128 * 1024)])))
        for fixture in invalid {
            let mock = CopilotSenderMock([fixture])
            await expectError(.invalidResponse) { try await self.api(mock).startDevice(now: self.now) }
            let calls = await mock.calls
            XCTAssertEqual(calls.count, 1, "No follow-up or redirect request")
        }
        let oversized = CopilotHTTPReply(status: 200, contentType: "application/json", body: Data(repeating: 32, count: 1024 * 1024 + 1))
        let mock = CopilotSenderMock([oversized])
        await expectError(.invalidResponse) { try await self.api(mock).models(accessToken: self.access) }
    }

    func testHTTPFailuresAreTypedWithoutEchoOrRetry() async throws {
        let cases: [(Int, CopilotAuthError)] = [(401, .invalidCredential), (403, .denied),
                                              (429, .rateLimited), (500, .unavailable), (503, .unavailable)]
        for (status, expected) in cases {
            let mock = CopilotSenderMock([try reply(["message": github + access], status: status)])
            await expectError(expected) { try await self.api(mock).exchange(githubToken: self.github, now: self.now) }
            let calls = await mock.calls
            XCTAssertEqual(calls.count, 1)
            XCTAssertFalse(expected.localizedDescription.contains(github))
            XCTAssertFalse(expected.localizedDescription.contains(access))
        }
        let mock = CopilotSenderMock([try reply(["access_token": github], status: 400)])
        await expectError(.denied) { try await self.api(mock).poll(deviceCode: "device-fixture") }
    }

    func testInvalidInputsNeverSendAndTransportCancellationPropagates() async throws {
        let mock = CopilotSenderMock([])
        let service = api(mock)
        await expectError(.invalidCredential) { try await service.poll(deviceCode: "bad\ncode") }
        await expectError(.invalidCredential) { try await service.identity(githubToken: "short") }
        await expectError(.invalidCredential) { try await service.exchange(githubToken: "bad\r\ntoken", now: self.now) }
        await expectError(.invalidCredential) { try await service.models(accessToken: "") }
        let calls = await mock.calls
        XCTAssertTrue(calls.isEmpty)
        for cancelled in [false, true] {
            let failure = CopilotFailureSenderMock()
            let service = CopilotAPI(send: { request, limit in
                try await failure.send(request, limit: limit, cancelled: cancelled)
            })
            do {
                _ = try await service.startDevice(now: now)
                XCTFail("Expected transport failure")
            } catch is CancellationError { XCTAssertTrue(cancelled) }
            catch {
                XCTAssertFalse(cancelled)
                XCTAssertEqual(error as? CopilotAuthError, .unavailable)
                XCTAssertFalse(String(describing: error).contains("fixture-sensitive-error"))
            }
            let count = await failure.count
            XCTAssertEqual(count, 1, "Transport failures never trigger implicit API retries")
        }
    }

    func testSensitiveDescriptionsAreRedactedIncludingAuthorizedPoll() throws {
        let flow = CopilotDeviceFlow(deviceCode: github, userCode: "ABCD-EFGH",
            verificationURL: try XCTUnwrap(URL(string: "https://github.com/login/device")),
            expiresAt: now, interval: 5)
        let token = CopilotAccess(token: access, expiresAt: now)
        let poll = CopilotOAuthPoll.authorized(github)
        let response = try reply(["secret": github + access])
        let descriptions = [String(describing: flow), String(reflecting: flow), String(describing: token),
            String(reflecting: token), String(describing: poll), String(reflecting: poll),
            String(describing: response), String(reflecting: response)]
        for description in descriptions {
            XCTAssertTrue(description.contains("redacted"))
            XCTAssertFalse(description.contains(github))
            XCTAssertFalse(description.contains(access))
            XCTAssertFalse(description.contains("ABCD-EFGH"))
        }
    }
}

private actor CopilotFailureSenderMock {
    private(set) var count = 0
    func send(_ request: URLRequest, limit: Int, cancelled: Bool) throws -> CopilotHTTPReply {
        count += 1
        if cancelled { throw CancellationError() }
        throw NSError(domain: "fixture-sensitive-error", code: 1,
                      userInfo: [NSLocalizedDescriptionKey: "fixture-sensitive-error"])
    }
}
