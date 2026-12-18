import Foundation

enum ParameterProtocol: String, Codable, CaseIterable, Identifiable {
    case chat, messages, responses
    var id: String { rawValue }
    var gatewayProtocol: GatewayProtocol {
        switch self { case .chat: return .chat; case .messages: return .messages; case .responses: return .responses }
    }
}

enum ParameterAction: String, Codable { case set, delete }

/// Deliberately excludes objects, null and booleans. This is tuning, not arbitrary payload rewriting.
enum ParameterValue: Codable, Hashable {
    case number(Double), string(String), strings([String])

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let n = try? c.decode(Double.self), n.isFinite { self = .number(n) }
        else if let text = try? c.decode(String.self) { self = .string(text) }
        else if let list = try? c.decode([String].self) { self = .strings(list) }
        else { throw DecodingError.dataCorruptedError(in: c, debugDescription: "Unsupported parameter value") }
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self { case .number(let n): try c.encode(n); case .string(let s): try c.encode(s); case .strings(let s): try c.encode(s) }
    }
    var jsonObject: Any {
        switch self { case .number(let n): return n; case .string(let s): return s; case .strings(let s): return s }
    }
}

struct ParameterRule: Codable, Hashable {
    var protocolKind: ParameterProtocol
    var path: String
    var action: ParameterAction
    var value: ParameterValue? = nil
    private enum CodingKeys: String, CodingKey { case protocolKind = "protocol", path, action, value }

    var isValid: Bool {
        guard ParameterOverridePolicy.supportedPaths(protocolKind).contains(path) else { return false }
        if action == .delete { return value == nil }
        guard let value else { return false }
        switch path {
        case "temperature": return inRange(value, 0...(protocolKind == .messages ? 1 : 2))
        case "top_p": return inRange(value, 0...1)
        case "presence_penalty", "frequency_penalty": return inRange(value, -2...2)
        case "seed": return integer(value, -2_147_483_648...2_147_483_647)
        case "top_k": return integer(value, 0...2_147_483_647)
        case "max_tokens", "max_completion_tokens", "max_output_tokens": return integer(value, 1...2_000_000)
        case "reasoning_effort", "reasoning.effort":
            guard case .string(let s) = value else { return false }
            return ["none", "minimal", "low", "medium", "high", "xhigh"].contains(s)
        case "text.verbosity":
            guard case .string(let s) = value else { return false }
            return ["low", "medium", "high"].contains(s)
        case "stop", "stop_sequences":
            let strings: [String]
            switch value {
            case .string(let s) where path == "stop": strings = [s]
            case .strings(let list): strings = list
            default: return false
            }
            return (1...16).contains(strings.count) && strings.allSatisfy { text in
                !text.isEmpty && text.utf8.count <= 4096 && !text.unicodeScalars.contains {
                    CharacterSet.controlCharacters.contains($0) && ![9, 10, 13].contains($0.value)
                }
            } && strings.reduce(0, { $0 + $1.utf8.count }) <= 4096
        default: return false
        }
    }
    private func inRange(_ value: ParameterValue, _ range: ClosedRange<Double>) -> Bool {
        guard case .number(let n) = value else { return false }
        return n.isFinite && range.contains(n)
    }
    private func integer(_ value: ParameterValue, _ range: ClosedRange<Double>) -> Bool {
        guard case .number(let n) = value else { return false }
        return n.isFinite && range.contains(n) && n.rounded(.towardZero) == n
    }
}

struct ParameterOverridePolicy: Codable, Hashable {
    static let maximumRules = 64
    static let maximumBytes = 32_768
    var enabled: Bool = false
    var rules: [ParameterRule] = []

    static func supportedPaths(_ kind: ParameterProtocol) -> [String] {
        switch kind {
        case .chat: return ["temperature", "top_p", "presence_penalty", "frequency_penalty", "seed", "max_tokens", "max_completion_tokens", "stop", "reasoning_effort"]
        case .messages: return ["temperature", "top_p", "top_k", "max_tokens", "stop_sequences"]
        case .responses: return ["temperature", "top_p", "max_output_tokens", "reasoning.effort", "text.verbosity"]
        }
    }

    var isValid: Bool {
        guard rules.count <= Self.maximumRules, !enabled || !rules.isEmpty,
              rules.allSatisfy(\.isValid),
              Set(rules.map { $0.protocolKind.rawValue + "/" + $0.path }).count == rules.count,
              let data = try? JSONEncoder().encode(self), data.count <= Self.maximumBytes else { return false }
        return true
    }

    static func decodeRules(_ text: String) throws -> [ParameterRule] {
        guard text.utf8.count <= maximumBytes else { throw invalidRules() }
        let data = Data(text.utf8)
        do {
            var scanner = GatewayJSONScanner(bytes: Array(data), maximumFields: 2048)
            try scanner.value(depth: 0); scanner.whitespace()
            guard scanner.index == data.count,
                  let array = try JSONSerialization.jsonObject(with: data) as? [[String: Any]],
                  array.count <= maximumRules,
                  array.allSatisfy({ object in
                      let keys = Set(object.keys)
                      return keys.isSubset(of: ["protocol", "path", "action", "value"]) &&
                          Set(["protocol", "path", "action"]).isSubset(of: keys) &&
                          !(object["value"] is NSNull)
                  }) else { throw invalidRules() }
            let rules = try JSONDecoder().decode([ParameterRule].self, from: data)
            guard ParameterOverridePolicy(rules: rules).isValid else { throw invalidRules() }
            return rules
        } catch { throw invalidRules() }
    }

    private static func invalidRules() -> GatewayFailure {
        GatewayFailure(422, "参数规则无效：仅支持规定的协议、路径和参数类型，禁止重复路径或额外字段；最多 64 条、32768 字节。")
    }
}
