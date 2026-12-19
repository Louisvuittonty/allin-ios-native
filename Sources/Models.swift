import Foundation

struct GatewayConfig: Codable {
    var port: Int = 3425
    // Fresh installs must require an explicit user action before opening a listener.
    var enabled: Bool = false
    var maxRequestBytes: Int = 8 * 1024 * 1024
    var timeoutSeconds: Int = 120
    var requestsPerMinute: Int = 0
    var maxConcurrentRequests: Int = 16
    var allowBareModelNames: Bool = false
    var maxContextTokens: Int = 0
    var reserveOutputTokens: Int = 4096
    var maxOutputTokens: Int = 0
    var keepRecentMessages: Int = 12
    var sessionAffinityEnabled: Bool = false
    var systemPrompt: SystemPromptPolicy? = nil
    var parameterOverrides: ParameterOverridePolicy? = nil
    var wordGuard: WordGuardPolicy? = nil
    /// nil preserves the pre-policy direct connection behavior.
    var networkPolicy: GatewayNetworkPolicy? = nil

    private enum CodingKeys: String, CodingKey {
        case port, enabled, maxRequestBytes, timeoutSeconds, requestsPerMinute, maxConcurrentRequests
        case allowBareModelNames, maxContextTokens, reserveOutputTokens, maxOutputTokens, keepRecentMessages
        case sessionAffinityEnabled, systemPrompt, parameterOverrides, wordGuard, networkPolicy
    }
    init() {}
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        port = min(65535, max(1024, try values.decodeIfPresent(Int.self, forKey: .port) ?? 3425))
        enabled = try values.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        maxRequestBytes = min(128 * 1024 * 1024, max(1024 * 1024, try values.decodeIfPresent(Int.self, forKey: .maxRequestBytes) ?? 8 * 1024 * 1024))
        timeoutSeconds = min(600, max(5, try values.decodeIfPresent(Int.self, forKey: .timeoutSeconds) ?? 120))
        requestsPerMinute = min(100_000, max(0, try values.decodeIfPresent(Int.self, forKey: .requestsPerMinute) ?? 0))
        maxConcurrentRequests = min(256, max(1, try values.decodeIfPresent(Int.self, forKey: .maxConcurrentRequests) ?? 16))
        allowBareModelNames = try values.decodeIfPresent(Bool.self, forKey: .allowBareModelNames) ?? false
        maxContextTokens = min(2_000_000, max(0, try values.decodeIfPresent(Int.self, forKey: .maxContextTokens) ?? 0))
        reserveOutputTokens = min(200_000, max(0, try values.decodeIfPresent(Int.self, forKey: .reserveOutputTokens) ?? 4096))
        maxOutputTokens = min(2_000_000, max(0, try values.decodeIfPresent(Int.self, forKey: .maxOutputTokens) ?? 0))
        keepRecentMessages = min(500, max(0, try values.decodeIfPresent(Int.self, forKey: .keepRecentMessages) ?? 12))
        sessionAffinityEnabled = try values.decodeIfPresent(Bool.self, forKey: .sessionAffinityEnabled) ?? false
        systemPrompt = try values.decodeIfPresent(SystemPromptPolicy.self, forKey: .systemPrompt)
        if let systemPrompt, !systemPrompt.isValid {
            throw DecodingError.dataCorruptedError(forKey: .systemPrompt, in: values, debugDescription: "Invalid system prompt middleware configuration")
        }
        parameterOverrides = try values.decodeIfPresent(ParameterOverridePolicy.self, forKey: .parameterOverrides)
        if let parameterOverrides, !parameterOverrides.isValid {
            throw DecodingError.dataCorruptedError(forKey: .parameterOverrides, in: values, debugDescription: "Invalid parameter override configuration")
        }
        wordGuard = try values.decodeIfPresent(WordGuardPolicy.self, forKey: .wordGuard)
        if let wordGuard, !wordGuard.isValid {
            throw DecodingError.dataCorruptedError(forKey: .wordGuard, in: values, debugDescription: "Invalid word guard configuration")
        }
        networkPolicy = try values.decodeIfPresent(GatewayNetworkPolicy.self, forKey: .networkPolicy)
        if let networkPolicy, !networkPolicy.isValid {
            throw DecodingError.dataCorruptedError(forKey: .networkPolicy, in: values, debugDescription: "Invalid network policy configuration")
        }
        if maxContextTokens > 0 {
            let ceiling = maxContextTokens - 1
            reserveOutputTokens = min(reserveOutputTokens, ceiling)
            maxOutputTokens = min(maxOutputTokens, ceiling)
        }
    }
}

enum ProviderProtocol: String, Codable, CaseIterable, Identifiable {
    case openAI = "OpenAI-compatible"
    case responses = "OpenAI Responses"
    case anthropic = "Anthropic Messages"
    var id: String { rawValue }
}

struct ProviderAccount: Codable, Identifiable, Hashable {
    var id: String = UUID().uuidString
    var name: String = "Account 1"
    var enabled: Bool = true
    var weight: Int = 1
    var secretRef: String = UUID().uuidString
    /// `nil` preserves legacy behavior: this key can serve every enabled model.
    /// A present list is an exact allowlist; an empty list grants no inference models.
    var allowedModels: [String]? = nil
    var requestLimitPerMinute: Int? = nil
    /// `nil` preserves legacy behavior: no per-credential in-flight cap.
    var maxConcurrentRequests: Int? = nil
    var requestCount: Int = 0
    var failureCount: Int = 0
    var coolDownUntil: Date? = nil
    /// Non-secret verified GitHub identity; the corresponding OAuth credential lives only in Keychain.
    var copilotIdentity: CopilotIdentity? = nil

    mutating func recordAttempt(status: Int, credentialRef: String, at date: Date) {
        guard secretRef == credentialRef else { return }
        requestCount = Self.saturatedIncrement(requestCount)
        failureCount = min(requestCount, max(0, failureCount))
        guard !(200..<300).contains(status) else { return }
        failureCount = min(requestCount, Self.saturatedIncrement(failureCount))
        let cooldown: TimeInterval
        switch status {
        case 401, 403: cooldown = 5 * 60
        case 429: cooldown = 60
        default: return
        }
        let proposed = date.addingTimeInterval(cooldown)
        if coolDownUntil.map({ $0 < proposed }) ?? true { coolDownUntil = proposed }
    }

    private static func saturatedIncrement(_ value: Int) -> Int {
        value == Int.max ? Int.max : max(0, value) + 1
    }

    func allows(model: String) -> Bool {
        guard hasValidModelAllowlist else { return false }
        return allowedModels.map { $0.contains(model) } ?? true
    }

    var hasValidRateLimit: Bool {
        requestLimitPerMinute.map { (1...10_000).contains($0) } ?? true
    }

    var hasValidConcurrencyLimit: Bool {
        maxConcurrentRequests.map { (1...32).contains($0) } ?? true
    }

    var hasValidRuntimeStats: Bool {
        requestCount >= 0 && failureCount >= 0 && failureCount <= requestCount
    }

    var hasValidModelAllowlist: Bool {
        guard let allowedModels else { return true }
        return allowedModels.count <= 1000 && Set(allowedModels).count == allowedModels.count &&
            allowedModels.allSatisfy { !$0.isEmpty && $0.utf8.count <= 512 &&
                !$0.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) }
    }
}

enum AccountRoutingStrategy: String, Codable, CaseIterable, Identifiable {
    case rotate = "轮换"
    case usage = "用量均衡"
    case pace = "本地节奏"

    var id: String { rawValue }
    var explanation: String {
        switch self {
        case .rotate: return "保持现有权重轮换；不读取供应商额度。"
        case .usage: return "优先选择近 24 小时已观测 Token 较少的账户；未知用量不当作 0。"
        case .pace: return "优先选择本机在途请求较少、近期已观测用量较低的账户；没有供应商额度时不作额度推断。"
        }
    }
}

struct Provider: Codable, Identifiable, Hashable {
    var id: String = UUID().uuidString.lowercased()
    var name: String
    var endpoint: String
    var protocolKind: ProviderProtocol = .openAI
    var models: [String] = []
    var enabled: Bool = true
    var accounts: [ProviderAccount] = []
    /// `nil` preserves legacy weighted rotation for old configurations.
    var accountRouting: AccountRoutingStrategy? = nil
    /// Public alias → exact upstream model ID. Legacy providers decode with no aliases.
    var modelAliases: [String: String]? = nil
    var defaultHeaders: [String: String] = [:]
    var serviceKind: ProviderServiceKind? = nil

    var hasValidServiceConfiguration: Bool {
        if serviceKind == .githubCopilot {
            return endpoint == ProviderCredentialPolicy.copilotBase && protocolKind == .openAI && defaultHeaders.isEmpty &&
                accounts.allSatisfy { $0.copilotIdentity?.isValid == true }
        }
        return accounts.allSatisfy { $0.copilotIdentity == nil }
    }

    func upstreamModel(for requestedName: String) -> String? {
        if modelAliases != nil && !hasValidModelAliases {
            return models.contains(requestedName) ? requestedName : nil
        }
        if let alias = modelAliases?[requestedName] {
            guard alias != requestedName, models.contains(alias) else { return nil }
            return alias
        }
        return models.contains(requestedName) ? requestedName : nil
    }

    var hasValidModelAliases: Bool {
        guard let modelAliases else { return true }
        return modelAliases.count <= 128 && modelAliases.allSatisfy { alias, upstream in
            !alias.isEmpty && alias == alias.trimmingCharacters(in: .whitespacesAndNewlines) &&
            alias.utf8.count <= 320 && !alias.contains("/") &&
            !alias.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) &&
            !upstream.isEmpty && upstream.utf8.count <= 512 &&
            !upstream.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) &&
            !models.contains(alias) && models.contains(upstream)
        }
    }
}

enum RouteStrategy: String, Codable, CaseIterable, Identifiable {
    case failover = "顺序主备"
    case roundRobin = "轮询均摊"
    case leastLoad = "低负载优先"
    case manual = "手动指定"
    var id: String { rawValue }
}

struct RouteMember: Codable, Identifiable, Hashable {
    var id: String = UUID().uuidString
    var providerID: String
    var model: String
    var enabled: Bool = true
}

struct RouteGroup: Codable, Identifiable, Hashable {
    var id: String = UUID().uuidString.lowercased()
    var name: String
    var enabled: Bool = true
    var strategy: RouteStrategy = .failover
    var members: [RouteMember] = []
}

struct PrivacySettings: Codable {
    var enabled: Bool = true
    var maskKeys: Bool = true
    var maskEmails: Bool = true
    var maskPhones: Bool = true
    var maskNationalIDs: Bool = false
    var maskBankCards: Bool = false
    var maskLandlines: Bool = false
    var customPatterns: [String] = []

    private enum CodingKeys: String, CodingKey {
        case enabled, maskKeys, maskEmails, maskPhones, maskNationalIDs, maskBankCards, maskLandlines, customPatterns
    }
    init() {}
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try values.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        maskKeys = try values.decodeIfPresent(Bool.self, forKey: .maskKeys) ?? true
        maskEmails = try values.decodeIfPresent(Bool.self, forKey: .maskEmails) ?? true
        maskPhones = try values.decodeIfPresent(Bool.self, forKey: .maskPhones) ?? true
        maskNationalIDs = try values.decodeIfPresent(Bool.self, forKey: .maskNationalIDs) ?? false
        maskBankCards = try values.decodeIfPresent(Bool.self, forKey: .maskBankCards) ?? false
        maskLandlines = try values.decodeIfPresent(Bool.self, forKey: .maskLandlines) ?? false
        customPatterns = try values.decodeIfPresent([String].self, forKey: .customPatterns) ?? []
    }
}

enum UsageExecutionState: String, Codable {
    /// A response was observed from the selected upstream; this does not imply provider billing.
    case responseObserved
    /// Dispatch began, but the gateway cannot safely determine the final upstream outcome.
    case unknownAfterDispatch

    var displayName: String {
        switch self {
        case .responseObserved: return "已收到上游响应"
        case .unknownAfterDispatch: return "已派发，结局未知"
        }
    }
}

enum UsageResponsePhase: String, Codable {
    case headersObserved
    case responseCompleted
    case unknown

    var displayName: String {
        switch self {
        case .headersObserved: return "已收到响应头"
        case .responseCompleted: return "响应已完成"
        case .unknown: return "阶段未知"
        }
    }
}

enum UsageResponseTerminal: String, Codable {
    case completed
    case incomplete
    case failed

    var displayName: String {
        switch self {
        case .completed: return "已完成"
        case .incomplete: return "未完成"
        case .failed: return "失败"
        }
    }
}

enum UsageFailureKind: String, Codable {
    case authorization
    case rateLimit
    case upstreamRejected
    case upstreamServerError
    case transportOrProtocol
    case cancelled

    var displayName: String {
        switch self {
        case .authorization: return "认证拒绝"
        case .rateLimit: return "上游限流"
        case .upstreamRejected: return "上游拒绝"
        case .upstreamServerError: return "上游服务器错误"
        case .transportOrProtocol: return "传输或协议异常"
        case .cancelled: return "请求已取消"
        }
    }

    static func classifyHTTPStatus(_ status: Int) -> UsageFailureKind {
        if status == 401 || status == 403 { return .authorization }
        if status == 429 { return .rateLimit }
        if (500...599).contains(status) { return .upstreamServerError }
        return .upstreamRejected
    }
}

struct UsageRecord: Codable, Identifiable {
    var id: String = UUID().uuidString
    var time: Date = Date()
    var model: String
    var provider: String
    var statusCode: Int
    var inputTokens: Int = 0
    var outputTokens: Int = 0
    var durationMs: Int = 0
    var note: String = ""
    var attemptNumber: Int? = nil
    var providerID: String? = nil
    var accountID: String? = nil
    var accountCredentialRef: String? = nil
    var tokenUsageObserved: Bool? = nil
    /// Protocol transport completeness only; not a claim that generation succeeded.
    var streamCompleted: Bool? = nil
    var timeToFirstByteMs: Int? = nil
    /// Safe, bounded facts only; no payload, provider error text, or identity data.
    var executionState: UsageExecutionState? = nil
    var responsePhase: UsageResponsePhase? = nil
    var failureKind: UsageFailureKind? = nil
    /// An application fact only; never the configured prompt text. Nil denotes legacy records.
    var systemPromptApplied: Bool? = nil
    var parameterOverrideApplied: Bool? = nil
    var wordGuardApplied: Bool? = nil
    /// Responses API generation terminal; nil preserves legacy/non-Responses records.
    var responseTerminal: UsageResponseTerminal? = nil
    var hasValidDiagnosticFacts: Bool {
        if let responseTerminal {
            // Terminals are currently recorded only for fully transported Responses SSE.
            guard executionState == .responseObserved,
                  responsePhase == .responseCompleted,
                  (200..<300).contains(statusCode), streamCompleted == true else { return false }
            switch responseTerminal {
            case .completed, .incomplete:
                return failureKind == nil
            case .failed:
                // HTTP 2xx only describes the SSE transport; Responses terminal owns outcome.
                return failureKind == .upstreamServerError
            }
        }
        // Preserve the legacy/non-terminal diagnostic constraints unchanged.
        switch (executionState, responsePhase, failureKind) {
        case (nil, nil, nil):
            return true // legacy usage rows
        case (.some(.responseObserved), .some(.headersObserved), .some(let failure)):
            return !(200..<300).contains(statusCode) && failure == UsageFailureKind.classifyHTTPStatus(statusCode)
        case (.some(.responseObserved), .some(.responseCompleted), nil):
            return (200..<300).contains(statusCode)
        case (.some(.unknownAfterDispatch), .some(.unknown), .some(.transportOrProtocol)),
             (.some(.unknownAfterDispatch), .some(.unknown), .some(.cancelled)):
            return true
        default:
            return false
        }
    }

    static func saturatedAdd(_ lhs: Int, _ rhs: Int) -> Int {
        let (sum, overflow) = lhs.addingReportingOverflow(rhs)
        return overflow ? Int.max : sum
    }
    var safeTokenTotal: Int {
        Self.saturatedAdd(max(0, inputTokens), max(0, outputTokens))
    }

    var ledgerSafe: UsageRecord {
        var copy = self
        copy.accountCredentialRef = nil
        return copy
    }
}

struct PersistentState: Codable {
    var gateway = GatewayConfig()
    var providers: [Provider] = []
    var groups: [RouteGroup] = []
    var privacy = PrivacySettings()
    var usage: [UsageRecord] = []
    var logLines: [String] = []

    mutating func appendUsage(_ record: UsageRecord) {
        if let providerID = record.providerID, let accountID = record.accountID,
           let credentialRef = record.accountCredentialRef,
           let providerIndex = providers.firstIndex(where: { $0.id == providerID }),
           let accountIndex = providers[providerIndex].accounts.firstIndex(where: {
               $0.id == accountID && $0.secretRef == credentialRef
           }) {
            // A known Responses `failed` terminal is a semantic upstream failure despite HTTP 2xx.
            // Keep record.statusCode untouched; synthesize 502 only for account-health aggregation.
            let healthStatus = record.responseTerminal == .failed ? 502 : record.statusCode
            providers[providerIndex].accounts[accountIndex].recordAttempt(
                status: healthStatus, credentialRef: credentialRef, at: record.time)
        }
        usage.append(record.ledgerSafe)
        if usage.count > 20_000 { usage.removeFirst(usage.count - 20_000) }
    }
}

enum BuiltInProvider: String, CaseIterable, Identifiable {
    case workbuddy = "WorkBuddy AI"
    case deepseek = "DeepSeek"
    case siliconFlow = "SiliconFlow"
    case openAI = "OpenAI"
    case anthropic = "Anthropic"
    case openRouter = "OpenRouter"
    case hunyuan = "Tencent Hunyuan"
    case minimax = "MiniMax"
    var id: String { rawValue }
    var endpoint: String {
        switch self {
        case .workbuddy: return "https://www.workbuddy.ai/v2"
        case .deepseek: return "https://api.deepseek.com/v1"
        case .siliconFlow: return "https://api.siliconflow.cn/v1"
        case .openAI: return "https://api.openai.com/v1"
        case .anthropic: return "https://api.anthropic.com/v1"
        case .openRouter: return "https://openrouter.ai/api/v1"
        case .hunyuan: return "https://api.hunyuan.cloud.tencent.com/v1"
        case .minimax: return "https://api.minimaxi.com/v1"
        }
    }
    var protocolKind: ProviderProtocol { self == .anthropic ? .anthropic : .openAI }
}

enum LocalPaths {
    static var support: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AllIn", isDirectory: true)
    }
    static var state: URL { support.appendingPathComponent("state.json") }
    static var restoreJournal: URL { support.appendingPathComponent("restore-transaction.json") }
    static func restoreStateBackup(_ id: String) -> URL { support.appendingPathComponent("restore-state-\(id).bak") }
}