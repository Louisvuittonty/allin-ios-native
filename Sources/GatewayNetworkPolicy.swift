import Foundation
import Network

/// Global outbound routing for provider requests. The legacy nil value means direct
/// (the pre-policy behavior); a proxy never receives loopback gateway traffic.
enum GatewayNetworkMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case direct
    case systemDefault
    case httpProxy

    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .direct: return "直连"
        case .systemDefault: return "跟随系统"
        case .httpProxy: return "HTTP 代理"
        }
    }
}

struct GatewayNetworkPolicy: Codable, Hashable, Sendable {
    var mode: GatewayNetworkMode = .direct
    var host: String = ""
    var port: Int = 8080

    private enum CodingKeys: String, CodingKey { case mode, host, port }

    var isValid: Bool {
        guard (1...65535).contains(port), host.utf8.count <= 253,
              host == host.trimmingCharacters(in: .whitespacesAndNewlines),
              !host.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7f }) else { return false }
        switch mode {
        case .direct, .systemDefault:
            return host.isEmpty
        case .httpProxy:
            return Self.validHost(host)
        }
    }

    /// Invalid settings never silently fall back to direct. This check also runs
    /// before authorization, rate-slot reservation, or inference dispatch.
    func validate(ownPort: UInt16) throws {
        guard isValid else { throw GatewayFailure(422, "invalid inference network policy") }
        // Reject the listener port regardless of hostname: DNS aliases may resolve locally.
        guard mode != .httpProxy || port != Int(ownPort) else {
            throw GatewayFailure(422, "proxy port must differ from this gateway listener")
        }
    }

    /// Only inference sessions use this snapshot; login/catalog/quota sessions are unchanged.
    /// Loopback upstreams stay local. Explicit CONNECT proxies cannot fail over to direct.
    func apply(to configuration: URLSessionConfiguration, for url: URL?) throws {
        guard isValid, let url, let targetHost = url.host, !targetHost.isEmpty else {
            throw GatewayFailure(422, "invalid inference network configuration")
        }
        configuration.proxyConfigurations = []
        if Self.isLoopback(targetHost) || mode == .direct {
            configuration.connectionProxyDictionary = Self.directDictionary()
            return
        }
        switch mode {
        case .direct:
            configuration.connectionProxyDictionary = Self.directDictionary()
        case .systemDefault:
            configuration.connectionProxyDictionary = nil
        case .httpProxy:
            guard let proxyPort = NWEndpoint.Port(rawValue: UInt16(port)) else {
                throw GatewayFailure(422, "invalid proxy port")
            }
            var proxy = ProxyConfiguration(httpCONNECTProxy: .hostPort(host: NWEndpoint.Host(host), port: proxyPort))
            proxy.allowFailover = false
            configuration.connectionProxyDictionary = nil
            configuration.proxyConfigurations = [proxy]
        }
    }

    static func directDictionary() -> [AnyHashable: Any] {
        ["HTTPEnable": 0, "HTTPSEnable": 0, "SOCKSEnable": 0,
         "ProxyAutoConfigEnable": 0, "ProxyAutoDiscoveryEnable": 0]
    }

    static func validHost(_ raw: String) -> Bool {
        guard !raw.isEmpty, raw.utf8.count <= 253,
              raw == raw.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.contains(where: { $0 == "/" || $0 == "\\" || $0 == "@" || $0 == "?" || $0 == "#" || $0 == "%" }),
              !raw.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7f }) else { return false }
        if raw.contains(":") {
            guard let address = IPv6Address(raw) else { return false }
            return address.rawValue.contains { $0 != 0 }
        }
        let ascii = Array(raw.utf8)
        if ascii.allSatisfy({ (48...57).contains($0) || $0 == 46 }) {
            // Reject abbreviated/octal/hex numeric addresses with ambiguous loopback meaning.
            let parts = raw.split(separator: ".", omittingEmptySubsequences: false)
            return parts.count == 4 && parts.allSatisfy {
                !$0.isEmpty && ($0.count == 1 || $0.first != "0") &&
                    (0...255).contains(Int($0) ?? -1)
            } && raw != "0.0.0.0"
        }
        let labels = raw.split(separator: ".", omittingEmptySubsequences: false)
        return labels.allSatisfy { label in
            !label.isEmpty && label.utf8.count <= 63 && label.first != "-" && label.last != "-" &&
                label.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) ||
                    (97...122).contains($0) || $0 == 45 }
        }
    }

    static func isLoopback(_ raw: String) -> Bool {
        let host = raw.trimmingCharacters(in: CharacterSet(charactersIn: "[]")).lowercased()
        if host == "localhost" || host == "localhost." || host.hasSuffix(".localhost") { return true }
        if let ipv6 = IPv6Address(host) {
            let bytes = Array(ipv6.rawValue)
            if bytes.count == 16 {
                if bytes.dropLast().allSatisfy({ $0 == 0 }) && bytes.last == 1 { return true }
                if bytes.prefix(10).allSatisfy({ $0 == 0 }) && bytes[10] == 255 && bytes[11] == 255 {
                    return bytes[12] == 127
                }
            }
        }
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 4 && parts.first == "127" &&
            parts.allSatisfy { !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } &&
                (0...255).contains(Int($0) ?? -1) }
    }
}
