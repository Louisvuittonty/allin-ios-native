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

    static func providerID(for name: String) -> String? {
        let normalized = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            .replacingOccurrences(of: "_", with: "-")
        let aliases: [String: String] = [
            "workbuddy ai": "workbuddy-ai", "workbuddy-ai": "workbuddy-ai",
            "deepseek": "deepseek", "siliconflow": "siliconflow", "silicon flow": "siliconflow",
            "openai": "openai", "open ai": "openai", "anthropic": "anthropic",
            "openrouter": "openrouter", "open router": "openrouter",
            "tencent": "tencent", "tencent hunyuan": "tencent", "hunyuan": "tencent"
        ]
        guard let id = aliases[normalized], supportedProviderIDs.contains(id) else { return nil }
        return id
    }

    static func parse(_ data: Data, expectedProviderID: String) throws -> [TransferredAPIKey] {
        guard data.count <= maximumBytes else { throw GatewayFailure(413, "账号文件超过 4 MiB 限制") }
        var scanner = GatewayJSONScanner(bytes: Array(data))
        try scanner.value(depth: 0)
        scanner.whitespace()
        guard scanner.index == data.count else { throw GatewayFailure(422, "账号 JSON 含重复字段、异常嵌套或尾随数据") }
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw GatewayFailure(422, "账号 JSON 根节点必须是对象")
        }
        guard Set(root.keys).isSubset(of: ["format", "version", "exportedAt", "notice", "providers"]),
              (root["exportedAt"] == nil || root["exportedAt"] is String),
              (root["notice"] == nil || root["notice"] is String),
              supportedProviderIDs.contains(expectedProviderID),
              root["format"] as? String == "all-in-accounts",
              let version = root["version"] as? NSNumber,
              CFGetTypeID(version) != CFBooleanGetTypeID(), version.doubleValue == 1,
              let providers = root["providers"] as? [[String: Any]], providers.count <= 128 else {
            throw GatewayFailure(422, "仅支持 All In 明文账号格式 v1，请选择正确供应商文件")
        }
        for provider in providers {
            guard Set(provider.keys).isSubset(of: ["id", "accounts", "keys", "displayName"]),
                  let id = provider["id"] as? String, supportedProviderIDs.contains(id),
                  (provider["accounts"] == nil || (provider["accounts"] as? [Any])?.isEmpty == true),
                  (provider["displayName"] == nil || provider["displayName"] is String) else {
                throw GatewayFailure(422, "供应商条目包含不支持的字段或账户数据")
            }
        }
        var matching: [[String: Any]] = []
        for provider in providers where provider["id"] as? String == expectedProviderID { matching.append(provider) }
        guard matching.count == 1, let block = matching.first,
              let rawKeys = block["keys"] as? [Any], rawKeys.count <= 1024 else {
            throw GatewayFailure(422, "文件不包含唯一的所选供应商 API Key 列表")
        }
        var entries: [TransferredAPIKey] = []
        for raw in rawKeys {
            let object = raw as? [String: Any]
            let secret = (raw as? String) ?? (object?["key"] as? String) ?? ""
            guard !secret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  secret.utf8.count <= 16_384,
                  secret.utf8.allSatisfy({ (33...126).contains($0) }) else {
                throw GatewayFailure(422, "文件包含空白、过长或带非法字符的 API Key")
            }
            let labelRaw = (object?["label"] as? String) ?? (object?["name"] as? String) ?? "API Key \(entries.count + 1)"
            guard labelRaw.utf8.count <= 256,
                  !labelRaw.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
                throw GatewayFailure(422, "文件包含无效账户名称")
            }
            if let enabled = object?["enabled"] {
                guard let number = enabled as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
                    throw GatewayFailure(422, "文件启用状态必须为布尔值")
                }
            }
            entries.append(TransferredAPIKey(secret: secret, label: String(labelRaw.prefix(80)), enabled: object?["enabled"] as? Bool ?? true))
        }
        guard !entries.isEmpty else { throw GatewayFailure(422, "文件中没有 API Key") }
        return entries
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
            return ["key": secret, "label": String(label.prefix(80)), "enabled": enabled]
        }
        let formatter = ISO8601DateFormatter()
        let root: [String: Any] = [
            "format": "all-in-accounts", "version": 1,
            "exportedAt": formatter.string(from: Date()),
            "notice": "Contains plaintext API credentials. Store only in a trusted location.",
            "providers": [["id": providerID, "accounts": [], "keys": rows, "displayName": providerName]]
        ]
        let data = try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys, .prettyPrinted])
        guard data.count <= maximumBytes else { throw GatewayFailure(413, "导出文件超过 4 MiB 限制") }
        return data
    }
}
