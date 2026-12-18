import Foundation

/// The initial middleware subset is global, opt-in and merge-only. No replacement or vendor skip list.
enum SystemPromptMode: String, Codable, CaseIterable, Identifiable {
    case prepend, append
    var id: String { rawValue }
    var displayName: String { self == .prepend ? "前置合并" : "后置合并" }
}

struct SystemPromptPolicy: Codable, Hashable {
    static let maximumTextBytes = 16_384
    var enabled: Bool = false
    var text: String = ""
    var mode: SystemPromptMode = .prepend

    var isValid: Bool {
        text.utf8.count <= Self.maximumTextBytes &&
        !text.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) && ![9, 10, 13].contains($0.value) } &&
        (!enabled || !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }
}

struct SystemPromptResult {
    let body: Data
    let applied: Bool
    var responseHeaders: [String: String] { applied ? ["X-AllIn-Middleware": "system-prompt"] : [:] }
}

enum SystemPromptMiddleware {
    static func apply(_ data: Data, protocolKind: GatewayProtocol, config: GatewayConfig) throws -> SystemPromptResult {
        guard let policy = config.systemPrompt else { return SystemPromptResult(body: data, applied: false) }
        guard policy.isValid else { throw GatewayFailure(422, "invalid system prompt middleware configuration") }
        guard policy.enabled else { return SystemPromptResult(body: data, applied: false) }
        guard data.count <= config.maxRequestBytes else { throw GatewayFailure(413, "request exceeds configured body limit") }
        // Detect duplicates and bound JSON before a rewrite could collapse fields.
        var body = try GatewayJSONDocument(data).object
        switch protocolKind {
        case .chat:
            guard var messages = body["messages"] as? [[String: Any]] else {
                throw GatewayFailure(422, "system prompt middleware requires a messages array")
            }
            if let index = messages.firstIndex(where: { $0["role"] as? String == "system" }) {
                guard let current = messages[index]["content"] else { throw unsupportedContent() }
                messages[index]["content"] = try merged(current, policy: policy, allowsBlocks: true)
            } else {
                messages.insert(["role": "system", "content": policy.text], at: 0)
            }
            body["messages"] = messages
        case .messages:
            body["system"] = try body["system"].map { try merged($0, policy: policy, allowsBlocks: true) } ?? policy.text
        case .responses:
            body["instructions"] = try body["instructions"].map { try merged($0, policy: policy, allowsBlocks: false) } ?? policy.text
        }
        let output = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        guard output.count <= config.maxRequestBytes else { throw GatewayFailure(413, "middleware request exceeds configured body limit") }
        return SystemPromptResult(body: output, applied: true)
    }

    private static func merged(_ current: Any, policy: SystemPromptPolicy, allowsBlocks: Bool) throws -> Any {
        if let text = current as? String {
            if text.isEmpty { return policy.text }
            return policy.mode == .prepend ? policy.text + "\n\n" + text : text + "\n\n" + policy.text
        }
        if allowsBlocks, var blocks = current as? [[String: Any]],
           blocks.allSatisfy({ $0["type"] as? String == "text" && $0["text"] is String }) {
            // Preserve cache controls and every other existing block field; never flatten a native block.
            let addition = ["type": "text", "text": policy.text]
            if policy.mode == .prepend { blocks.insert(addition, at: 0) } else { blocks.append(addition) }
            return blocks
        }
        throw unsupportedContent()
    }

    private static func unsupportedContent() -> GatewayFailure {
        // Never echo original instructions, configured prompt, or upstream error text.
        GatewayFailure(422, "system prompt middleware cannot safely merge this instruction shape")
    }
}
