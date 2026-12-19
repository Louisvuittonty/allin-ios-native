import Foundation
import XCTest
@testable import AllInIOS

final class CopilotResponsesStreamTrackerTests: XCTestCase {
    private func message(_ text: String = "ok") -> [String: Any] {
        ["id": "msg-1", "type": "message", "role": "assistant", "status": "completed",
         "content": [["type": "output_text", "text": text, "annotations": [Any](), "logprobs": [Any]()]]]
    }

    private func response(_ status: String, text: String = "ok") -> [String: Any] {
        ["id": "r-1", "object": "response", "created_at": 123, "status": status, "model": "m",
         "error": NSNull(), "incomplete_details": NSNull(), "store": false, "background": false,
         "previous_response_id": NSNull(), "conversation": NSNull(), "reasoning": NSNull(),
         "tools": [Any](), "tool_choice": "auto", "parallel_tool_calls": true,
         "metadata": [String: Any](), "instructions": NSNull(), "usage": NSNull(),
         "text": ["format": ["type": "text"], "verbosity": "medium"], "truncation": "disabled",
         "service_tier": "default", "output": status == "in_progress" ? [] : [message(text)]]
    }

    private func event(_ type: String, _ values: [String: Any], crlf: Bool = false, multiline: Bool = false) throws -> Data {
        var object = values; object["type"] = type
        let options: JSONSerialization.WritingOptions = multiline ? [.sortedKeys, .prettyPrinted] : [.sortedKeys]
        let data = try JSONSerialization.data(withJSONObject: object, options: options)
        let newline = crlf ? "\r\n" : "\n"
        let lines = String(decoding: data, as: UTF8.self).components(separatedBy: "\n").map { "data: " + $0 }
        return Data((["event: " + type] + lines + ["", ""]).joined(separator: newline).utf8)
    }

    private func final() throws -> Data {
        try event("response.completed", ["sequence_number": 10, "response": response("completed")])
    }

    func testNeutralStandardEnvelopesEmptyLogprobsAndRefusalRemainNative() throws {
        var stream = try event("response.created", ["sequence_number": 0, "response": response("in_progress")])
        stream.append(try event("response.output_text.delta", ["sequence_number": 1, "item_id": "msg-1",
            "output_index": 0, "content_index": 0, "delta": "ok", "logprobs": [Any]()]))
        stream.append(try event("response.output_text.done", ["sequence_number": 2, "item_id": "msg-1",
            "output_index": 0, "content_index": 0, "text": "ok", "logprobs": [Any]()]))
        stream.append(try event("response.output_item.done", ["sequence_number": 3, "output_index": 0, "item": message()]))
        stream.append(try final())
        var tracker = CopilotResponsesStreamTracker(); tracker.consume(stream)
        XCTAssertTrue(tracker.completed)
        XCTAssertEqual(tracker.terminal, .completed)
        XCTAssertNoThrow(try CopilotResponsesPolicy.terminal(JSONSerialization.data(withJSONObject: response("completed"))))

        var refusal = Data()
        for type in ["response.refusal.delta", "response.refusal.done"] {
            refusal.append(try event(type, ["item_id": "msg-1", "output_index": 0, "content_index": 0,
                type.hasSuffix("delta") ? "delta" : "refusal": "cannot comply"]))
        }
        var root = response("completed")
        root["output"] = [["id": "msg-1", "type": "message", "role": "assistant", "status": "completed",
            "content": [["type": "refusal", "refusal": "cannot comply"]]]]
        refusal.append(try event("response.completed", ["response": root]))
        tracker = CopilotResponsesStreamTracker(); tracker.consume(refusal)
        XCTAssertTrue(tracker.completed, "A native text refusal is not a tool or opaque reasoning item")
    }

    func testCRLFMultilineUnicodeAndLargeFinalEventsAcrossChunkBoundaries() throws {
        let stream = try event("response.completed", ["response": response("completed", text: String(repeating: "问🙂", count: 2000))],
            crlf: true, multiline: true)
        XCTAssertGreaterThan(stream.count, 4096)
        for size in [1, 2, 7, 4096] {
            var tracker = CopilotResponsesStreamTracker()
            var offset = 0
            while offset < stream.count {
                let end = min(stream.count, offset + size)
                tracker.consume(stream.subdata(in: offset..<end)); offset = end
            }
            XCTAssertTrue(tracker.completed, "chunk size \(size)")
        }
    }

    func testTerminalWithUnfinishedTrailingLineOrEventNeverCompletesAtEOF() throws {
        let valid = try final()
        for tail in ["event: response.output_text.delta", "event: response.completed\n", "data: [DONE]\n",
                     "data: [DONE]", ": unterminated", "event: response.failed\ndata: {}\n"] {
            var tracker = CopilotResponsesStreamTracker(); tracker.consume(valid); XCTAssertTrue(tracker.completed)
            tracker.consume(Data(tail.utf8)); XCTAssertFalse(tracker.completed, tail)
        }
        var tracker = CopilotResponsesStreamTracker(); tracker.consume(valid)
        tracker.consume(Data(": safe comment\r\n\r\n".utf8)); XCTAssertTrue(tracker.completed)
        tracker.consume(Data([0xff])); XCTAssertFalse(tracker.completed)
    }

    func testMissingOrInvalidTextIndicesIDsSequenceAndLogprobsAreStickyFailures() throws {
        let valid: [String: Any] = ["sequence_number": 1, "item_id": "msg-1", "output_index": 0,
            "content_index": 0, "delta": "ok", "logprobs": [Any]()]
        for (key, value) in [("item_id", NSNull() as Any), ("item_id", 1 as Any), ("item_id", "" as Any),
                             ("output_index", true as Any), ("output_index", -1 as Any), ("output_index", 0.5 as Any),
                             ("content_index", NSNull() as Any), ("sequence_number", true as Any),
                             ("sequence_number", -1 as Any), ("logprobs", [1] as Any)] {
            var fields = valid; fields[key] = value
            var tracker = CopilotResponsesStreamTracker(); tracker.consume(try event("response.output_text.delta", fields))
            tracker.consume(try final()); XCTAssertFalse(tracker.completed, key)
            XCTAssertTrue(tracker.invalid, key)
        }
        for key in ["item_id", "output_index", "content_index"] {
            var fields = valid; fields.removeValue(forKey: key)
            var tracker = CopilotResponsesStreamTracker(); tracker.consume(try event("response.output_text.delta", fields))
            tracker.consume(try final()); XCTAssertFalse(tracker.completed, key)
        }
        var tracker = CopilotResponsesStreamTracker()
        tracker.consume(try event("response.output_text.delta", valid))
        tracker.consume(try event("response.output_text.delta", valid))
        tracker.consume(try final()); XCTAssertFalse(tracker.completed, "Duplicate sequence numbers are ambiguous")
    }

    func testStateToolsOpaqueDataAndUnknownResponseFieldsAreNotAcceptedAsNeutralDefaults() throws {
        for (key, value) in [("store", true as Any), ("background", true as Any), ("previous_response_id", "prior" as Any),
                             ("conversation", "thread" as Any), ("reasoning", ["encrypted_content": "sealed"] as Any),
                             ("tools", [["type": "function", "name": "run"]] as Any),
                             ("text", ["format": ["type": "json_schema"]] as Any), ("unknown", NSNull() as Any)] {
            var root = response("completed"); root[key] = value
            var tracker = CopilotResponsesStreamTracker(); tracker.consume(try event("response.completed", ["response": root]))
            XCTAssertFalse(tracker.completed, key)
            XCTAssertThrowsError(try CopilotResponsesPolicy.terminal(JSONSerialization.data(withJSONObject: root)), key)
        }
    }

    func testEventSizeCeilingAndMalformedFailureDoNotComplete() throws {
        let oversized = try event("response.output_text.delta", ["item_id": "msg-1", "output_index": 0,
            "content_index": 0, "delta": String(repeating: "a", count: 1024 * 1024)])
        var tracker = CopilotResponsesStreamTracker(); tracker.consume(oversized); tracker.consume(try final())
        XCTAssertTrue(tracker.invalid); XCTAssertFalse(tracker.completed)
        for error: Any in [NSNull(), ["code": "server_error"], ["code": true, "message": "offline"],
                           ["code": "server_error", "message": "offline", "encrypted_content": "sealed"]] {
            tracker = CopilotResponsesStreamTracker()
            tracker.consume(try event("response.failed", ["response": ["status": "failed", "output": [Any](), "error": error]]))
            XCTAssertFalse(tracker.completed)
        }
        var failed = response("failed"); failed["error"] = ["code": "server_error", "message": "offline"]
        tracker = CopilotResponsesStreamTracker(); tracker.consume(try event("response.failed", ["response": failed]))
        XCTAssertTrue(tracker.completed); XCTAssertEqual(tracker.terminal, .failed)
    }
}
