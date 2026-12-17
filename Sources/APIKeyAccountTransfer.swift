import Foundation
import CoreFoundation

struct TransferredAPIKey: Identifiable, Hashable {
    let id: UUID
    let secret: String
    let label: String
    let enabled: Bool
    init(secret: String, label: String, enabled: Bool) {
        self.id = UUID(); self.secret = secret; self.label = label; self.enabled = enabled
    }
}

enum APIKeyAccountTransfer {
    static let maximumBytes = 4 * 1024 * 1024
    static let supportedProviderIDs: Set<String> = ["workbuddy-ai", "deepseek", "siliconflow", "openai", "anthropic", "openrouter", "tencent"]
    private static let sensitiveCredentialFields: Set<String> = [
        "token", "access", "accesstoken", "refresh", "refreshtoken", "jwt", "giftjwt", "apikey", "openaiapikey",
        "authkey", "password", "passwd", "secret", "clientsecret", "idtoken", "cookie", "authorization", "sessionid",
        "session", "sid", "credential", "accesskey", "privatekey", "deviceprivatekey", "devicerefresh", "keys"
    ]
    private struct LegacyRecord {
        let raw: Any
        let kind: String
    }

    static func providerID(for name: String) -> String? {
        guard let provider = canonicalProvider(name), supportedProviderIDs.contains(provider) else { return nil }
        return provider
    }

    private static func canonicalProvider(_ raw: String) -> String? {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let slot = value.firstIndex(of: "#") { value = String(value[..<slot]) }
        if value.hasPrefix("plugin:") { value.removeFirst("plugin:".count) }
        if value.hasPrefix("@magpie-community/") { value.removeFirst("@magpie-community/".count) }
        if value.hasPrefix("opencode-") { value.removeFirst("opencode-".count) }
        if value.hasSuffix("-auth") { value.removeLast("-auth".count) }
        value = value.replacingOccurrences(of: "_", with: "-")
        let aliases = [
            "open-ai": "openai", "open ai": "openai",
            "silicon-flow": "siliconflow", "silicon flow": "siliconflow",
            "open-router": "openrouter", "open router": "openrouter",
            "workbuddy ai": "workbuddy-ai",
            "tencent-hunyuan": "tencent", "tencent hunyuan": "tencent", "hunyuan": "tencent"
        ]
        return aliases[value] ?? value
    }

    static func parse(_ data: Data, expectedProviderID: String) throws -> [TransferredAPIKey] {
        guard data.count <= maximumBytes else { throw GatewayFailure(413, "账号文件超过 4 MiB 限制") }
        let input: Data
        if data.starts(with: [0xEF, 0xBB, 0xBF]) {
            input = Data(data.dropFirst(3))
        } else if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) {
            let encoding: String.Encoding = data.starts(with: [0xFF, 0xFE]) ? .utf16LittleEndian : .utf16BigEndian
            let body = Data(data.dropFirst(2))
            guard let text = String(data: body, encoding: encoding) else {
                throw GatewayFailure(422, "账号 JSON UTF-16 编码无效")
            }
            input = Data(text.utf8)
        } else {
            input = data
        }
        guard input.count <= maximumBytes else { throw GatewayFailure(413, "解码后的账号文件超过 4 MiB 限制") }
        guard input.range(of: Data("allin-secret-ref:".utf8)) == nil else {
            throw GatewayFailure(422, "文件包含脱敏凭据引用；请导出实际 API Key 后再迁移")
        }
        var scanner = GatewayJSONScanner(bytes: Array(input))
        try scanner.value(depth: 0)
        scanner.whitespace()
        guard scanner.index == input.count else { throw GatewayFailure(422, "账号 JSON 含重复字段、异常嵌套或尾随数据") }
        let jsonObject = try JSONSerialization.jsonObject(with: input)
        guard !containsUnsupportedAccountPolicyField(in: jsonObject) else {
            throw GatewayFailure(422, "文件含账户级模型、速率或并发限制；选择性 API Key 导入无法保留该策略。请使用完整加密备份。")
        }
        guard let root = jsonObject as? [String: Any] else {
            if let records = jsonObject as? [Any] {
                guard supportedProviderIDs.contains(expectedProviderID) else {
                    throw GatewayFailure(422, "所选供应商不支持 API Key 迁移")
                }
                return try parseLegacyRecords(records.map { LegacyRecord(raw: $0, kind: "accounts") }, providerID: expectedProviderID)
            }
            throw GatewayFailure(422, "账号 JSON 根节点必须是对象或旧版账号数组")
        }
        guard supportedProviderIDs.contains(expectedProviderID) else {
            throw GatewayFailure(422, "所选供应商不支持 API Key 迁移")
        }
        if root["format"] == nil {
            return try parseLegacy(root, expectedProviderID: expectedProviderID)
        }
        guard Set(root.keys).isSubset(of: ["format", "version", "exportedAt", "notice", "providers"]),
              (root["exportedAt"] == nil || root["exportedAt"] is String),
              (root["notice"] == nil || root["notice"] is String),
              root["format"] as? String == "all-in-accounts",
              let version = root["version"] as? NSNumber,
              CFGetTypeID(version) != CFBooleanGetTypeID(), version.doubleValue == 1,
              let providers = root["providers"] as? [[String: Any]], providers.count <= 128 else {
            throw GatewayFailure(422, "仅支持 All In 明文账号格式 v1，请选择正确供应商文件")
        }
        var matching: [[String: Any]] = []
        var totalRows = 0
        for provider in providers {
            guard Set(provider.keys).isSubset(of: ["id", "accounts", "keys", "displayName", "checkinRecords"]),
                  let id = provider["id"] as? String, id.utf8.count <= 256,
                  !id.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
                  (provider["accounts"] == nil || provider["accounts"] is [Any]),
                  (provider["keys"] == nil || provider["keys"] is [Any]),
                  (provider["displayName"] == nil || provider["displayName"] is String),
                  (provider["checkinRecords"] == nil || provider["checkinRecords"] is [String: Any]) else {
                throw GatewayFailure(422, "供应商条目包含无效字段或账号结构")
            }
            totalRows += (provider["accounts"] as? [Any])?.count ?? 0
            totalRows += (provider["keys"] as? [Any])?.count ?? 0
            guard totalRows <= 1024 else { throw GatewayFailure(413, "账号数量超过 1024 条限制") }
            guard canonicalProvider(id) == expectedProviderID else { continue }
            matching.append(provider)
        }
        guard matching.count == 1, let block = matching.first else {
            throw GatewayFailure(422, "文件不包含唯一的所选供应商账号分组")
        }
        let accountRows = block["accounts"] as? [Any] ?? []
        let keyRows = block["keys"] as? [Any] ?? []
        guard accountRows.count + keyRows.count <= 1024 else {
            throw GatewayFailure(413, "账号数量超过 1024 条限制")
        }
        var records = accountRows.map { LegacyRecord(raw: $0, kind: "accounts") }
        records.append(contentsOf: keyRows.map { LegacyRecord(raw: $0, kind: "keys") })
        return try parseLegacyRecords(records, providerID: expectedProviderID)
    }


    private static func containsUnsupportedAccountPolicyField(in value: Any) -> Bool {
        if let object = value as? [String: Any] {
            let fields: Set<String> = ["allowedModels", "allowed_models", "modelAllowlist", "model_allowlist"]
            return object.contains { key, child in
                let normalized = key.lowercased().filter { $0.isLetter }
                let looksLikeModelRestriction = normalized.contains("model") &&
                    ["allow", "restrict", "permission", "access", "scope"].contains { normalized.contains($0) }
                let looksLikeRateLimit = ["requestlimitperminute", "requestsperminutelimit",
                    "accountrequestlimitperminute", "accountrequestsperminute", "peraccountrequestlimit",
                    "peraccountrequestsperminute", "peraccountrpm", "accountrpm", "ratelimitperminute",
                    "perminutelimit", "rpmlimit", "rpm"].contains(normalized)
                let looksLikeConcurrencyLimit = ["maxconcurrentrequests", "accountmaxconcurrentrequests",
                    "accountconcurrencylimit", "peraccountconcurrency", "concurrentrequestlimit",
                    "maxinflightrequests", "maxinflightperaccount"].contains(normalized)
                return looksLikeModelRestriction || looksLikeRateLimit || looksLikeConcurrencyLimit || fields.contains(key) ||
                    containsUnsupportedAccountPolicyField(in: child)
            }
        }
        if let array = value as? [Any] {
            return array.contains { containsUnsupportedAccountPolicyField(in: $0) }
        }
        return false
    }

    private static func parseLegacy(_ root: [String: Any], expectedProviderID: String) throws -> [TransferredAPIKey] {
        var records: [LegacyRecord] = []
        var matchingBlocks = 0

        func append(_ values: [Any]?, provider: String?, recordKind: String) {
            guard let values, provider.flatMap(canonicalProvider) == expectedProviderID else { return }
            matchingBlocks += 1
            records.append(contentsOf: values.map { LegacyRecord(raw: $0, kind: recordKind) })
        }

        if let providers = root["providers"] as? [Any] {
            guard providers.count <= 128 else { throw GatewayFailure(413, "供应商分组超过限制") }
            for item in providers {
                guard let provider = item as? [String: Any] else { continue }
                let id = (provider["id"] as? String) ?? providerNameForRecord(provider)
                append(provider["accounts"] as? [Any], provider: id, recordKind: "accounts")
                append(provider["keys"] as? [Any], provider: id, recordKind: "keys")
            }
        } else if let plugins = root["plugins"] as? [String: Any] {
            for (name, value) in plugins {
                if let object = value as? [String: Any] {
                    if let accounts = object["accounts"] as? [Any] {
                        append(accounts, provider: name, recordKind: "accounts")
                    } else if object["accounts"] == nil && object["keys"] == nil {
                        append([object], provider: name, recordKind: "accounts")
                    }
                    append(object["keys"] as? [Any], provider: name, recordKind: "keys")
                } else if let list = value as? [Any] {
                    append(list, provider: name, recordKind: "accounts")
                }
            }
            let selected: [Any]
            if let logins = root["logins"] as? [Any] {
                guard logins.count <= 1024 else { throw GatewayFailure(413, "登录记录超过 1024 条限制") }
                selected = logins.filter { raw in
                    guard let object = raw as? [String: Any],
                          let name = providerNameForRecord(object) else { return false }
                    return canonicalProvider(name) == expectedProviderID
                }
            } else { selected = [] }
            append(selected, provider: expectedProviderID, recordKind: "accounts")
        } else if root["accounts"] is [Any] || root["keys"] is [Any] {
            let provider = providerNameForRecord(root) ?? expectedProviderID
            append(root["keys"] as? [Any], provider: provider, recordKind: "keys")
            append(root["accounts"] as? [Any], provider: provider, recordKind: "accounts")
        } else if let provider = providerNameForRecord(root),
                  root["key"] != nil || root["apiKey"] != nil || root["api_key"] != nil || root["token"] != nil || root["credentials"] != nil || root["auth"] != nil {
            append([root], provider: provider, recordKind: "accounts")
        } else if root["key"] != nil || root["apiKey"] != nil || root["api_key"] != nil || root["token"] != nil || root["credentials"] != nil || root["auth"] != nil || root["tokens"] != nil {
            append([root], provider: expectedProviderID, recordKind: "accounts")
        } else {
            // OpenCode-style auth maps use the provider name as the top-level key.
            for (name, value) in root {
                if let list = value as? [Any] {
                    append(list, provider: name, recordKind: "accounts")
                } else if let object = value as? [String: Any] {
                    if let accounts = object["accounts"] as? [Any] {
                        append(accounts, provider: name, recordKind: "accounts")
                    } else if object["accounts"] == nil && object["keys"] == nil {
                        append([object], provider: name, recordKind: "accounts")
                    }
                    append(object["keys"] as? [Any], provider: name, recordKind: "keys")
                }
            }
        }
        guard matchingBlocks > 0 else {
            throw GatewayFailure(422, "旧版文件中没有所选供应商的账号记录")
        }
        return try parseLegacyRecords(records, providerID: expectedProviderID)
    }

    private static func parseLegacyRecords(_ records: [LegacyRecord], providerID: String) throws -> [TransferredAPIKey] {
        guard records.count <= 1024 else { throw GatewayFailure(413, "账号数量超过 1024 条限制") }
        var result: [TransferredAPIKey] = []
        let apiModes: Set<String> = ["api", "apikey", "api-key"]
        let sessionFields = ["access", "accessToken", "access_token", "refresh", "refresh_token", "refreshToken", "cookie", "bizToken", "deviceToken", "device_token", "deviceRefresh", "deviceRefreshToken", "devicePrivateKey", "session", "sessionToken", "session_token", "jwt", "idToken", "id_token"]

        for entry in records {
            if entry.kind == "keys", let secret = entry.raw as? String {
                result.append(try makeTransferredKey(secret: secret, label: "API Key \(result.count + 1)", enabled: true))
                continue
            }
            guard var object = entry.raw as? [String: Any] else {
                throw GatewayFailure(422, "旧版账号记录必须是对象；仅 keys 列表可包含字符串")
            }
            if object.keys.contains(where: { ["allowedModels", "allowed_models", "modelAllowlist", "model_allowlist"].contains($0) }) {
                throw GatewayFailure(422, "文件含账户级模型限制；选择性 API Key 导入无法保留该权限。请使用完整加密备份。")
            }
            if let ownProvider = providerNameForRecord(object), canonicalProvider(ownProvider) != providerID { continue }

            for container in ["credentials", "auth", "tokens"] {
                guard let nested = object[container] as? [String: Any] else { continue }
                for (field, value) in nested {
                    if let existing = object[field] {
                        guard let oldString = existing as? String, let newString = value as? String, oldString == newString else {
                            throw GatewayFailure(422, "旧版账号的嵌套凭据存在冲突")
                        }
                    } else {
                        object[field] = value
                    }
                }
            }
            let identities = providerIdentities(in: object)
            guard identities.allSatisfy({ canonicalProvider($0) == providerID }) else {
                throw GatewayFailure(422, "旧版账号供应商标识相互冲突或与所选供应商不符")
            }

            let type: String
            if let raw = object["type"] {
                guard let string = raw as? String else { throw GatewayFailure(422, "账号类型必须是字符串") }
                type = string.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().replacingOccurrences(of: "_", with: "-")
            } else { type = "" }
            let authRaw = object["authMode"] ?? object["auth_mode"]
            let authMode: String
            if let raw = authRaw {
                guard let string = raw as? String else { throw GatewayFailure(422, "认证类型必须是字符串") }
                authMode = string.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().replacingOccurrences(of: "_", with: "-")
            } else { authMode = "" }
            guard type != "oauth", type != "success", authMode != "oauth", !authMode.contains("chatgpt") else {
                throw GatewayFailure(422, "所选账号包含 OAuth 会话；iOS 仅导入明确的 API Key")
            }
            for field in sessionFields {
                guard let raw = object[field] else { continue }
                guard let value = raw as? String else { throw GatewayFailure(422, "旧版账号会话凭据字段类型无效") }
                if !value.isEmpty {
                    throw GatewayFailure(422, "所选账号包含 OAuth、Cookie 或设备会话；iOS 仅导入明确的 API Key")
                }
            }
            if let raw = object["token"] {
                guard let token = raw as? String else { throw GatewayFailure(422, "Token 字段必须是字符串") }
                if !token.isEmpty && (entry.kind == "keys" || (!apiModes.contains(type) && !apiModes.contains(authMode))) {
                    throw GatewayFailure(422, "未标明为 API Key 的 token 可能是会话凭据，已拒绝导入")
                }
            }
            if !type.isEmpty && !apiModes.contains(type) {
                throw GatewayFailure(422, "旧版账号类型不是 API Key")
            }
            if !authMode.isEmpty && !apiModes.contains(authMode) {
                throw GatewayFailure(422, "旧版账号认证模式不是 API Key")
            }

            var candidates: [String] = []
            for field in ["key", "apiKey", "api_key", "OPENAI_API_KEY"] {
                if let raw = object[field] {
                    guard let value = raw as? String else { throw GatewayFailure(422, "API Key 字段必须是字符串") }
                    candidates.append(value)
                }
            }
            if entry.kind != "keys", apiModes.contains(type) || apiModes.contains(authMode),
               let raw = object["token"] {
                guard let token = raw as? String else { throw GatewayFailure(422, "API Token 字段必须是字符串") }
                candidates.append(token)
            }
            guard let secret = candidates.first, candidates.allSatisfy({ $0 == secret }) else {
                throw GatewayFailure(422, "旧版账号不是唯一且明确的 API Key")
            }

            let labelRaw = object["label"] as? String ?? object["name"] as? String ?? "API Key \(result.count + 1)"
            var enabled = true
            if let raw = object["enabled"] {
                guard let number = raw as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
                    throw GatewayFailure(422, "旧版账号的 enabled 标志必须是布尔值")
                }
                enabled = number.boolValue
            }
            if let raw = object["off"] {
                guard let number = raw as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
                    throw GatewayFailure(422, "旧版账号的 off 标志必须是布尔值")
                }
                enabled = !number.boolValue
            }
            result.append(try makeTransferredKey(secret: secret, label: labelRaw, enabled: enabled,
                                                 additionalCredentials: credentialValues(in: object)))
        }
        guard !result.isEmpty else { throw GatewayFailure(422, "旧版文件没有可导入的 API Key") }
        return result
    }

    private static func providerNameForRecord(_ object: [String: Any]) -> String? {
        for field in ["providerId", "provider", "agent"] {
            if let value = object[field] as? String, !value.isEmpty { return value }
        }
        return nil
    }

    private static func providerIdentities(in object: [String: Any]) -> [String] {
        let fields = ["providerId", "provider", "agent"]
        var names = fields.compactMap { key -> String? in
            guard let value = object[key] as? String, !value.isEmpty else { return nil }
            return value
        }
        for container in ["credentials", "auth", "tokens"] {
            guard let nested = object[container] as? [String: Any] else { continue }
            names.append(contentsOf: fields.compactMap { key -> String? in
                guard let value = nested[key] as? String, !value.isEmpty else { return nil }
                return value
            })
        }
        return names
    }

    private static func credentialValues(in value: Any) -> [String] {
        if let object = value as? [String: Any] {
            var secrets: [String] = []
            for (field, raw) in object {
                let name = field.lowercased().replacingOccurrences(of: "_", with: "").replacingOccurrences(of: "-", with: "")
                let sensitive = name.hasSuffix("token") || name.hasSuffix("secret") || sensitiveCredentialFields.contains(name)
                if sensitive {
                    secrets.append(contentsOf: stringValues(in: raw))
                } else {
                    secrets.append(contentsOf: credentialValues(in: raw))
                }
            }
            return secrets
        }
        guard let array = value as? [Any] else { return [] }
        return array.flatMap { credentialValues(in: $0) }
    }

    private static func stringValues(in value: Any) -> [String] {
        if let text = value as? String { return text.isEmpty ? [] : [text] }
        if let array = value as? [Any] { return array.flatMap { stringValues(in: $0) } }
        if let object = value as? [String: Any] { return object.values.flatMap { stringValues(in: $0) } }
        return []
    }

    private static func redactingCredential(in text: String, secret: String) -> String {
        var safe = text.replacingOccurrences(of: secret, with: "[已隐藏凭据]")
        let keyPrefix = String(secret.prefix(8))
        if secret.count >= 8 && safe.contains(keyPrefix) {
            safe = "[已隐藏凭据]"
        }
        return safe
    }

    private static func redactedLabel(_ label: String, credentials: [String]) -> String {
        let meaningful = credentials.filter { $0.count >= 4 }
        var safe = label
        for credential in meaningful {
            safe = redactingCredential(in: safe, secret: credential)
            if safe == "[已隐藏凭据]" { break }
        }
        return String(safe.prefix(80))
    }

    private static func makeTransferredKey(secret: String, label: String, enabled: Bool,
                                           additionalCredentials: [String] = []) throws -> TransferredAPIKey {
        guard !secret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              secret.utf8.count <= 16_384,
              secret.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw GatewayFailure(422, "文件包含空白、过长或带非法字符的 API Key")
        }
        guard label.utf8.count <= 256,
              !label.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw GatewayFailure(422, "文件包含无效账户名称")
        }
        return TransferredAPIKey(secret: secret,
                                 label: redactedLabel(label, credentials: [secret] + additionalCredentials),
                                 enabled: enabled)
    }

    static func validateImportCompatibility(existingAllowlists: [[String]?], requestLimits: [Int?] = [],
                                             concurrencyLimits: [Int?] = []) throws {
        guard !existingAllowlists.contains(where: { $0 != nil }) && !requestLimits.contains(where: { $0 != nil }) &&
                !concurrencyLimits.contains(where: { $0 != nil }) else {
            throw GatewayFailure(409, "当前供应商已有账户级模型、速率或并发限制；普通 API Key 导入不能继承该策略。请在账户设置中创建密钥并明确配置。")
        }
    }

    static func validatePlainExport(allowlists: [[String]?], requestLimits: [Int?] = [],
                                    concurrencyLimits: [Int?] = []) throws {
        guard !allowlists.contains(where: { $0 != nil }) && !requestLimits.contains(where: { $0 != nil }) &&
                !concurrencyLimits.contains(where: { $0 != nil }) else {
            throw GatewayFailure(409, "账户含模型、每分钟速率或并发限制；Android 兼容 API Key JSON 无法保留该权限，请使用加密完整备份导出。")
        }
    }

    static func export(providerID: String, providerName: String, keys: [(String, String, Bool)]) throws -> Data {
        guard supportedProviderIDs.contains(providerID), !providerName.isEmpty,
              providerName.utf8.count <= 512,
              !providerName.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              !keys.isEmpty, keys.count <= 1024 else {
            throw GatewayFailure(422, "所选供应商不支持此格式，或 API Key 数量无效")
        }
        let rows: [[String: Any]] = try keys.map { label, secret, enabled in
            guard !secret.isEmpty, secret.utf8.count <= 16_384,
                  !label.isEmpty, label.utf8.count <= 256,
                  !label.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
                  secret.utf8.allSatisfy({ (33...126).contains($0) }) else { throw GatewayFailure(422, "账户名称或密钥无效") }
            return ["key": secret, "label": redactedLabel(label, credentials: keys.map { $0.1 }), "enabled": enabled]
        }
        let safeProviderName = keys.reduce(providerName) { current, key in
            redactingCredential(in: current, secret: key.1)
        }
        let formatter = ISO8601DateFormatter()
        let root: [String: Any] = [
            "format": "all-in-accounts", "version": 1,
            "exportedAt": formatter.string(from: Date()),
            "notice": "Contains plaintext API credentials. Store only in a trusted location.",
            "providers": [["id": providerID, "accounts": [], "keys": rows, "displayName": safeProviderName]]
        ]
        let data = try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys, .prettyPrinted])
        guard data.count <= maximumBytes else { throw GatewayFailure(413, "导出文件超过 4 MiB 限制") }
        return data
    }
}
