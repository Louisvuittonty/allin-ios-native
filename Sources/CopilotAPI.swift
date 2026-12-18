import Foundation
import CoreFoundation

struct CopilotHTTPReply: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let status: Int
    let contentType: String
    let body: Data
    var description: String { "CopilotHTTPReply(status: \(status), body: redacted)" }
    var debugDescription: String { description }
}

struct CopilotDeviceFlow: CustomStringConvertible, CustomDebugStringConvertible {
    let deviceCode: String
    let userCode: String
    let verificationURL: URL
    let expiresAt: Date
    let interval: TimeInterval
    var description: String { "CopilotDeviceFlow(redacted)" }
    var debugDescription: String { description }
}

enum CopilotOAuthPoll: CustomStringConvertible, CustomDebugStringConvertible {
    case pending, slowDown, authorized(String), denied, expired
    var description: String {
        switch self {
        case .pending: return "CopilotOAuthPoll.pending"
        case .slowDown: return "CopilotOAuthPoll.slowDown"
        case .authorized: return "CopilotOAuthPoll.authorized(redacted)"
        case .denied: return "CopilotOAuthPoll.denied"
        case .expired: return "CopilotOAuthPoll.expired"
        }
    }
    var debugDescription: String { description }
}

struct CopilotAccess: CustomStringConvertible, CustomDebugStringConvertible {
    let token: String
    let expiresAt: Date
    var description: String { "CopilotAccess(redacted)" }
    var debugDescription: String { description }
}

/// Reference Copilot client constants, not an OAuth application registered for AllInIOS.
/// This layer performs one request per operation: the caller owns polling, refresh and retry policy.
struct CopilotAPI {
    typealias Sender = (URLRequest, Int) async throws -> CopilotHTTPReply

    static let clientID = "Iv1.b507a08c87ecfe98"
    static let userAgent = "GitHubCopilotChat/0.68.0"
    static let editorVersion = "vscode/1.140.0"
    static let pluginVersion = "copilot-chat/0.68.0"
    static let integrationID = "vscode-chat"
    static let openAIIntent = "conversation-edits"
    static let inferenceBase = "https://api.githubcopilot.com"
    static let clientHeaders = [
        "User-Agent": userAgent, "Editor-Version": editorVersion,
        "Editor-Plugin-Version": pluginVersion, "Copilot-Integration-Id": integrationID,
        "Openai-Intent": openAIIntent
    ]
    private static let authLimit = 128 * 1024
    private static let modelsLimit = 1024 * 1024
    private static let verificationAddress = "https://github.com/login/device"
    private let send: Sender

    init(send: Sender? = nil) {
        self.send = send ?? { request, limit in
            try await Self.defaultSend(request, maximumBytes: limit)
        }
    }

    func startDevice(now: Date = Date()) async throws -> CopilotDeviceFlow {
        guard now.timeIntervalSince1970.isFinite else { throw CopilotAuthError.invalidResponse }
        let request = try Self.request("https://github.com/login/device/code", body: [
            "client_id": Self.clientID, "scope": "read:user"
        ])
        let reply = try await perform(request, limit: Self.authLimit)
        try Self.requireSuccess(reply.status)
        let object = try Self.object(reply)
        guard let code = object["device_code"] as? String, Self.validToken(code, maximum: 4096),
              let userCode = object["user_code"] as? String,
              !userCode.isEmpty, userCode.utf8.count <= 64,
              userCode.utf8.allSatisfy({ (33...126).contains($0) }),
              let address = object["verification_uri"] as? String,
              address == Self.verificationAddress, let url = URL(string: address) else {
            throw CopilotAuthError.invalidResponse
        }
        let lifetime = try Self.duration(object, key: "expires_in", fallback: 900, range: 1...1800)
        let interval = try Self.duration(object, key: "interval", fallback: 5, range: 5...60)
        return CopilotDeviceFlow(deviceCode: code, userCode: userCode, verificationURL: url,
                                 expiresAt: now.addingTimeInterval(lifetime), interval: interval)
    }

    func poll(deviceCode: String) async throws -> CopilotOAuthPoll {
        guard Self.validToken(deviceCode, maximum: 4096) else { throw CopilotAuthError.invalidCredential }
        let request = try Self.request("https://github.com/login/oauth/access_token", body: [
            "client_id": Self.clientID, "device_code": deviceCode,
            "grant_type": "urn:ietf:params:oauth:grant-type:device_code"
        ])
        let reply = try await perform(request, limit: Self.authLimit)
        // OAuth errors may be returned as HTTP 400; credentials are accepted only on 2xx.
        if !(200..<300).contains(reply.status) && reply.status != 400 { try Self.requireSuccess(reply.status) }
        let object = try Self.object(reply)
        if let rawError = object["error"] {
            guard let error = rawError as? String, !error.isEmpty, object["access_token"] == nil else {
                throw CopilotAuthError.invalidResponse
            }
            switch error {
            case "authorization_pending": return .pending
            case "slow_down": return .slowDown
            case "access_denied": return .denied
            case "expired_token": return .expired
            case "incorrect_device_code", "incorrect_client_credentials", "unsupported_grant_type", "device_flow_disabled":
                return .denied
            default: throw CopilotAuthError.unavailable
            }
        }
        try Self.requireSuccess(reply.status)
        guard let token = object["access_token"] as? String, CopilotCredential.validToken(token) else {
            throw CopilotAuthError.invalidResponse
        }
        if let rawType = object["token_type"] {
            guard let type = rawType as? String, type.lowercased() == "bearer" else { throw CopilotAuthError.invalidResponse }
        }
        return .authorized(token)
    }

    func identity(githubToken: String) async throws -> CopilotIdentity {
        try Self.validateGitHubToken(githubToken)
        let request = try Self.request("https://api.github.com/user", bearer: githubToken)
        let reply = try await perform(request, limit: Self.authLimit)
        try Self.requireSuccess(reply.status)
        let object = try Self.object(reply)
        guard let number = object["id"] as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID(),
              let login = object["login"] as? String else { throw CopilotAuthError.invalidResponse }
        let id = number.stringValue
        let identity = CopilotIdentity(id: id, login: login)
        guard identity.isValid, id.utf8.allSatisfy({ (48...57).contains($0) }),
              id.utf8.contains(where: { $0 != 48 }) else { throw CopilotAuthError.invalidResponse }
        return identity
    }

    func exchange(githubToken: String, now: Date = Date()) async throws -> CopilotAccess {
        try Self.validateGitHubToken(githubToken)
        guard now.timeIntervalSince1970.isFinite else { throw CopilotAuthError.invalidResponse }
        var request = try Self.request("https://api.github.com/copilot_internal/v2/token", bearer: githubToken)
        request.setValue(Self.editorVersion, forHTTPHeaderField: "Editor-Version")
        request.setValue(Self.pluginVersion, forHTTPHeaderField: "Editor-Plugin-Version")
        let reply = try await perform(request, limit: Self.authLimit)
        try Self.requireSuccess(reply.status)
        let object = try Self.object(reply)
        guard let token = object["token"] as? String, Self.validToken(token, maximum: 16_384),
              token != githubToken, let seconds = Self.integer(object["expires_at"]),
              seconds >= now.timeIntervalSince1970 + 30,
              seconds <= now.timeIntervalSince1970 + 24 * 60 * 60 else {
            throw CopilotAuthError.invalidResponse
        }
        if let rawEndpoints = object["endpoints"] {
            guard let endpoints = rawEndpoints as? [String: Any] else { throw CopilotAuthError.invalidResponse }
            if let rawAPI = endpoints["api"] {
                guard let api = rawAPI as? String,
                      api == Self.inferenceBase || api == Self.inferenceBase + "/" else {
                    throw CopilotAuthError.invalidResponse
                }
            }
        }
        return CopilotAccess(token: token, expiresAt: Date(timeIntervalSince1970: seconds))
    }

    func models(accessToken: String) async throws -> [String] {
        guard Self.validToken(accessToken, maximum: 16_384) else { throw CopilotAuthError.invalidCredential }
        var request = try Self.request(Self.inferenceBase + "/models", bearer: accessToken)
        for (name, value) in Self.clientHeaders { request.setValue(value, forHTTPHeaderField: name) }
        let reply = try await perform(request, limit: Self.modelsLimit)
        try Self.requireSuccess(reply.status)
        let object = try Self.object(reply)
        guard let rows = (object["data"] ?? object["models"]) as? [[String: Any]], rows.count <= 1000 else {
            throw CopilotAuthError.invalidResponse
        }
        var seen = Set<String>()
        var result: [String] = []
        for row in rows {
            guard let id = row["id"] as? String, !id.isEmpty, id.utf8.count <= 512,
                  id == id.trimmingCharacters(in: .whitespacesAndNewlines),
                  !id.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
                throw CopilotAuthError.invalidResponse
            }
            if seen.insert(id).inserted { result.append(id) }
        }
        return result
    }

    /// Optional user-triggered read-only allowance lookup; uses GitHub OAuth, never the inference token.
    func allowance(githubToken: String, observedAt: Date = Date()) async throws -> CopilotAllowance? {
        try Self.validateGitHubToken(githubToken)
        guard observedAt.timeIntervalSince1970.isFinite else { throw CopilotAuthError.invalidResponse }
        var request = try Self.request("https://api.github.com/copilot_internal/user")
        request.timeoutInterval = 10
        request.setValue("token \(githubToken)", forHTTPHeaderField: "Authorization")
        request.setValue(Self.editorVersion, forHTTPHeaderField: "Editor-Version")
        request.setValue(Self.pluginVersion, forHTTPHeaderField: "Editor-Plugin-Version")
        request.setValue(Self.integrationID, forHTTPHeaderField: "Copilot-Integration-Id")
        let reply = try await perform(request, limit: 256 * 1024)
        guard reply.status == 200 else {
            try Self.requireSuccess(reply.status)
            throw CopilotAuthError.invalidResponse
        }
        return CopilotAllowance.parse(try Self.object(reply), observedAt: observedAt)
    }

    private static func request(_ address: String, body: [String: String]? = nil,
                                bearer: String? = nil) throws -> URLRequest {
        guard let url = URL(string: address) else { throw CopilotAuthError.invalidResponse }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.httpMethod = body == nil ? "GET" : "POST"
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        if let bearer { request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization") }
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            do { request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys]) }
            catch { throw CopilotAuthError.invalidResponse }
        }
        return request
    }

    private func perform(_ request: URLRequest, limit: Int) async throws -> CopilotHTTPReply {
        do {
            try Task.checkCancellation()
            let reply = try await send(request, limit)
            try Task.checkCancellation()
            try Self.validateEnvelope(status: reply.status, contentType: reply.contentType)
            guard reply.body.count <= limit else { throw CopilotAuthError.invalidResponse }
            return reply
        } catch let cancellation as CancellationError { throw cancellation }
        catch let error as CopilotAuthError { throw error }
        catch let error as URLError where error.code == .cancelled { throw CancellationError() }
        catch { throw CopilotAuthError.unavailable }
    }

    private static func defaultSend(_ request: URLRequest, maximumBytes: Int) async throws -> CopilotHTTPReply {
        let transport = GatewayTransport()
        defer { transport.cancel() }
        let headers = try await transport.open(request)
        try validateEnvelope(status: headers.status, contentType: headers.contentType)
        var data = Data()
        while let chunk = try await transport.next() {
            try Task.checkCancellation()
            guard chunk.count <= maximumBytes - data.count else { throw CopilotAuthError.invalidResponse }
            data.append(chunk)
        }
        return CopilotHTTPReply(status: headers.status, contentType: headers.contentType, body: data)
    }

    private static func validateEnvelope(status: Int, contentType: String) throws {
        let type = contentType.components(separatedBy: ";")[0]
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let json = type == "application/json" || (type.hasPrefix("application/") && type.hasSuffix("+json"))
        guard (200...599).contains(status), !(300..<400).contains(status), json else {
            throw CopilotAuthError.invalidResponse
        }
    }

    private static func requireSuccess(_ status: Int) throws {
        guard !(200..<300).contains(status) else { return }
        switch status {
        case 401: throw CopilotAuthError.invalidCredential
        case 400, 403: throw CopilotAuthError.denied
        case 429: throw CopilotAuthError.rateLimited
        default: throw CopilotAuthError.unavailable
        }
    }

    private static func object(_ reply: CopilotHTTPReply) throws -> [String: Any] {
        do {
            guard let object = try JSONSerialization.jsonObject(with: reply.body) as? [String: Any] else {
                throw CopilotAuthError.invalidResponse
            }
            return object
        } catch { throw CopilotAuthError.invalidResponse }
    }

    private static func validToken(_ value: String, maximum: Int) -> Bool {
        !value.isEmpty && value.utf8.count <= maximum && value.utf8.allSatisfy { (33...126).contains($0) }
    }

    private static func validateGitHubToken(_ token: String) throws {
        guard CopilotCredential.validToken(token) else { throw CopilotAuthError.invalidCredential }
    }

    private static func integer(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let value = number.doubleValue
        return value.isFinite && value.rounded(.towardZero) == value ? value : nil
    }

    private static func duration(_ object: [String: Any], key: String, fallback: Int,
                                 range: ClosedRange<Int>) throws -> TimeInterval {
        guard let raw = object[key] else { return TimeInterval(fallback) }
        guard let value = integer(raw), value >= Double(range.lowerBound), value <= Double(range.upperBound) else {
            throw CopilotAuthError.invalidResponse
        }
        return value
    }
}
