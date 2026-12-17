import Foundation
import Network

struct GatewayFailure: Error {
    let status: Int
    let message: String
    init(_ status: Int, _ message: String) { self.status = status; self.message = message }
}

struct IncomingRequest {
    let method: String
    let path: String
    let headers: [String: String]
    let body: Data
}

/// One HTTP/1.1 request per connection. Chunked uploads and pipelining are intentionally unsupported.
struct HTTPParser {
    static let maximumHeaderBytes = 16 * 1024
    static let hardBodyLimit = 8 * 1024 * 1024
    let maximumBodyBytes: Int
    private var buffer = Data()
    private var head: (String, String, [String: String], Int, Int)?
    private var finished = false

    init(maximumBodyBytes: Int = HTTPParser.hardBodyLimit) {
        self.maximumBodyBytes = max(0, min(Self.hardBodyLimit, maximumBodyBytes))
    }

    var parsedHead: IncomingRequest? {
        head.map { IncomingRequest(method: $0.0, path: $0.1, headers: $0.2, body: Data()) }
    }

    mutating func append(_ data: Data, endOfStream: Bool = false,
                         validateHead: ((IncomingRequest) throws -> Void)? = nil) throws -> IncomingRequest? {
        guard !finished else { throw GatewayFailure(400, "pipelining is not supported") }
        guard data.count <= Self.maximumHeaderBytes + maximumBodyBytes - buffer.count else {
            throw GatewayFailure(413, "request too large")
        }
        buffer.append(data)
        if head == nil {
            if let separator = buffer.range(of: Data("\r\n\r\n".utf8)) {
                guard separator.upperBound <= Self.maximumHeaderBytes else { throw GatewayFailure(431, "headers too large") }
                head = try parseHead(Data(buffer[..<separator.lowerBound]), offset: separator.upperBound)
                if let metadata = parsedHead { try validateHead?(metadata) }
                if let count = head?.3, count > maximumBodyBytes { throw GatewayFailure(413, "request body too large") }
            } else {
                guard buffer.count < Self.maximumHeaderBytes else { throw GatewayFailure(431, "headers too large") }
            }
        }
        if let (method, path, headers, count, offset) = head {
            let received = buffer.count - offset
            guard received <= count else { throw GatewayFailure(400, "unexpected bytes after request") }
            if received == count {
                finished = true
                return IncomingRequest(method: method, path: path, headers: headers,
                                       body: buffer.subdata(in: offset..<buffer.count))
            }
        }
        if endOfStream { throw GatewayFailure(400, "incomplete request") }
        return nil
    }

    private func parseHead(_ data: Data, offset: Int) throws -> (String, String, [String: String], Int, Int) {
        guard data.allSatisfy({ $0 == 9 || $0 == 10 || $0 == 13 || (32...126).contains($0) }),
              let text = String(data: data, encoding: .ascii) else { throw GatewayFailure(400, "invalid headers") }
        let lines = text.components(separatedBy: "\r\n")
        guard lines.count <= 65, lines.allSatisfy({ $0.utf8.count <= 4096 }), let first = lines.first else {
            throw GatewayFailure(431, "header limits exceeded")
        }
        let parts = first.components(separatedBy: " ")
        guard parts.count == 3, parts[2] == "HTTP/1.1", !parts[0].isEmpty,
              parts[0].utf8.allSatisfy({ (65...90).contains($0) }),
              parts[1].hasPrefix("/"), !parts[1].hasPrefix("//"), parts[1].utf8.allSatisfy({ (33...126).contains($0) }),
              !parts[1].contains(where: { "?#%\\".contains($0) }),
              !parts[1].components(separatedBy: "/").contains(where: { $0 == "." || $0 == ".." }) else {
            throw GatewayFailure(400, "invalid request line")
        }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { throw GatewayFailure(400, "invalid header") }
            let name = String(line[..<colon]).lowercased()
            let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .init(charactersIn: " \t"))
            guard Self.validHeaderName(name), headers[name] == nil,
                  value.utf8.allSatisfy({ $0 == 9 || (32...126).contains($0) }) else {
                throw GatewayFailure(400, "duplicate or invalid header")
            }
            headers[name] = value
        }
        guard headers["host"]?.isEmpty == false else { throw GatewayFailure(400, "Host required") }
        // Reject all transfer coding, even with a Content-Length. No TE/CL ambiguity survives.
        guard headers["transfer-encoding"] == nil, headers["trailer"] == nil,
              headers["upgrade"] == nil, headers["content-encoding"] == nil else {
            throw GatewayFailure(400, "unsupported request framing")
        }
        guard headers["expect"] == nil else { throw GatewayFailure(417, "Expect is unsupported") }
        var count = 0
        if let length = headers["content-length"] {
            guard !length.isEmpty, length.count <= 10, length.utf8.allSatisfy({ (48...57).contains($0) }),
                  let parsed = Int(length) else { throw GatewayFailure(400, "invalid Content-Length") }
            count = parsed
        } else if parts[0] == "POST" { throw GatewayFailure(411, "Content-Length required") }
        guard parts[0] == "POST" || count == 0 else { throw GatewayFailure(400, "unexpected request body") }
        return (parts[0], parts[1], headers, count, offset)
    }

    static func validHeaderName(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) ||
            (97...122).contains($0) || "!#$%&'*+-.^_`|~".utf8.contains($0) }
    }
}

struct GatewayAccessPolicy {
    static func constantTimeEqual(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        // Int length differences cannot alias modulo 256.
        var difference = x.count ^ y.count
        for i in 0..<max(x.count, y.count) {
            difference |= Int((i < x.count ? x[i] : 0) ^ (i < y.count ? y[i] : 0))
        }
        return difference == 0 && !y.isEmpty
    }

    static func authenticated(_ headers: [String: String], key: String) -> Bool {
        var values: [String] = []
        if let auth = headers["authorization"] {
            guard auth.lowercased().hasPrefix("bearer ") else { return false }
            let token = String(auth.dropFirst(7))
            guard !token.isEmpty, !token.contains(where: { $0.isWhitespace }) else { return false }
            values.append(token)
        }
        if let apiKey = headers["x-api-key"] { values.append(apiKey) }
        return !values.isEmpty && values.map { constantTimeEqual($0, key) }.reduce(true, { $0 && $1 })
    }

    static func cors(_ headers: [String: String], port: UInt16) throws -> [String: String] {
        guard let authority = headers["host"], let target = URLComponents(string: "http://" + authority),
              let host = target.host?.lowercased(), target.user == nil, target.password == nil,
              target.path.isEmpty, target.query == nil, target.fragment == nil,
              (target.port ?? 80) == Int(port), numericOrLocal(host) else {
            throw GatewayFailure(403, "Host not allowed")
        }
        if let site = headers["sec-fetch-site"], !["same-origin", "none"].contains(site) {
            throw GatewayFailure(403, "cross-origin request forbidden")
        }
        guard let origin = headers["origin"] else { return [:] }
        guard let parsed = URLComponents(string: origin), parsed.scheme == "http", parsed.user == nil,
              parsed.password == nil, parsed.path.isEmpty, parsed.query == nil, parsed.fragment == nil,
              parsed.host?.lowercased() == host, (parsed.port ?? 80) == Int(port) else {
            throw GatewayFailure(403, "cross-origin request forbidden")
        }
        return ["Access-Control-Allow-Origin": origin, "Vary": "Origin"]
    }

    static func numericOrLocal(_ raw: String) -> Bool {
        let host = raw.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        return host == "localhost" || IPv4Address(host) != nil || IPv6Address(host) != nil
    }
}

/// Reject duplicate JSON keys and excessive nesting, and retain the exact native bytes outside model.
struct GatewayJSONDocument {
    let object: [String: Any]
    let raw: Data
    let modelRange: Range<Int>

    init(_ data: Data) throws {
        var scanner = GatewayJSONScanner(bytes: Array(data))
        try scanner.value(depth: 0)
        scanner.whitespace()
        guard scanner.index == data.count, let range = scanner.modelRange,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let model = object["model"] as? String, !model.isEmpty, model.utf8.count <= 512 else {
            throw GatewayFailure(400, "JSON object with a nonempty model required")
        }
        self.object = object; raw = data; modelRange = range
    }

    func replacingModel(_ model: String) throws -> Data {
        if object["model"] as? String == model { return raw }
        let encoded = try JSONSerialization.data(withJSONObject: model, options: [.fragmentsAllowed])
        var data = Data(raw[..<modelRange.lowerBound]); data.append(encoded)
        data.append(raw[modelRange.upperBound...]); return data
    }
}

struct GatewayJSONScanner {
    let bytes: [UInt8]
    let maximumFields: Int
    var index = 0
    var fields = 0
    init(bytes: [UInt8], maximumFields: Int = 16_384) {
        self.bytes = bytes
        self.maximumFields = maximumFields
    }
    var modelRange: Range<Int>?
    mutating func whitespace() {
        while index < bytes.count && [9, 10, 13, 32].contains(bytes[index]) { index += 1 }
    }
    mutating func value(depth: Int) throws {
        guard depth <= 64 else { throw GatewayFailure(400, "JSON nesting limit exceeded") }
        whitespace()
        guard index < bytes.count else { throw GatewayFailure(400, "invalid JSON") }
        switch bytes[index] {
        case 123:
            index += 1; whitespace(); var keys = Set<String>()
            if consume(125) { return }
            while true {
                whitespace(); let keyRange = try string()
                guard let key = try? JSONSerialization.jsonObject(with: Data(bytes[keyRange]), options: [.fragmentsAllowed]) as? String,
                      keys.insert(key).inserted else { throw GatewayFailure(400, "duplicate or invalid JSON key") }
                fields += 1
                guard fields <= maximumFields else { throw GatewayFailure(400, "JSON field limit exceeded") }
                whitespace(); guard consume(58) else { throw GatewayFailure(400, "invalid JSON") }
                whitespace(); let start = index
                try value(depth: depth + 1)
                if depth == 0 && key == "model" { modelRange = start..<index }
                whitespace(); if consume(125) { return }
                guard consume(44) else { throw GatewayFailure(400, "invalid JSON") }
            }
        case 91:
            index += 1; whitespace(); if consume(93) { return }
            while true {
                try value(depth: depth + 1); whitespace(); if consume(93) { return }
                guard consume(44) else { throw GatewayFailure(400, "invalid JSON") }
            }
        case 34: _ = try string()
        default:
            let start = index
            while index < bytes.count && ![9, 10, 13, 32, 44, 93, 125].contains(bytes[index]) { index += 1 }
            guard index > start else { throw GatewayFailure(400, "invalid JSON") }
        }
    }
    mutating func consume(_ byte: UInt8) -> Bool {
        guard index < bytes.count, bytes[index] == byte else { return false }
        index += 1; return true
    }
    mutating func string() throws -> Range<Int> {
        let start = index
        guard consume(34) else { throw GatewayFailure(400, "invalid JSON string") }
        while index < bytes.count {
            let byte = bytes[index]; index += 1
            if byte == 34 { return start..<index }
            if byte == 92 {
                guard index < bytes.count else { throw GatewayFailure(400, "invalid JSON escape") }
                index += 1
            } else if byte < 32 { throw GatewayFailure(400, "invalid JSON string") }
        }
        throw GatewayFailure(400, "unterminated JSON string")
    }
}

/// Runs synchronously as soon as the header delimiter is seen, before any further receive.
struct GatewayIngressPolicy {
    static func authorize(_ request: IncomingRequest, config: GatewayRuntimeConfig, port: UInt16) throws {
        _ = try GatewayAccessPolicy.cors(request.headers, port: port)
        guard config.state.gateway.enabled else { throw GatewayFailure(503, "gateway disabled") }
        let inference = GatewayProtocol.inbound(request.path) != nil
        guard inference || request.path == "/v1/models" || request.path == "/api/health" || request.path == "/api/status" else {
            throw GatewayFailure(404, "route not found")
        }
        if request.method == "OPTIONS" {
            guard request.headers["origin"] != nil else { throw GatewayFailure(403, "Origin required for preflight") }
            return
        }
        guard request.method == (inference ? "POST" : "GET") else { throw GatewayFailure(405, "method not allowed") }
        if request.path != "/api/health" {
            guard GatewayAccessPolicy.authenticated(request.headers, key: config.gatewayKey) else {
                throw GatewayFailure(401, "invalid API key")
            }
        }
        if inference {
            guard request.headers["content-type"]?.components(separatedBy: ";")[0].lowercased().trimmingCharacters(in: .whitespaces) == "application/json" else {
                throw GatewayFailure(400, "application/json required")
            }
        }
    }
}
