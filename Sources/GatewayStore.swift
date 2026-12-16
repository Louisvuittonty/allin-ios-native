import Foundation
import Combine

@MainActor
final class GatewayStore: ObservableObject {
    @Published private(set) var state: PersistentState
    @Published private(set) var isRunning = false
    @Published private(set) var lastServerError: String?
    @Published var gatewayKey: String
    private var server: GatewayHTTPServer?
    private var listenerGeneration = UUID()
    private var persistenceBlocked = false

    init() {
        try? FileManager.default.createDirectory(at: LocalPaths.support, withIntermediateDirectories: true)
        let loadedState: PersistentState
        if FileManager.default.fileExists(atPath: LocalPaths.state.path) {
            do {
                let data = try Data(contentsOf: LocalPaths.state)
                loadedState = try JSONDecoder.allIn.decode(PersistentState.self, from: data)
            } catch {
                var safe = PersistentState()
                safe.gateway.enabled = false
                loadedState = safe
                persistenceBlocked = true
                lastServerError = "配置读取失败，已保留原文件且禁止覆盖；请先恢复备份。"
            }
        } else {
            loadedState = PersistentState()
        }
        state = loadedState
        let loadedKey: String
        if let key = SecretStore.shared.read("gateway-key"), !key.isEmpty {
            loadedKey = key
        } else {
            loadedKey = Self.makeKey()
            if !SecretStore.shared.write(loadedKey, for: "gateway-key") {
                lastServerError = "钥匙串初始化失败；网关不可安全启动。"
                persistenceBlocked = true
            }
        }
        gatewayKey = loadedKey
        if state.gateway.enabled && !persistenceBlocked { start() }
    }

    var enabledProviderCount: Int {
        state.providers.filter { item in
            item.enabled && item.accounts.contains(where: { account in
                account.enabled && !(SecretStore.shared.read("provider-secret-\(account.secretRef)") ?? "").isEmpty
            })
        }.count
    }
    var modelCount: Int { publicModelCatalog.count }
    var publicModelCatalog: [(id: String, name: String, owner: String)] {
        func usableProvider(_ id: String) -> Provider? {
            state.providers.first(where: { item in
                item.id == id && item.enabled && item.accounts.contains(where: { account in
                    account.enabled && !(SecretStore.shared.read("provider-secret-\(account.secretRef)") ?? "").isEmpty
                })
            })
        }
        var models: [(id: String, name: String, owner: String)] = []
        for item in state.providers where item.enabled && usableProvider(item.id) != nil {
            for name in Set(item.models).sorted() where !name.isEmpty {
                models.append(("\(item.id)/\(name)", name, item.name))
            }
        }
        for group in state.groups where group.enabled {
            let members = group.members.filter { member in
                guard member.enabled, let target = usableProvider(member.providerID) else { return false }
                return target.models.contains(member.model)
            }
            let canResolve: Bool
            if group.strategy == .manual {
                if let first = group.members.first(where: \.enabled) {
                    canResolve = members.contains(where: { $0.id == first.id })
                } else { canResolve = false }
            } else { canResolve = !members.isEmpty }
            if canResolve { models.append(("group/\(group.id)", group.name, "路由组")) }
        }
        return models
    }
    var totalRequests: Int { state.usage.count }
    var totalTokens: Int { state.usage.reduce(0) { $0 + $1.inputTokens + $1.outputTokens } }
    var totalRequests24h: Int { state.usage.filter { $0.time >= Date().addingTimeInterval(-86_400) }.count }
    var totalTokens24h: Int {
        state.usage.filter { $0.time >= Date().addingTimeInterval(-86_400) }
            .reduce(0) { $0 + $1.inputTokens + $1.outputTokens }
    }
    var recentFailures: Int { state.usage.filter { $0.statusCode >= 400 }.count }

    func snapshot() -> PersistentState { state }

    func makeBackupPayload() throws -> EncryptedBackupPayload {
        guard !persistenceBlocked else { throw BackupError.malformed }
        var backupState = state
        backupState.gateway.enabled = false // Restores are never started without a fresh user action.
        let refs = Set(state.providers.flatMap { $0.accounts.map(\.secretRef) })
        guard refs.count <= 512 else { throw BackupError.tooLarge }
        var secrets: [String: String] = [:]
        for ref in refs {
            if let secret = try SecretStore.shared.readRequired("provider-secret-\(ref)"), !secret.isEmpty {
                secrets[ref] = secret
            }
        }
        let payload = EncryptedBackupPayload(state: backupState, gatewayKey: gatewayKey, secrets: secrets)
        try Self.validateBackupPayload(payload, state: backupState)
        return payload
    }

    func restoreBackupPayload(_ payload: EncryptedBackupPayload) throws {
        // A validated backup is also the recovery path for a damaged configuration file.
        var restored = payload.state
        restored.gateway.enabled = false
        try Self.validateBackupPayload(payload, state: restored)
        var stagedSecrets: [String: String] = [:]
        let transactionID = UUID().uuidString.lowercased()
        for providerIndex in restored.providers.indices {
            for accountIndex in restored.providers[providerIndex].accounts.indices {
                let oldRef = restored.providers[providerIndex].accounts[accountIndex].secretRef
                let newRef = "restore-\(transactionID)-\(UUID().uuidString.lowercased())"
                restored.providers[providerIndex].accounts[accountIndex].secretRef = newRef
                if let secret = payload.secrets[oldRef] { stagedSecrets[newRef] = secret }
            }
        }
        var rewrittenPayload = payload
        rewrittenPayload.state = restored
        rewrittenPayload.secrets = stagedSecrets
        try Self.validateBackupPayload(rewrittenPayload, state: restored)
        let stateData = try JSONEncoder.allIn.encode(restored)
        let oldRefs = Set(state.providers.flatMap { $0.accounts.map(\.secretRef) })
        let oldGatewayKey = try SecretStore.shared.readRequired("gateway-key")
        guard let oldGatewayKey, !oldGatewayKey.isEmpty else { throw BackupError.derivationFailed }

        // Persist a stopped version before changing the active gateway key or any live credential.
        // If the process exits mid-restore, a valid pre-existing state can never auto-start.
        if !persistenceBlocked {
            var stopped = state
            stopped.gateway.enabled = false
            try JSONEncoder.allIn.encode(stopped).write(to: LocalPaths.state, options: .atomic)
            state = stopped
        }
        listenerGeneration = UUID()
        server?.stop(); server = nil; isRunning = false

        var stagedWritten: [String] = []
        var gatewayKeyChanged = false
        do {
            for (ref, secret) in stagedSecrets {
                let key = "provider-secret-\(ref)"
                guard SecretStore.shared.write(secret, for: key) else { throw BackupError.derivationFailed }
                stagedWritten.append(key)
            }
            guard SecretStore.shared.write(payload.gatewayKey, for: "gateway-key") else { throw BackupError.derivationFailed }
            gatewayKeyChanged = true
            try FileManager.default.createDirectory(at: LocalPaths.support, withIntermediateDirectories: true)
            try stateData.write(to: LocalPaths.state, options: .atomic)
        } catch {
            // An atomic rename can succeed immediately before an I/O error is reported.
            // If the committed file is byte-for-byte the prepared state, keep its staged keys.
            if (try? Data(contentsOf: LocalPaths.state)) == stateData {
                state = restored
                gatewayKey = payload.gatewayKey
                persistenceBlocked = false
                lastServerError = nil
                for ref in oldRefs { _ = SecretStore.shared.delete("provider-secret-\(ref)") }
                return
            }
            let gatewayRolledBack = !gatewayKeyChanged || SecretStore.shared.write(oldGatewayKey, for: "gateway-key")
            let stagedRemoved = stagedWritten.reversed().reduce(true) { SecretStore.shared.delete($1) && $0 }
            if !gatewayRolledBack || !stagedRemoved {
                persistenceBlocked = true
                lastServerError = "备份恢复失败且钥匙串回滚无法确认；为避免凭据错配，网关已保持停止。"
                throw BackupError.rollbackFailed
            }
            throw error
        }
        state = restored
        gatewayKey = payload.gatewayKey
        persistenceBlocked = false
        lastServerError = nil
        // The new state references only staged IDs. Old credentials can now be removed safely.
        for ref in oldRefs { _ = SecretStore.shared.delete("provider-secret-\(ref)") }
    }

    private static func validateBackupPayload(_ payload: EncryptedBackupPayload, state: PersistentState) throws {
        let key = payload.gatewayKey
        guard key.utf8.count >= 32, key.utf8.count <= 512,
              key.utf8.allSatisfy({ (33...126).contains($0) }),
              state.providers.count <= 200, state.groups.count <= 200,
              state.usage.count <= 20_000, state.logLines.count <= 500,
              (1024...65535).contains(state.gateway.port),
              (1...(128 * 1024 * 1024)).contains(state.gateway.maxRequestBytes),
              (5...600).contains(state.gateway.timeoutSeconds),
              (0...100_000).contains(state.gateway.requestsPerMinute),
              (1...256).contains(state.gateway.maxConcurrentRequests) else { throw BackupError.malformed }
        let reservedHeaders: Set<String> = ["authorization", "x-api-key", "anthropic-version", "anthropic-beta", "proxy-authorization", "cookie", "set-cookie", "host", "content-type", "accept", "origin", "referer", "forwarded", "transfer-encoding", "content-length"]
        let providerIDs = state.providers.map(\.id)
        guard Set(providerIDs).count == providerIDs.count,
              state.providers.allSatisfy({ provider in
                  !provider.id.isEmpty && provider.id.utf8.count <= 128 &&
                  !provider.name.isEmpty && provider.name.utf8.count <= 512 &&
                  provider.endpoint.utf8.count <= 4096 && EndpointPolicy.validate(provider.endpoint) == nil &&
                  provider.models.count <= 1000 && provider.accounts.count <= 256 && provider.defaultHeaders.count <= 128 &&
                  provider.defaultHeaders.allSatisfy { key, value in
                      HTTPParser.validHeaderName(key) && key.utf8.count <= 128 &&
                      !reservedHeaders.contains(key.lowercased()) && !key.lowercased().hasPrefix("proxy-") &&
                      !key.lowercased().hasPrefix("sec-") && !key.lowercased().hasPrefix("access-control-") &&
                      value.utf8.count <= 4096 && value.utf8.allSatisfy({ (32...126).contains($0) })
                  }
              }) else { throw BackupError.malformed }
        guard state.usage.allSatisfy({ record in
                  (0...Int(Int32.max)).contains(record.inputTokens) && (0...Int(Int32.max)).contains(record.outputTokens) &&
                  (0...86_400_000).contains(record.durationMs) && (100...599).contains(record.statusCode) &&
                  record.model.utf8.count <= 512 && record.provider.utf8.count <= 512 && record.note.utf8.count <= 4096
              }),
              state.logLines.allSatisfy({ $0.utf8.count <= 4096 }) else {
            throw BackupError.malformed
        }
        let groups = state.groups.map(\.id)
        guard Set(groups).count == groups.count else { throw BackupError.malformed }
        let accounts = state.providers.flatMap(\.accounts)
        let refs = accounts.map(\.secretRef)
        guard accounts.count <= 512,
              refs.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 128 }), Set(refs).count == refs.count,
              Set(accounts.map(\.id)).count == accounts.count,
              accounts.allSatisfy({ (0...100).contains($0.weight) }),
              payload.secrets.keys.allSatisfy(refs.contains),
              payload.secrets.values.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 16_384 && $0.utf8.allSatisfy({ (33...126).contains($0) }) }) else {
            throw BackupError.malformed
        }
        let idSet = Set(providerIDs)
        guard state.groups.allSatisfy({ group in
            !group.id.isEmpty && group.id.utf8.count <= 128 && group.name.utf8.count <= 512 && group.members.count <= 512 &&
            group.members.allSatisfy { idSet.contains($0.providerID) && !$0.model.isEmpty && $0.model.utf8.count <= 512 }
        }) else { throw BackupError.malformed }
        do { try PrivacySession.validate(state.privacy) }
        catch { throw BackupError.malformed }
    }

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
        guard server == nil, !persistenceBlocked else { return }
        let generation = UUID()
        listenerGeneration = generation
        do {
            let port = UInt16(max(1024, min(65535, state.gateway.port)))
            let instance = try GatewayHTTPServer(port: port,
                configuration: { [weak self] in
                    guard let self else { return nil }
                    return await self.runtimeConfig()
                },
                usage: { [weak self] record in await self?.recordUsage(record) },
                status: { [weak self] running, error in
                    Task { @MainActor in
                        guard let self, self.listenerGeneration == generation else { return }
                        self.isRunning = running
                        self.lastServerError = error
                        if running {
                            self.state.gateway.enabled = true
                            self.persist()
                        } else if error != nil {
                            self.server = nil
                            self.state.gateway.enabled = false
                            self.persist()
                        }
                    }
                })
            try instance.start()
            server = instance
            state.gateway.enabled = true
            isRunning = false
            lastServerError = nil
            appendLog("正在启动网关监听，端口 \(port)")
            persist()
        } catch {
            lastServerError = error.localizedDescription
            isRunning = false
            appendLog("启动失败：\(error.localizedDescription)")
        }
    }

    func stop() {
        listenerGeneration = UUID()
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
        let replacement = Self.makeKey()
        guard SecretStore.shared.write(replacement, for: "gateway-key") else {
            lastServerError = "钥匙串保存失败，旧密钥未更改。"
            return
        }
        gatewayKey = replacement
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
        guard !persistenceBlocked else {
            lastServerError = "配置损坏状态下已禁止写入，以免覆盖可恢复数据。"
            return
        }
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
