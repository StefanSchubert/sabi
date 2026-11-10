import XCTest
import Security
@testable import SabiApp

/// Unit tests for the Keychain credential store (spec 008-native-ios-client, T039).
///
/// Pins FR-046: tokens/refresh material live ONLY in the Keychain, never in
/// plain app storage. The store is a single-slot key-value vault keyed by a
/// service tag; tests use unique tags so the simulator's persistent Keychain
/// never leaks state between runs.
final class CredentialStoreTests: XCTestCase {

    private var service: String!
    private var store: CredentialStore!

    override func setUpWithError() throws {
        try super.setUpWithError()
        service = "sabi-test-\(UUID().uuidString)"
        store = CredentialStore(service: service)
    }

    override func tearDownWithError() throws {
        store?.clear()
        service = nil
        store = nil
        try super.tearDownWithError()
    }

    private let credentials = CredentialStore.StoredCredentials(
        email: "sabi@bluewhale.de", token: "Bearer eyJ0eXAiOiJKV1Qi.abc.def")

    func testFreshStoreHasNoCredentials() {
        XCTAssertFalse(store.hasCredentials)
        XCTAssertNil(store.load())
    }

    func testSaveThenLoadRoundTrips() throws {
        try store.save(credentials)
        XCTAssertTrue(store.hasCredentials)
        XCTAssertEqual(try store.load(), credentials)
    }

    func testSaveReplacesPreviousCredentials() throws {
        try store.save(credentials)
        let renewed = CredentialStore.StoredCredentials(
            email: "sabi@bluewhale.de", token: "Bearer eyJ0eXAiOiJKV1Qi.renewed")
        try store.save(renewed)
        XCTAssertEqual(try store.load(), renewed)   // single slot — latest wins
    }

    func testClearRemovesCredentials() throws {
        try store.save(credentials)
        store.clear()
        XCTAssertFalse(store.hasCredentials)
        XCTAssertNil(store.load())
    }

    func testClearIsIdempotent() throws {
        store.clear()
        store.clear()   // no throw, no state change
        XCTAssertNil(store.load())
    }

    func testCorruptItemIsReportedAsNotSignedIn() throws {
        // Write raw non-JSON bytes under the same key; load must degrade to nil,
        // never crash or throw (a broken store must not break the app — FR-014).
        let key = "sabi-auth"
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
        ]
        query[kSecValueData as String] = Data("not-json".utf8)
        let status = SecItemAdd(query as CFDictionary, nil)
        XCTAssertEqual(status, errSecSuccess)

        XCTAssertNil(store.load())
        // A subsequent save must recover the slot.
        try store.save(credentials)
        XCTAssertEqual(try store.load(), credentials)
    }
}
