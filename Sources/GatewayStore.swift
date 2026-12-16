import Foundation
import Combine

@MainActor
final class GatewayStore: ObservableObject {
    @Published private(set) var state: PersistentState
    @Published private(set) var isRunning = false
    @Published private(set) var lastServerError: String?
    @Published var gatewayKey: String
    private var server: GatewayHTTPServer?

    init() {
        try? FileManager.default.createDirectory(at: LocalPaths.support, withIntermediateDirectories: true)
        if let data = try? Data(contentsOf: LocalPaths.state),
           let restored = try? JSONDecoder.allIn.decode(PersistentState.self, from: data) {
            state = restored
        } else {
            state = PersistentState()
        }
        if let key = SecretStore.shared.read("gateway-key"), !key.isEmpty {
            gatewayKey = key
        } else {
            gatewayKey = Self.makeKey()
            SecretStore.shared.write(gatewayKey, for: "gateway-key")
        }
        if state.gateway.enabled { start() }
    }

    var enabledProviderCount: Int { state.providers.filter { $0.enabled && $0.accounts.contains(where: \.enabled) }.count }
    var modelCount: Int { state.providers.filter(\.enabled).flatMap(\.models).count }
    var totalRequests: Int { state.usage.count }
    var totalTokens: Int { state.usage.reduce(0) { $0 + $1.inputTokens + $1.outputTokens } }
    var recentFailures: Int { state.usage.filter { $0.statusCode >= 400 }.count }

    func snapshot() -> PersistentState { state }
    func runtimeConfig() -> GatewayRuntimeConfig {
        var secrets: [String: String] = [:]
        for p in state.providers {
            for a in p.accounts {
                if let value = SecretStore.shared.read("provider-secret-\(a.secretRef)"), !value.isEmpty {
                    secrets[a.secretRef] = value
                }
            }
        }
        return GatewayRuntimeConfig(state: state, gatewayKey: gatewayKey, secrets: secrets)
    }

    func start() {
        guard server == nil else { return }
        do {
            let port = UInt16(max(1024, min(65535, state.gateway.port)))
            let instance = try GatewayHTTPServer(port: port,
                configuration: { [weak self] in
                    guard let self else { return nil }
                    return await self.runtimeConfig()
                },
                usage: { [weak self] record in await self?.recordUsage(record) },
                status: { [weak self] running, error in
                    Task { @MainActor in self?.isRunning = running; self?.lastServerError = error }
                })
            try instance.start()
            server = instance
            state.gateway.enabled = true
            isRunning = true
            lastServerError = nil
            appendLog("网关已启动，监听端口 \(port)")
            persist()
        } catch {
            lastServerError = error.localizedDescription
            isRunning = false
            appendLog("启动失败：\(error.localizedDescription)")
        }
    }

    func stop() {
        server?.stop(); server = nil
        state.gateway.enabled = false
        isRunning = false
        appendLog("网关已停止")
        persist()
    }

    func toggleGateway() { isRunning ? stop() : start() }

    func setPort(_ port: Int) {
        let valid = max(1024, min(65535, port))
        let wasRunning = isRunning
        if wasRunning { stop() }
        state.gateway.port = valid
        persist()
        if wasRunning { start() }
    }

    func saveProvider(_ incoming: Provider, apiKey: String) {
        var provider = incoming
        if provider.accounts.isEmpty { provider.accounts = [ProviderAccount(name: "API Key")] }
        if !apiKey.isEmpty, let ref = provider.accounts.first?.secretRef {
            SecretStore.shared.write(apiKey, for: "provider-secret-\(ref)")
        }
        if let i = state.providers.firstIndex(where: { $0.id == provider.id }) {
            state.providers[i] = provider
        } else { state.providers.append(provider) }
        appendLog("已保存供应商：\(provider.name)")
        persist()
    }

    func deleteProvider(_ id: String) {
        guard let provider = state.providers.first(where: { $0.id == id }) else { return }
        provider.accounts.forEach { SecretStore.shared.delete("provider-secret-\($0.secretRef)") }
        state.providers.removeAll { $0.id == id }
        state.groups.indices.forEach { i in state.groups[i].members.removeAll { $0.providerID == id } }
        persist()
    }

    func updateProvider(_ provider: Provider) {
        guard let i = state.providers.firstIndex(where: { $0.id == provider.id }) else { return }
        state.providers[i] = provider; persist()
    }

    func providerKey(_ provider: Provider) -> String {
        guard let ref = provider.accounts.first?.secretRef else { return "" }
        return SecretStore.shared.read("provider-secret-\(ref)") ?? ""
    }

    func saveGroup(_ group: RouteGroup) {
        if let i = state.groups.firstIndex(where: { $0.id == group.id }) { state.groups[i] = group }
        else { state.groups.append(group) }
        persist()
    }

    func deleteGroup(_ id: String) { state.groups.removeAll { $0.id == id }; persist() }

    func updateGateway(_ update: (inout GatewayConfig) -> Void) {
        update(&state.gateway); persist()
    }

    func updatePrivacy(_ update: (inout PrivacySettings) -> Void) {
        update(&state.privacy); persist()
    }

    func recordUsage(_ record: UsageRecord) {
        state.usage.append(record)
        if state.usage.count > 20_000 { state.usage.removeFirst(state.usage.count - 20_000) }
        persist()
    }

    func clearUsage() { state.usage.removeAll(); persist() }

    func appendLog(_ line: String) {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss"
        state.logLines.append("\(f.string(from: Date()))  \(line)")
        if state.logLines.count > 500 { state.logLines.removeFirst(state.logLines.count - 500) }
        persist()
    }

    func rotateGatewayKey() {
        gatewayKey = Self.makeKey()
        SecretStore.shared.write(gatewayKey, for: "gateway-key")
        appendLog("网关口令已重新生成")
    }

    func exportCSV() -> URL? {
        let rows = ["time,provider,model,status,input_tokens,output_tokens,duration_ms,note"] + state.usage.map {
            let date = ISO8601DateFormatter().string(from: $0.time)
            return [date, $0.provider, $0.model, "\($0.statusCode)", "\($0.inputTokens)", "\($0.outputTokens)", "\($0.durationMs)", $0.note]
                .map { "\"\($0.replacingOccurrences(of: "\"", with: "\"\""))\"" }.joined(separator: ",")
        }
        let url = LocalPaths.support.appendingPathComponent("allin-usage.csv")
        do {
            try rows.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
            return url
        } catch {
            lastServerError = "导出失败：\(error.localizedDescription)"
            return nil
        }
    }

    private func persist() {
        do {
            let data = try JSONEncoder.allIn.encode(state)
            try data.write(to: LocalPaths.state, options: .atomic)
        } catch { lastServerError = "保存失败：\(error.localizedDescription)" }
    }

    private static func makeKey() -> String {
        let bytes = (0..<32).map { _ in UInt8.random(in: 0...255) }
        return Data(bytes).base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}

extension JSONEncoder {
    static var allIn: JSONEncoder { let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys]; e.dateEncodingStrategy = .iso8601; return e }
}
extension JSONDecoder {
    static var allIn: JSONDecoder { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }
}
