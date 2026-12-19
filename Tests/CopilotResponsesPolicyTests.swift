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
