import Foundation
import Combine
import CryptoKit

@MainActor
final class GatewayStore: ObservableObject {
    @Published private(set) var state: PersistentState
    @Published private(set) var isRunning = false
    @Published private(set) var lastServerError: String?
    @Published var gatewayKey: String
    private var server: GatewayHTTPServer?
    private var listenerGeneration = UUID()
    private var persistenceBlocked = false
    private var stateDecodeFailed = false
    private var restoreRecoveryBlocked = false

    init() {
        try? FileManager.default.createDirectory(at: LocalPaths.support, withIntermediateDirectories: true)
        let restoreRecovered = Self.recoverInterruptedRestore()
        var loadedState: PersistentState
        if FileManager.default.fileExists(atPath: LocalPaths.state.path) {
            do {
                let data = try Data(contentsOf: LocalPaths.state)
                loadedState = try JSONDecoder.allIn.decode(PersistentState.self, from: data)
            } catch {
                var safe = PersistentState()
                safe.gateway.enabled = false
                loadedState = safe
                persistenceBlocked = true
                stateDecodeFailed = true
                lastServerError = "配置读取失败，已保留原文件且禁止覆盖；请先恢复备份。"
            }
        } else {
            loadedState = PersistentState()
        }
        if !restoreRecovered {
            restoreRecoveryBlocked = true
            persistenceBlocked = true
            loadedState.gateway.enabled = false
            lastServerError = "检测到备份恢复中断，无法确认凭据/配置事务；网关已保持停止，请勿继续导入或启动。保留恢复日志与文件供修复。"
        }
        state = loadedState
        let loadedKey: String
        do {
            if let key = try SecretStore.shared.readRequired("gateway-key"), !key.isEmpty {
                loadedKey = key
            } else {
                let generated = Self.makeKey()
                guard SecretStore.shared.write(generated, for: "gateway-key") else {
                    loadedKey = ""
                    lastServerError = "钥匙串初始化失败；网关不可安全启动。"
                    persistenceBlocked = true
                    gatewayKey = loadedKey
                    return
                }
                loadedKey = generated
            }
        } catch {
            loadedKey = ""
            lastServerError = "钥匙串暂不可访问；为避免覆盖已有网关密钥，网关已锁定。"
            persistenceBlocked = true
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
    var totalTokens: Int { state.usage.reduce(0) { UsageRecord.saturatedAdd($0, $1.safeTokenTotal) } }
    var totalRequests24h: Int { state.usage.filter { $0.time >= Date().addingTimeInterval(-86_400) }.count }
    var totalTokens24h: Int {
        state.usage.filter { $0.time >= Date().addingTimeInterval(-86_400) }
                        .reduce(0) { UsageRecord.saturatedAdd($0, $1.safeTokenTotal) }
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
        for provider in state.providers {
            for account in provider.accounts {
                if let secret = try SecretStore.shared.readRequired("provider-secret-\(account.secretRef)"), !secret.isEmpty {
                    secrets[account.secretRef] = secret
                } else if provider.enabled && account.enabled {
                    throw GatewayFailure(409, "启用供应商中的账户 \(account.name) 缺少可读取的钥匙串凭据；未生成不完整备份。")
                }
            }
        }
        let payload = EncryptedBackupPayload(state: backupState, gatewayKey: gatewayKey, secrets: secrets)
        try Self.validateBackupPayload(payload, state: backupState)
        return payload
    }

    func restoreBackupPayload(_ payload: EncryptedBackupPayload) throws {
        guard !restoreRecoveryBlocked else { throw BackupError.rollbackFailed }
        let stateWasCorrupt = stateDecodeFailed
        let corruptOriginal: Data? = stateWasCorrupt ? (try? Data(contentsOf: LocalPaths.state)) : nil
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
        if stateWasCorrupt {
            guard let corruptOriginal else { throw BackupError.malformed }
            let recovery = LocalPaths.state.appendingPathExtension("corrupt-recovery-\(transactionID).bak")
            do { try corruptOriginal.write(to: recovery, options: [.atomic, .completeFileProtection]) }
            catch { throw BackupError.rollbackFailed }
        }
        let oldRefs = Set(state.providers.flatMap { $0.accounts.map(\.secretRef) })
        guard let oldGatewayKey = try SecretStore.shared.readRequired("gateway-key"), !oldGatewayKey.isEmpty else {
            throw BackupError.derivationFailed
        }
        let originalState = state
        let previousStateURL = LocalPaths.restoreStateBackup(transactionID)
        let hadStateFile = FileManager.default.fileExists(atPath: LocalPaths.state.path)
        if hadStateFile {
            guard let bytes = stateWasCorrupt ? corruptOriginal : (try? Data(contentsOf: LocalPaths.state)) else {
                throw BackupError.malformed
            }
            try bytes.write(to: previousStateURL, options: [.atomic, .completeFileProtection])
        }
        let newRefs = Set(restored.providers.flatMap { $0.accounts.map(\.secretRef) })
        let stagedRefs = Set(stagedSecrets.keys)
        let rollbackKeyRef = "restore-rollback-\(transactionID)"
        let journal = RestoreJournal(transactionID: transactionID, stagedSecretRefs: Array(stagedRefs),
            newSecretRefs: Array(newRefs), oldSecretRefs: Array(oldRefs), rollbackGatewayKeyRef: rollbackKeyRef,
            previousStateFile: hadStateFile ? previousStateURL.lastPathComponent : nil,
            committedStateSHA256: SHA256.hash(data: stateData).map { String(format: "%02x", $0) }.joined())
        do {
            try JSONEncoder.allIn.encode(journal).write(to: LocalPaths.restoreJournal, options: [.atomic, .completeFileProtection])
        } catch {
            try? FileManager.default.removeItem(at: previousStateURL)
            throw error
        }
        guard SecretStore.shared.write(oldGatewayKey, for: rollbackKeyRef) else {
            try? FileManager.default.removeItem(at: LocalPaths.restoreJournal)
            try? FileManager.default.removeItem(at: previousStateURL)
            throw BackupError.derivationFailed
        }

        do {
            // Persist a stopped version before changing credentials; the durable journal can roll back
            // either side of the atomic state replacement after process termination.
            if !stateWasCorrupt {
                var stopped = state
                stopped.gateway.enabled = false
                try JSONEncoder.allIn.encode(stopped).write(to: LocalPaths.state, options: [.atomic, .completeFileProtection])
                state = stopped
            }
            listenerGeneration = UUID()
            server?.stop(); server = nil; isRunning = false
            for (ref, secret) in stagedSecrets {
                let key = "provider-secret-\(ref)"
                guard SecretStore.shared.write(secret, for: key) else { throw BackupError.derivationFailed }
            }
            guard SecretStore.shared.write(payload.gatewayKey, for: "gateway-key") else { throw BackupError.derivationFailed }
            try FileManager.default.createDirectory(at: LocalPaths.support, withIntermediateDirectories: true)
            try stateData.write(to: LocalPaths.state, options: .atomic)
        } catch {
            // An atomic rename can succeed immediately before an I/O error is reported.
            // If the committed file is byte-for-byte the prepared state, keep its staged keys.
            listenerGeneration = UUID()
            server?.stop(); server = nil; isRunning = false
            if (try? Data(contentsOf: LocalPaths.state)) == stateData {
                state = restored
                gatewayKey = payload.gatewayKey
                persistenceBlocked = false
                stateDecodeFailed = false
                lastServerError = nil
                if !Self.finalizeCommittedRestore(journal) {
                    persistenceBlocked = true
                    restoreRecoveryBlocked = true
                    state.gateway.enabled = false
                    lastServerError = "配置已提交，但钥匙串清理尚未确认；网关已锁定。重新启动应用后将重试恢复。"
                }
                return
            }
            let gatewayRolledBack = SecretStore.shared.write(oldGatewayKey, for: "gateway-key")
            let stagedRemoved = stagedRefs.reduce(true) { SecretStore.shared.delete("provider-secret-\($1)") && $0 }
            if !gatewayRolledBack || !stagedRemoved {
                persistenceBlocked = true
                state.gateway.enabled = false
                lastServerError = "备份恢复失败且钥匙串回滚无法确认；为避免凭据错配，网关已保持停止。"
                throw BackupError.rollbackFailed
            }
            let rollbackFile: Data?
            if stateWasCorrupt { rollbackFile = corruptOriginal }
            else {
                var safeState = originalState
                safeState.gateway.enabled = false
                rollbackFile = try? JSONEncoder.allIn.encode(safeState)
            }
            var durableRollback = rollbackFile != nil
            do {
                if let rollbackFile {
                    try rollbackFile.write(to: LocalPaths.state, options: [.atomic, .completeFileProtection])
                    durableRollback = (try Data(contentsOf: LocalPaths.state)) == rollbackFile
                } else if !hadStateFile {
                    try FileManager.default.removeItem(at: LocalPaths.state)
                    durableRollback = !FileManager.default.fileExists(atPath: LocalPaths.state.path)
                }
            } catch { durableRollback = false }
            guard durableRollback, SecretStore.shared.delete(rollbackKeyRef) else {
                persistenceBlocked = true
                restoreRecoveryBlocked = true
                state.gateway.enabled = false
                lastServerError = "恢复失败；原配置或钥匙串回滚日志仍保留，网关已锁定，请重新启动应用重试恢复。"
                throw BackupError.rollbackFailed
            }
            do {
                try FileManager.default.removeItem(at: LocalPaths.restoreJournal)
                try? FileManager.default.removeItem(at: previousStateURL)
            } catch {
                persistenceBlocked = true
                restoreRecoveryBlocked = true
                state.gateway.enabled = false
                lastServerError = "恢复回滚已写入，但事务日志清理失败；网关已锁定，重新启动应用后将重试。"
                throw BackupError.rollbackFailed
            }
            state = originalState
            state.gateway.enabled = false
            persistenceBlocked = stateWasCorrupt
            stateDecodeFailed = stateWasCorrupt
            throw error
        }
        state = restored
        gatewayKey = payload.gatewayKey
        persistenceBlocked = false
        stateDecodeFailed = false
        lastServerError = nil
        if !Self.finalizeCommittedRestore(journal) {
            persistenceBlocked = true
            restoreRecoveryBlocked = true
            state.gateway.enabled = false
            lastServerError = "配置已恢复，但旧钥匙串凭据清理尚未完成；网关已锁定，重新启动应用后将重试。"
            return
        }
    }

    private static func recoverInterruptedRestore() -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: LocalPaths.restoreJournal.path) else { return true }
        guard let journalData = try? Data(contentsOf: LocalPaths.restoreJournal),
              let journal = try? JSONDecoder.allIn.decode(RestoreJournal.self, from: journalData),
              journal.transactionID.utf8.count == 36, UUID(uuidString: journal.transactionID) != nil,
              journal.committedStateSHA256.count == 64,
              journal.committedStateSHA256.utf8.allSatisfy({ byte in
                  (48...57).contains(byte) || (65...70).contains(byte) || (97...102).contains(byte)
              }),
              journal.rollbackGatewayKeyRef == "restore-rollback-\(journal.transactionID)",
              journal.stagedSecretRefs.allSatisfy({ $0.hasPrefix("restore-\(journal.transactionID)-") }),
              Set(journal.stagedSecretRefs).isSubset(of: Set(journal.newSecretRefs)),
              Set(journal.newSecretRefs).count == journal.newSecretRefs.count,
              Set(journal.oldSecretRefs).count == journal.oldSecretRefs.count,
              journal.newSecretRefs.count <= 512, journal.oldSecretRefs.count <= 512,
              journal.stagedSecretRefs.count <= 512,
              journal.previousStateFile == nil || journal.previousStateFile == "restore-state-\(journal.transactionID).bak"
        else { return false }
        let committed: Bool
        if let raw = try? Data(contentsOf: LocalPaths.state),
           SHA256.hash(data: raw).map({ String(format: "%02x", $0) }).joined() == journal.committedStateSHA256,
           let state = try? JSONDecoder.allIn.decode(PersistentState.self, from: raw) {
            let refs = Set(state.providers.flatMap { $0.accounts.map(\.secretRef) })
            committed = Set(journal.newSecretRefs).isSubset(of: refs)
        } else { committed = false }

        if committed {
            guard let activeGateway = try? SecretStore.shared.readRequired("gateway-key"), !activeGateway.isEmpty else { return false }
            for ref in journal.stagedSecretRefs {
                do {
                    guard let secret = try SecretStore.shared.readRequired("provider-secret-\(ref)"), !secret.isEmpty else { return false }
                } catch { return false }
            }
            for ref in journal.oldSecretRefs where !Set(journal.newSecretRefs).contains(ref) {
                guard SecretStore.shared.delete("provider-secret-\(ref)") else { return false }
            }
        } else {
            for ref in journal.stagedSecretRefs {
                guard SecretStore.shared.delete("provider-secret-\(ref)") else { return false }
            }
            do {
                if let oldKey = try SecretStore.shared.readRequired(journal.rollbackGatewayKeyRef), !oldKey.isEmpty {
                    guard SecretStore.shared.write(oldKey, for: "gateway-key") else { return false }
                } else {
                    // The rollback item is absent only if the process terminated before creating it.
                    guard let active = try SecretStore.shared.readRequired("gateway-key"), !active.isEmpty else { return false }
                }
            } catch { return false }
            if let filename = journal.previousStateFile,
               filename.hasPrefix("restore-state-"), filename.hasSuffix(".bak") {
                let backup = LocalPaths.support.appendingPathComponent(filename)
                guard let original = try? Data(contentsOf: backup) else { return false }
                let rollbackBytes: Data
                if var previous = try? JSONDecoder.allIn.decode(PersistentState.self, from: original) {
                    previous.gateway.enabled = false
                    guard let safe = try? JSONEncoder.allIn.encode(previous) else { return false }
                    rollbackBytes = safe
                } else {
                    // Preserve an already-corrupt state for user recovery; it cannot auto-start.
                    rollbackBytes = original
                }
                do { try rollbackBytes.write(to: LocalPaths.state, options: [.atomic, .completeFileProtection]) }
                catch { return false }
                guard (try? Data(contentsOf: LocalPaths.state)) == rollbackBytes else { return false }
            } else if journal.previousStateFile == nil {
                try? fm.removeItem(at: LocalPaths.state)
            }
        }
        guard SecretStore.shared.delete(journal.rollbackGatewayKeyRef) else { return false }
        do {
            try fm.removeItem(at: LocalPaths.restoreJournal)
            if let name = journal.previousStateFile { try? fm.removeItem(at: LocalPaths.support.appendingPathComponent(name)) }
            return true
        } catch { return false }
    }

    private static func finalizeCommittedRestore(_ journal: RestoreJournal) -> Bool {
        let fm = FileManager.default
        guard let raw = try? Data(contentsOf: LocalPaths.state),
              SHA256.hash(data: raw).map({ String(format: "%02x", $0) }).joined() == journal.committedStateSHA256 else { return false }
        guard let activeGateway = try? SecretStore.shared.readRequired("gateway-key"), !activeGateway.isEmpty else { return false }
        for ref in journal.stagedSecretRefs {
            guard let secret = try? SecretStore.shared.readRequired("provider-secret-\(ref)"), !secret.isEmpty else { return false }
        }
        for ref in journal.oldSecretRefs where !Set(journal.newSecretRefs).contains(ref) {
            guard SecretStore.shared.delete("provider-secret-\(ref)") else { return false }
        }
        guard SecretStore.shared.delete(journal.rollbackGatewayKeyRef) else { return false }
        do {
            try fm.removeItem(at: LocalPaths.restoreJournal)
            if let name = journal.previousStateFile { try? fm.removeItem(at: LocalPaths.support.appendingPathComponent(name)) }
            return true
        } catch { return false }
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
              (1...256).contains(state.gateway.maxConcurrentRequests),
              (0...2_000_000).contains(state.gateway.maxContextTokens),
              (0...200_000).contains(state.gateway.reserveOutputTokens),
              (0...2_000_000).contains(state.gateway.maxOutputTokens),
              state.gateway.maxContextTokens == 0 || max(state.gateway.reserveOutputTokens, state.gateway.maxOutputTokens) < state.gateway.maxContextTokens,
              (0...500).contains(state.gateway.keepRecentMessages) else { throw BackupError.malformed }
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
        for provider in state.providers {
            do { try GatewayOutboundPolicy.validateDefaultHeaders(provider.defaultHeaders) }
            catch { throw BackupError.malformed }
        }
        guard state.usage.allSatisfy({ record in
                  (0...Int(Int32.max)).contains(record.inputTokens) && (0...Int(Int32.max)).contains(record.outputTokens) &&
                  (0...86_400_000).contains(record.durationMs) && (100...599).contains(record.statusCode) &&
                  record.model.utf8.count <= 512 && record.provider.utf8.count <= 512 && record.note.utf8.count <= 4096 &&
                  (record.attemptNumber == nil || (1...512).contains(record.attemptNumber!)) &&
                  (record.timeToFirstByteMs == nil || (0...86_400_000).contains(record.timeToFirstByteMs!))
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
              accounts.allSatisfy({ !$0.enabled || !(payload.secrets[$0.secretRef] ?? "").isEmpty }),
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
        if provider.accounts.isEmpty { provider.accounts = [ProviderAccount(name: "API Key", enabled: apiKey.isEmpty ? false : true)] }
        var oldRef: String?
        var stagedRef: String?
        if !apiKey.isEmpty, !provider.accounts.isEmpty {
            oldRef = provider.accounts[0].secretRef
            let newRef = "api-key-\(UUID().uuidString.lowercased())"
            guard SecretStore.shared.write(apiKey, for: "provider-secret-\(newRef)") else {
                lastServerError = "钥匙串写入失败，供应商未保存。"; return
            }
            provider.accounts[0].secretRef = newRef
            stagedRef = newRef
        }
        do { try commitProvider(provider, allowCreate: true) }
        catch {
            if let stagedRef { _ = SecretStore.shared.delete("provider-secret-\(stagedRef)") }
            lastServerError = "供应商保存失败：\(error.localizedDescription)"
            return
        }
        if let oldRef, oldRef != stagedRef { _ = SecretStore.shared.delete("provider-secret-\(oldRef)") }
    }

    func commitProvider(_ incoming: Provider, allowCreate: Bool) throws {
        guard !persistenceBlocked else { throw GatewayFailure(503, "配置持久化被锁定") }
        let existing = state.providers.firstIndex(where: { $0.id == incoming.id })
        guard existing != nil || allowCreate else { throw GatewayFailure(409, "供应商已被删除") }
        guard existing != nil || state.providers.count < 200 else { throw GatewayFailure(413, "供应商数量达到安全上限") }
        var next = state
        if let existing { next.providers[existing] = incoming } else { next.providers.append(incoming) }
        let encoded = try JSONEncoder.allIn.encode(next)
        do {
            try FileManager.default.createDirectory(at: LocalPaths.support, withIntermediateDirectories: true)
            try encoded.write(to: LocalPaths.state, options: [.atomic, .completeFileProtection])
        } catch {
            if (try? Data(contentsOf: LocalPaths.state)) != encoded { throw error }
        }
        state = next
        appendLog("已保存供应商：\(incoming.name)")
    }

    func deleteProvider(_ id: String) {
        guard !persistenceBlocked, let provider = state.providers.first(where: { $0.id == id }) else { return }
        var next = state
        next.providers.removeAll { $0.id == id }
        next.groups.indices.forEach { i in next.groups[i].members.removeAll { $0.providerID == id } }
        do {
            let encoded = try JSONEncoder.allIn.encode(next)
            try encoded.write(to: LocalPaths.state, options: [.atomic, .completeFileProtection])
            state = next
            provider.accounts.forEach { _ = SecretStore.shared.delete("provider-secret-\($0.secretRef)") }
        } catch { lastServerError = "供应商删除失败：\(error.localizedDescription)" }
    }

    func updateProvider(_ provider: Provider) {
        do { try commitProvider(provider, allowCreate: false) }
        catch { lastServerError = "供应商保存失败：\(error.localizedDescription)" }
    }

    func importTransferredAPIKeys(_ entries: [TransferredAPIKey], providerID: String, intoProvider id: String) throws -> (added: Int, duplicates: Int) {
        guard !persistenceBlocked,
              let index = state.providers.firstIndex(where: { $0.id == id }),
              APIKeyAccountTransfer.providerID(for: state.providers[index].name) == providerID else {
            throw GatewayFailure(409, "供应商已变化或配置当前不可安全写入，请重新打开迁移页。")
        }
        guard !entries.isEmpty, entries.count <= 1024 else { throw GatewayFailure(422, "导入账户数量无效") }
        var updated = state.providers[index]
        var existingSecrets = Set<String>()
        for account in updated.accounts {
            if let value = try SecretStore.shared.readRequired("provider-secret-\(account.secretRef)"), !value.isEmpty {
                existingSecrets.insert(value)
            }
        }
        var seen = existingSecrets
        var duplicates = 0
        var selected: [TransferredAPIKey] = []
        for item in entries {
            if !seen.insert(item.secret).inserted { duplicates += 1; continue }
            selected.append(item)
        }
        guard !selected.isEmpty || duplicates == entries.count else { throw GatewayFailure(422, "没有可导入的 API Key") }
        guard updated.accounts.count + selected.count <= 256 else { throw GatewayFailure(413, "供应商账户数量超过 256 个安全上限") }
        guard !selected.isEmpty else { return (0, duplicates) }
        let additions = selected.map { ProviderAccount(name: $0.label, enabled: $0.enabled) }
        let oldState = state
        updated.accounts.append(contentsOf: additions)
        var nextState = state
        nextState.providers[index] = updated
        let encoded = try JSONEncoder.allIn.encode(nextState)
        var written: [String] = []
        do {
            for (item, account) in zip(selected, additions) {
                let key = "provider-secret-\(account.secretRef)"
                guard SecretStore.shared.write(item.secret, for: key) else { throw GatewayFailure(500, "钥匙串写入失败，未提交账户资料") }
                written.append(key)
            }
            try FileManager.default.createDirectory(at: LocalPaths.support, withIntermediateDirectories: true)
            try encoded.write(to: LocalPaths.state, options: [.atomic, .completeFileProtection])
        } catch {
            if (try? Data(contentsOf: LocalPaths.state)) == encoded {
                state = nextState
                return (additions.count, duplicates)
            }
            let rolledBack = written.reversed().reduce(true) { SecretStore.shared.delete($1) && $0 }
            if !rolledBack {
                persistenceBlocked = true
                state = oldState
                lastServerError = "账户导入中途失败；钥匙串清理状态不确定，网关已保持停止以避免凭据错配。"
                throw GatewayFailure(500, "导入失败且需检查未引用的钥匙串凭据；网关已停止。")
            }
            state = oldState
            throw error
        }
        state = nextState
        return (additions.count, duplicates)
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

    func exportCSV() -> URL? { exportCSV(records: state.usage) }

    func exportCSV(records: [UsageRecord]) -> URL? {
        let rows = ["time,provider,model,status,input_tokens,output_tokens,duration_ms,attempt,token_usage_observed,ttft_ms,stream_completed,note"] + records.map {
            let date = ISO8601DateFormatter().string(from: $0.time)
            let attempt = $0.attemptNumber.map { String($0) } ?? ""
            let observed = $0.tokenUsageObserved.map { $0 ? "true" : "false" } ?? ""
            let ttft = $0.timeToFirstByteMs.map { String($0) } ?? ""
            let stream = $0.streamCompleted.map { $0 ? "true" : "false" } ?? ""
            return [date, $0.provider, $0.model, "\($0.statusCode)", "\($0.inputTokens)", "\($0.outputTokens)", "\($0.durationMs)", attempt, observed, ttft, stream, $0.note]
                .map { "\"\($0.replacingOccurrences(of: "\"", with: "\"\""))\"" }.joined(separator: ",")
        }
        let url = LocalPaths.support.appendingPathComponent("allin-usage-\(UUID().uuidString).csv")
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
