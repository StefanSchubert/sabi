import XCTest
@testable import SabiApp

/// Unit tests for the FR-032 mapping: a protocol version mismatch (HTTP 426,
/// `SYNC_VERSION_MISMATCH`) is TERMINAL and actionable — the sync status
/// surface must show a dedicated "app update required" message instead of the
/// raw `SyncError` description. Everything else passes the PII-free
/// description through (FR-038/FR-051).
///
/// The literal localized text is asserted in the UI E2E (T089, en_US); here
/// only the branch selection is pinned — the unit-test target does not embed
/// the app's Localizable.strings.
final class ProtocolVersionMismatchMappingTests: XCTestCase {

    func testVersionMismatchGetsDedicatedMessage() {
        let reason = SyncFailureReason.text(
            lastError: SyncError.versionMismatch,
            description: "versionMismatch")
        XCTAssertNotNil(reason)
        // The raw description must NOT leak into the user-facing reason —
        // that is the whole point of the mapping (spec edge case, FR-032).
        XCTAssertNotEqual(reason, "versionMismatch")
    }

    func testTransportErrorPassesDescriptionThrough() {
        let reason = SyncFailureReason.text(
            lastError: SyncError.transport("network down"),
            description: "transport(network down)")
        XCTAssertEqual(reason, "transport(network down)")
    }

    func testUnrelatedErrorPassesDescriptionThrough() {
        struct DomainError: Error {}
        let reason = SyncFailureReason.text(
            lastError: DomainError(),
            description: "DomainError()")
        XCTAssertEqual(reason, "DomainError()")
    }

    func testNilErrorYieldsNilReason() {
        XCTAssertNil(SyncFailureReason.text(lastError: nil, description: nil))
    }

    func testNilErrorWithStaleDescriptionPassesThrough() {
        // A clean cycle clears BOTH fields in the engine; if only one were
        // cleared, the stale description would resurface — pin the contract.
        let reason = SyncFailureReason.text(
            lastError: nil, description: "stale")
        XCTAssertEqual(reason, "stale")
    }

    // MARK: - AppConfig override (the test seam for the 426 path)

    func testSyncProtocolVersionsDefault() {
        // Without the DEBUG override key, the app advertises exactly 1.0 —
        // the only version the server implements (sync-protocol.md §2).
        UserDefaults.standard.removeObject(forKey: "sabi.syncProtocolVersions")
        XCTAssertEqual(AppConfig.syncProtocolVersions, ["1.0"])
    }

    func testSyncProtocolVersionsDebugOverride() {
        // The launch-argument seam (`-sabi.syncProtocolVersions 0.9`) must
        // reach the advertised version set — this is what T089's E2E uses to
        // simulate an old client against the current server.
        UserDefaults.standard.set("0.9", forKey: "sabi.syncProtocolVersions")
        defer { UserDefaults.standard.removeObject(forKey: "sabi.syncProtocolVersions") }
        XCTAssertEqual(AppConfig.syncProtocolVersions, ["0.9"])

        UserDefaults.standard.set(" 2.0 , 1.5 ", forKey: "sabi.syncProtocolVersions")
        XCTAssertEqual(AppConfig.syncProtocolVersions, ["2.0", "1.5"])

        // Empty/whitespace-only override falls back to the default set.
        UserDefaults.standard.set("  ", forKey: "sabi.syncProtocolVersions")
        XCTAssertEqual(AppConfig.syncProtocolVersions, ["1.0"])
    }

    func testSessionCacheAdvertisesAppConfigVersions() {
        UserDefaults.standard.set("9.9", forKey: "sabi.syncProtocolVersions")
        defer { UserDefaults.standard.removeObject(forKey: "sabi.syncProtocolVersions") }
        XCTAssertEqual(SyncSessionCache.supportedProtocolVersions, ["9.9"])
    }
}
