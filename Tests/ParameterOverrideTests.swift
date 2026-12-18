import CoreFoundation
import Foundation
import XCTest
@testable import AllInIOS

final class ParameterOverrideTests: XCTestCase {
    private let protocols: [(ParameterProtocol, GatewayProtocol)] = [
        (.chat, .chat), (.messages, .messages), (.responses, .responses)
    ]

    private func set(_ kind: ParameterProtocol, _ path: String, _ value: ParameterValue) -> ParameterRule {
        ParameterRule(protocolKind: kind, path: path, action: .set, value: value)
    }

    private func remove(_ kind: ParameterProtocol, _ path: String) -> ParameterRule {
        ParameterRule(protocolKind: kind, path: path, action: .delete)
    }

    private func makeConfig(_ rules: [ParameterRule], enabled: Bool = true) -> GatewayConfig {
        var config = GatewayConfig()
        config.parameterOverrides = ParameterOverridePolicy(enabled: enabled, rules: rules)
        return config
    }

    private func request(_ body: [String: Any]) throws -> Data {
        var validRequest = body
        if validRequest["model"] == nil { validRequest["model"] = "m" }
        return try JSONSerialization.data(withJSONObject: validRequest, options: [.sortedKeys])
    }

    private func object(_ data: Data) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func assertUnchanged(_ result: ParameterOverrideResult, _ data: Data,
                                 file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(result.body, data, file: file, line: line)
        XCTAssertFalse(result.applied, file: file, line: line)
        XCTAssertTrue(result.responseHeaders.isEmpty, file: file, line: line)
    }

    private func assertApplied(_ result: ParameterOverrideResult, equals expected: [String: Any],
                               file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertTrue(result.applied, file: file, line: line)
        XCTAssertEqual(result.responseHeaders, ["X-AllIn-Middleware": "param-override"], file: file, line: line)
        var expectedRequest = expected
        if expectedRequest["model"] == nil { expectedRequest["model"] = "m" }
        XCTAssertTrue(NSDictionary(dictionary: try object(result.body)).isEqual(to: expectedRequest), file: file, line: line)
    }

    @discardableResult
    private func assertRejected(_ data: Data, kind: GatewayProtocol, config: GatewayConfig,
                                status: Int, secrets: [String] = [],
                                file: StaticString = #filePath, line: UInt = #line) -> String {
        var message = ""
        XCTAssertThrowsError(try ParameterOverrideMiddleware.apply(data, protocolKind: kind, config: config),
                             file: file, line: line) { error in
            guard let failure = error as? GatewayFailure else {
                XCTFail("Expected GatewayFailure", file: file, line: line)
                return
            }
            message = failure.message
            XCTAssertEqual(failure.status, status, file: file, line: line)
            let descriptions = [failure.message, String(describing: error), error.localizedDescription].joined(separator: " ")
            for secret in secrets {
                XCTAssertFalse(descriptions.contains(secret), "Error must not disclose request or rule text", file: file, line: line)
            }
        }
        return message
    }

    private func assertValidSet(_ kind: ParameterProtocol, gateway: GatewayProtocol, path: String,
                                value: ParameterValue, file: StaticString = #filePath, line: UInt = #line) throws {
        let rule = set(kind, path, value)
        let config = makeConfig([rule])
        XCTAssertTrue(try XCTUnwrap(config.parameterOverrides).isValid, file: file, line: line)
        let jsonValue: Any
        switch value {
        case .number(let number): jsonValue = number
        case .string(let string): jsonValue = string
        case .strings(let strings): jsonValue = strings
        }
        let parts = path.split(separator: ".").map(String.init)
        let expected: [String: Any] = parts.count == 1 ? [path: jsonValue] : [parts[0]: [parts[1]: jsonValue]]
        let result = try ParameterOverrideMiddleware.apply(Data(#"{"model":"m"}"#.utf8), protocolKind: gateway, config: config)
        try assertApplied(result, equals: expected, file: file, line: line)
    }

    func testInactivePoliciesPreserveExactBytesWithoutParsingOrMarker() throws {
        let bodies = [
            Data(" { \"model\" : \"m\", \"temperature\" : 1.00, \"vendor\" : true }\n".utf8),
            Data(#"{"model":"first","model":"second"}"#.utf8),
            Data(#"{"messages":["#.utf8), Data([0xFF, 0x00, 0xFE])
        ]
        let policies: [ParameterOverridePolicy?] = [nil, ParameterOverridePolicy(),
            ParameterOverridePolicy(enabled: false, rules: [set(.chat, "temperature", .number(0.5))])]
        for policy in policies {
            var config = GatewayConfig()
            config.parameterOverrides = policy
            for (_, kind) in protocols {
                for data in bodies {
                    assertUnchanged(try ParameterOverrideMiddleware.apply(data, protocolKind: kind, config: config), data)
                }
            }
        }
        // The bypass does not waive validation by the next middleware in the pipeline.
        XCTAssertThrowsError(try ContextBudget.apply(bodies[1], protocolKind: .chat, config: GatewayConfig())) { error in
            XCTAssertEqual((error as? GatewayFailure)?.status, 400)
        }
    }

    func testProtocolSpecificScalarAndArraySetsAndDeletesAreIsolated() throws {
        let rules = [set(.chat, "temperature", .number(1.75)), remove(.chat, "seed"),
            set(.chat, "stop", .strings(["END", "\n\n"])),
            set(.messages, "temperature", .number(0.25)), remove(.messages, "top_k"),
            set(.messages, "stop_sequences", .strings(["STOP"])),
            set(.responses, "temperature", .number(0.75)), remove(.responses, "max_output_tokens")]
        let body: [String: Any] = ["model": "native-model", "stream": true,
            "messages": [["role": "user", "content": "Keep me"]], "input": "Native input",
            "system": "Native system", "instructions": "Native instructions",
            "tools": [["name": "lookup"]], "metadata": ["keep": [1, 2]],
            "temperature": 1, "seed": 17, "top_k": 4, "max_output_tokens": 32,
            "stop": "old", "stop_sequences": ["old-sequence"]]
        for (kind, gateway) in protocols {
            var expected = body
            switch kind {
            case .chat:
                expected["temperature"] = 1.75; expected.removeValue(forKey: "seed")
                expected["stop"] = ["END", "\n\n"]
            case .messages:
                expected["temperature"] = 0.25; expected.removeValue(forKey: "top_k")
                expected["stop_sequences"] = ["STOP"]
            case .responses:
                expected["temperature"] = 0.75; expected.removeValue(forKey: "max_output_tokens")
            }
            let result = try ParameterOverrideMiddleware.apply(request(body), protocolKind: gateway, config: makeConfig(rules))
            try assertApplied(result, equals: expected)
        }
    }

    func testNestedResponsesRulesPreserveSiblingsAndCreateOnlySetParents() throws {
        let body: [String: Any] = ["model": "m", "input": "Hello", "metadata": ["request": "keep"],
            "reasoning": ["effort": "low", "summary": "auto", "metadata": ["keep": true]],
            "text": ["verbosity": "high", "format": ["type": "json_schema", "name": "keep"]]]
        let rules = [set(.responses, "reasoning.effort", .string("xhigh")), remove(.responses, "text.verbosity")]
        var expected = body
        expected["reasoning"] = ["effort": "xhigh", "summary": "auto", "metadata": ["keep": true]]
        expected["text"] = ["format": ["type": "json_schema", "name": "keep"]]
        try assertApplied(ParameterOverrideMiddleware.apply(request(body), protocolKind: .responses,
                                                            config: makeConfig(rules)), equals: expected)
        let create = makeConfig([set(.responses, "reasoning.effort", .string("high")),
                                 set(.responses, "text.verbosity", .string("low"))])
        try assertApplied(ParameterOverrideMiddleware.apply(Data(#"{"model":"m"}"#.utf8), protocolKind: .responses, config: create),
                          equals: ["reasoning": ["effort": "high"], "text": ["verbosity": "low"]])
        let delete = makeConfig([remove(.responses, "reasoning.effort"), remove(.responses, "text.verbosity")])
        for data in [Data(" { \"model\":\"m\" }\n".utf8), Data(#"{ "model":"m", "reasoning": {"summary":"auto"}, "text": {} }"#.utf8)] {
            assertUnchanged(try ParameterOverrideMiddleware.apply(data, protocolKind: .responses, config: delete), data)
        }
    }

    func testNonObjectNestedParentsAreRejectedRatherThanErased() throws {
        let secret = "REQUEST_PRIVATE_PARENT_91"
        let conflicts: [Any] = [NSNull(), secret, 7, true, ["not", "an", "object"]]
        for path in ["reasoning.effort", "text.verbosity"] {
            let parent = String(try XCTUnwrap(path.split(separator: ".").first))
            for value in conflicts {
                let data = try request([parent: value, "input": secret, "metadata": ["preserve": true]])
                for rule in [set(.responses, path, .string("low")), remove(.responses, path)] {
                    assertRejected(data, kind: .responses, config: makeConfig([rule]), status: 422, secrets: [secret])
                }
            }
        }
    }

    func testAllowedFieldBoundariesAndTypedValuesAreAccepted() throws {
        let numeric: [(ParameterProtocol, GatewayProtocol, String, Double, Double)] = [
            (.chat, .chat, "temperature", 0, 2), (.chat, .chat, "top_p", 0, 1),
            (.chat, .chat, "presence_penalty", -2, 2), (.chat, .chat, "frequency_penalty", -2, 2),
            (.chat, .chat, "seed", -2_147_483_648, 2_147_483_647),
            (.chat, .chat, "max_tokens", 1, 2_000_000), (.chat, .chat, "max_completion_tokens", 1, 2_000_000),
            (.messages, .messages, "temperature", 0, 1), (.messages, .messages, "top_p", 0, 1),
            (.messages, .messages, "top_k", 0, 2_147_483_647), (.messages, .messages, "max_tokens", 1, 2_000_000),
            (.responses, .responses, "temperature", 0, 2), (.responses, .responses, "top_p", 0, 1),
            (.responses, .responses, "max_output_tokens", 1, 2_000_000)
        ]
        for (kind, gateway, path, lower, upper) in numeric {
            for value in [lower, upper] {
                try assertValidSet(kind, gateway: gateway, path: path, value: .number(value))
            }
        }
        for effort in ["none", "minimal", "low", "medium", "high", "xhigh"] {
            try assertValidSet(.chat, gateway: .chat, path: "reasoning_effort", value: .string(effort))
            try assertValidSet(.responses, gateway: .responses, path: "reasoning.effort", value: .string(effort))
        }
        for verbosity in ["low", "medium", "high"] {
            try assertValidSet(.responses, gateway: .responses, path: "text.verbosity", value: .string(verbosity))
        }
        let utf8Limit = String(repeating: "😀", count: 1_024)
        XCTAssertEqual(utf8Limit.utf8.count, 4_096)
        for value: ParameterValue in [.string(utf8Limit), .strings([utf8Limit]), .strings(Array(repeating: "end", count: 16))] {
            try assertValidSet(.chat, gateway: .chat, path: "stop", value: value)
        }
        for value: ParameterValue in [.strings([utf8Limit]), .strings(Array(repeating: "end", count: 16))] {
            try assertValidSet(.messages, gateway: .messages, path: "stop_sequences", value: value)
        }
        // Zero and one must remain JSON numbers, never CFBoolean-backed values.
        let result = try ParameterOverrideMiddleware.apply(Data(#"{"model":"m"}"#.utf8), protocolKind: .chat,
            config: makeConfig([set(.chat, "seed", .number(0)), set(.chat, "temperature", .number(1))]))
        let rewritten = try object(result.body)
        for key in ["seed", "temperature"] {
            let value = try XCTUnwrap(rewritten[key] as? NSNumber)
            XCTAssertNotEqual(CFGetTypeID(value), CFBooleanGetTypeID())
        }
    }

    func testForbiddenPathsInvalidValuesAndBooleanCoercionsAreRejected() throws {
        let bodySecret = "REQUEST_SECRET_78"
        let ruleSecret = "RULE_SECRET_64"
        let data = try request(["model": bodySecret, "messages": [], "input": bodySecret])
        var invalid: [ParameterRule] = []
        let forbidden = ["model", "stream", "system", "messages", "tools", "input", "instructions", "metadata",
            "session", "session_id", "auth", "authorization", "headers.Authorization", "__proto__", "",
            "temperature.child", "Temperature", " temperature", "temperature ", "/temperature",
            "reasoning", "reasoning.summary", "reasoning..effort", "text", "text.format", "metadata.temperature"]
        for (kind, _) in protocols {
            for path in forbidden {
                invalid += [set(kind, path, .string(ruleSecret)), remove(kind, path)]
            }
        }
        let invalidValues: [(ParameterProtocol, String, [ParameterValue])] = [
            (.chat, "temperature", [.number(-0.01), .number(2.01), .number(.nan), .number(.infinity), .string("1"), .strings(["1"])]),
            (.chat, "top_p", [.number(-0.01), .number(1.01)]),
            (.chat, "presence_penalty", [.number(-2.01), .number(2.01)]),
            (.chat, "frequency_penalty", [.number(-2.01), .number(2.01)]),
            (.chat, "seed", [.number(-2_147_483_649), .number(2_147_483_648), .number(0.5)]),
            (.chat, "max_tokens", [.number(0), .number(2_000_001), .number(1.5)]),
            (.chat, "max_completion_tokens", [.number(0), .number(2_000_001), .number(1.5)]),
            (.chat, "stop", [.number(1), .strings([]), .strings(Array(repeating: "x", count: 17)),
                             .string(String(repeating: "😀", count: 1_025)), .strings([String(repeating: "a", count: 2_049), String(repeating: "b", count: 2_048)])]),
            (.chat, "reasoning_effort", [.string("HIGH"), .string(ruleSecret), .number(1)]),
            (.messages, "temperature", [.number(-0.01), .number(1.01)]),
            (.messages, "top_p", [.number(-0.01), .number(1.01)]),
            (.messages, "top_k", [.number(-1), .number(2_147_483_648), .number(1.5)]),
            (.messages, "max_tokens", [.number(0), .number(2_000_001), .number(1.5)]),
            (.messages, "stop_sequences", [.string("end"), .strings([]), .strings(Array(repeating: "x", count: 17)),
                                         .strings([String(repeating: "😀", count: 1_025)])]),
            (.responses, "temperature", [.number(-0.01), .number(2.01)]),
            (.responses, "top_p", [.number(-0.01), .number(1.01)]),
            (.responses, "max_output_tokens", [.number(0), .number(2_000_001), .number(1.5)]),
            (.responses, "reasoning.effort", [.string("HIGH"), .strings(["low"])]),
            (.responses, "text.verbosity", [.string("xhigh"), .string("Low"), .number(1)]),
            (.chat, "max_output_tokens", [.number(1)]), (.chat, "stop_sequences", [.strings(["end"])]),
            (.messages, "seed", [.number(1)]), (.messages, "reasoning_effort", [.string("low")]),
            (.responses, "max_tokens", [.number(1)]), (.responses, "stop", [.string("end")])
        ]
        for (kind, path, values) in invalidValues {
            invalid += values.map { set(kind, path, $0) }
        }
        invalid += [ParameterRule(protocolKind: .chat, path: "temperature", action: .set),
                    ParameterRule(protocolKind: .chat, path: "temperature", action: .delete, value: .number(1))]
        var fixedMessage: String?
        for rule in invalid {
            for enabled in [false, true] {
                XCTAssertFalse(ParameterOverridePolicy(enabled: enabled, rules: [rule]).isValid)
            }
            let message = assertRejected(data, kind: .chat, config: makeConfig([rule]), status: 422,
                                         secrets: [bodySecret, ruleSecret])
            if let fixedMessage { XCTAssertEqual(message, fixedMessage) } else { fixedMessage = message }
        }
        for value in ["true", "false", "null", #""1""#, "{}", "[1]"] {
            let json = "[{\"protocol\":\"chat\",\"path\":\"temperature\",\"action\":\"set\",\"value\":" + value + "}]"
            XCTAssertThrowsError(try ParameterOverridePolicy.decodeRules(json))
        }
    }

    func testPolicyRejectsEmptyEnabledDuplicateAndOversizedDrafts() throws {
        let defaults = ParameterOverridePolicy()
        XCTAssertFalse(defaults.enabled)
        XCTAssertTrue(defaults.rules.isEmpty)
        XCTAssertTrue(defaults.isValid)
        XCTAssertFalse(ParameterOverridePolicy(enabled: true).isValid)
        assertRejected(Data(#"{"model":"m"}"#.utf8), kind: .chat, config: makeConfig([]), status: 422)
        let first = set(.chat, "temperature", .number(0.5))
        let duplicate = [first, remove(.chat, "temperature")]
        let tooMany = Array(repeating: first, count: 65)
        // Both stop values meet their own 4096-byte limit, but JSON escaping exceeds the policy byte limit.
        let escaped = String(repeating: "\u{1}", count: 4_096)
        let oversized = [set(.chat, "stop", .string(escaped)),
                         set(.messages, "stop_sequences", .strings([escaped]))]
        XCTAssertGreaterThan(try JSONEncoder().encode(oversized).count, 32_768)
        for rules in [duplicate, tooMany, oversized] {
            for enabled in [false, true] {
                XCTAssertFalse(ParameterOverridePolicy(enabled: enabled, rules: rules).isValid)
            }
            assertRejected(Data(#"{"model":"m"}"#.utf8), kind: .responses, config: makeConfig(rules), status: 422)
        }
        let perProtocol = [set(.chat, "temperature", .number(0.5)), set(.messages, "temperature", .number(0.5)),
                           set(.responses, "temperature", .number(0.5))]
        XCTAssertTrue(ParameterOverridePolicy(enabled: true, rules: perProtocol).isValid)
    }

    func testRuleParserRequiresStrictArraySyntaxKeysActionsAndTypes() throws {
        let valid = #"[{"protocol":"chat","path":"temperature","action":"set","value":0.5},{"protocol":"chat","path":"stop","action":"set","value":["END","STOP"]},{"protocol":"messages","path":"top_k","action":"delete"},{"protocol":"responses","path":"text.verbosity","action":"set","value":"low"}]"#
        let expected = [set(.chat, "temperature", .number(0.5)), set(.chat, "stop", .strings(["END", "STOP"])),
                        remove(.messages, "top_k"), set(.responses, "text.verbosity", .string("low"))]
        XCTAssertEqual(try ParameterOverridePolicy.decodeRules(valid), expected)
        XCTAssertEqual(try ParameterOverridePolicy.decodeRules(" []\n"), [])
        let encoded = try JSONEncoder.allIn.encode(expected)
        XCTAssertEqual(try JSONDecoder.allIn.decode([ParameterRule].self, from: encoded), expected)
        let first = try XCTUnwrap((JSONSerialization.jsonObject(with: encoded) as? [[String: Any]])?.first)
        XCTAssertEqual(Set(first.keys), Set(["protocol", "path", "action", "value"]))
        XCTAssertEqual(first["protocol"] as? String, "chat")
        XCTAssertNil(first["protocolKind"])
        let invalid = [
            "", "null", "true", "{}", #"{"rules":[]}"#, "[1]", "[null]", "[{}]", "[", "[] []",
            #"[{"protocol":"chat","path":"temperature","action":"set","value":1},]"#,
            #"[/* comment */]"#,
            #"[{"protocolKind":"chat","path":"temperature","action":"set","value":1}]"#,
            #"[{"protocol":"CHAT","path":"temperature","action":"set","value":1}]"#,
            #"[{"protocol":"unknown","path":"temperature","action":"set","value":1}]"#,
            #"[{"protocol":"chat","path":"temperature","action":"replace","value":1}]"#,
            #"[{"protocol":"chat","path":"temperature","action":"set","value":1,"enabled":true}]"#,
            #"[{"protocol":"chat","path":1,"action":"set","value":1}]"#,
            #"[{"protocol":"chat","path":"temperature","action":"set"}]"#,
            #"[{"protocol":"chat","path":"temperature","action":"delete","value":1}]"#,
            #"[{"protocol":"chat","path":"stop","action":"set","value":["end",1]}]"#,
            #"[{"protocol":"chat","path":"seed","action":"set","value":1.5}]"#,
            #"[{"protocol":"chat","path":"model","action":"delete"}]"#
        ]
        for text in invalid { XCTAssertThrowsError(try ParameterOverridePolicy.decodeRules(text)) }
    }

    func testRuleParserRejectsDuplicateKeysAndEnforcesUTF8SourceLimit() throws {
        let duplicateKeys = [
            #"[{"protocol":"chat","protocol":"messages","path":"temperature","action":"set","value":1}]"#,
            #"[{"protocol":"chat","path":"temperature","p\u0061th":"top_p","action":"set","value":1}]"#,
            #"[{"protocol":"chat","path":"temperature","action":"delete","action":"set","value":1}]"#,
            #"[{"protocol":"chat","path":"temperature","action":"set","value":0,"value":1}]"#,
            #"[{"protocol":"chat","path":"stop","action":"set","value":{"secret":1,"secret":2}}]"#,
            #"[{"protocol":"chat","path":"top_p","action":"delete"},{"protocol":"chat","path":"top_p","action":"delete"}]"#
        ]
        for text in duplicateKeys { XCTAssertThrowsError(try ParameterOverridePolicy.decodeRules(text)) }
        let rule = #"[{"protocol":"chat","path":"temperature","action":"set","value":1}]"#
        let atLimit = rule + String(repeating: " ", count: 32_768 - rule.utf8.count)
        XCTAssertEqual(atLimit.utf8.count, 32_768)
        XCTAssertEqual(try ParameterOverridePolicy.decodeRules(atLimit), [set(.chat, "temperature", .number(1))])
        XCTAssertThrowsError(try ParameterOverridePolicy.decodeRules(atLimit + " "))
        let unicodeRule = #"[{"protocol":"chat","path":"stop","action":"set","value":"界"}]"#
        let unicodeAtLimit = unicodeRule + String(repeating: " ", count: 32_768 - unicodeRule.utf8.count)
        XCTAssertEqual(try ParameterOverridePolicy.decodeRules(unicodeAtLimit), [set(.chat, "stop", .string("界"))])
        XCTAssertThrowsError(try ParameterOverridePolicy.decodeRules(unicodeAtLimit + " "))
        let many = "[" + Array(repeating: String(rule.dropFirst().dropLast()), count: 65).joined(separator: ",") + "]"
        XCTAssertThrowsError(try ParameterOverridePolicy.decodeRules(many))
    }

    func testMalformedAndDuplicateRequestJSONIsRejectedBeforeRewrite() {
        let secret = "REQUEST_JSON_SECRET_51"
        let config = makeConfig([set(.chat, "temperature", .number(0.5)),
            set(.messages, "temperature", .number(0.5)), set(.responses, "temperature", .number(0.5))])
        let invalid = [
            #"{"temperature":0,"temperature":1}"#,
            #"{"temperature":0,"temperat\u0075re":1}"#,
            #"{"model":"first","model":"second","temperature":1}"#,
            #"{"metadata":{"secret":"REQUEST_JSON_SECRET_51","keep":1,"keep":2}}"#,
            #"{"messages":[{"role":"user","content":"first","content":"REQUEST_JSON_SECRET_51"}]}"#,
            #"{"private":"REQUEST_JSON_SECRET_51","temperature":"#,
            "[]", "null", "true"
        ]
        for (_, kind) in protocols {
            for text in invalid {
                assertRejected(Data(text.utf8), kind: kind, config: config, status: 400, secrets: [secret])
            }
        }
    }

    func testInputAndRewrittenBodiesBothRespectByteLimit() throws {
        let expanded = String(repeating: "界", count: 256)
        let cases: [(GatewayProtocol, [ParameterRule])] = [
            (.chat, [set(.chat, "stop", .string(expanded))]),
            (.messages, [set(.messages, "stop_sequences", .strings([expanded]))]),
            (.responses, [set(.responses, "reasoning.effort", .string("xhigh")),
                          set(.responses, "text.verbosity", .string("high"))])
        ]
        let data = Data(" { \"model\":\"m\", \"temperature\" : 0 }\n".utf8)
        for (kind, rules) in cases {
            var config = makeConfig(rules)
            let baseline = try ParameterOverrideMiddleware.apply(data, protocolKind: kind, config: config)
            XCTAssertGreaterThan(baseline.body.count, data.count)
            config.maxRequestBytes = data.count - 1
            assertRejected(data, kind: kind, config: config, status: 413)
            config.maxRequestBytes = baseline.body.count - 1
            XCTAssertGreaterThanOrEqual(config.maxRequestBytes, data.count)
            assertRejected(data, kind: kind, config: config, status: 413)
            config.maxRequestBytes = baseline.body.count
            let exact = try ParameterOverrideMiddleware.apply(data, protocolKind: kind, config: config)
            XCTAssertTrue(exact.applied)
            XCTAssertEqual(exact.body.count, config.maxRequestBytes)
            assertUnchanged(try ParameterOverrideMiddleware.apply(exact.body, protocolKind: kind, config: config), exact.body)
        }
        let shrinkingInput = try request(["stop": expanded])
        var deleting = makeConfig([remove(.chat, "stop")])
        deleting.maxRequestBytes = shrinkingInput.count - 1
        assertRejected(shrinkingInput, kind: .chat, config: deleting, status: 413)
    }

    func testNonmatchingAndSemanticNoOpRulesPreserveExactBytesAndAreIdempotent() throws {
        let data = Data((#" { "model":"m", "temperature" : 1.00, "top_p" : 0.50, "seed" : 0, "stop" : ["A", "B"], "metadata" : {"native":true}, "reasoning" : {"effort":"low", "summary":"auto"}, "text" : {"verbosity":"medium"} }"# + "\n").utf8)
        let noOps: [(GatewayProtocol, [ParameterRule])] = [
            (.chat, [set(.chat, "temperature", .number(1)), set(.chat, "top_p", .number(0.5)),
                     set(.chat, "seed", .number(0)), set(.chat, "stop", .strings(["A", "B"])), remove(.chat, "max_tokens")]),
            (.messages, [set(.messages, "temperature", .number(1)), remove(.messages, "top_k")]),
            (.responses, [set(.responses, "reasoning.effort", .string("low")),
                          set(.responses, "text.verbosity", .string("medium")), remove(.responses, "max_output_tokens")])
        ]
        for (kind, rules) in noOps {
            assertUnchanged(try ParameterOverrideMiddleware.apply(data, protocolKind: kind, config: makeConfig(rules)), data)
        }
        let chatOnly = makeConfig([set(.chat, "temperature", .number(0.75))])
        for kind: GatewayProtocol in [.messages, .responses] {
            assertUnchanged(try ParameterOverrideMiddleware.apply(data, protocolKind: kind, config: chatOnly), data)
        }
        let first = try ParameterOverrideMiddleware.apply(data, protocolKind: .chat, config: chatOnly)
        XCTAssertTrue(first.applied)
        assertUnchanged(try ParameterOverrideMiddleware.apply(first.body, protocolKind: .chat, config: chatOnly), first.body)
        // A JSON boolean must not compare equal to a numeric zero through NSNumber bridging.
        let boolean = Data(#"{"model":"m","temperature":true,"seed":false}"#.utf8)
        let numeric = try ParameterOverrideMiddleware.apply(boolean, protocolKind: .chat,
            config: makeConfig([set(.chat, "temperature", .number(1)), set(.chat, "seed", .number(0))]))
        try assertApplied(numeric, equals: ["temperature": 1, "seed": 0])
        let rewritten = try object(numeric.body)
        for key in ["temperature", "seed"] {
            XCTAssertNotEqual(CFGetTypeID(try XCTUnwrap(rewritten[key] as? NSNumber)), CFBooleanGetTypeID())
        }
    }

    func testSystemPromptThenParametersThenBudgetPreservesInstructionsAndOutputCaps() throws {
        let prompt = "Global safety rules"
        var config = makeConfig([
            set(.chat, "max_tokens", .number(4_096)), set(.chat, "max_completion_tokens", .number(2_048)),
            set(.chat, "temperature", .number(0.4)), set(.messages, "max_tokens", .number(4_096)),
            set(.messages, "temperature", .number(0.4)), set(.responses, "max_output_tokens", .number(4_096)),
            set(.responses, "reasoning.effort", .string("high"))
        ])
        config.systemPrompt = SystemPromptPolicy(enabled: true, text: prompt, mode: .prepend)
        config.maxContextTokens = 400
        config.maxOutputTokens = 64
        config.reserveOutputTokens = 64
        config.keepRecentMessages = 1
        let cases: [(GatewayProtocol, [String: Any], String)] = [
            (.chat, ["model": "m", "max_tokens": 8, "max_completion_tokens": 8, "messages": [
                ["role": "developer", "content": "Keep developer instructions"],
                ["role": "system", "content": "Client instructions"],
                ["role": "user", "content": String(repeating: "old history ", count: 500)],
                ["role": "assistant", "content": "Old answer"],
                ["role": "user", "content": "Newest question"]]], "max_tokens"),
            (.messages, ["model": "m", "system": "Client instructions", "max_tokens": 8,
                         "messages": [["role": "user", "content": "Newest question"]]], "max_tokens"),
            (.responses, ["model": "m", "instructions": "Client instructions", "input": "Newest question",
                          "max_output_tokens": 8], "max_output_tokens")
        ]
        for (kind, body, outputKey) in cases {
            let injected = try SystemPromptMiddleware.apply(request(body), protocolKind: kind, config: config)
            XCTAssertTrue(injected.applied)
            let overridden = try ParameterOverrideMiddleware.apply(injected.body, protocolKind: kind, config: config)
            XCTAssertTrue(overridden.applied)
            XCTAssertEqual(overridden.responseHeaders, ["X-AllIn-Middleware": "param-override"])
            XCTAssertEqual(try object(overridden.body)[outputKey] as? Int, 4_096)
            let budgeted = try ContextBudget.apply(overridden.body, protocolKind: kind, config: config)
            let final = try object(budgeted.body)
            XCTAssertEqual(final[outputKey] as? Int, 64)
            XCTAssertLessThanOrEqual(budgeted.inputTokenEstimate + 64, config.maxContextTokens)
            switch kind {
            case .chat:
                let messages = try XCTUnwrap(final["messages"] as? [[String: Any]])
                XCTAssertEqual(messages.first(where: { $0["role"] as? String == "system" })?["content"] as? String,
                               prompt + "\n\nClient instructions")
                XCTAssertEqual(messages.first(where: { $0["role"] as? String == "developer" })?["content"] as? String,
                               "Keep developer instructions")
                XCTAssertEqual(messages.last?["content"] as? String, "Newest question")
                XCTAssertEqual(budgeted.droppedMessages, 2)
                XCTAssertEqual(final["max_completion_tokens"] as? Int, 64)
                XCTAssertEqual(final["temperature"] as? Double, 0.4)
            case .messages:
                XCTAssertEqual(final["system"] as? String, prompt + "\n\nClient instructions")
                let messages = try XCTUnwrap(final["messages"] as? [[String: Any]])
                XCTAssertEqual(messages.last?["content"] as? String, "Newest question")
                XCTAssertEqual(final["temperature"] as? Double, 0.4)
            case .responses:
                XCTAssertEqual(final["instructions"] as? String, prompt + "\n\nClient instructions")
                XCTAssertEqual(final["input"] as? String, "Newest question")
                XCTAssertEqual((final["reasoning"] as? [String: Any])?["effort"] as? String, "high")
            }
        }
    }

    func testStopOverridesUseExactUTF8RatherThanUnicodeCanonicalEquality() throws {
        let original = "\u{00E9}"
        let desired = "e\u{0301}"
        XCTAssertEqual(original, desired, "Swift compares canonically equivalent strings as equal")
        XCTAssertNotEqual(Array(original.utf8), Array(desired.utf8))
        let cases: [(ParameterProtocol, GatewayProtocol, String, ParameterValue, Any)] = [
            (.chat, .chat, "stop", .string(desired), original),
            (.chat, .chat, "stop", .strings([desired]), [original]),
            (.messages, .messages, "stop_sequences", .strings([desired]), [original])
        ]
        for (kind, gateway, path, value, current) in cases {
            let data = try request([path: current])
            let config = makeConfig([set(kind, path, value)])
            let result = try ParameterOverrideMiddleware.apply(data, protocolKind: gateway, config: config)
            XCTAssertTrue(result.applied)
            let body = try object(result.body)
            let actual: String
            if let scalar = body[path] as? String { actual = scalar }
            else { actual = try XCTUnwrap((body[path] as? [String])?.first) }
            XCTAssertEqual(Array(actual.utf8), Array(desired.utf8))
            assertUnchanged(try ParameterOverrideMiddleware.apply(result.body, protocolKind: gateway, config: config), result.body)
        }
    }

    func testParameterPolicyChangesInvalidateSessionPreferences() throws {
        var store = SessionAffinityStore()
        let account = ProviderAccount(id: "a", secretRef: "s")
        let provider = Provider(id: "p", name: "P", endpoint: "https://example.invalid/v1", models: ["m"], accounts: [account])
        let target = SessionAffinityTarget(providerID: "p", endpoint: provider.endpoint, protocolKind: .openAI,
            model: "m", accountID: "a", secretRef: "s")
        let key = try XCTUnwrap(store.key(headers: ["x-session-id": "parameter-fixture"], body: [:], protocolKind: .chat, model: "p/m"))
        let policies: [ParameterOverridePolicy?] = [nil,
            ParameterOverridePolicy(enabled: true, rules: [set(.chat, "temperature", .number(0.25))]),
            ParameterOverridePolicy(enabled: true, rules: [set(.chat, "temperature", .number(0.75))]),
            ParameterOverridePolicy(enabled: false, rules: [set(.chat, "temperature", .number(0.75))])]
        var previous: Data?
        for (index, policy) in policies.enumerated() {
            let fingerprint = store.observeConfiguration(enabled: true, providers: [provider], groups: [], parameterOverrides: policy)
            if let previous { XCTAssertNotEqual(fingerprint, previous) }
            let time = TimeInterval(index + 20)
            XCTAssertNil(store.target(for: key, now: time))
            let reservation = try XCTUnwrap(store.reserve(key, configuration: fingerprint, now: time, proposedTarget: { target }).0)
            store.bind(reservation, target: target, configuration: fingerprint, now: time)
            XCTAssertEqual(store.target(for: key, now: time), target)
            previous = fingerprint
        }
    }

    func testLegacyGatewayConfigurationDefaultsOffAndPoliciesRoundTrip() throws {
        let legacy = Data(#"{"port":3425,"enabled":false,"maxRequestBytes":8388608,"timeoutSeconds":120,"requestsPerMinute":0,"maxConcurrentRequests":16,"allowBareModelNames":false}"#.utf8)
        let old = try JSONDecoder.allIn.decode(GatewayConfig.self, from: legacy)
        XCTAssertNil(old.parameterOverrides)
        XCTAssertNil(GatewayConfig().parameterOverrides)
        let oldAgain = try JSONDecoder.allIn.decode(GatewayConfig.self, from: JSONEncoder.allIn.encode(old))
        XCTAssertNil(oldAgain.parameterOverrides)
        let explicitNull = Data(#"{"parameterOverrides":null}"#.utf8)
        XCTAssertNil(try JSONDecoder.allIn.decode(GatewayConfig.self, from: explicitNull).parameterOverrides)
        let rules = [set(.chat, "temperature", .number(0.5)), set(.chat, "stop", .strings(["END"])),
                     remove(.messages, "top_k"), set(.responses, "reasoning.effort", .string("high"))]
        for enabled in [false, true] {
            let policy = ParameterOverridePolicy(enabled: enabled, rules: rules)
            let decodedPolicy = try JSONDecoder.allIn.decode(ParameterOverridePolicy.self,
                                                              from: JSONEncoder.allIn.encode(policy))
            XCTAssertEqual(decodedPolicy, policy)
            XCTAssertEqual(Set([decodedPolicy, policy]).count, 1)
            var config = old
            config.parameterOverrides = policy
            let data = try JSONEncoder.allIn.encode(config)
            XCTAssertNotNil(try object(data)["parameterOverrides"] as? [String: Any])
            let restored = try JSONDecoder.allIn.decode(GatewayConfig.self, from: data)
            XCTAssertEqual(restored.parameterOverrides, policy)
            XCTAssertEqual(restored.port, old.port)
            XCTAssertEqual(restored.enabled, old.enabled)
            XCTAssertEqual(restored.maxRequestBytes, old.maxRequestBytes)
            XCTAssertEqual(restored.maxContextTokens, old.maxContextTokens)
            XCTAssertEqual(restored.systemPrompt, old.systemPrompt)
        }
    }
}
