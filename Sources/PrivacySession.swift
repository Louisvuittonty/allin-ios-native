import Foundation

/// All replacement state belongs to a single request; it is never persisted.
struct PrivacySession {
    let settings: PrivacySettings
    private(set) var replacements: [String: String] = [:]
    private let nonce = UUID().uuidString.replacingOccurrences(of: "-", with: "")
    var hitCount: Int { replacements.count }

    mutating func redact(_ input: Any) throws -> Any {
        guard settings.enabled else { return input }
        if let value = input as? String { return try redactText(value) }
        if let dict = input as? [String: Any] {
            // Only user content is walked by the caller, never API routing or tool schema fields.
            var out: [String: Any] = [:]
            for (key, value) in dict { out[key] = try redact(value) }
            return out
        }
        if let values = input as? [Any] { return try values.map { try redact($0) } }
        return input
    }

    mutating func redactText(_ text: String) throws -> String {
        guard settings.enabled else { return text }
        var output = text
        for pattern in try Self.patterns(settings) {
            let original = output as NSString
            for match in pattern.matches(in: output, range: NSRange(location: 0, length: original.length)).reversed() {
                let value = original.substring(with: match.range)
                guard !value.isEmpty else { continue }
                let token = "ALLIN_\(nonce)_\(replacements.count)_PRIVATE"
                replacements[token] = value
                output = (output as NSString).replacingCharacters(in: match.range, with: token)
            }
        }
        return output
    }

    mutating func redactRequest(_ body: [String: Any]) throws -> [String: Any] {
        var out = body
        for key in ["messages", "input", "instructions", "system", "prompt"] {
            if let value = body[key] { out[key] = try redactContent(value) }
        }
        return out
    }

    private mutating func redactContent(_ value: Any) throws -> Any {
        if let text = value as? String { return try redactText(text) }
        if let array = value as? [Any] { return try array.map { try redactContent($0) } }
        if let dict = value as? [String: Any] {
            var result = dict
            // Preserve URLs, model names, call IDs, tool names, and thought signatures.
            for key in ["content", "text", "arguments", "output", "thinking"] {
                if let text = dict[key] { result[key] = try redactContent(text) }
            }
            return result
        }
        return value
    }

    func restoreText(_ text: String) -> String {
        replacements.reduce(text) { $0.replacingOccurrences(of: $1.key, with: $1.value) }
    }
    func restore(_ value: Any) -> Any {
        if let text = value as? String { return restoreText(text) }
        if let dict = value as? [String: Any] { return dict.mapValues(restore) }
        if let array = value as? [Any] { return array.map(restore) }
        return value
    }
    func restoreJSON(_ data: Data) throws -> Data {
        // Decode before restoring so quote/newline characters cannot corrupt JSON.
        let value = try JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed)
        return try JSONSerialization.data(withJSONObject: restore(value), options: [.fragmentsAllowed, .sortedKeys])
    }

    static func validate(_ settings: PrivacySettings) throws { _ = try patterns(settings) }
    private static func patterns(_ settings: PrivacySettings) throws -> [NSRegularExpression] {
        var expressions: [String] = []
        if settings.maskKeys {
            expressions.append(#"(?<![A-Za-z0-9])(sk-[A-Za-z0-9][A-Za-z0-9_-]{19,}|ghp_[A-Za-z0-9]{36}|github_pat_[A-Za-z0-9_]{30,}|xox[baprs]-[A-Za-z0-9]{10,}|AIza[0-9A-Za-z_-]{35}|Bearer\s+[A-Za-z0-9_.-]{24,})(?![A-Za-z0-9])"#)
            expressions.append(#"\beyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\b"#)
        }
        if settings.maskEmails { expressions.append(#"(?<![A-Za-z0-9._%+-])[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,7}(?![A-Za-z0-9-])"#) }
        if settings.maskPhones { expressions.append(#"(?<!\d)(?:\+?\d{1,3}[- ]?)?1[3-9]\d{9}(?!\d)"#) }
        if settings.maskNationalIDs {
            expressions.append(#"(?<!\d)[1-9]\d{5}(?:19|20)\d{2}(?:0[1-9]|1[0-2])(?:0[1-9]|[12]\d|3[01])\d{3}[\dXx](?![\dXx])"#)
        }
        if settings.maskBankCards { expressions.append(#"(?<!\d)\d{16,19}(?!\d)"#) }
        if settings.maskLandlines { expressions.append(#"(?<!\d)0\d{2,3}[- ]?\d{7,8}(?!\d)"#) }
        expressions += settings.customPatterns.filter { !$0.isEmpty }
        guard settings.customPatterns.count <= 32,
              settings.customPatterns.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 512 }) else {
            throw GatewayFailure(422, "privacy custom rule count or length exceeds the limit")
        }
        return try expressions.map { try NSRegularExpression(pattern: $0, options: .caseInsensitive) }
    }
}
