import Foundation
import CryptoKit

struct SessionAffinityTarget: Equatable {
    let providerID: String
    let endpoint: String
    let protocolKind: ProviderProtocol
    let model: String
    let accountID: String
    let secretRef: String

    func matches(_ provider: Provider, model candidateModel: String) -> Bool {
        providerID == provider.id && endpoint == provider.endpoint && protocolKind == provider.protocolKind &&
        model == candidateModel
    }
}

/// Process-local, bounded preference. Only HMAC fingerprints of explicit session IDs are retained.
struct SessionAffinityStore {
    private struct Entry {
        let target: SessionAffinityTarget
        let created: TimeInterval
        var lastAccess: TimeInterval
    }

    private let hmacKey = SymmetricKey(size: .bits256)
    private var entries: [String: Entry] = [:]
    private var configurationFingerprint: Data?
    private let capacity = 1024
    private let ttl: TimeInterval = 30 * 60

    var count: Int { entries.count }

    static func sessionID(headers: [String: String], body: [String: Any]) -> String? {
        let normalized = Dictionary(headers.map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { first, _ in first })
        let headerNames = [
            "x-magpie-session", "x-claude-code-session-id", "x-session-id", "session-id",
            "session_id", "x-conversation-id", "x-opencode-session-id", "x-opencode-session",
            "x-session-affinity", "thread-id", "thread_id", "x-thread-id"
        ]
        for name in headerNames {
            if let id = validated(normalized[name]) { return id }
        }
        for name in ["conversation_id", "session_id", "thread_id"] {
            if let id = validated(body[name] as? String) { return id }
        }
        if let metadata = body["metadata"] as? [String: Any] {
            for name in ["session_id", "thread_id"] {
                if let id = validated(metadata[name] as? String) { return id }
            }
        }
        return nil
    }

    static func validated(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.utf8.count <= 512,
              !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return nil }
        return value
    }

    func key(headers: [String: String], body: [String: Any], protocolKind: GatewayProtocol, model: String) -> String? {
        guard let session = Self.sessionID(headers: headers, body: body),
              !model.isEmpty, model.utf8.count <= 512 else { return nil }
        let protocolName: String
        switch protocolKind { case .chat: protocolName = "chat"; case .messages: protocolName = "messages"; case .responses: protocolName = "responses" }
        var message = Data()
        for part in [session, protocolName, model] {
            let bytes = Data(part.utf8)
            let count = UInt32(bytes.count)
            message.append(UInt8((count >> 24) & 0xff)); message.append(UInt8((count >> 16) & 0xff))
            message.append(UInt8((count >> 8) & 0xff)); message.append(UInt8(count & 0xff))
            message.append(bytes)
        }
        return HMAC<SHA256>.authenticationCode(for: message, using: hmacKey)
            .map { String(format: "%02x", $0) }.joined()
    }

    /// Changes to routable identities/availability invalidate every old preference.
    mutating func observeConfiguration(enabled: Bool, providers: [Provider], groups: [RouteGroup]) -> Data {
        let snapshot = RoutingFingerprint(enabled: enabled, providers: providers.map { RoutingFingerprint.ProviderFingerprint($0) },
                                         groups: groups.map { RoutingFingerprint.Group($0) })
        let data = (try? JSONEncoder().encode(snapshot)) ?? Data()
        let fingerprint = Data(SHA256.hash(data: data))
        if let old = configurationFingerprint, old != fingerprint { entries.removeAll(keepingCapacity: true) }
        configurationFingerprint = fingerprint
        return fingerprint
    }

    mutating func target(for key: String?, now: TimeInterval) -> SessionAffinityTarget? {
        guard let key else { return nil }
        purge(now: now)
        guard var entry = entries[key] else { return nil }
        entry.lastAccess = now
        entries[key] = entry
        return entry.target
    }

    mutating func bind(_ key: String?, target: SessionAffinityTarget, configuration: Data, now: TimeInterval) {
        guard let key, configuration == configurationFingerprint else { return }
        purge(now: now)
        entries[key] = Entry(target: target, created: now, lastAccess: now)
        while entries.count > capacity {
            guard let oldest = entries.min(by: { $0.value.lastAccess < $1.value.lastAccess })?.key else { break }
            entries.removeValue(forKey: oldest)
        }
    }

    mutating func remove(_ key: String?) {
        guard let key else { return }
        entries.removeValue(forKey: key)
    }

    mutating func clear() { entries.removeAll(keepingCapacity: true) }

    private mutating func purge(now: TimeInterval) {
        entries = entries.filter { now >= $0.value.lastAccess && now - $0.value.lastAccess < ttl && now >= $0.value.created }
    }
}

private struct RoutingFingerprint: Codable {
    struct Account: Codable {
        let id: String
        let secretRef: String
        let enabled: Bool
        let weight: Int
        let coolDownUntil: Date?
        init(_ account: ProviderAccount) {
            id = account.id; secretRef = account.secretRef; enabled = account.enabled
            weight = account.weight; coolDownUntil = account.coolDownUntil
        }
    }
    struct ProviderFingerprint: Codable {
        let id: String
        let endpoint: String
        let protocolKind: String
        let enabled: Bool
        let models: [String]
        let accounts: [Account]
        init(_ provider: Provider) {
            id = provider.id; endpoint = provider.endpoint; protocolKind = provider.protocolKind.rawValue
            enabled = provider.enabled; models = provider.models.sorted(); accounts = provider.accounts.map(Account.init)
        }
    }
    struct Member: Codable {
        let id: String
        let providerID: String
        let model: String
        let enabled: Bool
        init(_ member: RouteMember) { id = member.id; providerID = member.providerID; model = member.model; enabled = member.enabled }
    }
    struct Group: Codable {
        let id: String
        let enabled: Bool
        let strategy: String
        let members: [Member]
        init(_ group: RouteGroup) { id = group.id; enabled = group.enabled; strategy = group.strategy.rawValue; members = group.members.map(Member.init) }
    }
    let enabled: Bool
    let providers: [ProviderFingerprint]
    let groups: [Group]
}
