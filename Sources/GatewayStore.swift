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

    // Shared across card recreation and windows, deliberately outside PersistentState.
    let allowanceChecks = CopilotAllowanceChecks(
        read: { SecretStore.shared.read("provider-secret-\($0)") },
        fetch: { credential in try await CopilotAPI().allowance(githubToken: credential.githubToken) }
    )

    var allowanceChecksAvailable: Bool { !persistenceBlocked && !restoreRecoveryBlocked }

    func checkCopilotAllowance(_ target: CopilotAllowanceTarget) async {
        await allowanceChecks.refresh(target) {
            self.allowanceChecksAvailable ? self.state.providers : []
        }
    }

    init() {
        try? FileManager.default.createDirectory(at: LocalPaths.support, withIntermediateDirectories: true)
        let restoreRecovered = Self.recoverInterruptedRestore()
        var loadedState: PersistentState
        do {
            if let data = try GatewayRestoreIO().readFile(RestoreTransaction.stateFile) {
                loadedState = try JSONDecoder.allIn.decode(PersistentState.self, from: data)
            } else {
                loadedState = PersistentState()
            }
        } catch {
            var safe = PersistentState()
            safe.gateway.enabled = false
            loadedState = safe
            persistenceBlocked = true
            stateDecodeFailed = true
            lastServerError = "配置读取失败，已保留原文件且禁止覆盖；请先恢复备份。"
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
            if let key = try SecretStore.shared.readRequired("gateway-key") {
                guard !key.isEmpty else { throw RestoreTransactionError.blocked }
                loadedKey = key
            } else if restoreRecovered && !stateDecodeFailed {
                let generated = Self.makeKey()
                guard SecretStore.shared.write(generated, for: "gateway-key") else {
                    loadedKey = ""
                    lastServerError = "钥匙串初始化失败；网关不可安全启动。"
                    persistenceBlocked = true
                    gatewayKey = loadedKey
                    return
                }
                loadedKey = generated
            } else {
                // A missing key during recovery is not permission to create a replacement.
                loadedKey = ""
                persistenceBlocked = true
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
        state.providers.filter { provider in
            provider.enabled && provider.models.contains { model in
                provider.accounts.contains { account in
                    account.enabled && account.weight > 0 && account.allows(model: model) &&
                        ProviderCredentialPolicy.valid(provider: provider, account: account, secret: SecretStore.shared.read("provider-secret-\(account.secretRef)"))
                }
            }
        }.count
    }
    var modelCount: Int { publicModelCatalog.count }
    var publicModelCatalog: [(id: String, name: String, owner: String)] {
        func usableProvider(_ id: String, for requestedModel: String) -> Provider? {
            state.providers.first(where: { item in
                guard item.id == id && item.enabled, let upstream = item.upstreamModel(for: requestedModel) else { return false }
                return item.accounts.contains(where: { account in
                    account.enabled && account.weight > 0 && account.allows(model: upstream) &&
                        ProviderCredentialPolicy.valid(provider: item, account: account, secret: SecretStore.shared.read("provider-secret-\(account.secretRef)"))
                })
            })
        }
        var models: [(id: String, name: String, owner: String)] = []
        for item in state.providers where item.enabled {
            for name in Set(item.models).sorted() where !name.isEmpty && usableProvider(item.id, for: name) != nil {
                models.append(("\(item.id)/\(name)", name, item.name))
            }
            if item.hasValidModelAliases {
                for alias in (item.modelAliases ?? [:]).keys.sorted() where usableProvider(item.id, for: alias) != nil {
                    models.append(("\(item.id)/\(alias)", alias, item.name))
                }
            }
        }
        for group in state.groups where group.enabled {
            let members = group.members.filter { member in
                guard member.enabled, let target = usableProvider(member.providerID, for: member.model) else { return false }
                return target.upstreamModel(for: member.model) != nil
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
    var totalRequests24h: Int { state.usage.filter { $0.time >= Date().addingTimeInterval(-86_400) }.count }
    private var usageRows24h: [UsageRecord] {
        state.usage.filter { $0.time >= Date().addingTimeInterval(-86_400) }
    }
    var totalObservedTokens24h: Int { UsageAggregation.observedTokenTotal(usageRows24h) }
    var unobservedTokenRecords24h: Int { UsageAggregation.unobservedTokenRecordCount(usageRows24h) }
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
        let transaction = Self.makeRestoreTransaction()
        do { try transaction.requireNoJournal() }
        catch { lockRestore(); throw BackupError.rollbackFailed }

        var restored = payload.state
        restored.gateway.enabled = false
        try Self.validateBackupPayload(payload, state: restored)
        let transactionID = UUID().uuidString.lowercased()
        var stagedSecrets: [String: String] = [:]
        for providerIndex in restored.providers.indices {
            for accountIndex in restored.providers[providerIndex].accounts.indices {
                let oldRef = restored.providers[providerIndex].accounts[accountIndex].secretRef
                let ref = "restore-\(transactionID)-\(UUID().uuidString.lowercased())"
                restored.providers[providerIndex].accounts[accountIndex].secretRef = ref
                if let secret = payload.secrets[oldRef] { stagedSecrets[ref] = secret }
            }
        }
        let rewritten = EncryptedBackupPayload(state: restored, gatewayKey: payload.gatewayKey, secrets: stagedSecrets)
        try Self.validateBackupPayload(rewritten, state: restored)
        let newState = try JSONEncoder.allIn.encode(restored)
        let io = GatewayRestoreIO()
        // All subsequent IO failures are uncertain: stop and refuse another transaction even
        // when the journal write itself reports an error after an atomic replacement.
        lockRestore()
        do {
            let original = try io.readFile(RestoreTransaction.stateFile)
            let previousState = original.flatMap { try? JSONDecoder.allIn.decode(PersistentState.self, from: $0) }
            let oldRefs = Set((previousState ?? state).providers.flatMap { $0.accounts.map(\.secretRef) })
            let rollbackState: Data?
            if var stopped = previousState {
                stopped.gateway.enabled = false
                rollbackState = try JSONEncoder.allIn.encode(stopped)
            } else if let original {
                rollbackState = original
            } else {
                // A restore on first launch must roll back to a durable stopped baseline,
                // without making an ordinary fresh install default to a disabled gateway.
                var safeDefault = PersistentState()
                safeDefault.gateway.enabled = false
                rollbackState = try JSONEncoder.allIn.encode(safeDefault)
            }
            if stateDecodeFailed {
                guard let original else { throw BackupError.malformed }
                try io.writeFile(original, to: "state.json.corrupt-recovery-\(transactionID).bak")
            }
            guard let oldKey = try io.readSecret("gateway-key"), !oldKey.isEmpty else {
                throw BackupError.rollbackFailed
            }
            var journal = RestoreJournal(transactionID: transactionID,
                stagedSecretRefs: stagedSecrets.keys.sorted(),
                newSecretRefs: restored.providers.flatMap { $0.accounts.map(\.secretRef) }.sorted(),
                oldSecretRefs: oldRefs.sorted(), rollbackGatewayKeyRef: "restore-rollback-\(transactionID)",
                previousStateFile: rollbackState == nil ? nil : "restore-state-\(transactionID).bak",
                committedStateSHA256: Self.restoreDigest(newState))
            journal.phase = .prepared
            journal.previousStateSHA256 = rollbackState.map(Self.restoreDigest)
            journal.oldGatewayKeySHA256 = Self.restoreDigest(Data(oldKey.utf8))
            journal.newGatewayKeySHA256 = Self.restoreDigest(Data(payload.gatewayKey.utf8))
            journal.stagedSecretSHA256 = stagedSecrets.mapValues { Self.restoreDigest(Data($0.utf8)) }
            try transaction.execute(journal, newState: newState, rollbackState: rollbackState,
                oldGatewayKey: oldKey, newGatewayKey: payload.gatewayKey, secrets: stagedSecrets)
        } catch {
            // No destructive speculative rollback. Startup replays the durable phase; callers
            // cannot overwrite a pending journal, including after a failed rollback/cleanup.
            lastServerError = "恢复事务尚未确认；配置、凭据和日志已保留，网关已锁定。请重新启动应用重试恢复。"
            throw BackupError.rollbackFailed
        }
        state = restored
        allowanceChecks.reconcile(with: restored.providers)
        gatewayKey = payload.gatewayKey
        persistenceBlocked = false
        restoreRecoveryBlocked = false
        stateDecodeFailed = false
        lastServerError = nil
    }

    private func lockRestore() {
        allowanceChecks.reconcile(with: [])
        listenerGeneration = UUID()
        server?.stop(); server = nil; isRunning = false
        state.gateway.enabled = false
        persistenceBlocked = true
        restoreRecoveryBlocked = true
        lastServerError = "恢复事务无法确认，网关已停止且禁止覆盖恢复日志。请重新启动应用重试恢复。"
    }

    nonisolated private static func restoreDigest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func makeRestoreTransaction() -> RestoreTransaction {
        RestoreTransaction(io: GatewayRestoreIO(), digest: restoreDigest) { data, journal in
            guard let decoded = try? JSONDecoder.allIn.decode(PersistentState.self, from: data),
                  !decoded.gateway.enabled, decoded.providers.count <= 200 else { return false }
            let accounts = decoded.providers.flatMap(\.accounts)
            let refs = accounts.map(\.secretRef)
            let required = Set(accounts.filter(\.enabled).map(\.secretRef))
            return refs.count <= 512 && Set(refs).count == refs.count &&
                Set(refs) == Set(journal.newSecretRefs) && required.isSubset(of: Set(journal.stagedSecretRefs))
        }
    }

    private static func recoverInterruptedRestore() -> Bool {
        do { try makeRestoreTransaction().recover(); return true }
        catch { return false }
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
              (0...500).contains(state.gateway.keepRecentMessages),
              state.gateway.systemPrompt?.isValid ?? true,
              state.gateway.parameterOverrides?.isValid ?? true,
              state.gateway.wordGuard?.isValid ?? true,
              state.gateway.networkPolicy?.isValid ?? true else { throw BackupError.malformed }
        if let network = state.gateway.networkPolicy {
            do { try network.validate(ownPort: UInt16(state.gateway.port)) }
            catch { throw BackupError.malformed }
        }
        let reservedHeaders: Set<String> = ["authorization", "x-api-key", "anthropic-version", "anthropic-beta", "proxy-authorization", "cookie", "set-cookie", "host", "content-type", "accept", "origin", "referer", "forwarded", "transfer-encoding", "content-length"]
        let providerIDs = state.providers.map(\.id)
        guard Set(providerIDs).count == providerIDs.count,
              state.providers.allSatisfy({ provider in
                  !provider.id.isEmpty && provider.id.utf8.count <= 128 &&
                  !provider.name.isEmpty && provider.name.utf8.count <= 512 &&
                  provider.endpoint.utf8.count <= 4096 && EndpointPolicy.validate(provider.endpoint) == nil &&
                  provider.models.count <= 1000 && provider.accounts.count <= 256 && provider.defaultHeaders.count <= 128 &&
                  provider.hasValidModelAliases && provider.hasValidServiceConfiguration &&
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
            for account in provider.accounts {
                if let secret = payload.secrets[account.secretRef],
                   !ProviderCredentialPolicy.valid(provider: provider, account: account, secret: secret) { throw BackupError.malformed }
            }
        }
        guard state.usage.allSatisfy({ record in
                  (0...Int(Int32.max)).contains(record.inputTokens) && (0...Int(Int32.max)).contains(record.outputTokens) &&
                  (0...86_400_000).contains(record.durationMs) && (100...599).contains(record.statusCode) &&
                  record.model.utf8.count <= 512 && record.provider.utf8.count <= 512 && record.note.utf8.count <= 4096 &&
                  (record.attemptNumber == nil || (1...512).contains(record.attemptNumber!)) &&
                  (record.timeToFirstByteMs == nil || (0...86_400_000).contains(record.timeToFirstByteMs!)) &&
                  record.hasValidDiagnosticFacts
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
              accounts.allSatisfy(\.hasValidModelAllowlist),
              accounts.allSatisfy(\.hasValidRuntimeStats),
              accounts.allSatisfy(\.hasValidRateLimit),
              accounts.allSatisfy(\.hasValidConcurrencyLimit),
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
        do { try (state.gateway.networkPolicy ?? GatewayNetworkPolicy()).validate(ownPort: UInt16(valid)) }
        catch { lastServerError = "网关端口不能与代理端口相同。"; return }
        let wasRunning = isRunning
        if wasRunning { stop() }
        state.gateway.port = valid
        persist()
        if wasRunning { start() }
    }

    func saveProvider(_ incoming: Provider, apiKey: String) {
        guard incoming.serviceKind == nil, apiKey.isEmpty || ProviderCredentialPolicy.validAPIKey(apiKey) else {
            lastServerError = "普通 API Key 字段不能保存专用授权凭据或结构化 JSON。"; return
        }
        guard !persistenceBlocked && !restoreRecoveryBlocked else {
            lastServerError = "配置或恢复事务已锁定，供应商凭据未更改。"
            return
        }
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
            // A commit with unreadable read-back may already reference this staged key.
            if let stagedRef, !persistenceBlocked { _ = SecretStore.shared.delete("provider-secret-\(stagedRef)") }
            lastServerError = "供应商保存失败：\(error.localizedDescription)"
            return
        }
        if let oldRef, oldRef != stagedRef { _ = SecretStore.shared.delete("provider-secret-\(oldRef)") }
    }

    /// Commit only after browser device authorization and a successful read-only credential check.
    /// This method performs no network work; stale editor/account generations cannot resurrect deleted data.
    func commitCopilotLogin(_ credential: CopilotCredential, target: CopilotLoginTarget,
                            providerName: String) throws -> String {
        guard !persistenceBlocked, !restoreRecoveryBlocked, credential.isValid else { throw CopilotAuthError.invalidCredential }
        var provider: Provider
        if let providerID = target.providerID {
            guard let current = state.providers.first(where: { $0.id == providerID }),
                  current.serviceKind == .githubCopilot, current.hasValidServiceConfiguration else { throw CopilotAuthError.staleAccount }
            provider = current
        } else {
            provider = Provider(name: providerName, endpoint: ProviderCredentialPolicy.copilotBase)
            provider.serviceKind = .githubCopilot
        }
        var account: ProviderAccount
        if let current = try target.replacement(in: provider, identity: credential.identity) {
            account = current
        } else {
            let existingCopilotAccounts = target.providerID == nil ? state.providers.flatMap(\.accounts) : provider.accounts
            guard !existingCopilotAccounts.contains(where: { $0.copilotIdentity?.id == credential.identity.id }),
                  state.providers.flatMap(\.accounts).count < 512 else {
                throw GatewayFailure(409, "该 GitHub 账号已存在，或已达到账号安全上限；请在原账号中重新授权。")
            }
            account = ProviderAccount(name: credential.identity.login)
        }
        let oldRef = target.replacing?.secretRef
        let serialized = try credential.serialized()
        let newRef = "copilot-\(UUID().uuidString.lowercased())"
        guard SecretStore.shared.write(serialized, for: "provider-secret-\(newRef)") else { throw CopilotAuthError.unavailable }
        account.secretRef = newRef
        account.copilotIdentity = credential.identity
        account.coolDownUntil = nil
        if let index = provider.accounts.firstIndex(where: { $0.id == account.id }) { provider.accounts[index] = account }
        else { provider.accounts.append(account) }
        do { try commitProvider(provider, allowCreate: target.providerID == nil) }
        catch {
            if !persistenceBlocked { _ = SecretStore.shared.delete("provider-secret-\(newRef)") }
            throw error
        }
        if let oldRef, oldRef != newRef {
            if let previous = SecretStore.shared.read("provider-secret-\(oldRef)") {
                Task { await CopilotTokenBroker.shared.invalidate(previous) }
            }
            _ = SecretStore.shared.delete("provider-secret-\(oldRef)")
        }
        return provider.id
    }

    func commitProvider(_ incoming: Provider, allowCreate: Bool) throws {
        guard !persistenceBlocked else { throw GatewayFailure(503, "配置持久化被锁定") }
        let existing = state.providers.firstIndex(where: { $0.id == incoming.id })
        guard existing != nil || allowCreate else { throw GatewayFailure(409, "供应商已被删除") }
        guard existing != nil || state.providers.count < 200 else { throw GatewayFailure(413, "供应商数量达到安全上限") }
        if let existing, state.providers[existing].serviceKind != incoming.serviceKind {
            throw GatewayFailure(422, "认证类型不能通过普通供应商编辑转换，请新建专用供应商。")
        }
        guard incoming.models.count <= 1000, incoming.accounts.count <= 256,
              incoming.hasValidModelAliases, incoming.hasValidServiceConfiguration,
              incoming.accounts.allSatisfy(\.hasValidModelAllowlist),
              incoming.accounts.allSatisfy(\.hasValidRuntimeStats),
              incoming.accounts.allSatisfy(\.hasValidRateLimit),
              incoming.accounts.allSatisfy(\.hasValidConcurrencyLimit) else {
            throw GatewayFailure(422, "供应商模型或账户权限配置无效")
        }
        var next = state
        if let existing { next.providers[existing] = incoming } else { next.providers.append(incoming) }
        let encoded = try JSONEncoder.allIn.encode(next)
        do {
            try FileManager.default.createDirectory(at: LocalPaths.support, withIntermediateDirectories: true)
            try encoded.write(to: LocalPaths.state, options: [.atomic, .completeFileProtection])
        } catch {
            let originalError = error
            let durable: Data?
            do { durable = try GatewayRestoreIO().readFile(RestoreTransaction.stateFile) }
            catch { lockRestore(); throw RestoreTransactionError.blocked }
            if durable != encoded { throw originalError }
        }
        state = next
        allowanceChecks.reconcile(with: next.providers)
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
            allowanceChecks.reconcile(with: next.providers)
            provider.accounts.forEach { _ = SecretStore.shared.delete("provider-secret-\($0.secretRef)") }
        } catch { lastServerError = "供应商删除失败：\(error.localizedDescription)" }
    }

    func updateProvider(_ provider: Provider) {
        do { try commitProvider(provider, allowCreate: false) }
        catch { lastServerError = "供应商保存失败：\(error.localizedDescription)" }
    }

    func clearAccountCooldown(providerID: String, accountID: String) {
        guard !persistenceBlocked,
              var provider = state.providers.first(where: { $0.id == providerID }),
              let index = provider.accounts.firstIndex(where: { $0.id == accountID }) else { return }
        provider.accounts[index].coolDownUntil = nil
        updateProvider(provider)
    }

    func importTransferredAPIKeys(_ entries: [TransferredAPIKey], providerID: String, intoProvider id: String) throws -> (added: Int, duplicates: Int) {
        guard !persistenceBlocked,
              let index = state.providers.firstIndex(where: { $0.id == id }),
              state.providers[index].serviceKind == nil,
              APIKeyAccountTransfer.providerID(for: state.providers[index].name) == providerID else {
            throw GatewayFailure(409, "供应商已变化或配置当前不可安全写入，请重新打开迁移页。")
        }
        guard !entries.isEmpty, entries.count <= 1024 else { throw GatewayFailure(422, "导入账户数量无效") }
        var updated = state.providers[index]
        try APIKeyAccountTransfer.validateImportCompatibility(
            existingAllowlists: updated.accounts.map(\.allowedModels),
            requestLimits: updated.accounts.map(\.requestLimitPerMinute),
            concurrencyLimits: updated.accounts.map(\.maxConcurrentRequests))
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
            let originalError = error
            let durable: Data?
            do { durable = try GatewayRestoreIO().readFile(RestoreTransaction.stateFile) }
            catch {
                lockRestore() // Preserve all isolated additions if state commit cannot be inspected.
                throw GatewayFailure(500, "账户提交状态无法读取；凭据已保留，网关已锁定。")
            }
            if durable == encoded {
                state = nextState
                return (additions.count, duplicates)
            }
            let rolledBack = written.reversed().reduce(true) { SecretStore.shared.delete($1) && $0 }
            if !rolledBack {
                state = oldState
                lockRestore()
                lastServerError = "账户导入中途失败；钥匙串清理状态不确定，网关已保持停止以避免凭据错配。"
                throw GatewayFailure(500, "导入失败且需检查未引用的钥匙串凭据；网关已停止。")
            }
            state = oldState
            throw originalError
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

    func commitSystemPrompt(_ policy: SystemPromptPolicy) throws {
        guard !persistenceBlocked, !restoreRecoveryBlocked else { throw RestoreTransactionError.blocked }
        guard policy.isValid else { throw GatewayFailure(422, "系统提示词无效：启用时不可为空，最多 16384 UTF-8 字节，不能含特殊控制字符。") }
        var next = state
        next.gateway.systemPrompt = !policy.enabled && policy.text.isEmpty ? nil : policy
        let encoded = try JSONEncoder.allIn.encode(next)
        do {
            try FileManager.default.createDirectory(at: LocalPaths.support, withIntermediateDirectories: true)
            try encoded.write(to: LocalPaths.state, options: [.atomic, .completeFileProtection])
        } catch {
            let originalError = error
            let durable: Data?
            do { durable = try GatewayRestoreIO().readFile(RestoreTransaction.stateFile) }
            catch { lockRestore(); throw RestoreTransactionError.blocked }
            if durable != encoded { throw originalError }
        }
        state = next
    }

    func commitParameterOverrides(_ policy: ParameterOverridePolicy) throws {
        guard !persistenceBlocked, !restoreRecoveryBlocked else { throw RestoreTransactionError.blocked }
        guard policy.isValid else { throw GatewayFailure(422, "参数规则无效，未保存。") }
        var next = state
        next.gateway.parameterOverrides = !policy.enabled && policy.rules.isEmpty ? nil : policy
        let encoded = try JSONEncoder.allIn.encode(next)
        do {
            try FileManager.default.createDirectory(at: LocalPaths.support, withIntermediateDirectories: true)
            try encoded.write(to: LocalPaths.state, options: [.atomic, .completeFileProtection])
        } catch {
            let originalError = error
            let durable: Data?
            do { durable = try GatewayRestoreIO().readFile(RestoreTransaction.stateFile) }
            catch { lockRestore(); throw RestoreTransactionError.blocked }
            if durable != encoded { throw originalError }
        }
        state = next
    }

    func commitWordGuard(_ policy: WordGuardPolicy) throws {
        guard !persistenceBlocked, !restoreRecoveryBlocked else { throw RestoreTransactionError.blocked }
        guard policy.isValid else { throw GatewayFailure(422, "关键词防护配置无效，未保存。") }
        var next = state
        next.gateway.wordGuard = !policy.enabled && policy.words.isEmpty && policy.patterns.isEmpty ? nil : policy
        let encoded = try JSONEncoder.allIn.encode(next)
        do {
            try FileManager.default.createDirectory(at: LocalPaths.support, withIntermediateDirectories: true)
            try encoded.write(to: LocalPaths.state, options: [.atomic, .completeFileProtection])
        } catch {
            let originalError = error
            let durable: Data?
            do { durable = try GatewayRestoreIO().readFile(RestoreTransaction.stateFile) }
            catch { lockRestore(); throw RestoreTransactionError.blocked }
            if durable != encoded { throw originalError }
        }
        state = next
    }

    /// Commit the inference-only network policy without changing in-flight snapshots.
    func commitNetworkPolicy(_ policy: GatewayNetworkPolicy) throws {
        guard !persistenceBlocked, !restoreRecoveryBlocked else { throw RestoreTransactionError.blocked }
        try policy.validate(ownPort: UInt16(clamping: state.gateway.port))
        var next = state
        next.gateway.networkPolicy = policy.mode == .direct ? nil : policy
        let encoded = try JSONEncoder.allIn.encode(next)
        do {
            try FileManager.default.createDirectory(at: LocalPaths.support, withIntermediateDirectories: true)
            try encoded.write(to: LocalPaths.state, options: [.atomic, .completeFileProtection])
        } catch {
            let originalError = error
            let durable: Data?
            do { durable = try GatewayRestoreIO().readFile(RestoreTransaction.stateFile) }
            catch { lockRestore(); throw RestoreTransactionError.blocked }
            if durable != encoded { throw originalError }
        }
        state = next
    }

    func updatePrivacy(_ update: (inout PrivacySettings) -> Void) {
        update(&state.privacy); persist()
    }

    func recordUsage(_ record: UsageRecord) {
        state.appendUsage(record)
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
        guard !persistenceBlocked && !restoreRecoveryBlocked else {
            lastServerError = "恢复事务尚未确认，已禁止更改网关口令。"
            return
        }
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
        let rows = ["time,provider,model,status,input_tokens,output_tokens,duration_ms,attempt,token_usage_observed,ttft_ms,stream_completed,execution_state,response_phase,failure_kind,system_prompt_applied,parameter_override_applied,word_guard_applied,note,response_terminal"] + records.map {
            let date = ISO8601DateFormatter().string(from: $0.time)
            let attempt = $0.attemptNumber.map { String($0) } ?? ""
            let observed = $0.tokenUsageObserved.map { $0 ? "true" : "false" } ?? ""
            let ttft = $0.timeToFirstByteMs.map { String($0) } ?? ""
            let stream = $0.streamCompleted.map { $0 ? "true" : "false" } ?? ""
            let execution = $0.executionState?.rawValue ?? ""
            let phase = $0.responsePhase?.rawValue ?? ""
            let failure = $0.failureKind?.rawValue ?? ""
            let promptApplied = $0.systemPromptApplied.map { $0 ? "true" : "false" } ?? ""
            let parametersApplied = $0.parameterOverrideApplied.map { $0 ? "true" : "false" } ?? ""
            let wordGuardApplied = $0.wordGuardApplied.map { $0 ? "true" : "false" } ?? ""
            let responseTerminal = $0.responseTerminal?.rawValue ?? ""
            return [date, $0.provider, $0.model, "\($0.statusCode)", "\($0.inputTokens)", "\($0.outputTokens)", "\($0.durationMs)", attempt, observed, ttft, stream, execution, phase, failure, promptApplied, parametersApplied, wordGuardApplied, $0.note, responseTerminal]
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

/// Production adapter: only actual not-found is nil/idempotent; all other IO errors propagate.
private struct GatewayRestoreIO: RestoreTransactionIO {
    private func url(_ name: String) throws -> URL {
        guard !name.isEmpty, !name.contains("/"), !name.contains("\\"),
              name != ".", name != "..", name.utf8.count <= 180 else {
            throw RestoreTransactionError.blocked
        }
        return LocalPaths.support.appendingPathComponent(name)
    }

    private func isMissing(_ error: Error) -> Bool {
        let ns = error as NSError
        return ns.domain == NSCocoaErrorDomain &&
            (ns.code == NSFileReadNoSuchFileError || ns.code == NSFileNoSuchFileError)
    }

    func readFile(_ name: String) throws -> Data? {
        do { return try Data(contentsOf: url(name)) }
        catch { if isMissing(error) { return nil }; throw error }
    }

    func writeFile(_ data: Data, to name: String) throws {
        try FileManager.default.createDirectory(at: LocalPaths.support, withIntermediateDirectories: true)
        try data.write(to: url(name), options: [.atomic, .completeFileProtection])
    }

    func removeFile(_ name: String) throws {
        do { try FileManager.default.removeItem(at: url(name)) }
        catch { if !isMissing(error) { throw error } }
    }

    func readSecret(_ key: String) throws -> String? { try SecretStore.shared.readRequired(key) }
    func writeSecret(_ value: String, for key: String) throws {
        guard SecretStore.shared.write(value, for: key) else { throw RestoreTransactionError.blocked }
    }
    func removeSecret(_ key: String) throws {
        guard SecretStore.shared.delete(key) else { throw RestoreTransactionError.blocked }
    }
}

extension JSONEncoder {
    static var allIn: JSONEncoder { let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys]; e.dateEncodingStrategy = .iso8601; return e }
}
extension JSONDecoder {
    static var allIn: JSONDecoder { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }
}
