import Foundation
import Combine

/// A row is bound to a credential generation, not an account name, list position or routing choice.
struct CopilotAllowanceTarget: Hashable {
    let providerID: String
    let accountID: String
    let identity: CopilotIdentity
    fileprivate let secretRef: String

    init?(providerID: String, account: ProviderAccount) {
        guard !providerID.isEmpty, !account.id.isEmpty, !account.secretRef.isEmpty,
              let identity = account.copilotIdentity, identity.isValid else { return nil }
        self.providerID = providerID
        accountID = account.id
        secretRef = account.secretRef
        self.identity = identity
    }

    enum Availability: Equatable { case removed, disabled, eligible }

    func availability(in providers: [Provider]) -> Availability {
        let matching = providers.filter { $0.id == providerID }
        guard matching.count == 1, let provider = matching.first,
              provider.serviceKind == .githubCopilot, provider.hasValidServiceConfiguration else { return .removed }
        let rows = provider.accounts.filter { $0.id == accountID }
        guard rows.count == 1, let account = rows.first,
              account.secretRef == secretRef, account.copilotIdentity == identity else { return .removed }
        guard provider.enabled, account.enabled, account.weight > 0, account.hasValidModelAllowlist,
              account.allowedModels?.isEmpty != true else { return .disabled }
        return .eligible
    }
}

/// Runtime UI state only. No credential, error body, billing history or timers in persistent state.
@MainActor
final class CopilotAllowanceChecks: ObservableObject {
    enum Phase: Equatable {
        case idle, loading, loaded, unreported, credentialUnavailable, unauthorized, denied
        case rateLimited, invalidResponse, unavailable, cancelled

        // Local manual-check limits only. These are not inference cooldowns or provider quota windows.
        var delay: Duration {
            switch self {
            case .idle, .loading: return .zero
            case .loaded, .unreported: return .seconds(60)
            case .rateLimited: return .seconds(120)
            case .unauthorized, .denied: return .seconds(300)
            case .credentialUnavailable, .invalidResponse, .unavailable, .cancelled: return .seconds(30)
            }
        }

        static func failure(_ error: Error) -> Phase {
            guard let auth = error as? CopilotAuthError else {
                return error is CancellationError ? .cancelled : .unavailable
            }
            switch auth {
            case .invalidCredential, .expired: return .unauthorized
            case .denied: return .denied
            case .rateLimited: return .rateLimited
            case .invalidResponse: return .invalidResponse
            case .cancelled: return .cancelled
            case .staleAccount: return .credentialUnavailable
            case .busy, .unavailable: return .unavailable
            }
        }
    }

    struct Status: Equatable {
        var phase: Phase = .idle
        var snapshot: CopilotAllowance?
        var retryAt: ContinuousClock.Instant?
        fileprivate var requestID: UUID?
    }

    @Published private var entries: [CopilotAllowanceTarget: Status] = [:]
    private let read: (String) -> String?
    private let fetch: (CopilotCredential) async throws -> CopilotAllowance?
    private let now: () -> ContinuousClock.Instant

    init(read: @escaping (String) -> String?,
         fetch: @escaping (CopilotCredential) async throws -> CopilotAllowance?,
         now: @escaping () -> ContinuousClock.Instant = { ContinuousClock().now }) {
        self.read = read
        self.fetch = fetch
        self.now = now
    }

    func status(for target: CopilotAllowanceTarget) -> Status { entries[target] ?? Status() }

    func secondsRemaining(for target: CopilotAllowanceTarget) -> Int {
        guard let deadline = entries[target]?.retryAt else { return 0 }
        let left = now().duration(to: deadline)
        guard left > .zero else { return 0 }
        let parts = left.components
        return Int(parts.seconds) + (parts.attoseconds > 0 ? 1 : 0)
    }

    /// Called synchronously on provider commits, deletion and restore lock, even with no row on screen.
    func reconcile(with providers: [Provider]) {
        guard !entries.isEmpty else { return }
        var next = entries
        for (key, state) in entries {
            switch key.availability(in: providers) {
            case .eligible: continue
            case .removed: next.removeValue(forKey: key)
            case .disabled:
                // Hide results immediately. A quick off/on must not reset an active local delay.
                let deadline = state.phase == .loading ? now().advanced(by: .seconds(60)) : state.retryAt
                if let deadline, deadline > now() { next[key] = Status(retryAt: deadline) }
                else { next.removeValue(forKey: key) }
            }
        }
        if next != entries { entries = next }
    }

    /// Only the tapped row may initiate a read. Repeated taps neither queue nor retry requests.
    func refresh(_ target: CopilotAllowanceTarget, providers: () -> [Provider]) async {
        guard !Task.isCancelled, target.availability(in: providers()) == .eligible,
              status(for: target).phase != .loading, secondsRemaining(for: target) == 0 else { return }
        guard let stored = read(target.secretRef), let credential = CopilotCredential.decode(stored),
              credential.identity == target.identity else {
            finish(target, phase: .credentialUnavailable, snapshot: nil)
            return
        }

        let previous = status(for: target).snapshot
        let id = UUID()
        entries[target] = Status(phase: .loading, snapshot: previous, requestID: id)
        let phase: Phase
        let snapshot: CopilotAllowance?
        do {
            try Task.checkCancellation()
            let value = try await fetch(credential)
            try Task.checkCancellation()
            phase = value == nil ? .unreported : .loaded
            snapshot = value
        } catch {
            phase = Task.isCancelled ? .cancelled : Phase.failure(error)
            switch phase {
            case .rateLimited, .unavailable, .invalidResponse, .cancelled: snapshot = previous
            default: snapshot = nil
            }
        }

        // A late success *or failure* must not affect a replacement or a newer request.
        guard entries[target]?.requestID == id else { return }
        guard target.availability(in: providers()) == .eligible,
              read(target.secretRef) == stored else {
            entries.removeValue(forKey: target)
            return
        }
        finish(target, phase: phase, snapshot: snapshot)
    }

    private func finish(_ target: CopilotAllowanceTarget, phase: Phase, snapshot: CopilotAllowance?) {
        entries[target] = Status(phase: phase, snapshot: snapshot, retryAt: now().advanced(by: phase.delay))
    }
}
