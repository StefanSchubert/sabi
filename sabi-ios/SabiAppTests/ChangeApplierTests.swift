import XCTest
import GRDB
@testable import SabiApp

/// Unit tests for local tombstone application (spec 008-native-ios-client, T060, FR-018).
///
/// Pins the contract of `ChangeApplier` for propagated deletions + `TombstoneSweeper`:
/// - a remote delete tombstones the row (`deleted = 1`) and ADOPTS the delete's
///   revision (R5) — a stale replay of an older update can never resurrect it (SC-005)
/// - every applied delete records a `sync_tombstone` marker (data-model.md §1.4);
///   wire tombstone metadata is optional (fallback: local apply time + 180 d, R6)
/// - a delete of an absent row records the marker only; re-applying it is idempotent
/// - once the checkpoint passes, the sweeper physically removes remote-tombstoned
///   rows (children first — local FKs are enforced), never locally-initiated ones
/// - an unresolved local edit blocks the delete (C3 surfaces on push, SC-005)
/// - end-to-end via `InitialSyncEngine`: delete in the stream → row gone locally,
///   marker kept, re-run does not resurrect (FR-018)
final class ChangeApplierTests: XCTestCase {

    private var db: AppDatabase!
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        // Temp file (not :memory:) — WAL mode cannot be activated on in-memory DBs.
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sabi-tombstone-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        db = try AppDatabase(path: tempDir.appendingPathComponent("sabi.sqlite").path)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
        db = nil
        try super.tearDownWithError()
    }

    // MARK: - Fakes (canonical documents per sync-protocol.md §3.1)

    private let tankA = "0192f3c1-7a2b-7000-8000-0000000000a1"
    private let tankB = "0192f3c1-7a2b-7000-8000-0000000000a2"
    private let meas1 = "0192f3c1-7a2b-7000-8000-0000000000b1"

    private func json(_ string: String) -> Data {
        string.data(using: .utf8)!
    }

    // MARK: - Helpers

    /// Applies one change inside a write transaction (the engine's contract, R4).
    private func apply(_ change: SyncChange, to category: String) throws -> ChangeApplier.Outcome {
        try db.dbQueue.write { database in
            try ChangeApplier(db: db).apply(change, to: category, in: database)
        }
    }

    private func sweep(_ categories: [String]) throws {
        try db.dbQueue.write { database in
            try TombstoneSweeper.sweep(categories: categories, in: database)
        }
    }

    /// Seeds a domain row directly (bypassing the applier — tests start from
    /// an arbitrary local state).
    private func seedTank(_ id: String, revision: Int64, deleted: Int64 = 0) throws {
        try db.dbQueue.write { database in
            try database.execute(
                sql: "INSERT INTO tank (id, name, revision, deleted) VALUES (?, ?, ?, ?)",
                arguments: [id, "Seeded Tank", revision, deleted])
        }
    }

    private func seedMeasurement(_ id: String, tankId: String, revision: Int64) throws {
        try db.dbQueue.write { database in
            try database.execute(
                sql: """
                    INSERT INTO measurement (id, tank_id, parameter_ref, value, measured_at, revision, deleted)
                    VALUES (?, ?, 'ph', 8.1, '2026-11-01T08:00:00Z', ?, 0)
                    """,
                arguments: [id, tankId, revision])
        }
    }

    private func seedPendingOutboxEntry(entityType: String, entityId: String) throws {
        try db.dbQueue.write { database in
            try database.execute(
                sql: """
                    INSERT INTO sync_outbox (id, idempotency_key, entity_type, entity_id, op, base_revision, local_revision, status)
                    VALUES (?, ?, ?, ?, 'update', 5, 6, 'pending')
                    """,
                arguments: [UUID().uuidString, UUID().uuidString, entityType, entityId])
        }
    }

    private func rowState(_ table: String, id: String) throws -> (deleted: Int64, revision: Int64)? {
        try db.dbQueue.read { database in
            guard let row = try Row.fetchOne(
                database, sql: "SELECT deleted, revision FROM \(table) WHERE id = ?", arguments: [id])
            else { return nil }
            return (row["deleted"] as? Int64 ?? -1, row["revision"] as? Int64 ?? -1)
        }
    }

    private func marker(entityType: String, entityId: String) throws -> Row? {
        try db.dbQueue.read { database in
            try Row.fetchOne(
                database,
                sql: "SELECT * FROM sync_tombstone WHERE entity_type = ? AND entity_id = ?",
                arguments: [entityType, entityId])
        }
    }

    private func count(_ table: String) throws -> Int {
        try db.dbQueue.read { database in
            try Int.fetchOne(database, sql: "SELECT COUNT(*) FROM \(table)") ?? -1
        }
    }

    private func checkpoint(_ category: String) throws -> Int64? {
        try db.dbQueue.read { database in
            try Row.fetchOne(
                database, sql: "SELECT cursor FROM sync_checkpoint WHERE category = ?", arguments: [category])?["cursor"] as? Int64
        }
    }

    private func deleteChange(seq: Int64, entityUuid: String, revision: Int64,
                              tombstone: SyncTombstoneInfo? = nil) -> SyncChange {
        SyncChange(seq: seq, op: "delete", entityUuid: entityUuid, revision: revision,
                   payload: nil, tombstone: tombstone)
    }

    // MARK: - Delete application (T060 core)

    func testApplyDeleteTombstonesAdoptsRevisionAndRecordsMarker() throws {
        try seedTank(tankA, revision: 5)

        let outcome = try apply(
            deleteChange(seq: 7, entityUuid: tankA, revision: 6,
                         tombstone: SyncTombstoneInfo(deletedAt: "2026-11-07T11:58:00Z", retentionDays: 180)),
            to: "tank")

        XCTAssertEqual(outcome, .applied)
        // Flagged AND the delete's revision adopted — a stale replay of an older
        // update (rev ≤ 6) is now rejected by the R5 guard.
        let state = try rowState("tank", id: tankA)
        XCTAssertEqual(state?.deleted, 1)
        XCTAssertEqual(state?.revision, 6)

        // The marker survives physical removal and mirrors the server retention (R6).
        let tombstone = try marker(entityType: "tank", entityId: tankA)
        XCTAssertNotNil(tombstone)
        // Wire timestamp normalized to the local format (fractional seconds).
        XCTAssertEqual(tombstone?["deleted_at"] as? String, "2026-11-07T11:58:00.000Z")
        XCTAssertEqual(tombstone?["local_revision"] as? Int64, 6)
        // expires_at = deletedAt + 180 d.
        let deletedDate = ISO8601Timestamp.date(from: tombstone?["deleted_at"] as? String ?? "")
        let expiresDate = ISO8601Timestamp.date(from: tombstone?["expires_at"] as? String ?? "")
        XCTAssertEqual(expiresDate?.timeIntervalSince(deletedDate!), 180 * 86_400)
    }

    func testApplyDeleteWithoutWireMetadataFallsBackToLocalTime() throws {
        try seedTank(tankA, revision: 5)

        let outcome = try apply(deleteChange(seq: 7, entityUuid: tankA, revision: 6), to: "tank")

        XCTAssertEqual(outcome, .applied)
        let tombstone = try marker(entityType: "tank", entityId: tankA)
        XCTAssertNotNil(tombstone)
        // No wire metadata → local apply time + the default retention (180 d).
        let deletedDate = ISO8601Timestamp.date(from: tombstone?["deleted_at"] as? String ?? "")
        let expiresDate = ISO8601Timestamp.date(from: tombstone?["expires_at"] as? String ?? "")
        XCTAssertEqual(expiresDate?.timeIntervalSince(deletedDate!), 180 * 86_400)
    }

    func testApplyDeleteStaleRevisionIsSkipped() throws {
        try seedTank(tankA, revision: 5)

        // The local row is NEWER than the delete — C3 territory; the push
        // surfaces the conflict, the row must stay untouched.
        let outcome = try apply(deleteChange(seq: 7, entityUuid: tankA, revision: 4), to: "tank")

        XCTAssertEqual(outcome, .skippedStale)
        let state = try rowState("tank", id: tankA)
        XCTAssertEqual(state?.deleted, 0)
        XCTAssertEqual(state?.revision, 5)
        XCTAssertNil(try marker(entityType: "tank", entityId: tankA))
    }

    func testApplyDeleteOfAbsentRowRecordsMarkerOnly() throws {
        // The entity was never seen locally (created + deleted before this device
        // linked): record the marker so a stale replay cannot resurrect it.
        let outcome = try apply(deleteChange(seq: 9, entityUuid: tankB, revision: 3), to: "tank")

        XCTAssertEqual(outcome, .applied)
        XCTAssertNil(try rowState("tank", id: tankB))
        let tombstone = try marker(entityType: "tank", entityId: tankB)
        XCTAssertEqual(tombstone?["local_revision"] as? Int64, 3)
    }

    func testApplyDeleteReapplyIsIdempotent() throws {
        try seedTank(tankA, revision: 5)
        XCTAssertEqual(try apply(deleteChange(seq: 7, entityUuid: tankA, revision: 6), to: "tank"), .applied)

        // Re-served delete (US2 AS5 overlap) and an older delete: both no-ops.
        XCTAssertEqual(try apply(deleteChange(seq: 8, entityUuid: tankA, revision: 6), to: "tank"), .skippedStale)
        XCTAssertEqual(try apply(deleteChange(seq: 9, entityUuid: tankA, revision: 5), to: "tank"), .skippedStale)

        // The marker keeps the FIRST delete's revision — never downgraded.
        let tombstone = try marker(entityType: "tank", entityId: tankA)
        XCTAssertEqual(tombstone?["local_revision"] as? Int64, 6)
    }

    func testUnresolvedLocalEditBlocksDelete() throws {
        try seedTank(tankA, revision: 5)
        try seedPendingOutboxEntry(entityType: "tank", entityId: tankA)

        // SC-005: the concurrent modification surfaces as C3 on push — the remote
        // delete must NOT be applied silently.
        let outcome = try apply(deleteChange(seq: 7, entityUuid: tankA, revision: 6), to: "tank")

        XCTAssertEqual(outcome, .skippedLocalEdit)
        let state = try rowState("tank", id: tankA)
        XCTAssertEqual(state?.deleted, 0)
        XCTAssertNil(try marker(entityType: "tank", entityId: tankA))
    }

    // MARK: - Resurrection guard (stale replay vs. explicit resurrection)

    func testStaleReplayAfterPhysicalRemovalDoesNotResurrect() throws {
        try seedTank(tankA, revision: 5)
        XCTAssertEqual(try apply(deleteChange(seq: 7, entityUuid: tankA, revision: 6), to: "tank"), .applied)
        try sweep(["tank"])

        // The row is physically gone; the marker remains.
        XCTAssertNil(try rowState("tank", id: tankA))
        XCTAssertEqual(try marker(entityType: "tank", entityId: tankA)?["local_revision"] as? Int64, 6)

        // A stale replay of an older update must not bring the row back.
        let outcome = try apply(
            SyncChange(seq: 8, op: "update", entityUuid: tankA, revision: 5,
                       payload: json(#"{"uuid":"\#(tankA)","name":"Reef Tank","volume":250}"#)),
            to: "tank")

        XCTAssertEqual(outcome, .skippedStale)
        XCTAssertNil(try rowState("tank", id: tankA))
    }

    func testNewerChangeResurrectsPhysicallyRemovedRow() throws {
        try seedTank(tankA, revision: 5)
        XCTAssertEqual(try apply(deleteChange(seq: 7, entityUuid: tankA, revision: 6), to: "tank"), .applied)
        try sweep(["tank"])

        // A strictly newer change is an explicit resurrection (T100 on the server).
        let outcome = try apply(
            SyncChange(seq: 9, op: "update", entityUuid: tankA, revision: 7,
                       payload: json(#"{"uuid":"\#(tankA)","name":"Reef Tank 2.0","volume":250}"#)),
            to: "tank")

        XCTAssertEqual(outcome, .applied)
        let state = try rowState("tank", id: tankA)
        XCTAssertEqual(state?.deleted, 0)
        XCTAssertEqual(state?.revision, 7)
    }

    func testUpsertResurrectsFlaggedRowWithNewerRevision() throws {
        try seedTank(tankA, revision: 5)
        XCTAssertEqual(try apply(deleteChange(seq: 7, entityUuid: tankA, revision: 6), to: "tank"), .applied)

        // Flagged (not yet swept): a newer remote change legitimately wins.
        let outcome = try apply(
            SyncChange(seq: 8, op: "update", entityUuid: tankA, revision: 7,
                       payload: json(#"{"uuid":"\#(tankA)","name":"Reef Tank 2.0","volume":250}"#)),
            to: "tank")

        XCTAssertEqual(outcome, .applied)
        let state = try rowState("tank", id: tankA)
        XCTAssertEqual(state?.deleted, 0)
        XCTAssertEqual(state?.revision, 7)
    }

    // MARK: - Sweeper (physical removal, data-model.md §1.4)

    func testSweeperLeavesLocalTombstonesAlone() throws {
        // Tank A: remote-tombstoned (marker). Tank B: locally tombstoned
        // (outbox pending, NO marker) — local truth, must never be removed.
        try seedTank(tankA, revision: 5)
        try seedTank(tankB, revision: 3)
        XCTAssertEqual(try apply(deleteChange(seq: 7, entityUuid: tankA, revision: 6), to: "tank"), .applied)
        try db.dbQueue.write { database in
            try database.execute(
                sql: "UPDATE tank SET deleted = 1, revision = 4 WHERE id = ?", arguments: [tankB])
        }

        try sweep(["tank"])

        XCTAssertNil(try rowState("tank", id: tankA))
        let stateB = try rowState("tank", id: tankB)
        XCTAssertEqual(stateB?.deleted, 1)
        // The marker of the propagated deletion stays (stale-replay guard).
        XCTAssertEqual(try marker(entityType: "tank", entityId: tankA)?["local_revision"] as? Int64, 6)
    }

    func testSweeperRemovesDependentsBeforeParents() throws {
        // A tank deletion cascades through the stream (server-side, T098): both
        // the tank and its measurement arrive as deletes. Local FKs are enforced
        // (NO ACTION) — the sweeper must remove children first.
        try seedTank(tankA, revision: 1)
        try seedMeasurement(meas1, tankId: tankA, revision: 1)
        XCTAssertEqual(try apply(deleteChange(seq: 7, entityUuid: tankA, revision: 2), to: "tank"), .applied)
        XCTAssertEqual(try apply(deleteChange(seq: 8, entityUuid: meas1, revision: 2), to: "measurement"), .applied)

        try sweep(["tank", "measurement"])   // parents first in the run order — reversed inside

        XCTAssertEqual(try count("tank"), 0)
        XCTAssertEqual(try count("measurement"), 0)
        XCTAssertEqual(try marker(entityType: "tank", entityId: tankA)?["local_revision"] as? Int64, 2)
        XCTAssertEqual(try marker(entityType: "measurement", entityId: meas1)?["local_revision"] as? Int64, 2)
    }

    func testSweeperIsANoOpWithoutMarkers() throws {
        try seedTank(tankA, revision: 1)

        try sweep(["tank"])   // nothing propagated — the row must stay

        XCTAssertEqual(try count("tank"), 1)
    }

    // MARK: - End-to-end via the engine (FR-018)

    /// A scripted stand-in for the pull endpoint: slices the per-category change
    /// log by cursor (strict `>`, contracts/sync-api.md) — stateless.
    private struct ScriptedPuller: SyncPuller {
        private let changes: [String: [SyncChange]]

        init(changes: [String: [SyncChange]]) {
            self.changes = changes
        }

        func pullChanges(category: String, cursor: Int64, limit: Int?) async throws -> SyncPullPage {
            let remaining = (changes[category] ?? []).filter { $0.seq > cursor }
            guard let last = remaining.last else {
                return SyncPullPage(category: category, changes: [], nextCursor: cursor, complete: true)
            }
            return SyncPullPage(category: category, changes: remaining, nextCursor: last.seq, complete: true)
        }
    }

    func testEndToEndDeletionPropagationViaEngine() async throws {
        // Webclient deletes a tank (the server cascades to its measurements, T098):
        // the change stream carries both deletes.
        let puller = ScriptedPuller(changes: [
            "tank": [
                SyncChange(seq: 1, op: "create", entityUuid: tankA, revision: 1,
                           payload: json(#"{"uuid":"\#(tankA)","name":"Reef Tank","volume":250}"#)),
                deleteChange(seq: 2, entityUuid: tankA, revision: 2),
            ],
            "measurement": [
                SyncChange(seq: 3, op: "create", entityUuid: meas1, revision: 1,
                           payload: json(#"{"uuid":"\#(meas1)","tankId":"\#(tankA)","parameterRef":"ph","value":8.2,"measuredAt":"2026-11-01T08:00:00Z"}"#)),
                deleteChange(seq: 4, entityUuid: meas1, revision: 2),
            ],
        ])

        try await InitialSyncEngine(puller: puller, db: db)
            .run(categories: ["tank", "measurement"])

        // FR-018: the deletion is visible locally — rows physically removed…
        XCTAssertEqual(try count("tank"), 0)
        XCTAssertEqual(try count("measurement"), 0)
        // …markers kept (stale-replay guard + retention display), checkpoints passed.
        XCTAssertEqual(try count("sync_tombstone"), 2)
        XCTAssertEqual(try checkpoint("tank"), 2)
        XCTAssertEqual(try checkpoint("measurement"), 4)

        // Re-run (catch-up pull): the deletion must NOT be resurrected.
        try await InitialSyncEngine(puller: puller, db: db)
            .run(categories: ["tank", "measurement"])

        XCTAssertEqual(try count("tank"), 0)
        XCTAssertEqual(try count("measurement"), 0)
        XCTAssertEqual(try count("sync_tombstone"), 2)
    }
}
