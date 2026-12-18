import Foundation

/// Missing service kind remains a generic API-Key provider.
enum ProviderServiceKind: String, Codable { case githubCopilot }

struct CopilotIdentity: Codable, Hashable {
    let id: String
    let login: String
    var isValid: Bool {
        !id.isEmpty && id.utf8.count <= 32 && id.utf8.allSatisfy { (48...57).contains($0) } &&
        !login.isEmpty && login.utf8.count <= 64 && login.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45
        }
    }
}

/// Stored only in Keychain (or password-encrypted backup), never public provider JSON.
struct CopilotCredential: Codable, CustomStringConvertible, CustomDebugStringConvertible {
    let version: Int
    let githubToken: String
    let identity: CopilotIdentity
    init(githubToken: String, identity: CopilotIdentity) {
        self.version = 1; self.githubToken = githubToken; self.identity = identity
    }
    var isValid: Bool { version == 1 && identity.isValid && Self.validToken(githubToken) }
    static func validToken(_ token: String) -> Bool {
        (16...4096).contains(token.utf8.count) && token.utf8.allSatisfy { (33...126).contains($0) }
    }
    func serialized() throws -> String {
        guard isValid else { throw CopilotAuthError.invalidCredential }
        let e = JSONEncoder(); e.outputFormatting = [.sortedKeys]
        return String(decoding: try e.encode(self), as: UTF8.self)
    }
    static func decode(_ value: String) -> CopilotCredential? {
        guard value.utf8.count <= 16_384, let data = value.data(using: .utf8),
              let credential = try? JSONDecoder().decode(Self.self, from: data), credential.isValid else { return nil }
        return credential
    }
    var description: String { "CopilotCredential(redacted)" }
    var debugDescription: String { description }
}

enum CopilotAuthError: String, Error, LocalizedError {
    case invalidResponse, invalidCredential, denied, expired, cancelled, unavailable, rateLimited, staleAccount, busy
    var errorDescription: String? {
        switch self {
        case .invalidResponse: return "授权服务响应无效，未保存凭据。"
        case .invalidCredential: return "Copilot 凭据不可用，请重新授权。"
        case .denied: return "授权被拒绝，或当前账号没有可用的 Copilot 权限。"
        case .expired: return "设备授权已过期，请重新开始。"
        case .cancelled: return "授权已取消。"
        case .unavailable: return "授权服务暂不可用；没有发送模型请求。"
        case .rateLimited: return "授权服务限流，请稍后重试。"
        case .staleAccount: return "账号配置已变化，迟到的授权结果未应用。"
        case .busy: return "已有授权检查正在进行。"
        }
    }
}

struct ProviderCredentialPolicy {
    static let copilotBase = "https://api.githubcopilot.com"

    /// Ordinary key fields never accept serialized objects/arrays (including malformed OAuth bundles).
    static func validAPIKey(_ secret: String) -> Bool {
        let firstMeaningful = secret.first { !$0.isWhitespace }
        return !secret.isEmpty && secret.utf8.count <= 16_384 &&
        secret.utf8.allSatisfy { (33...126).contains($0) } &&
        firstMeaningful != "{" && firstMeaningful != "["
    }

    static func valid(provider: Provider, account: ProviderAccount, secret: String?) -> Bool {
        guard provider.hasValidServiceConfiguration, let secret, !secret.isEmpty else { return false }
        if provider.serviceKind == .githubCopilot {
            guard let identity = account.copilotIdentity,
                  let credential = CopilotCredential.decode(secret) else { return false }
            return identity == credential.identity
        }
        return account.copilotIdentity == nil && validAPIKey(secret)
    }
}

/// Frozen when the login sheet is first created, not rebound when an observed store redraws it.
struct CopilotLoginTarget {
    let providerID: String?
    let replacing: ProviderAccount?

    func replacement(in provider: Provider, identity: CopilotIdentity) throws -> ProviderAccount? {
        guard provider.hasValidServiceConfiguration, provider.serviceKind == .githubCopilot,
              providerID == nil || providerID == provider.id else { throw CopilotAuthError.staleAccount }
        guard let replacing else { return nil }
        guard providerID != nil,
              let current = provider.accounts.first(where: { $0.id == replacing.id && $0.secretRef == replacing.secretRef }),
              current.copilotIdentity?.id == identity.id else { throw CopilotAuthError.staleAccount }
        return current // Preserve current enabled state, permissions and limits, never the stale form's values.
    }
}
