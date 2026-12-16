import Foundation

struct ContextBudgetResult {
    let body: Data
    let inputTokenEstimate: Int
    let droppedMessages: Int
    let responseHeaders: [String: String]
}

enum ContextBudget {
    // A conservative text heuristic, not a model tokenizer or an image/audio token counter.
    static func estimateTokens(_ text: String) -> Int {
        var extended = 0, other = 0
        for scalar in text.unicodeScalars {
            if scalar.value >= 0x2E80 { extended += 1 } else { other += 1 }
        }
        return UsageRecord.saturatedAdd(extended > Int.max / 2 ? Int.max : extended * 2, other / 2 + other % 2)
    }

    static func apply(_ data: Data, protocolKind: GatewayProtocol, config: GatewayConfig) throws -> ContextBudgetResult {
        guard config.maxContextTokens >= 0, config.maxContextTokens <= 2_000_000,
              config.maxOutputTokens >= 0, config.maxOutputTokens <= 2_000_000,
              config.reserveOutputTokens >= 0, config.reserveOutputTokens <= 200_000,
              config.keepRecentMessages >= 0, config.keepRecentMessages <= 500,
              config.maxContextTokens == 0 || max(config.reserveOutputTokens, config.maxOutputTokens) < config.maxContextTokens else {
            throw GatewayFailure(422, "invalid context budget configuration")
        }
        guard data.count <= config.maxRequestBytes else { throw GatewayFailure(413, "request exceeds configured body limit") }
        // Validate before Foundation can collapse duplicate keys during a rewrite.
        _ = try GatewayJSONDocument(data)
        guard var body = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw GatewayFailure(400, "JSON object required")
        }
        var changed = false
        let keys: [String]
        switch protocolKind {
        case .chat: keys = ["max_tokens", "max_completion_tokens"]
        case .messages: keys = ["max_tokens"]
        case .responses: keys = ["max_output_tokens"]
        }
        var requestedOutput: [Int] = []
        if config.maxOutputTokens > 0 || config.maxContextTokens > 0 {
            for key in keys where body[key] != nil {
                guard let value = try ProtocolBridge.integer(body[key]), value > 0 else {
                    throw GatewayFailure(422, "output token limit must be a positive integer")
                }
                let capped = config.maxOutputTokens > 0 ? min(value, config.maxOutputTokens) : value
                if capped != value { body[key] = capped; changed = true }
                requestedOutput.append(capped)
            }
            if config.maxOutputTokens > 0 && requestedOutput.isEmpty {
                body[keys[0]] = config.maxOutputTokens
                requestedOutput.append(config.maxOutputTokens)
                changed = true
            }
        }
        var estimate = 0, dropped = 0
        if config.maxContextTokens > 0 {
            // When a request specifies a generation cap, reserve it even if the global cap is off.
            let reserve = max(config.reserveOutputTokens, requestedOutput.min() ?? config.maxOutputTokens)
            guard reserve < config.maxContextTokens else { throw GatewayFailure(413, "output reservation exhausts the context budget") }
            let budget = config.maxContextTokens - reserve
            if let messages = body["messages"] as? [[String: Any]], !messages.isEmpty {
                var shell = body
                shell["messages"] = []
                let base = try estimatedObject(shell)
                let costs = try messages.map { UsageRecord.saturatedAdd(try estimatedObject($0), 8) }
                estimate = costs.reduce(base, UsageRecord.saturatedAdd)
                if estimate > budget {
                    guard canTrim(body, messages: messages) else {
                        throw GatewayFailure(413, "context exceeds the approximate budget; complex histories cannot be safely trimmed")
                    }
                    let conversation = messages.indices.filter { !isInstruction(messages[$0]) }
                    var protected = Set(conversation.suffix(config.keepRecentMessages))
                    if let lastUser = conversation.last(where: { messages[$0]["role"] as? String == "user" }) {
                        protected.insert(lastUser)
                    }
                    // Drop only complete oldest user-led turns, never a lone half of a turn.
                    var turns: [[Int]] = []
                    for index in conversation {
                        if messages[index]["role"] as? String == "user" { turns.append([index]) }
                        else {
                            guard !turns.isEmpty else { throw GatewayFailure(413, "history has no safe leading user turn") }
                            turns[turns.count - 1].append(index)
                        }
                    }
                    var removed = Set<Int>()
                    for turn in turns where estimate > budget {
                        if !protected.isDisjoint(with: turn) { break }
                        for index in turn { estimate -= costs[index]; removed.insert(index) }
                    }
                    guard estimate <= budget else {
                        throw GatewayFailure(413, "instructions and protected recent turns exceed the approximate context budget")
                    }
                    dropped = removed.count
                    if dropped > 0 {
                        body["messages"] = messages.enumerated().filter { !removed.contains($0.offset) }.map(\.element)
                        changed = true
                    }
                }
            } else {
                estimate = try estimatedObject(body)
                guard estimate <= budget else { throw GatewayFailure(413, "context exceeds the approximate budget; this payload cannot be safely trimmed") }
            }
        }
        let output = changed ? try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys]) : data
        guard output.count <= config.maxRequestBytes else { throw GatewayFailure(413, "bounded request exceeds configured body limit") }
        var headers: [String: String] = [:]
        if config.maxContextTokens > 0 {
            headers["X-AllIn-Context-Estimate"] = String(estimate)
            headers["X-AllIn-Context-Dropped"] = String(dropped)
            if dropped > 0 { headers["X-AllIn-Context-Trimmed"] = "true" }
        }
        return ContextBudgetResult(body: output, inputTokenEstimate: estimate, droppedMessages: dropped, responseHeaders: headers)
    }

    private static func estimatedObject(_ object: Any) throws -> Int {
        estimateTokens(String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self))
    }

    private static func isInstruction(_ message: [String: Any]) -> Bool {
        ["system", "developer"].contains(message["role"] as? String ?? "")
    }

    private static func canTrim(_ body: [String: Any], messages: [[String: Any]]) -> Bool {
        // Stateful response identifiers and vendor-specific fields may encode hidden history.
        guard Set(body.keys).isSubset(of: ["model", "messages", "system", "stream", "max_tokens", "max_completion_tokens", "temperature", "top_p", "stop", "stop_sequences"]) else { return false }
        return messages.allSatisfy { message in
            guard Set(message.keys).isSubset(of: ["role", "content"]),
                  let role = message["role"] as? String, ["system", "developer", "user", "assistant"].contains(role),
                  let content = message["content"] else { return false }
            if content is String { return true }
            guard let blocks = content as? [[String: Any]], !blocks.isEmpty else { return false }
            return blocks.allSatisfy { Set($0.keys).isSubset(of: ["type", "text"]) && $0["type"] as? String == "text" && $0["text"] is String }
        }
    }
}
