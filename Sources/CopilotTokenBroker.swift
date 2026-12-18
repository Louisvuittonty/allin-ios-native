import Foundation
import CryptoKit

/// GitHub OAuth access tokens used here are reusable credentials, not rotating refresh tokens.
/// Only token-exchange GETs are single-flighted. This actor never sends or retries inference.
actor CopilotTokenBroker {
    static let shared = CopilotTokenBroker()
    private struct Entry { let access: CopilotAccess; let refreshAfter: Date }
    private final class Flight {
        let id: UUID
        let task: Task<CopilotAccess, Error>
        var revoked = false // read/written only by this actor, shared by all waiters
        init(id: UUID, task: Task<CopilotAccess, Error>) { self.id = id; self.task = task }
    }
    private let api: CopilotAPI
    private let now: () -> Date
    private var entries: [String: Entry] = [:]
    private var flights: [String: Flight] = [:]
    private var cooldowns: [String: (Date, CopilotAuthError)] = [:]
    private let capacity = 512

    init(api: CopilotAPI = CopilotAPI(), now: @escaping () -> Date = Date.init) {
        self.api = api; self.now = now
    }

    func access(for serialized: String) async throws -> CopilotAccess {
        try Task.checkCancellation()
        guard let credential = CopilotCredential.decode(serialized) else { throw CopilotAuthError.invalidCredential }
        let key = Self.key(serialized)
        let date = now()
        if let entry = entries[key], entry.refreshAfter > date, entry.access.expiresAt > date.addingTimeInterval(30) {
            return entry.access
        }
        if let cooldown = cooldowns[key], cooldown.0 > date { throw cooldown.1 }
        cooldowns = cooldowns.filter { $0.value.0 > date }
        entries = entries.filter { $0.value.access.expiresAt > date }
        let flight: Flight
        if let existing = flights[key] { flight = existing }
        else {
            guard flights.count < capacity, entries.count + cooldowns.count < capacity || entries[key] != nil else {
                throw CopilotAuthError.busy
            }
            let api = self.api
            let id = UUID()
            let task = Task { try await api.exchange(githubToken: credential.githubToken, now: date) }
            flight = Flight(id: id, task: task)
            flights[key] = flight
        }
        do {
            let access = try await flight.task.value
            guard !flight.revoked else { throw CopilotAuthError.staleAccount }
            if flights[key]?.id == flight.id {
                flights.removeValue(forKey: key)
                let current = now()
                guard access.expiresAt > current.addingTimeInterval(30) else { throw CopilotAuthError.expired }
                entries[key] = Entry(access: access,
                    refreshAfter: min(access.expiresAt.addingTimeInterval(-30), max(current.addingTimeInterval(30), access.expiresAt.addingTimeInterval(-300))))
                cooldowns.removeValue(forKey: key)
            }
            try Task.checkCancellation()
            guard access.expiresAt > now().addingTimeInterval(30) else { throw CopilotAuthError.expired }
            return access
        } catch {
            if flights[key]?.id == flight.id {
                flights.removeValue(forKey: key)
                let safe = error as? CopilotAuthError ?? .unavailable
                let wait: TimeInterval = safe == .rateLimited ? 120 : (safe == .invalidCredential || safe == .denied ? 300 : 30)
                cooldowns[key] = (now().addingTimeInterval(wait), safe)
            }
            if error is CancellationError { throw CancellationError() }
            throw error as? CopilotAuthError ?? .unavailable
        }
    }

    func invalidate(_ serialized: String) {
        let key = Self.key(serialized)
        entries.removeValue(forKey: key); cooldowns.removeValue(forKey: key)
        if let flight = flights.removeValue(forKey: key) { flight.revoked = true; flight.task.cancel() }
    }

    private static func key(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
