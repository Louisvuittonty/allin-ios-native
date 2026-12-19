import Foundation
import Network

struct GatewayRuntimeConfig {
    var state: PersistentState
    let gatewayKey: String
    let secrets: [String: String]
}

/// Foreground-only HTTP/1.1 listener. All accepted sockets, including slow readers, are capped.
final class GatewayHTTPServer {
    let listener: NWListener
    let queue = DispatchQueue(label: "allin.gateway.listener", qos: .userInitiated)
    private let queueKey = DispatchSpecificKey<UInt8>()
    private let configuration: () async -> GatewayRuntimeConfig?
    private let usage: (UsageRecord) async -> Void
    private let status: (Bool, String?) -> Void
    private let router: GatewayRouter
    private var clients: [UUID: GatewayConnection] = [:] // listener queue only
    var boundPort: UInt16? { listener.port?.rawValue }

    init(port: UInt16, configuration: @escaping () async -> GatewayRuntimeConfig?,
         usage: @escaping (UsageRecord) async -> Void, status: @escaping (Bool, String?) -> Void,
         copilotTokens: CopilotTokenBroker = .shared,
         copilotDispatcher: (@Sendable (URLRequest) async throws -> CopilotDispatchReply)? = nil,
         transportFactory: @escaping GatewayTransportFactory = { GatewayTransport(networkPolicy: $0) }) throws {
        listener = try NWListener(using: .tcp, on: NWEndpoint.Port(rawValue: port)!)
        self.configuration = configuration; self.usage = usage; self.status = status
        self.router = GatewayRouter(copilotTokens: copilotTokens, copilotDispatcher: copilotDispatcher,
                                   transportFactory: transportFactory)
        queue.setSpecific(key: queueKey, value: 1)
    }

    func start() throws {
        listener.newConnectionHandler = { [weak self] connection in
            guard let self, self.clients.count < 64 else { connection.cancel(); return }
            let id = UUID()
            let client = GatewayConnection(connection: connection, queue: self.queue,
                configuration: self.configuration, router: self.router, usage: self.usage,
                port: self.listener.port?.rawValue ?? 0,
                onClose: { [weak self] in self?.clients.removeValue(forKey: id) })
            self.clients[id] = client; client.start()
        }
        listener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready: self.status(true, nil)
            case .failed(let error):
                self.closeClients(); self.status(false, "listener failed: \(error.localizedDescription)")
            case .cancelled: self.closeClients(); self.status(false, nil)
            default: break
            }
        }
        listener.start(queue: queue)
    }
    func stop() {
        listener.cancel()
        // Drain accepted connections before the owner starts a replacement listener.
        // A queue-specific key avoids sync-to-self deadlock if stop is called by a callback.
        if DispatchQueue.getSpecific(key: queueKey) != nil { closeClients() }
        else { queue.sync { closeClients() } }
    }
    private func closeClients() {
        let current = Array(clients.values); clients.removeAll()
        current.forEach { $0.cancel() }
    }
}

final class GatewayConnection {
    let connection: NWConnection
    let queue: DispatchQueue
    private let configuration: () async -> GatewayRuntimeConfig?
    private let router: GatewayRouter
    private let usage: (UsageRecord) async -> Void
    private let port: UInt16
    private let onClose: () -> Void
    private var work: Task<Void, Never>?
    private var deadline: DispatchWorkItem?
    private var closed = false // listener queue only

    init(connection: NWConnection, queue: DispatchQueue,
         configuration: @escaping () async -> GatewayRuntimeConfig?, router: GatewayRouter,
         usage: @escaping (UsageRecord) async -> Void, port: UInt16, onClose: @escaping () -> Void) {
        self.connection = connection; self.queue = queue; self.configuration = configuration
        self.router = router; self.usage = usage; self.port = port; self.onClose = onClose
    }
    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed: self?.cancel()
            case .cancelled:
                // Idempotent local cancels are guarded by `closed`; if the peer initiated the
                // terminal state, cancel the route task so a blocked upstream stream is released.
                self?.cancel()
            default: break
            }
        }
        connection.start(queue: queue)
        armDeadline(15)
        work = Task { await run() }
    }
    func cancel() {
        guard !closed else { return }; closed = true
        deadline?.cancel(); deadline = nil; work?.cancel(); work = nil
        connection.stateUpdateHandler = nil; connection.cancel(); onClose()
    }
    private func armDeadline(_ seconds: TimeInterval) {
        guard !closed else { return }
        deadline?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.cancel() }
        deadline = item; queue.asyncAfter(deadline: .now() + seconds, execute: item)
    }
    private func run() async {
        let writer = GatewayResponseWriter(connection: connection)
        var monitor: Task<Void, Never>?
        defer { monitor?.cancel() }
        do {
            guard let config = await configuration() else { throw GatewayFailure(503, "gateway unavailable") }
            try Task.checkCancellation()
            var parser = HTTPParser(maximumBodyBytes: config.state.gateway.maxRequestBytes)
            var incoming: IncomingRequest?
            while incoming == nil {
                let (data, end) = try await receive()
                incoming = try parser.append(data, endOfStream: end) { metadata in
                    try GatewayIngressPolicy.authorize(metadata, config: config, port: self.port)
                }
            }
            guard let request = incoming else { throw GatewayFailure(400, "missing request") }
            let seconds = TimeInterval(max(5, min(600, config.state.gateway.timeoutSeconds)))
            await withCheckedContinuation { continuation in
                queue.async { self.armDeadline(seconds); continuation.resume() }
            }
            // HTTP clients may half-close their upload side after sending the request. Treat FIN
            // as a valid request boundary; only extra bytes or a hard transport error abort work.
            monitor = Task {
                do {
                    let (extra, _) = try await self.receive()
                    if !extra.isEmpty { self.queue.async { self.cancel() } }
                } catch { self.queue.async { self.cancel() } }
            }
            try await router.handle(request, config: config, port: port, writer: writer, record: usage,
                                    currentConfiguration: configuration)
        } catch {
            if !writer.started && !Task.isCancelled {
                let failure = error as? GatewayFailure ?? GatewayFailure(502, "upstream outcome unknown; request was not replayed")
                try? await writer.json(["error": ["message": failure.message, "type": "gateway_error"]], status: failure.status)
            }
            // Once headers are written, abort without a terminating chunk. Never report a truncated stream as complete.
        }
        queue.async { self.cancel() }
    }
    func receive() async throws -> (Data, Bool) {
        try await withTaskCancellationHandler(operation: {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { data, _, end, error in
                    if let error { continuation.resume(throwing: error) }
                    else { continuation.resume(returning: (data ?? Data(), end)) }
                }
            }
        }, onCancel: { self.connection.cancel() })
    }
}

final class GatewayResponseWriter {
    let connection: NWConnection
    private(set) var started = false
    private var chunked = false
    init(connection: NWConnection) { self.connection = connection }

    func head(status: Int, type: String, headers: [String: String] = [:], length: Int?) async throws {
        guard !started else { throw GatewayFailure(500, "response already started") }
        started = true; chunked = length == nil
        var text = "HTTP/1.1 \(status) \(Self.reason(status))\r\nContent-Type: \(type)\r\nConnection: close\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\n"
        text += length.map { "Content-Length: \($0)\r\n" } ?? "Transfer-Encoding: chunked\r\n"
        for (key, value) in headers.sorted(by: { $0.key < $1.key }) {
            guard HTTPParser.validHeaderName(key), value.utf8.allSatisfy({ (32...126).contains($0) }) else { throw GatewayFailure(500, "invalid response header") }
            text += "\(key): \(value)\r\n"
        }
        text += "\r\n"; try await write(Data(text.utf8))
    }
    func body(_ data: Data) async throws {
        guard !data.isEmpty else { return }
        var offset = 0
        while offset < data.count {
            let end = min(data.count, offset + 16 * 1024)
            let payload = data.subdata(in: offset..<end)
            if chunked {
                var frame = Data((String(payload.count, radix: 16) + "\r\n").utf8)
                frame.append(payload); frame.append(Data("\r\n".utf8)); try await write(frame)
            } else { try await write(payload) }
            offset = end
        }
    }
    func finish() async throws { if chunked { try await write(Data("0\r\n\r\n".utf8)) } }
    func json(_ value: Any, status: Int = 200, headers: [String: String] = [:]) async throws {
        let data = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
        try await head(status: status, type: "application/json; charset=utf-8", headers: headers, length: data.count)
        try await body(data)
    }
    private func write(_ data: Data) async throws {
        try await withTaskCancellationHandler(operation: {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                connection.send(content: data, completion: .contentProcessed { error in
                    if let error { continuation.resume(throwing: error) } else { continuation.resume() }
                })
            }
        }, onCancel: { self.connection.cancel() })
    }
    static func reason(_ status: Int) -> String {
        switch status {
        case 200: return "OK"; case 204: return "No Content"; case 400: return "Bad Request"
        case 401: return "Unauthorized"; case 403: return "Forbidden"; case 404: return "Not Found"
        case 405: return "Method Not Allowed"; case 411: return "Length Required"; case 413: return "Payload Too Large"
        case 417: return "Expectation Failed"; case 422: return "Unprocessable Content"
        case 429: return "Too Many Requests"; case 431: return "Request Header Fields Too Large"
        case 503: return "Service Unavailable"; default: return "Bad Gateway"
        }
    }
}

struct ResolvedTarget { let provider: Provider; let model: String }

struct AccountRequestWindow {
    private(set) var arrivals: [TimeInterval] = []

    mutating func prune(now: TimeInterval) {
        let cutoff = now - 60
        arrivals.removeAll { $0 <= cutoff }
    }

    mutating func hasCapacity(limit: Int, now: TimeInterval) -> Bool {
        prune(now: now)
        return limit > 0 && arrivals.count < limit
    }

    mutating func reserve(limit: Int, now: TimeInterval) -> Bool {
        guard hasCapacity(limit: limit, now: now) else { return false }
        arrivals.append(now)
        return true
    }
}

private struct AccountRateWindowKey: Hashable {
    let providerID: String
    let accountID: String
    let credentialRef: String
}

private struct AccountLoadKey: Hashable {
    let providerID: String
    let accountID: String
    let credentialRef: String
}

/// Actor isolation covers admission, account selection, and load counters across suspended I/O.
actor GatewayRouter {
    private var nextIndex: [String: Int] = [:]
    private var accountLoad: [AccountLoadKey: Int] = [:]
    private var providerLoad: [String: Int] = [:]
    private var accountRequestArrivals: [AccountRateWindowKey: AccountRequestWindow] = [:]
    private var active = 0
    private var arrivals: [TimeInterval] = []
    private var sessionAffinity = SessionAffinityStore()
    private let copilotTokens: CopilotTokenBroker
    private let copilotDispatcher: (@Sendable (URLRequest) async throws -> CopilotDispatchReply)?
    private let transportFactory: GatewayTransportFactory

    init(copilotTokens: CopilotTokenBroker = .shared,
         copilotDispatcher: (@Sendable (URLRequest) async throws -> CopilotDispatchReply)? = nil,
         transportFactory: @escaping GatewayTransportFactory = { GatewayTransport(networkPolicy: $0) }) {
        self.copilotTokens = copilotTokens; self.copilotDispatcher = copilotDispatcher
        self.transportFactory = transportFactory
    }

    private func rateWindowKey(_ provider: Provider, _ account: ProviderAccount) -> AccountRateWindowKey {
        AccountRateWindowKey(providerID: provider.id, accountID: account.id, credentialRef: account.secretRef)
    }

    private func accountLoadKey(_ provider: Provider, _ account: ProviderAccount) -> AccountLoadKey {
        AccountLoadKey(providerID: provider.id, accountID: account.id, credentialRef: account.secretRef)
    }

    private func accountConcurrencyAvailable(_ provider: Provider, _ account: ProviderAccount) -> Bool {
        guard let limit = account.maxConcurrentRequests else { return true }
        guard account.hasValidConcurrencyLimit else { return false }
        return accountLoad[accountLoadKey(provider, account), default: 0] < limit
    }

    private func accountRateAllowed(_ provider: Provider, account: ProviderAccount, reserve: Bool) -> Bool {
        guard let limit = account.requestLimitPerMinute else { return true }
        guard account.hasValidRateLimit else { return false }
        let now = ProcessInfo.processInfo.systemUptime
        let key = rateWindowKey(provider, account)
        var window = accountRequestArrivals[key] ?? AccountRequestWindow()
        let allowed = reserve ? window.reserve(limit: limit, now: now) : window.hasCapacity(limit: limit, now: now)
        if window.arrivals.isEmpty { accountRequestArrivals.removeValue(forKey: key) }
        else { accountRequestArrivals[key] = window }
        if accountRequestArrivals.count > 256 {
            for oldKey in Array(accountRequestArrivals.keys) {
                var oldWindow = accountRequestArrivals[oldKey] ?? AccountRequestWindow()
                oldWindow.prune(now: now)
                if oldWindow.arrivals.isEmpty { accountRequestArrivals.removeValue(forKey: oldKey) }
                else { accountRequestArrivals[oldKey] = oldWindow }
            }
        }
        return allowed
    }

    private func accountRateAvailable(_ provider: Provider, account: ProviderAccount) -> Bool {
        accountRateAllowed(provider, account: account, reserve: false)
    }

    private func reserveAccountRateSlot(_ provider: Provider, account: ProviderAccount) -> Bool {
        accountRateAllowed(provider, account: account, reserve: true)
    }

    func usableAccounts(_ provider: Provider, model: String, config: GatewayRuntimeConfig,
                        respectAccountLimits: Bool = true) -> [ProviderAccount] {
        guard provider.hasValidServiceConfiguration else { return [] }
        return provider.accounts.filter { account in
            account.enabled && account.weight > 0 && (account.coolDownUntil ?? .distantPast) <= Date() &&
            ProviderCredentialPolicy.valid(provider: provider, account: account, secret: config.secrets[account.secretRef]) && account.allows(model: model) &&
            (!respectAccountLimits || accountRateAvailable(provider, account: account))
        }
    }
    func resolve(_ model: String, config: GatewayRuntimeConfig, advanceGroup: Bool = true,
                 respectAccountLimits: Bool = true) -> [ResolvedTarget] {
        let state = config.state
        func target(_ member: RouteMember) -> ResolvedTarget? {
            guard member.enabled, let p = state.providers.first(where: { $0.id == member.providerID }),
                  p.enabled, let upstream = p.upstreamModel(for: member.model),
                  !usableAccounts(p, model: upstream, config: config,
                    respectAccountLimits: respectAccountLimits).isEmpty else { return nil }
            return ResolvedTarget(provider: p, model: upstream)
        }
        if model.hasPrefix("group/") {
            guard let group = state.groups.first(where: { $0.id == String(model.dropFirst(6)) && $0.enabled }) else { return [] }
            // Manual means the first enabled member is THE choice, even when it is unusable.
            if group.strategy == .manual {
                guard let first = group.members.first(where: \.enabled), let choice = target(first) else { return [] }
                return [choice]
            }
            let members = Array(group.members.compactMap(target).prefix(64))
            guard !members.isEmpty else { return [] }
            switch group.strategy {
            case .manual, .failover: return members
            case .roundRobin:
                let key = "group/" + group.id
                let i = advanceGroup ? advance(key, count: members.count) : nextIndex[key, default: 0] % members.count
                return Array(members[i...]) + Array(members[..<i])
            case .leastLoad:
                return members.enumerated().sorted {
                    let a = providerLoad[$0.element.provider.id, default: 0]
                    let b = providerLoad[$1.element.provider.id, default: 0]
                    return a == b ? $0.offset < $1.offset : a < b
                }.map(\.element)
            }
        }
        if let slash = model.firstIndex(of: "/") {
            let id = String(model[..<slash]), name = String(model[model.index(after: slash)...])
            guard let p = state.providers.first(where: { $0.id == id && $0.enabled }),
                  let upstream = p.upstreamModel(for: name),
                  !usableAccounts(p, model: upstream, config: config, respectAccountLimits: respectAccountLimits).isEmpty else { return [] }
            return [ResolvedTarget(provider: p, model: upstream)]
        }
        guard state.gateway.allowBareModelNames else { return [] }
        return Array(state.providers.filter { provider in
            guard provider.enabled, let upstream = provider.upstreamModel(for: model) else { return false }
            return !usableAccounts(provider, model: upstream, config: config, respectAccountLimits: respectAccountLimits).isEmpty
        }.prefix(64).compactMap { provider in
            guard let upstream = provider.upstreamModel(for: model) else { return nil }
            return ResolvedTarget(provider: provider, model: upstream)
        })
    }
    private func advance(_ key: String, count: Int) -> Int {
        let value = nextIndex[key, default: 0] % count
        nextIndex[key] = (value + 1) % count
        // Local configuration changes cannot grow runtime routing metadata without a bound.
        if nextIndex.count > 4096 { nextIndex = [key: (value + 1) % count] }
        return value
    }
    private func account(_ provider: Provider, model: String, config: GatewayRuntimeConfig,
                         preferred: SessionAffinityTarget? = nil, excluding: Set<String> = []) -> ProviderAccount? {
        let accounts = Array(usableAccounts(provider, model: model, config: config)
            .filter { !excluding.contains($0.id) && accountConcurrencyAvailable(provider, $0) }.prefix(64))
        if let preferred, preferred.providerID == provider.id, preferred.endpoint == provider.endpoint,
           preferred.protocolKind == provider.protocolKind,
           let account = accounts.first(where: { $0.id == preferred.accountID && $0.secretRef == preferred.secretRef }) {
            return account
        }
        let strategy = provider.accountRouting ?? .rotate
        if strategy != .rotate {
            let activeLoad = Dictionary(uniqueKeysWithValues: accounts.map { account in
                (account.id, accountLoad[accountLoadKey(provider, account), default: 0])
            })
            return AccountRoutingPolicy.order(accounts: accounts, providerID: provider.id,
                strategy: strategy, usage: config.state.usage, activeLoad: activeLoad).first
        }
        let total = accounts.reduce(0) { $0 + min(100, $1.weight) }
        guard total > 0 else { return nil }
        var index = advance("account/" + provider.id, count: total)
        for account in accounts {
            index -= min(100, account.weight)
            if index < 0 { return account }
        }
        return nil
    }
    private func rateAllowed(_ limit: Int) -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        arrivals.removeAll { $0 <= now - 60 }
        guard limit > 0 else { arrivals.removeAll(keepingCapacity: true); return true }
        guard arrivals.count < min(limit, 10_000) else { return false }
        arrivals.append(now); return true
    }
    func models(_ config: GatewayRuntimeConfig) -> [[String: Any]] {
        var data: [[String: Any]] = []
        for p in config.state.providers where p.enabled {
            for model in Set(p.models).sorted() where !model.isEmpty && !usableAccounts(p, model: model, config: config).isEmpty {
                data.append(["id": p.id + "/" + model, "object": "model", "created": 0, "owned_by": p.name])
            }
            if p.hasValidModelAliases {
                for (alias, upstream) in (p.modelAliases ?? [:]).sorted(by: { $0.key < $1.key })
                    where !usableAccounts(p, model: upstream, config: config).isEmpty {
                    data.append(["id": p.id + "/" + alias, "object": "model", "created": 0, "owned_by": p.name])
                }
            }
        }
        for group in config.state.groups where group.enabled {
            if !resolve("group/" + group.id, config: config).isEmpty {
                data.append(["id": "group/" + group.id, "object": "model", "created": 0, "owned_by": "allin-route"])
            }
        }
        return data
    }

    func handle(_ request: IncomingRequest, config: GatewayRuntimeConfig, port: UInt16,
                writer: GatewayResponseWriter, record: @escaping (UsageRecord) async -> Void,
                currentConfiguration: (() async -> GatewayRuntimeConfig?)? = nil) async throws {
        let cors = try GatewayAccessPolicy.cors(request.headers, port: port)
        guard config.state.gateway.enabled else { throw GatewayFailure(503, "gateway disabled") }
        let protocolKind = GatewayProtocol.inbound(request.path)
        let known = protocolKind != nil || request.path == "/v1/models" || request.path == "/api/health" || request.path == "/api/status"
        // No management surface exists on this listener, even for an inference credential.
        guard known else { throw GatewayFailure(404, "route not found") }
        if request.method == "OPTIONS" {
            guard request.headers["origin"] != nil else { throw GatewayFailure(403, "Origin required for preflight") }
            let allowed: Set<String> = ["authorization", "content-type", "x-api-key", "anthropic-version", "anthropic-beta"]
            let requested = (request.headers["access-control-request-headers"] ?? "").lowercased().split(separator: ",")
                .map { String($0).trimmingCharacters(in: .whitespaces) }
            let method = request.headers["access-control-request-method"] ?? ""
            guard requested.allSatisfy(allowed.contains), method == (protocolKind == nil ? "GET" : "POST") else {
                throw GatewayFailure(403, "preflight forbidden")
            }
            var headers = cors
            headers["Access-Control-Allow-Methods"] = method
            headers["Access-Control-Allow-Headers"] = requested.joined(separator: ", ")
            try await writer.head(status: 204, type: "text/plain", headers: headers, length: 0); return
        }
        guard request.method == (protocolKind == nil ? "GET" : "POST") else { throw GatewayFailure(405, "method not allowed") }
        if request.path == "/api/health" { try await writer.json(["ok": true, "name": "All In iOS"], headers: cors); return }
        guard GatewayAccessPolicy.authenticated(request.headers, key: config.gatewayKey) else { throw GatewayFailure(401, "invalid API key") }
        guard rateAllowed(config.state.gateway.requestsPerMinute) else { throw GatewayFailure(429, "rate limit exceeded") }
        if request.path == "/v1/models" { try await writer.json(["object": "list", "data": models(config)], headers: cors); return }
        if request.path == "/api/status" {
            let usable = config.state.providers.filter { provider in
                provider.enabled && provider.models.contains { model in
                    !usableAccounts(provider, model: model, config: config).isEmpty
                }
            }.count
            let response: [String: Any] = [
                "ok": true,
                "name": "All In iOS",
                "gateway": ["running": true, "port": Int(port), "foregroundOnly": true],
                "configuredProviders": config.state.providers.count,
                "usableProviders": usable,
                "availableModels": models(config).count
            ]
            try await writer.json(response, headers: cors); return
        }
        guard let inbound = protocolKind else { throw GatewayFailure(404, "route not found") }
        guard active < max(1, min(32, config.state.gateway.maxConcurrentRequests)) else { throw GatewayFailure(429, "concurrency limit reached") }
        guard request.headers["content-type"]?.components(separatedBy: ";")[0].lowercased().trimmingCharacters(in: .whitespaces) == "application/json" else {
            throw GatewayFailure(400, "application/json required")
        }
        active += 1; defer { active -= 1 }
        try await inference(request, inbound: inbound, config: config, port: port, cors: cors, writer: writer,
                            record: record, currentConfiguration: currentConfiguration)
    }

    private func inference(_ request: IncomingRequest, inbound: GatewayProtocol, config: GatewayRuntimeConfig,
                           port: UInt16, cors: [String: String], writer: GatewayResponseWriter,
                           record: @escaping (UsageRecord) async -> Void,
                           currentConfiguration: (() async -> GatewayRuntimeConfig?)?) async throws {
        let networkPolicy = config.state.gateway.networkPolicy ?? GatewayNetworkPolicy()
        try networkPolicy.validate(ownPort: port)
        let middleware = try SystemPromptMiddleware.apply(request.body, protocolKind: inbound, config: config.state.gateway)
        let parameters = try ParameterOverrideMiddleware.apply(middleware.body, protocolKind: inbound, config: config.state.gateway)
        let preBudgetDocument = try GatewayJSONDocument(parameters.body)
        let streaming = try ProtocolBridge.stream(preBudgetDocument.object)
        let wordGuard = try WordGuardMiddleware.apply(parameters.body, protocolKind: inbound,
            config: config.state.gateway, streaming: streaming)
        let budget = try ContextBudget.apply(wordGuard.body, protocolKind: inbound, config: config.state.gateway)
        let document = try GatewayJSONDocument(budget.body)
        let model = document.object["model"] as! String
        var responseHeaders = cors.merging(budget.responseHeaders) { _, newValue in newValue }
        let appliedMiddleware = [middleware.applied ? "system-prompt" : nil,
            parameters.applied ? "param-override" : nil, wordGuard.applied ? "word-guard" : nil].compactMap { $0 }
        if !appliedMiddleware.isEmpty { responseHeaders["X-AllIn-Middleware"] = appliedMiddleware.joined(separator: ", ") }
        let exposedHeaders = Array(budget.responseHeaders.keys) + (appliedMiddleware.isEmpty ? [] : ["X-AllIn-Middleware"])
        if cors["Access-Control-Allow-Origin"] != nil, !exposedHeaders.isEmpty {
            responseHeaders["Access-Control-Expose-Headers"] = exposedHeaders.sorted().joined(separator: ", ")
        }
        let affinityConfiguration = sessionAffinity.observeConfiguration(enabled: config.state.gateway.sessionAffinityEnabled,
            providers: config.state.providers, groups: config.state.groups, systemPrompt: config.state.gateway.systemPrompt,
            parameterOverrides: config.state.gateway.parameterOverrides, wordGuard: config.state.gateway.wordGuard,
            networkPolicy: config.state.gateway.networkPolicy)
        let affinityKey = config.state.gateway.sessionAffinityEnabled
            ? sessionAffinity.key(headers: request.headers, body: document.object, protocolKind: inbound, model: model) : nil
        var preferredTarget = sessionAffinity.target(for: affinityKey, now: ProcessInfo.processInfo.systemUptime)
        var reservation: SessionAffinityReservation?
        if preferredTarget == nil, let affinityKey {
            let now = ProcessInfo.processInfo.systemUptime
            let reserved = sessionAffinity.reserve(affinityKey, configuration: affinityConfiguration, now: now) {
                guard let first = resolve(model, config: config, advanceGroup: true).first,
                      let firstAccount = account(first.provider, model: first.model, config: config) else { return nil }
                return SessionAffinityTarget(providerID: first.provider.id, endpoint: first.provider.endpoint,
                    protocolKind: first.provider.protocolKind, model: first.model,
                    accountID: firstAccount.id, secretRef: firstAccount.secretRef)
            }
            reservation = reserved.0
            preferredTarget = reserved.1
        }
        defer { sessionAffinity.release(reservation) }
        var candidates = resolve(model, config: config, advanceGroup: preferredTarget == nil)
        if let cachedTarget = preferredTarget {
            if let preferredIndex = candidates.firstIndex(where: { cachedTarget.matches($0.provider, model: $0.model) }),
               usableAccounts(candidates[preferredIndex].provider, model: candidates[preferredIndex].model, config: config).contains(where: {
                   $0.id == cachedTarget.accountID && $0.secretRef == cachedTarget.secretRef
               }) {
                let preferred = candidates.remove(at: preferredIndex)
                candidates.insert(preferred, at: 0)
            } else {
                sessionAffinity.remove(affinityKey)
                preferredTarget = nil
                candidates = resolve(model, config: config, advanceGroup: true)
            }
        }
        guard !candidates.isEmpty else {
            sessionAffinity.remove(affinityKey)
            if !resolve(model, config: config, advanceGroup: false, respectAccountLimits: false).isEmpty {
                throw GatewayFailure(429, "all eligible accounts reached their per-minute request limit")
            }
            throw GatewayFailure(404, "model not found or no usable account")
        }
        var privacy = PrivacySession(settings: config.state.privacy)
        let redacted: [String: Any]
        do { redacted = try privacy.redactRequest(document.object) }
        catch { throw GatewayFailure(422, "invalid privacy rules") }
        // Redaction tokens can be split across arbitrary JSON fields AND SSE events. Until a
        // protocol-aware delta restorer exists, fail BEFORE dispatch; never leak token fragments.
        guard !streaming || privacy.hitCount == 0 else {
            throw GatewayFailure(422, "privacy restoration for streaming redacted content is not supported; use non-streaming")
        }
        let start = Date()
        var localFailure = GatewayFailure(503, "no usable route")
        var rejectedAccountIDsByProvider: [String: Set<String>] = [:]
        var authorizationHasYielded = false
        for (index, candidate) in candidates.enumerated() {
            try Task.checkCancellation()
            if authorizationHasYielded {
                try await GatewayAuthorizationFence.validate(expected: config, currentConfiguration: currentConfiguration)
            }
            let preferredAccount = preferredTarget.flatMap { $0.matches(candidate.provider, model: candidate.model) ? $0 : nil }
            let excluded = rejectedAccountIDsByProvider[candidate.provider.id] ?? []
            guard let account = account(candidate.provider, model: candidate.model, config: config,
                preferred: preferredAccount, excluding: excluded),
                  let secret = config.secrets[account.secretRef] else {
                let eligible = usableAccounts(candidate.provider, model: candidate.model, config: config)
                    .filter { !excluded.contains($0.id) }
                if !eligible.isEmpty && eligible.allSatisfy({ !accountConcurrencyAvailable(candidate.provider, $0) }) {
                    localFailure = GatewayFailure(429, "all eligible accounts reached their concurrent request limit")
                }
                continue
            }
            let outbound: GatewayProtocol
            let urlRequest: URLRequest
            let copilotResponses = candidate.provider.serviceKind == .githubCopilot && inbound == .responses
            do {
                // The stored Copilot protocol stays pinned to its Chat default. Select the native
                // wire format from this request, not from a model-name prefix or mutable URL.
                if copilotResponses { outbound = .responses }
                else { outbound = try GatewayProtocol.provider(candidate.provider.protocolKind) }
                var body = redacted
                body["model"] = candidate.model
                var strippedSessionFields = false
                // Validate all Responses fields, including state IDs, rather than silently stripping them.
                if affinityKey != nil && !copilotResponses {
                    let sanitized = SessionAffinityStore.removingSessionIdentifiers(from: body)
                    body = sanitized.body
                    strippedSessionFields = sanitized.changed
                }
                let converted = try ProtocolBridge.request(body, from: inbound, to: outbound)
                var data = inbound == outbound && privacy.hitCount == 0 && !strippedSessionFields ? try document.replacingModel(candidate.model) :
                    try JSONSerialization.data(withJSONObject: converted, options: [.sortedKeys])
                var inferenceSecret = secret
                if candidate.provider.serviceKind == .githubCopilot {
                    guard inbound == outbound else { throw GatewayFailure(422, "Copilot requires a native text protocol") }
                    if copilotResponses {
                        data = try CopilotResponsesPolicy.prepare(data, streaming: streaming,
                            maximumBytes: config.state.gateway.maxRequestBytes)
                        if config.state.gateway.maxContextTokens > 0 {
                            data = try ContextBudget.apply(data, protocolKind: .responses, config: config.state.gateway).body
                            // The budgeter may rewrite native fields; revalidate and reapply the byte ceiling.
                            data = try CopilotResponsesPolicy.prepare(data, streaming: streaming,
                                maximumBytes: config.state.gateway.maxRequestBytes)
                        }
                    } else {
                        try CopilotRequestPolicy.validate(data)
                    }
                    guard data.count <= HTTPParser.hardBodyLimit else { throw GatewayFailure(413, "outbound request exceeds limit") }
                    authorizationHasYielded = true
                    let authorization: Result<CopilotAccess, Error>
                    do { authorization = .success(try await copilotTokens.access(for: secret)) }
                    catch { authorization = .failure(error) }
                    try Task.checkCancellation()
                    // Revalidate on failure too: stale privacy/group policies must never fall through to an old route.
                    try await GatewayAuthorizationFence.validate(expected: config, currentConfiguration: currentConfiguration)
                    inferenceSecret = try authorization.get().token
                }
                urlRequest = try GatewayOutboundPolicy.request(provider: candidate.provider, secret: inferenceSecret, protocolKind: outbound,
                    body: data, streaming: streaming, incomingHeaders: request.headers, ownPort: port,
                    timeout: config.state.gateway.timeoutSeconds, routedModel: candidate.model)
            } catch {
                if error is CancellationError { throw CancellationError() }
                if let failure = error as? GatewayFailure, failure.status == 409 { throw failure }
                if error is CopilotAuthError {
                    localFailure = GatewayFailure(503, "Copilot authorization unavailable; no model request dispatched")
                } else { localFailure = error as? GatewayFailure ?? GatewayFailure(422, "unsupported route configuration") }
                continue // No upstream inference task was started; selecting another route is safe.
            }
            try Task.checkCancellation()
            guard accountConcurrencyAvailable(candidate.provider, account) else {
                localFailure = GatewayFailure(429, "account reached its concurrent request limit")
                continue
            }
            guard reserveAccountRateSlot(candidate.provider, account: account) else {
                localFailure = GatewayFailure(429, "account reached its per-minute request limit")
                continue
            }
            accountLoad[accountLoadKey(candidate.provider, account), default: 0] += 1
            let activeAccountLoadKey = accountLoadKey(candidate.provider, account)
            providerLoad[candidate.provider.id, default: 0] += 1
            defer { release(account: activeAccountLoadKey, provider: candidate.provider.id) }
            do {
                let outcome: Outcome
                if candidate.provider.serviceKind == .githubCopilot, let copilotDispatcher {
                    outcome = try await forwardCopilot(urlRequest, dispatcher: copilotDispatcher, streaming: streaming,
                        inbound: inbound, outbound: outbound, privacy: privacy, cors: responseHeaders, writer: writer)
                } else {
                    outcome = try await forward(urlRequest, streaming: streaming, inbound: inbound, outbound: outbound,
                        privacy: privacy, cors: responseHeaders, writer: writer, networkPolicy: networkPolicy,
                        copilotResponses: candidate.provider.serviceKind == .githubCopilot && outbound == .responses)
                }
                if candidate.provider.serviceKind == .githubCopilot, outcome.status == 401 {
                    await copilotTokens.invalidate(secret)
                }
                if outcome.responseTerminal == .failed {
                    // A semantic generation failure is not a transport retry permission and
                    // must not preserve a session's affinity to this target.
                    sessionAffinity.remove(affinityKey)
                } else if (200..<300).contains(outcome.status), let affinityKey {
                    if let reservation {
                        sessionAffinity.bind(reservation, target: SessionAffinityTarget(providerID: candidate.provider.id,
                            endpoint: candidate.provider.endpoint, protocolKind: candidate.provider.protocolKind,
                            model: candidate.model, accountID: account.id, secretRef: account.secretRef),
                            configuration: affinityConfiguration, now: ProcessInfo.processInfo.systemUptime)
                    }
                } else if [401, 403, 429].contains(outcome.status) {
                    // Explicit rejection/rate-limit invalidates this preference; unknown outcomes do not.
                    sessionAffinity.remove(affinityKey)
                    rejectedAccountIDsByProvider[candidate.provider.id, default: []].insert(account.id)
                }
                if Self.mayFailover(status: outcome.status, request: document.object), index + 1 < candidates.count {
                    localFailure = GatewayFailure(outcome.status, "explicit upstream authorization/rate rejection; no fallback succeeded")
                    await record(UsageRecord(model: model, provider: candidate.provider.name, statusCode: outcome.status,
                        durationMs: Int(Date().timeIntervalSince(start) * 1000), note: "explicit upstream authorization/rate rejection; next route attempted",
                        attemptNumber: index + 1, providerID: candidate.provider.id, accountID: account.id,
                        accountCredentialRef: account.secretRef, tokenUsageObserved: false, streamCompleted: false,
                        executionState: .responseObserved, responsePhase: .headersObserved,
                        failureKind: UsageFailureKind.classifyHTTPStatus(outcome.status), systemPromptApplied: middleware.applied,
                        parameterOverrideApplied: parameters.applied, wordGuardApplied: wordGuard.applied))
                    continue // Only explicit auth/rate rejection; never 5xx or an unknown network outcome.
                }
                let tokens = Self.usage(outcome.body)
                var notes: [String] = []
                if streaming { notes.append(outcome.streamCompleted == true ? "native stream protocol completion marker observed" : "stream ended without a recognized protocol completion marker") }
                else if !Self.tokenUsageObserved(outcome.body) { notes.append("upstream token usage not observed") }
                if let terminal = outcome.responseTerminal { notes.append("native Responses generation terminal: " + terminal.rawValue) }
                if index > 0 { notes.append("completed after route candidate \(index + 1)") }
                if budget.droppedMessages > 0 { notes.append("context guard dropped \(budget.droppedMessages) old messages; estimated input \(budget.inputTokenEstimate) tokens") }
                await record(UsageRecord(model: model, provider: candidate.provider.name, statusCode: outcome.status,
                    inputTokens: tokens.0, outputTokens: tokens.1, durationMs: Int(Date().timeIntervalSince(start) * 1000),
                    note: notes.joined(separator: "; "), attemptNumber: index + 1,
                    providerID: candidate.provider.id, accountID: account.id, accountCredentialRef: account.secretRef,
                    tokenUsageObserved: Self.tokenUsageObserved(outcome.body),
                    streamCompleted: streaming ? outcome.streamCompleted : nil,
                    timeToFirstByteMs: outcome.timeToFirstByteMs,
                    executionState: .responseObserved, responsePhase: outcome.responsePhase,
                    failureKind: outcome.responseTerminal == .failed ? .upstreamServerError : ((200..<300).contains(outcome.status) ? nil : UsageFailureKind.classifyHTTPStatus(outcome.status)),
                    systemPromptApplied: middleware.applied, parameterOverrideApplied: parameters.applied,
                    wordGuardApplied: wordGuard.applied, responseTerminal: outcome.responseTerminal))
                if !(200..<300).contains(outcome.status) {
                    let status = (300..<400).contains(outcome.status) ? 502 : outcome.status
                    try await writer.json(["error": ["message": "upstream rejected request", "type": "upstream_error"]], status: status, headers: responseHeaders)
                }
                return
            } catch {
                await record(UsageRecord(model: model, provider: candidate.provider.name,
                    statusCode: Task.isCancelled ? 499 : 502, durationMs: Int(Date().timeIntervalSince(start) * 1000),
                    note: "upstream outcome unknown or interrupted; not replayed", attemptNumber: index + 1,
                    providerID: candidate.provider.id, accountID: account.id, accountCredentialRef: account.secretRef,
                    tokenUsageObserved: false, streamCompleted: streaming ? false : nil,
                    timeToFirstByteMs: nil, executionState: .unknownAfterDispatch, responsePhase: .unknown,
                    failureKind: Task.isCancelled ? .cancelled : .transportOrProtocol,
                    systemPromptApplied: middleware.applied, parameterOverrideApplied: parameters.applied,
                    wordGuardApplied: wordGuard.applied))
                // Crossing this boundary means a request may have executed, even if no headers arrived.
                // Do not classify DNS, connection resets, timeouts or 5xx as permission to replay.
                if Task.isCancelled { throw CancellationError() }
                throw GatewayFailure(502, "upstream outcome unknown or unsupported response; request was not replayed")
            }
        }
        throw localFailure
    }
    private func release(account: AccountLoadKey, provider: String) {
        accountLoad[account] = max(0, accountLoad[account, default: 0] - 1)
        providerLoad[provider] = max(0, providerLoad[provider, default: 0] - 1)
        if accountLoad[account] == 0 { accountLoad.removeValue(forKey: account) }
        if providerLoad[provider] == 0 { providerLoad.removeValue(forKey: provider) }
    }
    static func mayFailover(status: Int, request: [String: Any]) -> Bool {
        guard [401, 403, 429].contains(status) else { return false }
        func hasSideEffects(_ value: Any) -> Bool {
            if let object = value as? [String: Any] {
                if !Set(object.keys).isDisjoint(with: ["tools", "tool_calls", "tool_call_id", "function_call", "functions",
                    "tool_choice", "previous_response_id", "conversation", "background"]) { return true }
                if let type = object["type"] as? String,
                   ["tool_use", "tool_result", "function_call", "function_call_output", "computer_call", "mcp_call"].contains(type) { return true }
                return object.values.contains(where: hasSideEffects)
            }
            return (value as? [Any])?.contains(where: hasSideEffects) ?? false
        }
        return !hasSideEffects(request)
    }
    static func usage(_ data: Data) -> (Int, Int) {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let usage = object["usage"] as? [String: Any] else { return (0, 0) }
        let input = (try? ProtocolBridge.integer(usage["prompt_tokens"] ?? usage["input_tokens"])) ?? 0
        let output = (try? ProtocolBridge.integer(usage["completion_tokens"] ?? usage["output_tokens"])) ?? 0
        return (input, output)
    }
    static func tokenUsageObserved(_ data: Data) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let usage = object["usage"] as? [String: Any],
              let input = usage["prompt_tokens"] ?? usage["input_tokens"],
              let output = usage["completion_tokens"] ?? usage["output_tokens"],
              let inputCount = try? ProtocolBridge.integer(input),
              let outputCount = try? ProtocolBridge.integer(output) else { return false }
        return inputCount >= 0 && outputCount >= 0
    }

    private struct Outcome {
        let status: Int
        let body: Data
        let timeToFirstByteMs: Int?
        let streamCompleted: Bool?
        let responsePhase: UsageResponsePhase
        var responseTerminal: UsageResponseTerminal? = nil
    }
    private func forwardCopilot(_ request: URLRequest,
                                dispatcher: @Sendable (URLRequest) async throws -> CopilotDispatchReply,
                                streaming: Bool, inbound: GatewayProtocol, outbound: GatewayProtocol,
                                privacy: PrivacySession, cors: [String: String],
                                writer: GatewayResponseWriter) async throws -> Outcome {
        let reply = try await dispatcher(request)
        guard (200...599).contains(reply.status), !(300..<400).contains(reply.status) else {
            throw GatewayFailure(502, "Copilot returned an invalid response status")
        }
        guard (200..<300).contains(reply.status) else {
            return Outcome(status: reply.status, body: Data(), timeToFirstByteMs: nil,
                           streamCompleted: nil, responsePhase: .headersObserved)
        }
        if streaming {
            let type = reply.contentType.components(separatedBy: ";")[0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard type == "text/event-stream", reply.body.count <= HTTPParser.hardBodyLimit else {
                throw GatewayFailure(502, "Copilot returned an unsupported event stream")
            }
            var responseTerminal: UsageResponseTerminal?
            if outbound == .responses {
                var tracker = CopilotResponsesStreamTracker(); tracker.consume(reply.body)
                guard tracker.completed else { throw GatewayFailure(502, "Copilot Responses stream ended without a valid terminal event") }
                responseTerminal = tracker.terminal.flatMap { UsageResponseTerminal(rawValue: $0.rawValue) }
            } else {
                var tracker = SSECompletionTracker(protocolKind: outbound); tracker.consume(reply.body)
                guard tracker.completed else { throw GatewayFailure(502, "Copilot stream ended without a completion event") }
            }
            try await writer.head(status: reply.status, type: "text/event-stream", headers: cors, length: nil)
            try await writer.body(reply.body)
            try await writer.finish()
            return Outcome(status: reply.status, body: Data(), timeToFirstByteMs: nil,
                           streamCompleted: true, responsePhase: .responseCompleted, responseTerminal: responseTerminal)
        }
        let type = reply.contentType.components(separatedBy: ";")[0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard type == "application/json" || (type.hasPrefix("application/") && type.hasSuffix("+json")),
              reply.body.count <= HTTPParser.hardBodyLimit,
              (try? JSONSerialization.jsonObject(with: reply.body)) != nil else {
            throw GatewayFailure(502, "Copilot returned an unsupported JSON response")
        }
        if outbound == .responses { _ = try CopilotResponsesPolicy.terminal(reply.body) }
        var body = reply.body
        if privacy.hitCount > 0 { body = try privacy.restoreJSON(body) }
        body = try ProtocolBridge.response(body, from: outbound, to: inbound)
        try await writer.head(status: reply.status, type: "application/json; charset=utf-8", headers: cors, length: body.count)
        try await writer.body(body)
        return Outcome(status: reply.status, body: body, timeToFirstByteMs: nil,
                       streamCompleted: nil, responsePhase: .responseCompleted)
    }

    private func forward(_ request: URLRequest, streaming: Bool, inbound: GatewayProtocol, outbound: GatewayProtocol,
                         privacy: PrivacySession, cors: [String: String], writer: GatewayResponseWriter,
                         networkPolicy: GatewayNetworkPolicy, copilotResponses: Bool = false) async throws -> Outcome {
        let transport = transportFactory(networkPolicy)
        defer { transport.cancel() }
        let upstreamStarted = Date()
        var firstByteMs: Int?
        let headers = try await transport.open(request)
        guard (200..<300).contains(headers.status) else {
            return Outcome(status: headers.status, body: Data(), timeToFirstByteMs: nil,
                           streamCompleted: nil, responsePhase: .headersObserved)
        }
        if streaming {
            let responseType = headers.contentType.components(separatedBy: ";")[0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard inbound == outbound, privacy.hitCount == 0, responseType == "text/event-stream" else {
                throw GatewayFailure(502, "upstream did not return a supported native event stream")
            }
            var responsesTracker = CopilotResponsesStreamTracker()
            var standardTracker = SSECompletionTracker(protocolKind: outbound)
            try await writer.head(status: headers.status, type: "text/event-stream", headers: cors, length: nil)
            while let chunk = try await transport.next() {
                if firstByteMs == nil { firstByteMs = Int(Date().timeIntervalSince(upstreamStarted) * 1000) }
                if copilotResponses {
                    responsesTracker.consume(chunk)
                    guard !responsesTracker.invalid else { throw GatewayFailure(502, "invalid Copilot Responses stream event") }
                } else { standardTracker.consume(chunk) }
                try await writer.body(chunk)
            }
            let streamCompleted = copilotResponses ? responsesTracker.completed : standardTracker.completed
            guard streamCompleted else {
                throw GatewayFailure(502, "upstream stream ended without a protocol completion event")
            }
            try await writer.finish()
            let responseTerminal = copilotResponses ? responsesTracker.terminal.flatMap { UsageResponseTerminal(rawValue: $0.rawValue) } : nil
            return Outcome(status: headers.status, body: Data(), timeToFirstByteMs: firstByteMs,
                           streamCompleted: true, responsePhase: .responseCompleted, responseTerminal: responseTerminal)
        }
        guard headers.contentType == "application/json" || headers.contentType.hasSuffix("+json") else {
            throw GatewayFailure(502, "upstream did not return JSON")
        }
        var collected = Data()
        while let chunk = try await transport.next() {
            if firstByteMs == nil { firstByteMs = Int(Date().timeIntervalSince(upstreamStarted) * 1000) }
            guard chunk.count <= HTTPParser.hardBodyLimit - collected.count else { throw GatewayFailure(502, "upstream response exceeds limit") }
            collected.append(chunk)
        }
        guard (try? JSONSerialization.jsonObject(with: collected)) != nil else { throw GatewayFailure(502, "invalid upstream JSON") }
        if copilotResponses { _ = try CopilotResponsesPolicy.terminal(collected) }
        if privacy.hitCount > 0 { collected = try privacy.restoreJSON(collected) }
        collected = try ProtocolBridge.response(collected, from: outbound, to: inbound)
        try await writer.head(status: headers.status, type: "application/json; charset=utf-8", headers: cors, length: collected.count)
        try await writer.body(collected)
        return Outcome(status: headers.status, body: collected, timeToFirstByteMs: firstByteMs,
                       streamCompleted: nil, responsePhase: .responseCompleted)
    }
}

struct GatewayOutboundPolicy {
    static func validateDefaultHeaders(_ headers: [String: String]) throws {
        let forbidden = Set(["authorization", "x-api-key", "anthropic-beta", "anthropic-version", "proxy-authorization", "proxy-authenticate", "cookie", "set-cookie", "host", "connection", "content-length", "transfer-encoding", "accept-encoding", "origin", "referer", "forwarded", "x-forwarded-for", "x-forwarded-host", "x-forwarded-proto", "content-type", "accept"])
        guard headers.count <= 128 else { throw GatewayFailure(422, "too many provider default headers") }
        for (name, value) in headers {
            let lower = name.lowercased()
            guard HTTPParser.validHeaderName(name), name.utf8.count <= 128,
                  !forbidden.contains(lower), !lower.hasPrefix("proxy-"),
                  !lower.hasPrefix("sec-"), !lower.hasPrefix("access-control-"),
                  !value.isEmpty, value.utf8.count <= 4096,
                  value.utf8.allSatisfy({ (32...126).contains($0) }) else {
                throw GatewayFailure(422, "provider contains unsafe default headers")
            }
        }
    }

    static func request(provider: Provider, secret: String, protocolKind: GatewayProtocol, body: Data,
                        streaming: Bool, incomingHeaders: [String: String], ownPort: UInt16,
                        timeout: Int, routedModel: String? = nil) throws -> URLRequest {
        guard provider.hasValidServiceConfiguration, ProviderCredentialPolicy.validAPIKey(secret) else {
            throw GatewayFailure(422, "invalid dedicated service credential or endpoint configuration")
        }
        var payload = body
        if provider.serviceKind == .githubCopilot {
            switch protocolKind {
            case .chat:
                try CopilotRequestPolicy.validate(body)
            case .responses:
                payload = try CopilotResponsesPolicy.prepare(body, streaming: streaming)
            case .messages:
                throw GatewayFailure(422, "Copilot does not support Messages ingress")
            }
            let json = try GatewayJSONDocument(payload).object
            guard let model = json["model"] as? String, !model.isEmpty,
                  routedModel == nil || routedModel == model else {
                throw GatewayFailure(422, "Copilot request model does not match the selected provider route")
            }
        }
        guard let components = URLComponents(string: provider.endpoint),
              let scheme = components.scheme?.lowercased(), let host = components.host?.lowercased(),
              components.user == nil, components.password == nil, components.query == nil,
              components.fragment == nil, !host.isEmpty else { throw GatewayFailure(422, "invalid provider endpoint") }
        let normalizedHost = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        let local = normalizedHost == "localhost" || normalizedHost == "::1" ||
            (IPv4Address(normalizedHost) != nil && normalizedHost.hasPrefix("127."))
        guard !secret.isEmpty, secret.utf8.count <= 16_384, secret.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw GatewayFailure(422, "invalid upstream credential format")
        }
        guard scheme == "https" || (scheme == "http" && local) else {
            throw GatewayFailure(422, "provider endpoint must use HTTPS; HTTP is allowed only on loopback")
        }
        guard (components.port ?? (scheme == "https" ? 443 : 80)) != Int(ownPort) else { throw GatewayFailure(422, "provider endpoint loops back to this gateway port") }
        let parts = components.path.split(separator: "/").map(String.init)
        guard !parts.contains(where: { $0 == "." || $0 == ".." }),
              !components.path.contains("%2f") && !components.path.contains("%2F") else {
            throw GatewayFailure(422, "invalid provider endpoint path")
        }
        var target = components
        target.path = "/" + (parts + [String(protocolKind.suffix.dropFirst())]).joined(separator: "/")
        guard let url = target.url else { throw GatewayFailure(422, "invalid provider endpoint URL") }
        var request = URLRequest(url: url, timeoutInterval: TimeInterval(max(5, min(600, timeout))))
        request.httpMethod = "POST"; request.httpBody = payload
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(streaming ? "text/event-stream" : "application/json", forHTTPHeaderField: "Accept")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.setValue("AllIn-iOS-Gateway/1", forHTTPHeaderField: "User-Agent")
        if protocolKind == .messages {
            request.setValue(secret, forHTTPHeaderField: "x-api-key")
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            if let beta = incomingHeaders["anthropic-beta"], beta.utf8.count <= 1024,
               beta.utf8.allSatisfy({ (32...126).contains($0) }) {
                request.setValue(beta, forHTTPHeaderField: "anthropic-beta")
            }
        } else { request.setValue("Bearer \(secret)", forHTTPHeaderField: "Authorization") }
        try validateDefaultHeaders(provider.defaultHeaders)
        for (name, value) in provider.defaultHeaders {
            request.setValue(value, forHTTPHeaderField: name)
        }
        if provider.serviceKind == .githubCopilot {
            if protocolKind == .responses { try CopilotResponsesPolicy.decorate(&request, data: body) }
            else { try CopilotRequestPolicy.decorate(&request, data: body) }
        }
        return request
    }
}
