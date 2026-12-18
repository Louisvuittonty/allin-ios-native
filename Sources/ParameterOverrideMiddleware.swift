import Foundation

struct ParameterOverrideResult {
    let body: Data
    let applied: Bool
    var responseHeaders: [String: String] { applied ? ["X-AllIn-Middleware": "param-override"] : [:] }
}

enum ParameterOverrideMiddleware {
    static func apply(_ data: Data, protocolKind: GatewayProtocol, config: GatewayConfig) throws -> ParameterOverrideResult {
        guard let policy = config.parameterOverrides else { return ParameterOverrideResult(body: data, applied: false) }
        guard policy.isValid else { throw GatewayFailure(422, "invalid parameter override configuration") }
        guard policy.enabled else { return ParameterOverrideResult(body: data, applied: false) }
        guard data.count <= config.maxRequestBytes else { throw GatewayFailure(413, "request exceeds configured body limit") }
        var body = try GatewayJSONDocument(data).object
        let rules = policy.rules.filter { $0.protocolKind.gatewayProtocol == protocolKind }
        var changed = false
        for rule in rules {
            let parts = rule.path.split(separator: ".").map(String.init)
            if try mutate(&body, path: parts[...], rule: rule) { changed = true }
        }
        guard changed else { return ParameterOverrideResult(body: data, applied: false) }
        let output = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        guard output.count <= config.maxRequestBytes else { throw GatewayFailure(413, "overridden request exceeds configured body limit") }
        return ParameterOverrideResult(body: output, applied: true)
    }

    private static func mutate(_ body: inout [String: Any], path: ArraySlice<String>, rule: ParameterRule) throws -> Bool {
        guard let key = path.first else { throw GatewayFailure(422, "invalid parameter override path") }
        if path.count == 1 {
            if rule.action == .delete { return body.removeValue(forKey: key) != nil }
            guard let value = rule.value else { throw GatewayFailure(422, "missing parameter override value") }
            if let current = body[key], matches(current, value: value) { return false }
            body[key] = value.jsonObject
            return true
        }
        var child: [String: Any]
        if let current = body[key] {
            guard let object = current as? [String: Any] else {
                throw GatewayFailure(422, "parameter override cannot safely traverse this request shape")
            }
            child = object
        } else {
            guard rule.action == .set else { return false }
            child = [:]
        }
        guard try mutate(&child, path: path.dropFirst(), rule: rule) else { return false }
        body[key] = child
        return true
    }

    private static func matches(_ current: Any, value: ParameterValue) -> Bool {
        switch value {
        case .number(let desired):
            guard ProtocolBridge.boolean(current) == nil, let n = current as? NSNumber else { return false }
            return n.doubleValue == desired
        case .string(let desired):
            guard let original = current as? String else { return false }
            return original.utf8.elementsEqual(desired.utf8)
        case .strings(let desired):
            guard let original = current as? [String], original.count == desired.count else { return false }
            return zip(original, desired).allSatisfy { $0.0.utf8.elementsEqual($0.1.utf8) }
        }
    }
}
