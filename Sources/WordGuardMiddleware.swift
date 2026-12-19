import Foundation

/// A deliberately bounded request-side word guard. Response-stream filtering is not
/// attempted: enabling this policy rejects streaming before dispatch to avoid leaking
/// a match across arbitrary SSE chunk boundaries.
enum WordGuardMode: String, Codable, CaseIterable, Identifiable {
    case mask
    case block
    var id: String { rawValue }
    var displayName: String { self == .mask ? "打码" : "拒绝" }
}

struct WordGuardPattern: Codable, Hashable {
    var pattern: String
    var label: String = ""

    var isValid: Bool {
        guard !pattern.isEmpty, pattern.utf8.count <= 512,
              !pattern.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return false }
        return (try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive])) != nil
    }
}

struct WordGuardPolicy: Codable, Hashable {
    static let maximumWords = 256
    static let maximumPatterns = 64
    static let maximumBytes = 32_768
    static let maximumWordBytes = 256
    static let maximumMaskBytes = 64

    var enabled: Bool = false
    var mode: WordGuardMode = .mask
    var words: [String] = []
    var patterns: [WordGuardPattern] = []
    var maskWith: String = "***"

    private enum CodingKeys: String, CodingKey { case enabled, mode, words, patterns, maskWith }
    init() {}
    init(enabled: Bool, mode: WordGuardMode, words: [String], patterns: [WordGuardPattern], maskWith: String) {
        self.enabled = enabled; self.mode = mode; self.words = words; self.patterns = patterns; self.maskWith = maskWith
    }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try values.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        mode = try values.decodeIfPresent(WordGuardMode.self, forKey: .mode) ?? .mask
        words = try values.decodeIfPresent([String].self, forKey: .words) ?? []
        patterns = try values.decodeIfPresent([WordGuardPattern].self, forKey: .patterns) ?? []
        maskWith = try values.decodeIfPresent(String.self, forKey: .maskWith) ?? "***"
    }

    var isValid: Bool {
        guard words.count <= Self.maximumWords, patterns.count <= Self.maximumPatterns,
              !enabled || (!words.isEmpty || !patterns.isEmpty),
              words.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                  $0.utf8.count <= Self.maximumWordBytes &&
                  !$0.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) }),
              Set(words.map { $0.lowercased() }).count == words.count,
              patterns.allSatisfy(\.isValid),
              maskWith.utf8.count > 0 && maskWith.utf8.count <= Self.maximumMaskBytes,
              !maskWith.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              let encoded = try? JSONEncoder().encode(self), encoded.count <= Self.maximumBytes else { return false }
        return true
    }
}

struct WordGuardResult {
    let body: Data
    let applied: Bool
}

enum WordGuardMiddleware {
    static func apply(_ data: Data, protocolKind: GatewayProtocol, config: GatewayConfig,
                      streaming: Bool = false) throws -> WordGuardResult {
        guard let policy = config.wordGuard else { return WordGuardResult(body: data, applied: false) }
        guard policy.isValid else { throw GatewayFailure(422, "invalid word guard configuration") }
        guard policy.enabled else { return WordGuardResult(body: data, applied: false) }
        guard !streaming else { throw GatewayFailure(422, "word guard does not support streaming responses; disable streaming or the policy") }
        let document = try GatewayJSONDocument(data)
        var root = document.object
        var matched = false
        switch protocolKind {
        case .chat, .messages:
            guard var messages = root["messages"] as? [[String: Any]], !messages.isEmpty else {
                throw GatewayFailure(422, "word guard requires a messages array")
            }
            for index in messages.indices {
                guard let role = messages[index]["role"] as? String,
                      ["user", "system", "developer"].contains(role) else { continue }
                messages[index]["content"] = try rewriteContent(messages[index]["content"], policy: policy, matched: &matched)
            }
            root["messages"] = messages
        case .responses:
            if let value = root["instructions"] {
                root["instructions"] = try rewriteTextValue(value, policy: policy, matched: &matched)
            }
            guard let input = root["input"] else { throw GatewayFailure(422, "word guard requires Responses input") }
            root["input"] = try rewriteInput(input, policy: policy, matched: &matched)
        }
        guard matched else { return WordGuardResult(body: data, applied: false) }
        if policy.mode == .block { throw GatewayFailure(422, "request blocked by word guard") }
        let output = try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
        guard output.count <= config.maxRequestBytes else { throw GatewayFailure(413, "word guard request exceeds configured body limit") }
        return WordGuardResult(body: output, applied: true)
    }

    private static func rewriteInput(_ value: Any, policy: WordGuardPolicy, matched: inout Bool) throws -> Any {
        if value is String { return try rewriteTextValue(value, policy: policy, matched: &matched) }
        guard var items = value as? [[String: Any]] else { throw GatewayFailure(422, "word guard supports only text Responses input") }
        for index in items.indices {
            let role = items[index]["role"] as? String
            guard role == nil || ["user", "system", "developer", "assistant"].contains(role!) else { continue }
            if let content = items[index]["content"] {
                items[index]["content"] = try rewriteContent(content, policy: policy, matched: &matched)
            }
        }
        return items
    }

    private static func rewriteContent(_ value: Any?, policy: WordGuardPolicy, matched: inout Bool) throws -> Any {
        guard let value else { throw GatewayFailure(422, "word guard found missing message content") }
        if value is String { return try rewriteTextValue(value, policy: policy, matched: &matched) }
        guard var blocks = value as? [[String: Any]] else {
            throw GatewayFailure(422, "word guard supports only text content blocks")
        }
        for index in blocks.indices where blocks[index]["text"] != nil {
            blocks[index]["text"] = try rewriteTextValue(blocks[index]["text"]!, policy: policy, matched: &matched)
        }
        return blocks
    }

    private static func rewriteTextValue(_ value: Any, policy: WordGuardPolicy, matched: inout Bool) throws -> Any {
        guard let text = value as? String else { throw GatewayFailure(422, "word guard supports only string text") }
        let hit = containsMatch(text, policy: policy)
        guard hit else { return text }
        matched = true
        if policy.mode == .block { return text }
        return mask(text, policy: policy)
    }

    private static func containsMatch(_ text: String, policy: WordGuardPolicy) -> Bool {
        if policy.words.contains(where: { text.range(of: $0, options: [.caseInsensitive]) != nil }) { return true }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return policy.patterns.contains { pattern in
            (try? NSRegularExpression(pattern: pattern.pattern, options: [.caseInsensitive]))?.firstMatch(in: text, options: [], range: range) != nil
        }
    }

    private static func mask(_ text: String, policy: WordGuardPolicy) -> String {
        var output = text
        for word in policy.words where !word.isEmpty {
            output = output.replacingOccurrences(of: word, with: policy.maskWith, options: [.caseInsensitive])
        }
        for pattern in policy.patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern.pattern, options: [.caseInsensitive]) else { continue }
            let range = NSRange(output.startIndex..<output.endIndex, in: output)
            output = regex.stringByReplacingMatches(in: output, options: [], range: range,
                withTemplate: NSRegularExpression.escapedTemplate(for: policy.maskWith))
        }
        return output
    }
}
