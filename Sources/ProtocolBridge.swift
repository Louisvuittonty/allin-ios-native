import Foundation
import CoreFoundation

enum GatewayProtocol: Equatable {
    case chat, messages, responses
    var suffix: String {
        switch self { case .chat: return "/chat/completions"; case .messages: return "/messages"; case .responses: return "/responses" }
    }
    static func inbound(_ path: String) -> GatewayProtocol? {
        switch path {
        case "/v1/chat/completions": return .chat
        case "/v1/messages": return .messages
        case "/v1/responses", "/responses": return .responses
        default: return nil
        }
    }
    static func provider(_ kind: ProviderProtocol) throws -> GatewayProtocol {
        if kind == .openAI { return .chat }
        if kind == .anthropic { return .messages }
        // Models can add case responses = "OpenAI Responses" without coupled gateway/UI edits.
        if ["OpenAI Responses", "OpenAI Responses API", "Responses"].contains(kind.rawValue) { return .responses }
        throw GatewayFailure(422, "unsupported provider protocol")
    }
}

struct ProtocolBridge {
    struct Turn { let role: String; let text: String }
    struct TextRequest {
        var turns: [Turn]; var system: String?; var maximum: Int?
        var temperature: NSNumber?; var topP: NSNumber?; var stop: [String]?
    }
    static func boolean(_ value: Any?) -> Bool? {
        guard let value = value as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID() else { return nil }
        return value.boolValue
    }
    static func stream(_ body: [String: Any]) throws -> Bool {
        guard let raw = body["stream"] else { return false }
        guard let value = boolean(raw) else { throw GatewayFailure(400, "stream must be boolean") }
        return value
    }
    static func keys(_ body: [String: Any], _ allowed: Set<String>) throws {
        guard Set(body.keys).isSubset(of: allowed) else { throw GatewayFailure(422, "unsupported field in protocol conversion; use a native route") }
    }
    static func integer(_ value: Any?) throws -> Int? {
        guard let value else { return nil }
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
              n.doubleValue.isFinite, n.doubleValue >= 0, n.doubleValue <= Double(Int32.max),
              n.doubleValue.rounded(.down) == n.doubleValue else { throw GatewayFailure(422, "invalid integer in protocol conversion") }
        return n.intValue
    }
    static func number(_ value: Any?) throws -> NSNumber? {
        guard let value else { return nil }
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue.isFinite else {
            throw GatewayFailure(422, "invalid number in protocol conversion")
        }
        return n
    }
    static func text(_ value: Any?, blockType: String) throws -> String {
        if let value = value as? String { return value }
        if let blocks = value as? [[String: Any]], blocks.count == 1, let block = blocks.first,
           block["type"] as? String == blockType, let text = block["text"] as? String {
            try keys(block, ["type", "text"]); return text
        }
        throw GatewayFailure(422, "only plain text can cross protocols; media/tools/reasoning require a native route")
    }

    static func request(_ body: [String: Any], from: GatewayProtocol, to: GatewayProtocol) throws -> [String: Any] {
        if from == to { return body }
        guard try !stream(body) else { throw GatewayFailure(422, "cross-protocol streaming is not supported; select a native route") }
        var common = TextRequest(turns: [])
        common.temperature = try number(body["temperature"]); common.topP = try number(body["top_p"])
        switch from {
        case .chat, .messages:
            if from == .chat {
                try keys(body, ["model", "messages", "stream", "max_tokens", "max_completion_tokens", "temperature", "top_p", "stop"])
                common.maximum = try integer(body["max_tokens"])
                if let completion = try integer(body["max_completion_tokens"]) {
                    common.maximum = min(common.maximum ?? completion, completion)
                }
            } else {
                try keys(body, ["model", "messages", "system", "stream", "max_tokens", "temperature", "top_p", "stop_sequences"])
                common.maximum = try integer(body["max_tokens"])
            }
            guard let messages = body["messages"] as? [[String: Any]], !messages.isEmpty else { throw GatewayFailure(422, "messages required") }
            if let system = body["system"] { common.system = try text(system, blockType: "text") }
            for (index, message) in messages.enumerated() {
                try keys(message, ["role", "content"])
                guard let role = message["role"] as? String else { throw GatewayFailure(422, "message role required") }
                let content = try text(message["content"], blockType: "text")
                if role == "system", from == .chat, index == 0 { common.system = content }
                else {
                    guard ["user", "assistant"].contains(role) else { throw GatewayFailure(422, "unsupported message role") }
                    common.turns.append(Turn(role: role, text: content))
                }
            }
            if let stop = body[from == .chat ? "stop" : "stop_sequences"] {
                if let text = stop as? String, from == .chat { common.stop = [text] }
                else if let values = stop as? [String] { common.stop = values }
                else { throw GatewayFailure(422, "unsupported stop sequences") }
            }
        case .responses:
            try keys(body, ["model", "input", "instructions", "stream", "max_output_tokens", "temperature", "top_p"])
            if let system = body["instructions"] {
                guard let text = system as? String else { throw GatewayFailure(422, "instructions must be text") }
                common.system = text
            }
            if let input = body["input"] as? String { common.turns = [Turn(role: "user", text: input)] }
            else if let input = body["input"] as? [[String: Any]] {
                for item in input {
                    try keys(item, ["type", "role", "content"])
                    guard item["type"] == nil || item["type"] as? String == "message",
                          let role = item["role"] as? String, ["user", "assistant"].contains(role) else {
                        throw GatewayFailure(422, "unsupported Responses input item")
                    }
                    common.turns.append(Turn(role: role, text: try text(item["content"], blockType: role == "user" ? "input_text" : "output_text")))
                }
            } else { throw GatewayFailure(422, "plain text input required") }
            common.maximum = try integer(body["max_output_tokens"])
        }
        guard !common.turns.isEmpty else { throw GatewayFailure(422, "at least one conversation turn required") }
        if let maximum = common.maximum, maximum == 0 { throw GatewayFailure(422, "token limit must be positive") }
        var out: [String: Any] = ["model": body["model"] ?? "", "stream": false]
        if let t = common.temperature { out["temperature"] = t }
        if let p = common.topP { out["top_p"] = p }
        switch to {
        case .chat:
            var turns = common.turns.map { ["role": $0.role, "content": $0.text] }
            if let system = common.system { turns.insert(["role": "system", "content": system], at: 0) }
            out["messages"] = turns; out["max_tokens"] = common.maximum; out["stop"] = common.stop
        case .messages:
            guard let maximum = common.maximum else { throw GatewayFailure(422, "max_tokens required when converting to Messages") }
            out["messages"] = common.turns.map { ["role": $0.role, "content": $0.text] }
            out["system"] = common.system; out["max_tokens"] = maximum; out["stop_sequences"] = common.stop
        case .responses:
            guard common.stop == nil else { throw GatewayFailure(422, "Responses cannot represent stop sequences") }
            out["input"] = common.turns.map { ["role": $0.role, "content": $0.text] }
            out["instructions"] = common.system; out["max_output_tokens"] = common.maximum
        }
        return out
    }

    static func response(_ data: Data, from: GatewayProtocol, to: GatewayProtocol) throws -> Data {
        guard from != to else { return data }
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw GatewayFailure(502, "cross-protocol response was not a JSON object")
        }
        func textOutput(_ value: Any?) throws -> String {
            if let text = value as? String { return text }
            throw GatewayFailure(502, "cross-protocol response contains non-text content")
        }
        func usage(_ raw: Any?) throws -> [String: Any] {
            guard let u = raw as? [String: Any] else { return [:] }
            try keys(u, ["prompt_tokens", "completion_tokens", "input_tokens", "output_tokens", "total_tokens"])
            return ["input_tokens": (try integer(u["prompt_tokens"] ?? u["input_tokens"])) ?? 0,
                    "output_tokens": (try integer(u["completion_tokens"] ?? u["output_tokens"])) ?? 0]
        }
        var answer = ""
        var finish = "stop"
        let tokenUsage: [String: Any]
        switch from {
        case .chat:
            try keys(root, ["id", "object", "created", "model", "choices", "usage", "system_fingerprint"])
            guard let choices = root["choices"] as? [[String: Any]], choices.count == 1,
                  let choice = choices.first else { throw GatewayFailure(502, "chat response has unsupported choices") }
            try keys(choice, ["index", "message", "finish_reason"])
            guard let message = choice["message"] as? [String: Any], message["role"] as? String == "assistant" else {
                throw GatewayFailure(502, "chat response has unsupported message")
            }
            try keys(message, ["role", "content"])
            answer = try textOutput(message["content"])
            guard let reason = choice["finish_reason"] as? String else { throw GatewayFailure(502, "missing chat completion reason") }
            switch reason {
            case "length": finish = "max_tokens"
            case "stop": finish = "end_turn"
            default: throw GatewayFailure(502, "chat response finish reason is unsupported")
            }
            tokenUsage = try usage(root["usage"])
        case .messages:
            try keys(root, ["id", "type", "role", "content", "model", "stop_reason", "stop_sequence", "usage"])
            guard root["role"] as? String == "assistant", let content = root["content"] as? [[String: Any]],
                  content.count == 1, let block = content.first, block["type"] as? String == "text" else {
                throw GatewayFailure(502, "Messages response has unsupported content")
            }
            try keys(block, ["type", "text"]); answer = try textOutput(block["text"])
            switch root["stop_reason"] as? String {
            case "max_tokens": finish = "max_tokens"
            case "end_turn": finish = "end_turn"
            default: throw GatewayFailure(502, "Messages response finish reason is unsupported")
            }
            tokenUsage = try usage(root["usage"])
        case .responses:
            try keys(root, ["id", "object", "created_at", "status", "error", "incomplete_details", "instructions", "max_output_tokens", "model", "output", "parallel_tool_calls", "previous_response_id", "reasoning", "store", "temperature", "text", "tool_choice", "tools", "top_p", "truncation", "usage", "user", "metadata"])
            guard root["status"] as? String == "completed", let output = root["output"] as? [[String: Any]],
                  output.count == 1, let item = output.first, item["type"] as? String == "message",
                  item["role"] as? String == "assistant", let content = item["content"] as? [[String: Any]],
                  content.count == 1, let block = content.first, block["type"] as? String == "output_text" else {
                throw GatewayFailure(502, "Responses result has unsupported output")
            }
            try keys(item, ["id", "type", "status", "role", "content"]); try keys(block, ["type", "text", "annotations"])
            answer = try textOutput(block["text"]); finish = "end_turn"
            tokenUsage = try usage(root["usage"])
        }
        let identifier = root["id"] as? String ?? "msg_allin"
        let model = root["model"] as? String ?? ""
        let converted: [String: Any]
        switch to {
        case .chat:
            converted = ["id": identifier, "object": "chat.completion", "created": 0, "model": model,
                         "choices": [["index": 0, "message": ["role": "assistant", "content": answer], "finish_reason": finish == "max_tokens" ? "length" : "stop"]],
                         "usage": ["prompt_tokens": tokenUsage["input_tokens"] ?? 0,
                                   "completion_tokens": tokenUsage["output_tokens"] ?? 0,
                                   "total_tokens": ((tokenUsage["input_tokens"] as? Int) ?? 0) + ((tokenUsage["output_tokens"] as? Int) ?? 0)]]
        case .messages:
            converted = ["id": identifier, "type": "message", "role": "assistant", "model": model,
                         "content": [["type": "text", "text": answer]], "stop_reason": finish,
                         "stop_sequence": NSNull(), "usage": tokenUsage]
        case .responses:
            converted = ["id": identifier, "object": "response", "status": "completed", "model": model,
                         "output": [["id": "msg_" + identifier, "type": "message", "status": "completed", "role": "assistant",
                                     "content": [["type": "output_text", "text": answer, "annotations": []]]]], "usage": tokenUsage]
        }
        return try JSONSerialization.data(withJSONObject: converted, options: [.sortedKeys])
    }
}
