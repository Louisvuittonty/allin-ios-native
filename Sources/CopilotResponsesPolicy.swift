import Foundation

/// A single-turn API contract: callers can supply a text history, but never a stored
/// conversation, tool result, or reasoning state. No conversion to Chat is permitted.
enum CopilotResponsesPolicy {
    enum Terminal: String, Equatable { case completed, incomplete }

    private static let fields: Set<String> = [
        "model", "input", "instructions", "stream", "store", "max_output_tokens", "temperature", "top_p"
    ]
    private static let unsupported = GatewayFailure(422, "Copilot Responses requires non-streaming, stateless text input")
    private static let invalidReply = GatewayFailure(502, "invalid or unsupported Copilot Responses result")
    private static let tooLarge = GatewayFailure(413, "Copilot Responses request exceeds the body limit")

    /// Run on the final native bytes, before acquiring an inference credential. Recheck at egress.
    static func prepare(_ data: Data, streaming: Bool, maximumBytes: Int = HTTPParser.hardBodyLimit) throws -> Data {
        let limit = min(maximumBytes, HTTPParser.hardBodyLimit)
        guard data.count <= limit else { throw tooLarge }
        guard !streaming else { throw unsupported }
        let body = try GatewayJSONDocument(data).object
        guard Set(body.keys).isSubset(of: fields),
              let model = body["model"] as? String, hasText(model),
              body["stream"] == nil || ProtocolBridge.boolean(body["stream"]) == false,
              body["store"] == nil || ProtocolBridge.boolean(body["store"]) == false,
              body["instructions"] == nil || body["instructions"] is String,
              validInput(body["input"]) else { throw unsupported }
        if let raw = body["max_output_tokens"] {
            guard let value = try? ProtocolBridge.integer(raw), value > 0, value <= Int(Int32.max) else { throw unsupported }
        }
        if let raw = body["temperature"] {
            guard let value = try? ProtocolBridge.number(raw), (0...2).contains(value.doubleValue) else { throw unsupported }
        }
        if let raw = body["top_p"] {
            guard let value = try? ProtocolBridge.number(raw), (0...1).contains(value.doubleValue) else { throw unsupported }
        }

        // Explicitly opt out of server-side storage. Preserve existing JSON spelling and text bytes.
        if body["store"] != nil { return data }
        let field = Data("\"store\":false,".utf8)
        guard field.count <= limit - data.count else { throw tooLarge }
        guard let opening = data.firstIndex(of: 0x7b) else { throw unsupported }
        var prepared = data
        prepared.insert(contentsOf: field, at: data.index(after: opening))
        return prepared
    }

    private static func hasText(_ text: String) -> Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private static func validInput(_ value: Any?) -> Bool {
        if let text = value as? String { return hasText(text) }
        guard let items = value as? [[String: Any]], !items.isEmpty else { return false }
        var hasUser = false
        for item in items {
            guard Set(item.keys).isSubset(of: ["type", "role", "content"]),
                  item["type"] == nil || item["type"] as? String == "message",
                  let role = item["role"] as? String,
                  ["user", "assistant", "developer", "system"].contains(role) else { return false }
            if role == "user" { hasUser = true }
            if let text = item["content"] as? String {
                guard hasText(text) else { return false }
                continue
            }
            let kind = role == "assistant" ? "output_text" : "input_text"
            guard let parts = item["content"] as? [[String: Any]], !parts.isEmpty else { return false }
            for part in parts {
                guard part.count == 2, part["type"] as? String == kind,
                      let text = part["text"] as? String, hasText(text) else { return false }
            }
        }
        return hasUser
    }

    /// A complete JSON document can represent an explicitly incomplete generation. Neither
    /// that terminal state nor a malformed result grants permission to dispatch a second POST.
    static func terminal(_ data: Data) throws -> Terminal {
        guard data.count <= HTTPParser.hardBodyLimit else { throw invalidReply }
        var scanner = GatewayJSONScanner(bytes: Array(data))
        do { try scanner.value(depth: 0) } catch { throw invalidReply }
        scanner.whitespace()
        let allowedRoot: Set<String> = ["id", "object", "created_at", "status", "error", "incomplete_details",
            "instructions", "max_output_tokens", "model", "output", "store", "temperature", "top_p", "usage"]
        guard scanner.index == data.count,
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              Set(root.keys).isSubset(of: allowedRoot),
              root["object"] == nil || root["object"] as? String == "response",
              let status = root["status"] as? String, let terminal = Terminal(rawValue: status),
              root["error"] == nil || root["error"] is NSNull,
              root["store"] == nil || ProtocolBridge.boolean(root["store"]) == false,
              root["previous_response_id"] == nil || root["previous_response_id"] is NSNull,
              root["conversation"] == nil || root["conversation"] is NSNull,
                  root["reasoning_opaque"] == nil, root["encrypted_content"] == nil,
                  !root.keys.contains(where: { ["tools", "tool_calls", "function_call", "output_text", "refusal"].contains($0) }),
                  let output = root["output"] as? [[String: Any]] else { throw invalidReply }
        var hasContent = false
        for item in output {
            guard Set(item.keys).isSubset(of: ["id", "type", "status", "role", "phase", "content"]),
                  item["phase"] == nil || ["final", "commentary"].contains(item["phase"] as? String ?? ""),
                  item["type"] as? String == "message", item["role"] as? String == "assistant",
                  item["tool_calls"] == nil, item["reasoning_opaque"] == nil, item["encrypted_content"] == nil,
                  let parts = item["content"] as? [[String: Any]] else { throw invalidReply }
            if let status = item["status"] {
                guard let state = status as? String,
                      state == "completed" || (terminal == .incomplete && state == "incomplete") else { throw invalidReply }
            }
            for part in parts {
                guard let kind = part["type"] as? String,
                      (kind == "output_text" && Set(part.keys).isSubset(of: ["type", "text", "annotations"]) &&
                          Set(part.keys).isSuperset(of: ["type", "text"]) && part["text"] is String &&
                          (part["annotations"] == nil || (part["annotations"] as? [Any])?.isEmpty == true)) ||
                      (kind == "refusal" && Set(part.keys) == ["type", "refusal"] && part["refusal"] is String) else { throw invalidReply }
                hasContent = true
            }
        }
        guard terminal == .incomplete || hasContent else { throw invalidReply }
        return terminal
    }

    /// Fingerprint the original native Responses request, not the locally-added store flag.
    static func decorate(_ request: inout URLRequest, data: Data) throws {
        let body = try GatewayJSONDocument(data).object
        guard let input = body["input"] else { throw unsupported }
        let initiator: String
        if let items = input as? [[String: Any]], let last = items.last {
            initiator = last["role"] as? String == "assistant" ? "agent" : "user"
        } else { initiator = "user" }
        request.setValue("GitHubCopilotChat/0.68.0", forHTTPHeaderField: "User-Agent")
        request.setValue("vscode/1.140.0", forHTTPHeaderField: "Editor-Version")
        request.setValue("copilot-chat/0.68.0", forHTTPHeaderField: "Editor-Plugin-Version")
        request.setValue("vscode-chat", forHTTPHeaderField: "Copilot-Integration-Id")
        request.setValue("conversation-edits", forHTTPHeaderField: "Openai-Intent")
        request.setValue(initiator, forHTTPHeaderField: "X-Initiator")
    }
}
