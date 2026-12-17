import XCTest
@testable import AllInIOS

final class SecretStoreTests: XCTestCase {
    func testKeychainFixtureCanBeReadUpdatedAndDeleted() throws {
        // Use an isolated synthetic entry, never the gateway key or user accounts.
        let key = "regression-fixture-\(UUID().uuidString.lowercased())"
        let store = SecretStore.shared
        defer { store.delete(key) }
        XCTAssertNil(try store.readRequired(key))
        XCTAssertTrue(store.write("synthetic-first-value", for: key))
        XCTAssertEqual(try store.readRequired(key), "synthetic-first-value")
        XCTAssertTrue(store.write("synthetic-updated-value", for: key))
        XCTAssertEqual(try store.readRequired(key), "synthetic-updated-value")
        XCTAssertTrue(store.delete(key))
        XCTAssertNil(try store.readRequired(key))
    }
}
