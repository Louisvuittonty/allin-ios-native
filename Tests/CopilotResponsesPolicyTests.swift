import Foundation
import XCTest
@testable import AllInIOS

final class CopilotResponsesPolicyTests: XCTestCase {
    private typealias Policy = CopilotResponsesPolicy
    private let message = #"{"type":"message","role":"assistant","content":[{"type":"output_text","text":"ok"}]}"#

    private func reject(_ json: String, file: StaticString = #file, line: UInt = #line) {
        XCTAssertThrowsError(try Policy.prepare(Data(json.utf8), streaming: false), json, file: file, line: line)
    }

    func testStringInputGetsBooleanStoreFalse() throws {
        struct Prepared: Decodable {
            let model: String
            let input: String
            let store: Bool
        }
        let body = Data(#"{"model":"m","input":" 你好 "}"#.utf8)
        let data = try Policy.prepare(body, streaming: false)
        let result = try JSONDecoder().decode(Prepared.self, from: data)
        XCTAssertEqual(result.model, "m")
        XCTAssertEqual(result.input, " 你好 ")
        XCTAssertFalse(result.store)
    }

    func testExplicitStoreFalsePreservesMessageBytes() throws {
        let body = Data("""
        { "store": false, "stream": false, "model": "m", "instructions": "brief", "input": [
          {"role":"system","content":"context"},
          {"role":"developer","content":[{"type":"input_text","text":"hint"}]},
          {"type":"message","role":"user","content":[{"type":"input_text","text":"hi"}]},
          \(message)
        ] }
        """.utf8)
        XCTAssertEqual(try Policy.prepare(body, streaming: false), body)
    }

    func testRequiresModelAndNonemptyInputWithUser() {
        for json in [
            "", "[]", #"{"input":"hi"}"#, #"{"model":"","input":"hi"}"#,
            #"{"model":1,"input":"hi"}"#, #"{"model":"m"}"#, #"{"model":"m","input":""}"#,
            #"{"model":"m","input":" \n\t"}"#, #"{"model":"m","input":{}}"#,
            #"{"model":"m","input":[]}"#, #"{"model":"m","input":[{"role":"system","content":"hi"}]}"#
        ] { reject(json) }
    }

    func testEveryMessageAndTextBlockIsValidated() {
        for item in [
            "null", #"{"role":"tool","content":"x"}"#, #"{"role":"user","content":""}"#,
            #"{"role":"user","content":[]}"#, #"{"role":"user","content":"x","name":"n"}"#,
            #"{"role":"user","content":"x","type":"function_call"}"#,
            #"{"role":"assistant","content":[{"type":"input_text","text":"x"}]}"#,
            #"{"role":"user","content":[{"type":"output_text","text":"x"}]}"#,
            #"{"role":"user","content":[{"type":"input_image","text":"x"}]}"#,
            #"{"role":"user","content":[{"type":"input_text","text":""}]}"#,
            #"{"role":"user","content":[{"type":"input_text","text":"x","extra":1}]}"#
        ] {
            reject(#"{"model":"m","input":[{"role":"user","content":"hi"},\#(item)]}"#)
        }
    }

    func testAcceptsBoundedResponsesStreamingAndInjectsStoreFalse() throws {
        let raw = Data(#"{"model":"m","input":"hi","stream":true}"#.utf8)
        let prepared = try Policy.prepare(raw, streaming: true)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: prepared) as? [String: Any])
        XCTAssertEqual(object["stream"] as? Bool, true)
        XCTAssertEqual(object["store"] as? Bool, false)
        XCTAssertThrowsError(try Policy.prepare(Data(#"{"model":"m","input":"hi"}"#.utf8), streaming: true))
        XCTAssertThrowsError(try Policy.prepare(Data(#"{"model":"m","input":"hi","stream":false}"#.utf8), streaming: true))
    }

    func testRejectsStreamingStorageAndUnsupportedFields() {
        let body = Data(#"{"model":"m","input":"hi","stream":false}"#.utf8)
        XCTAssertThrowsError(try Policy.prepare(body, streaming: true))
        for field in [
            #""stream":true"#, #""stream":0"#, #""store":true"#, #""store":0"#,
            #""store":"false""#, #""instructions":42"#, #""unknown":null"#,
            #""tools":[]"#, #""previous_response_id":"prior""#, #""conversation":"thread""#,
            #""include":["reasoning.encrypted_content"]"#
        ] {
            reject(#"{"model":"m","input":"hi",\#(field)}"#)
        }
    }

    func testNumericBoundsAndBooleanDistinction() {
        for fields in [
            #""temperature":0,"top_p":0,"max_output_tokens":1"#,
            #""temperature":2,"top_p":1,"max_output_tokens":2147483647"#
        ] {
            let body = Data(#"{"model":"m","input":"hi",\#(fields)}"#.utf8)
            XCTAssertNoThrow(try Policy.prepare(body, streaming: false), fields)
        }
        for field in [
            #""temperature":-0.01"#, #""temperature":2.01"#, #""temperature":true"#,
            #""top_p":-0.01"#, #""top_p":1.01"#, #""top_p":false"#,
            #""max_output_tokens":0"#, #""max_output_tokens":1.5"#,
            #""max_output_tokens":true"#, #""max_output_tokens":2147483648"#
        ] {
            reject(#"{"model":"m","input":"hi",\#(field)}"#)
        }
    }

    func testByteLimitAppliesBeforeAndAfterStoreInsertion() throws {
        let body = Data(#"{"model":"m","input":"问"}"#.utf8)
        let prepared = try Policy.prepare(body, streaming: false)
        let limit = prepared.count
        XCTAssertGreaterThan(limit, body.count)
        XCTAssertNoThrow(try Policy.prepare(body, streaming: false, maximumBytes: limit))
        XCTAssertThrowsError(try Policy.prepare(body, streaming: false, maximumBytes: limit - 1))
        XCTAssertThrowsError(try Policy.prepare(prepared, streaming: false, maximumBytes: limit - 1))
    }

    func testResponsesHeadersReflectNativeInputRoleWithoutChatProjection() throws {
        let raw = Data(#"{"model":"m","input":[{"role":"user","content":"first"},{"role":"assistant","content":"continue"}]}"#.utf8)
        let body = try Policy.prepare(raw, streaming: false)
        var request = URLRequest(url: try XCTUnwrap(URL(string: "https://api.githubcopilot.com/responses")))
        try Policy.decorate(&request, data: body)
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Initiator"), "agent")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Copilot-Integration-Id"), "vscode-chat")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Openai-Intent"), "conversation-edits")
    }

    private func event(_ type: String, _ fields: [String: Any] = [:]) throws -> Data {
        var object = fields
        object["type"] = type
        let json = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        return Data(("event: \(type)\ndata: " + String(decoding: json, as: UTF8.self) + "\n\n").utf8)
    }

    func testResponsesStreamTrackerValidatesTextEventsAcrossArbitraryChunks() throws {
        let finalMessage: [String: Any] = ["id": "msg_1", "type": "message", "role": "assistant", "status": "completed",
            "content": [["type": "output_text", "text": "hello", "annotations": []]]]
        let events = [
            try event("response.created", ["sequence_number": 0, "response": ["id": "r1", "object": "response", "status": "in_progress", "store": false, "output": []]]),
            try event("response.output_item.added", ["sequence_number": 1, "output_index": 0,
                "item": ["id": "msg_1", "type": "message", "role": "assistant", "status": "in_progress", "content": []]]),
            try event("response.content_part.added", ["sequence_number": 2, "item_id": "msg_1", "output_index": 0,
                "content_index": 0, "part": ["type": "output_text", "text": "", "annotations": []]]),
            try event("response.output_text.delta", ["sequence_number": 3, "item_id": "msg_1", "output_index": 0,
                "content_index": 0, "delta": "hel"]),
            try event("response.output_text.delta", ["sequence_number": 4, "item_id": "msg_1", "output_index": 0,
                "content_index": 0, "delta": "lo"]),
            try event("response.completed", ["sequence_number": 5, "response": ["id": "r1", "object": "response",
                "status": "completed", "output": [finalMessage]]])
        ]
        var tracker = CopilotResponsesStreamTracker()
        let stream = events.reduce(into: Data()) { $0.append($1) }
        for byte in stream { tracker.consume(Data([byte])) }
        XCTAssertEqual(tracker.terminal, .completed)
        XCTAssertTrue(tracker.completed)
    }

    func testResponsesStreamTrackerTreatsIncompleteAndFailedAsTerminals() throws {
        let incomplete = try event("response.incomplete", ["sequence_number": 1,
            "response": ["id": "r2", "status": "incomplete", "output": []]])
        var tracker = CopilotResponsesStreamTracker(); tracker.consume(incomplete)
        XCTAssertEqual(tracker.terminal, .incomplete)
        XCTAssertTrue(tracker.completed)

        let failed = try event("response.failed", ["sequence_number": 1,
            "response": ["id": "r3", "status": "failed", "error": ["code": "server_error", "message": "offline"]]])
        tracker = CopilotResponsesStreamTracker(); tracker.consume(failed)
        XCTAssertEqual(tracker.terminal, .failed)
        XCTAssertTrue(tracker.completed)
    }

    func testResponsesStreamTrackerRejectsMissingTerminalToolStateAndPostTerminalData() throws {
        var tracker = CopilotResponsesStreamTracker()
        tracker.consume(try event("response.created", ["sequence_number": 0,
            "response": ["id": "r", "status": "in_progress", "output": []]]))
        XCTAssertFalse(tracker.completed, "Nonterminal events must not complete the stream")

        tracker = CopilotResponsesStreamTracker()
        tracker.consume(try event("response.output_item.added", ["sequence_number": 1, "output_index": 0,
            "item": ["id": "fc", "type": "function_call", "status": "in_progress", "name": "x", "arguments": "{}"]]))
        XCTAssertFalse(tracker.completed, "Tool output is outside the text-only subset")

        let final = try event("response.completed", ["sequence_number": 2, "response": ["status": "completed", "output": [[
            "type": "message", "role": "assistant", "status": "completed", "content": [["type": "output_text", "text": "ok"]]]]]])
        tracker = CopilotResponsesStreamTracker(); tracker.consume(final); XCTAssertTrue(tracker.completed)
        tracker.consume(Data("data: [DONE]\n\n".utf8))
        XCTAssertFalse(tracker.completed, "Responses cannot append Chat [DONE] after terminal")
    }

    func testResponsesStreamRejectsAmbiguousJSONAndInvalidEventsEvenBeforeAValidTerminal() throws {
        let end = try event("response.incomplete", ["sequence_number": 2, "response": ["status": "incomplete", "output": []]])
        let invalid: [String] = [
            "event: response.created\n\n",
            "event: response.created\ndata: {\"type\":\"response.created\",\"type\":\"response.created\",\"response\":{\"status\":\"in_progress\"}}\n\n",
            "event: response.created\ndata: {\"type\":\"response.created\",\"response\":{\"status\":\"in_progress\",\"sta\\u0074us\":\"in_progress\"}}\n\n",
            "event: response.created\ndata: {\"type\":\"response.in_progress\",\"response\":{\"status\":\"in_progress\"}}\n\n",
            "event: response.created\ndata: {\"type\":\"response.created\",\"response\":{\"status\":\"in_progress\"},}\n\n",
            "data: [DONE]\n\n"
        ]
        for raw in invalid {
            var tracker = CopilotResponsesStreamTracker()
            tracker.consume(Data(raw.utf8)); tracker.consume(end)
            XCTAssertTrue(tracker.invalid, raw)
            XCTAssertFalse(tracker.completed, raw)
        }
    }

    func testResponsesStreamTrackerAcceptsStandardFinalAnswerPhase() throws {
        var root: [String: Any] = ["status": "completed", "output": [[
            "id": "msg-final", "type": "message", "role": "assistant", "status": "completed",
            "phase": "final_answer", "content": [["type": "output_text", "text": "ok"]]
        ]]]
        XCTAssertEqual(try Policy.terminal(JSONSerialization.data(withJSONObject: root)), .completed)
        let frame = try event("response.completed", ["response": root])
        var tracker = CopilotResponsesStreamTracker(); tracker.consume(frame)
        XCTAssertTrue(tracker.completed)
        root["output"] = [["type": "message", "role": "assistant", "status": "completed",
            "phase": "final", "content": [["type": "output_text", "text": "ok"]]]]
        XCTAssertThrowsError(try Policy.terminal(JSONSerialization.data(withJSONObject: root)), "Legacy phase spelling must fail closed")
    }

    func testTerminalAcceptsCompletedTextAndIncompleteEmptyOutput() throws {
        let completed = #"{"status":"completed","error":null,"output":[\#(message)]}"#
        let incomplete = #"{"status":"incomplete","output":[]}"#
        XCTAssertEqual(try Policy.terminal(Data(completed.utf8)), .completed)
        XCTAssertEqual(try Policy.terminal(Data(incomplete.utf8)), .incomplete)
        XCTAssertEqual(try Policy.terminal(Data((completed + " \n").utf8)), .completed)
    }

    func testTerminalRejectsInvalidJSONStatusAndUpstreamErrors() {
        for json in [
            "[]", #"{"status":"incomplete","output":[],}"#,
            #"{"status":"incomplete","status":"incomplete","output":[]}"#,
            #"{"output":[\#(message)]}"#,
            #"{"status":"in_progress","output":[\#(message)]}"#,
            #"{"status":"failed","output":[\#(message)]}"#,
            #"{"status":"completed","error":{"message":"bad"},"output":[\#(message)]}"#,
            #"{"status":"incomplete","error":false,"output":[]}"#,
            #"{"status":"completed","previous_response_id":"secret-state","output":[\#(message)]}"#,
            #"{"status":"completed","reasoning_opaque":"seal","output":[\#(message)]}"#,
            #"{"status":"completed","output":[\#(message)],"unknown":"unreviewed state"}"#
        ] {
            XCTAssertThrowsError(try Policy.terminal(Data(json.utf8)), json)
        }
    }

    func testTerminalRejectsMalformedOrMixedOutput() {
        for output in [
            "{}", "[null]",
            #"[{"type":"message","role":"assistant","content":"ok"}]"#,
            #"[{"type":"message","role":"user","content":[{"type":"output_text","text":"ok"}]}]"#,
            #"[{"type":"message","role":"assistant","content":[{"type":"output_text","text":1}]}]"#,
            #"[\#(message),{"type":"function_call","name":"lookup","arguments":"{}"}]"#,
            #"[\#(message),{"type":"reasoning","summary":[]}]"#
        ] {
            let json = #"{"status":"completed","output":\#(output)}"#
            XCTAssertThrowsError(try Policy.terminal(Data(json.utf8)), json)
        }
    }
}
