import XCTest
import Foundation
@testable import AllInIOS

final class GatewayNetworkPolicyTests: XCTestCase {
    func testLegacyAndDirectModesAreBoundedAndProxyModeRequiresSafeHost() throws {
        XCTAssertTrue(GatewayNetworkPolicy().isValid)
        XCTAssertTrue(GatewayNetworkPolicy(mode: .direct, host: "", port: 1).isValid)
        XCTAssertTrue(GatewayNetworkPolicy(mode: .systemDefault, host: "", port: 1).isValid)
        XCTAssertFalse(GatewayNetworkPolicy(mode: .httpProxy, host: "https://proxy.example", port: 8080).isValid)
        XCTAssertFalse(GatewayNetworkPolicy(mode: .httpProxy, host: "proxy.example/path", port: 8080).isValid)
        XCTAssertFalse(GatewayNetworkPolicy(mode: .httpProxy, host: "proxy.example", port: 0).isValid)
        XCTAssertFalse(GatewayNetworkPolicy(mode: .httpProxy, host: "127.1", port: 8080).isValid)
        XCTAssertTrue(GatewayNetworkPolicy(mode: .httpProxy, host: "proxy.example", port: 8080).isValid)
    }

    func testLoopbackTargetsNeverUseExplicitProxyAndInvalidPolicyNeverFallsBack() throws {
        let proxy = GatewayNetworkPolicy(mode: .httpProxy, host: "proxy.example", port: 8080)
        let local = try XCTUnwrap(URL(string: "http://127.0.0.1:9000/v1/chat/completions"))
        let remote = try XCTUnwrap(URL(string: "https://api.example/v1/chat/completions"))
        let localConfig = URLSessionConfiguration.ephemeral
        try proxy.apply(to: localConfig, for: local)
        XCTAssertEqual(localConfig.proxyConfigurations.count, 0)
        let remoteConfig = URLSessionConfiguration.ephemeral
        try proxy.apply(to: remoteConfig, for: remote)
        XCTAssertEqual(remoteConfig.proxyConfigurations.count, 1)
        XCTAssertNil(remoteConfig.connectionProxyDictionary)
        var invalid = proxy; invalid.host = "proxy.example/path"
        XCTAssertThrowsError(try invalid.apply(to: URLSessionConfiguration.ephemeral, for: remote))
    }

    func testListenerPortAndPersistenceRoundTripAreFailClosed() throws {
        let policy = GatewayNetworkPolicy(mode: .httpProxy, host: "proxy.example", port: 8080)
        XCTAssertThrowsError(try policy.validate(ownPort: 8080))
        XCTAssertNoThrow(try policy.validate(ownPort: 9090))
        let encoded = try JSONEncoder.allIn.encode(policy)
        let decoded = try JSONDecoder.allIn.decode(GatewayNetworkPolicy.self, from: encoded)
        XCTAssertEqual(decoded, policy)
        var legacy = GatewayConfig()
        XCTAssertNil(legacy.networkPolicy)
        legacy.networkPolicy = policy
        let restored = try JSONDecoder.allIn.decode(GatewayConfig.self, from: JSONEncoder.allIn.encode(legacy))
        XCTAssertEqual(restored.networkPolicy, policy)
    }
}
