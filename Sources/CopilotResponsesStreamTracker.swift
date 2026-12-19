import Foundation
import CoreFoundation

/// Bounded SSE parser for the explicit, stateless text-only Copilot Responses subset.
/// It observes bytes without rewriting them and only completes at a validated terminal event.
struct CopilotResponsesStreamTracker {
    enum Terminal: String, Equatable { case completed, incomplete, failed }
    // Terminal Responses events contain the full final output, not just one delta.
    private static let maximumEventBytes = 1024 * 1024
    private static let maximumLineBytes = maximumEventBytes
    private var line = [UInt8]()
    private var lineOverflow = false
    private var eventOverflow = false
    private var eventName = ""
    private var eventData = Data()
    private var hasData = false
    private var skipLF = false
    private var ended = false
    private var lastSequence: Double?
    private(set) var terminal: Terminal?
    private(set) var invalid = false
    // A terminal alone is insufficient if a following SSE line/event is truncated at EOF.
    var completed: Bool {
        terminal != nil && !invalid && line.isEmpty && !lineOverflow && !eventOverflow &&
            eventName.isEmpty && !hasData
    }

    mutating func consume(_ chunk: Data) {
        for byte in chunk {
            if byte == 10 && skipLF { skipLF = false; continue }
            skipLF = false
            if byte == 10 || byte == 13 {
                inspectLine()
                line.removeAll(keepingCapacity: true); lineOverflow = false
                skipLF = byte == 13
            } else if line.count < Self.maximumLineBytes { line.append(byte) }
            else { lineOverflow = true }
        }
    }

    private mutating func inspectLine() {
        guard !lineOverflow else { eventOverflow = true; return }
        if line.isEmpty { inspectEvent(); return }
        guard line.first != 58, let text = String(bytes: line, encoding: .utf8) else {
            if line.first != 58 { eventOverflow = true }
            return
        }
        let split = text.firstIndex(of: ":") ?? text.endIndex
        let field = text[..<split]
        let valueStart = split == text.endIndex ? split : text.index(after: split)
        var value = text[valueStart...]
        if value.first == " " { value = value.dropFirst() }
        if field == "event" { eventName = String(value) }
        if field == "data" {
            let bytes = Data(value.utf8)
            guard bytes.count < Self.maximumEventBytes - eventData.count else { eventOverflow = true; return }
            eventData.append(bytes); eventData.append(10); hasData = true
        }
    }

    private mutating func inspectEvent() {
        defer { eventName = ""; eventData.removeAll(keepingCapacity: true); hasData = false; eventOverflow = false }
        guard !eventOverflow else { invalid = true; terminal = nil; return }
        guard hasData else {
            if !eventName.isEmpty { invalid = true }
            return
        } // Comments and empty SSE separators are harmless.
        guard !invalid else { terminal = nil; return }
        guard !ended else { invalid = true; terminal = nil; return }
        eventData.removeLast()
        guard let object = strictObject(eventData),
              let type = object["type"] as? String, type == eventName,
              validSequence(object["sequence_number"]) else { invalid = true; return }
        if let sequence = object["sequence_number"] as? NSNumber {
            if let previous = lastSequence, sequence.doubleValue <= previous { invalid = true; return }
            lastSequence = sequence.doubleValue
        }

        switch type {
        case "response.content_part.added", "response.content_part.done", "response.output_text.delta", "response.output_text.done",
             "response.refusal.delta", "response.refusal.done":
            guard validIdentifier(object["item_id"]), validIndex(object["output_index"]), validIndex(object["content_index"]) else {
                invalid = true; return
            }
        case "response.output_item.added", "response.output_item.done":
            guard validIndex(object["output_index"]) else { invalid = true; return }
        default: break
        }

        switch type {
        case "response.created", "response.in_progress":
            guard Set(object.keys).isSubset(of: ["type", "sequence_number", "response"]),
                  let response = object["response"] as? [String: Any], validProgress(response) else { invalid = true; return }
        case "response.output_item.added", "response.output_item.done":
            guard Set(object.keys).isSubset(of: ["type", "sequence_number", "output_index", "item"]),
                  validSequence(object["output_index"]), let item = object["item"] as? [String: Any],
                  validMessage(item, allowIncomplete: true) else { invalid = true; return }
        case "response.content_part.added", "response.content_part.done":
            guard Set(object.keys).isSubset(of: ["type", "sequence_number", "item_id", "output_index", "content_index", "part"]),
                  validSequence(object["output_index"]), validSequence(object["content_index"]),
                  let part = object["part"] as? [String: Any], validTextPart(part) else { invalid = true; return }
        case "response.output_text.delta":
            guard Set(object.keys).isSubset(of: ["type", "sequence_number", "item_id", "output_index", "content_index", "delta", "logprobs"]),
                  validSequence(object["output_index"]), validSequence(object["content_index"]),
                  validEmptyLogprobs(object["logprobs"]),
                  let delta = object["delta"] as? String, delta.utf8.count <= Self.maximumEventBytes else { invalid = true; return }
        case "response.output_text.done":
            guard Set(object.keys).isSubset(of: ["type", "sequence_number", "item_id", "output_index", "content_index", "text", "logprobs"]),
                  validSequence(object["output_index"]), validSequence(object["content_index"]),
                  validEmptyLogprobs(object["logprobs"]),
                  let text = object["text"] as? String, text.utf8.count <= Self.maximumEventBytes else { invalid = true; return }
        case "response.refusal.delta", "response.refusal.done":
            let valueField = type == "response.refusal.delta" ? "delta" : "refusal"
            guard Set(object.keys).isSubset(of: ["type", "sequence_number", "item_id", "output_index", "content_index", valueField]),
                  validSequence(object["output_index"]), validSequence(object["content_index"]),
                  object[valueField] is String else { invalid = true; return }
        case "response.completed", "response.incomplete":
            guard Set(object.keys).isSubset(of: ["type", "sequence_number", "response"]),
                  let raw = object["response"] as? [String: Any],
                  let bytes = try? JSONSerialization.data(withJSONObject: raw),
                  let result = try? CopilotResponsesPolicy.terminal(bytes),
                  (type == "response.completed" && result == .completed) ||
                    (type == "response.incomplete" && result == .incomplete) else { invalid = true; return }
            terminal = type == "response.completed" ? .completed : .incomplete
            ended = true
        case "response.failed":
            guard Set(object.keys).isSubset(of: ["type", "sequence_number", "response"]),
                  let response = object["response"] as? [String: Any], validFailure(response) else { invalid = true; return }
            terminal = .failed; ended = true
        default:
            invalid = true
        }
    }

    private func strictObject(_ data: Data) -> [String: Any]? {
        var scanner = GatewayJSONScanner(bytes: Array(data))
        guard (try? scanner.value(depth: 0)) != nil else { return nil }
        scanner.whitespace()
        guard scanner.index == data.count else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    private func validSequence(_ raw: Any?) -> Bool {
        guard let raw else { return true }
        guard let value = raw as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID() else { return false }
        return value.doubleValue.isFinite && value.doubleValue >= 0 && value.doubleValue <= 9_007_199_254_740_991 &&
            value.doubleValue.rounded(.down) == value.doubleValue
    }

    private func validIndex(_ value: Any?) -> Bool {
        guard let number = value as? NSNumber, validSequence(value) else { return false }
        return number.doubleValue <= Double(Int32.max)
    }

    private func validIdentifier(_ value: Any?) -> Bool {
        guard let text = value as? String else { return false }
        return !text.isEmpty && text.utf8.count <= 512 &&
            !text.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }

    private func validProgress(_ response: [String: Any]) -> Bool {
        guard validEnvelope(response),
              ["queued", "in_progress"].contains(response["status"] as? String ?? ""),
              response["output"] == nil || ((response["output"] as? [[String: Any]])?.allSatisfy { validMessage($0, allowIncomplete: true) } == true) else { return false }
        return true
    }

    private func validMessage(_ item: [String: Any], allowIncomplete: Bool) -> Bool {
        guard Set(item.keys).isSubset(of: ["id", "type", "status", "role", "phase", "content"]),
              item["type"] as? String == "message", item["role"] as? String == "assistant",
              item["phase"] == nil || ["final_answer", "commentary"].contains(item["phase"] as? String ?? ""),
              let status = item["status"] as? String,
              status == "in_progress" || status == "completed" || (allowIncomplete && status == "incomplete"),
              let content = item["content"] as? [[String: Any]] else { return false }
        return content.allSatisfy(validTextPart)
    }

    private func validTextPart(_ part: [String: Any]) -> Bool {
        CopilotResponsesPolicy.validTextPart(part)
    }

    private func validEmptyLogprobs(_ value: Any?) -> Bool {
        value == nil || (value as? [Any])?.isEmpty == true
    }

    private func validEnvelope(_ response: [String: Any]) -> Bool {
        CopilotResponsesPolicy.validEnvelope(response) && (response["error"] == nil || response["error"] is NSNull)
    }

    private func validFailure(_ response: [String: Any]) -> Bool {
        guard CopilotResponsesPolicy.validEnvelope(response),
              response["status"] as? String == "failed",
              response["output"] == nil || (response["output"] as? [[String: Any]])?.allSatisfy({ validMessage($0, allowIncomplete: true) }) == true,
              let error = response["error"] as? [String: Any],
              Set(error.keys).isSubset(of: ["code", "message", "param"]),
              let code = error["code"] as? String, !code.isEmpty, code.utf8.count <= 128,
              let message = error["message"] as? String, message.utf8.count <= 4096,
              error["param"] == nil || error["param"] is String || error["param"] is NSNull else { return false }
        return true
    }
}
