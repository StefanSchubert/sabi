import XCTest
import GRDB
@testable import SabiApp

/// US7 (T079) — Open Science consent: three strictly separated states (FR-052),
/// explicit and revocable contribution consent (FR-053), privacy state machine (T083).
///
/// Written FIRST (TDD): these tests define the consent semantics —
/// - local-only mode (S0) never requests or implies a consent (AS1),
/// - sync runs without any consent and implies no contribution (FR-052/AS2),
/// - grant records scope + timestamp, revocation takes effect (FR-053/AS3/AS4),
/// - `device_profile.privacy_state` transitions: S0→S1 (sign-in), S1→S2 (grant),
///   S2→S1 (revoke), S*→S0 (unlink; local data remains, FR-048).
final class ConsentStateTests: XCTestCase {

    private var tempDir: URL!
    private var db: AppDatabase!

    override func setUpWithError() throws {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("consent-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        db = try AppDatabase(path: tempDir.appendingPathComponent("sabi.sqlite").path)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
        super.tearDown()
    }

    // MARK: - FR-052 / AS1: local-only mode (S0)

    func test_localOnlyStartsInStateS0WithoutAnyConsent() throws {
        let deviceId = try DeviceIdentity.deviceId(in: db)
        XCTAssertEqual(try PrivacyStateManager.current(deviceId: deviceId, in: db), .s0)
        XCTAssertNil(try ConsentService(db: db).activeConsent(for: .openScience))
    }

    func test_localOnlyModeRequestsNoConsent() throws {
        // S0: granting is rejected — no consent row, no outbox record (AS1).
        let deviceId = try DeviceIdentity.deviceId(in: db)
        XCTAssertEqual(try PrivacyStateManager.current(deviceId: deviceId, in: db), .s0)
        do {
            _ = try ConsentService(db: db).grant()
            XCTFail("grant must be rejected in local-only mode")
        } catch let error as ConsentError {
            XCTAssertEqual(error, .notLinked)
        }
        XCTAssertNil(try ConsentService(db: db).activeConsent(for: .openScience))
        XCTAssertEqual(try OutboxWriter(db: db).pendingCount(), 0)
    }

    // MARK: - FR-052 / AS2: sync without consent, no contribution implied

    func test_syncRunsWithoutConsentAndImpliesNoContribution() async throws {
        let deviceId = try DeviceIdentity.deviceId(in: db)
        try PrivacyStateManager.transition(deviceId: deviceId, to: .s1, in: db)   // linked account
        let service = ConsentService(db: db)
        XCTAssertNil(try service.activeConsent(for: .openScience))

        // A domain change in the outbox — sync must run WITHOUT any consent.
        let tankId = UuidV7.new()
        try OutboxWriter(db: db).apply(op: .create) { database in
            try database.execute(
                sql: "INSERT INTO tank (id, name) VALUES (?, ?)",
                arguments: [tankId, "Sync Tank"])
            return OutboxWriter.Change(
                entityType: "tank", entityId: tankId, baseRevision: 0, localRevision: 1)
        }

        let pusher = AcceptingPusher()
        let result = try await PushEngine(db: db, pusher: pusher)
            .pushPending(deviceId: deviceId)

        XCTAssertEqual(result.accepted, 1)               // sync ran — no consent required
        let pushed = await pusher.pushedCategories
        XCTAssertTrue(pushed.contains("tank"))

        // No contribution implied: the tier stays S1, and sync created no consent row.
        XCTAssertEqual(try PrivacyStateManager.current(deviceId: deviceId, in: db), .s1)
        XCTAssertNil(try service.activeConsent(for: .openScience))
    }

    // MARK: - FR-053 / AS3: grant records scope + timestamp

    func test_grantRecordsScopeAndTimestamp() throws {
        let deviceId = try DeviceIdentity.deviceId(in: db)
        try PrivacyStateManager.transition(deviceId: deviceId, to: .s1, in: db)
        let before = ISO8601Timestamp.now()

        let record = try ConsentService(db: db).grant()

        XCTAssertEqual(record.scope, ConsentScope.openScience.rawValue)
        XCTAssertNil(record.revokedAt)
        // The timestamp is recorded and parseable (UTC ISO-8601, fixed width →
        // lexicographic order == chronological order).
        XCTAssertNotNil(ISO8601Timestamp.date(from: record.grantedAt))
        XCTAssertFalse(record.grantedAt < before, "granted_at must not precede the grant call")

        // Visible in the app: the active consent is readable.
        let active = try ConsentService(db: db).activeConsent(for: .openScience)
        XCTAssertEqual(active?.id, record.id)

        // Enqueued for sync: consent_record → server sync_consent (data-model.md §1.1).
        let pending = try OutboxWriter(db: db).pendingRecords()
        XCTAssertEqual(pending.count, 1)
        XCTAssertEqual(pending.first?.entityType, "consent_record")
        XCTAssertEqual(pending.first?.entityId, record.id)
        XCTAssertEqual(pending.first?.op, "create")

        // Privacy tier S1 → S2 (T083).
        XCTAssertEqual(try PrivacyStateManager.current(deviceId: deviceId, in: db), .s2)
    }

    func test_grantIsIdempotent() throws {
        let deviceId = try DeviceIdentity.deviceId(in: db)
        try PrivacyStateManager.transition(deviceId: deviceId, to: .s1, in: db)
        let service = ConsentService(db: db)

        let first = try service.grant()
        let second = try service.grant()

        XCTAssertEqual(second.id, first.id)             // same consent, no second row
        XCTAssertEqual(try service.records(for: .openScience).count, 1)
        XCTAssertEqual(try OutboxWriter(db: db).pendingCount(), 1)   // one outbox record
        XCTAssertEqual(try PrivacyStateManager.current(deviceId: deviceId, in: db), .s2)
    }

    // MARK: - FR-053 / AS4: revocation takes effect

    func test_revokeTakesEffectAndIsVisible() throws {
        let deviceId = try DeviceIdentity.deviceId(in: db)
        try PrivacyStateManager.transition(deviceId: deviceId, to: .s1, in: db)
        let service = ConsentService(db: db)
        let granted = try service.grant()

        let revoked = try service.revoke()

        XCTAssertEqual(revoked?.id, granted.id)
        XCTAssertNotNil(revoked?.revokedAt)             // revocation timestamp recorded
        XCTAssertNil(try service.activeConsent(for: .openScience))   // takes effect immediately
        XCTAssertEqual(try PrivacyStateManager.current(deviceId: deviceId, in: db), .s1)

        // Enqueued as an update for the same entity (the server upserts sync_consent).
        let pending = try OutboxWriter(db: db).pendingRecords()
        XCTAssertEqual(pending.count, 2)                // create (grant) + update (revoke)
        let update = pending.first { $0.op == "update" }
        XCTAssertEqual(update?.entityType, "consent_record")
        XCTAssertEqual(update?.entityId, granted.id)
    }

    func test_revokeWithoutActiveConsentIsNoOp() throws {
        let deviceId = try DeviceIdentity.deviceId(in: db)
        try PrivacyStateManager.transition(deviceId: deviceId, to: .s1, in: db)
        let service = ConsentService(db: db)

        let result = try service.revoke()

        XCTAssertNil(result)
        XCTAssertEqual(try service.records(for: .openScience).count, 0)
        XCTAssertEqual(try OutboxWriter(db: db).pendingCount(), 0)
        XCTAssertEqual(try PrivacyStateManager.current(deviceId: deviceId, in: db), .s1)
    }

    // MARK: - T083: privacy state machine

    func test_privacyStateMachineFollowsAccountLifecycle() throws {
        let deviceId = try DeviceIdentity.deviceId(in: db)
        let service = ConsentService(db: db)

        // S0 → S1 (sign-in).
        try PrivacyStateManager.transition(deviceId: deviceId, to: .s1, in: db)
        XCTAssertEqual(try PrivacyStateManager.current(deviceId: deviceId, in: db), .s1)

        // S1 → S2 (consent granted).
        _ = try service.grant()
        XCTAssertEqual(try PrivacyStateManager.current(deviceId: deviceId, in: db), .s2)

        // S2 → S1 (revoked).
        _ = try service.revoke()
        XCTAssertEqual(try PrivacyStateManager.current(deviceId: deviceId, in: db), .s1)

        // S* → S0 (account unlinked).
        try PrivacyStateManager.transition(deviceId: deviceId, to: .s0, in: db)
        XCTAssertEqual(try PrivacyStateManager.current(deviceId: deviceId, in: db), .s0)
    }

    func test_invalidPrivacyTransitionThrowsAndLeavesStateUnchanged() throws {
        let deviceId = try DeviceIdentity.deviceId(in: db)

        // S0 → S2 is not a defined transition (no account, no consent).
        XCTAssertThrowsError(try PrivacyStateManager.transition(deviceId: deviceId, to: .s2, in: db))
        XCTAssertEqual(try PrivacyStateManager.current(deviceId: deviceId, in: db), .s0)
    }

    func test_unlinkResetsToS0RevokesConsentButKeepsLocalData() throws {
        let deviceId = try DeviceIdentity.deviceId(in: db)
        try PrivacyStateManager.transition(deviceId: deviceId, to: .s1, in: db)
        let service = ConsentService(db: db)
        _ = try service.grant()

        // A local domain record (the user's data).
        let tankId = UuidV7.new()
        try OutboxWriter(db: db).apply(op: .create) { database in
            try database.execute(
                sql: "INSERT INTO tank (id, name) VALUES (?, ?)",
                arguments: [tankId, "Local Tank"])
            return OutboxWriter.Change(
                entityType: "tank", entityId: tankId, baseRevision: 0, localRevision: 1)
        }

        // Unlink (S* → S0): the active consent is revoked …
        try ConsentService.revokeActiveOnUnlink(in: db)
        try PrivacyStateManager.transition(deviceId: deviceId, to: .s0, in: db)

        XCTAssertEqual(try PrivacyStateManager.current(deviceId: deviceId, in: db), .s0)
        XCTAssertNil(try service.activeConsent(for: .openScience))

        // … but the local data remains on the device (FR-048).
        let tank = try db.dbQueue.read { database in
            try Row.fetchOne(database, sql: "SELECT name FROM tank WHERE id = ?",
                             arguments: [tankId])
        }
        XCTAssertEqual(tank?["name"] as? String, "Local Tank")
    }

    // MARK: - Scripted push seam (HTTP-free, same pattern as SyncEngineTests)

    /// Accepts every item; records the pushed categories.
    private actor AcceptingPusher: SyncPusher {
        var pushedCategories: [String] = []

        func push(deviceId: String, items: [SyncPushItem]) async throws -> SyncPushOutcome {
            pushedCategories.append(contentsOf: items.map(\.category))
            return SyncPushOutcome(
                results: items.map { item in
                    SyncPushResult(idempotencyKey: item.idempotencyKey, status: .accepted,
                                   serverRevision: 1, seq: 1, conflictClass: nil,
                                   conflictServerRevision: nil, conflictServerPayload: nil,
                                   conflictServerTombstone: nil, rejectionCode: nil,
                                   rejectionDetail: nil)
                },
                cursor: 0)
        }
    }
}
