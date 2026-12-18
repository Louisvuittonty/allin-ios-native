import Foundation

/// Test-only-by-default injection point: production leaves this nil and uses GatewayTransport.
struct CopilotDispatchReply: Sendable {
    let status: Int
    let contentType: String
    let body: Data
}