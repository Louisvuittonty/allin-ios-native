import Foundation

/// A credential exchange can suspend while the user changes routing/privacy or revokes an account.
/// Do not reuse an earlier routing snapshot after that suspension, even if exchange itself failed.
/// This value is compared only in memory. It is never logged or persisted.
enum GatewayAuthorizationFence {
    static func validate(expected: GatewayRuntimeConfig, current: GatewayRuntimeConfig?) throws {
        guard let current, current.state.gateway.enabled,
              current.gatewayKey == expected.gatewayKey, current.secrets == expected.secrets,
              try snapshot(current.state) == snapshot(expected.state) else {
            throw GatewayFailure(409, "account or policy changed while authorizing; request not dispatched")
        }
    }

    static func validate(expected: GatewayRuntimeConfig,
                         currentConfiguration: (() async -> GatewayRuntimeConfig?)?) async throws {
        guard let currentConfiguration else {
            throw GatewayFailure(409, "current authorization configuration unavailable; request not dispatched")
        }
        let current = await currentConfiguration()
        try Task.checkCancellation()
        try validate(expected: expected, current: current)
    }

    private struct Snapshot: Encodable {
        let gateway: GatewayConfig
        let providers: [Provider]
        let groups: [RouteGroup]
        let privacy: PrivacySettings
    }

    private static func snapshot(_ state: PersistentState) throws -> Data {
        let providers = state.providers.map { provider -> Provider in
            var copy = provider
            for index in copy.accounts.indices {
                // Unrelated successful requests must not invalidate an authorization in flight.
                // Cooldown, permissions, enabled state and credential generations DO remain in the fence.
                copy.accounts[index].requestCount = 0
                copy.accounts[index].failureCount = 0
            }
            return copy
        }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(Snapshot(gateway: state.gateway, providers: providers,
                                           groups: state.groups, privacy: state.privacy))
    }
}
