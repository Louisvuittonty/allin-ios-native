import Foundation

/// First dedicated adapter is intentionally native text Chat only; no opaque/tool/media emulation.
enum CopilotRequestPolicy {
    static func validate(_ data: Data) throws {
        let body = try GatewayJSONDocument(data).object
        try ProtocolBridge.keys(body, ["model", "messages", "stream", "max_tokens", "max_completion_tokens", "temperature", "top_p", "stop", "presence_penalty", "frequency_penalty", "seed", "reasoning_effort"])
        guard let messages = body["messages"] as? [[String: Any]], !messages.isEmpty else { throw unsupported() }
        var user = false
        for message in messages {
            guard Set(message.keys).isSubset(of: ["role", "content"]),
                  let role = message["role"] as? String, ["system", "developer", "user", "assistant"].contains(role),
                  let content = message["content"] else { throw unsupported() }
            if role == "user" { user = true }
            if content is String { continue }
            guard let blocks = content as? [[String: Any]], !blocks.isEmpty,
                  blocks.allSatisfy({ Set($0.keys).isSubset(of: ["type", "text"]) && $0["type"] as? String == "text" && $0["text"] is String }) else { throw unsupported() }
        }
        guard user else { throw unsupported() }
    }

    static func decorate(_ request: inout URLRequest, data: Data) throws {
        try validate(data)
        request.setValue("GitHubCopilotChat/0.68.0", forHTTPHeaderField: "User-Agent")
        request.setValue("vscode/1.140.0", forHTTPHeaderField: "Editor-Version")
        request.setValue("copilot-chat/0.68.0", forHTTPHeaderField: "Editor-Plugin-Version")
        request.setValue("vscode-chat", forHTTPHeaderField: "Copilot-Integration-Id")
        request.setValue("conversation-edits", forHTTPHeaderField: "Openai-Intent")
        let body = try GatewayJSONDocument(data).object
        let last = (body["messages"] as? [[String: Any]])?.last?["role"] as? String
        request.setValue(last == "assistant" ? "agent" : "user", forHTTPHeaderField: "X-Initiator")
    }

    private static func unsupported() -> GatewayFailure {
        GatewayFailure(422, "Copilot adapter currently supports native text Chat only; tools, media and stateful Responses are unavailable")
    }
}
