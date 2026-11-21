import XCTest
import GRDB
@testable import SabiApp

/// Unit tests for the US3 conflict model + revision guard (spec 008-native-ios-client, T050).
///
/// Pins the contract of `ConflictHandler` (T057) and the shared `ChangeApplier`
/// (used by InitialSyncEngine and SyncEngine) for FR-033…FR-037 / SC-005:
///
/// **ConflictHandler** — per-item push result handling:
/// - accepted (C1 additive): outbox entry acked, NO conflict row — auto-merge, no user interaction
/// - conflict C2 (concurrent modification): `sync_conflict` row with BOTH versions
///   (local_payload = current domain row as JSON, remote_payload = server document),
///   outbox → `failed` with error `conflict:C2`
/// - conflict C3 (delete vs. edit): `sync_conflict` row with the server tombstone metadata
///   in remote_payload, outbox → `failed` with error `conflict:C3`
/// - rejected: NO conflict row, outbox → `failed` with error `code: detail` (FR-038)
/// - replaying the same conflict result never duplicates the OPEN conflict row
///   (one open conflict per entity; a resolved conflict may be superseded by a new row)
///
/// **ChangeApplier** — revision guard, zero silent overwrites (SC-005):
/// - create/update: applied only when the remote revision is strictly newer than the local
///   row (absent row = apply); equal or older revision = skipped, local state untouched
/// - a pending/sent/failed outbox entry for the entity blocks any remote overwrite — the
///   concurrent modification surfaces as C2/C3 on push instead of being silently lost
/// - delete: tombstones (deleted=1) only when no unresolved local edit exists AND the remote
///   revision is >= the local row's revision; a blocked delete surfaces as C3 on push. Every
///   applied delete records a sync_tombstone marker (T060) — including deletes of absent rows
///   (marker only), so stale replays cannot resurrect a propagated deletion.
/// - an acked outbox entry never blocks (the server already has that edit)
///
/// Written FIRST: these tests fail until `ChangeApplier` + `ConflictHandler` (T057) exist.
/// Expected API:
/// ```swift
/// enum ConflictClass: String { case c1Additive = "C1", c2ConcurrentModification = "C2", c3DeleteVsEdit = "C3" }
///
/// struct ChangeApplier {
///     init(db: AppDatabase)
///     enum Outcome { case applied, skippedStale, skippedLocalEdit }
///     func apply(_ change: SyncChange, to category: String, in database: Database) throws -> Outcome
/// }
///
/// struct ConflictHandler {
///     init(db: AppDatabase)
///     func handle(_ result: SyncPushResult, outbox record: OutboxWriter.OutboxRecord) throws -> ConflictClass?
/// }
/// ```
final class ConflictClassTests: XCTestCase {

    private var db: AppDatabase!
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        // Temp file (not :memory:) — WAL mode cannot be activated on in-memory DBs.
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sabi-conflict-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        db = try AppDatabase(path: tempDir.appendingPathComponent("sabi.sqlite").path)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
        db = nil
        try super.tearDownWithError()
    }

    // MARK: - Fake data

    private let tankA = "0192f3c1-7a2b-7000-8000-0000000000c1"
    private let tankB = "0192f3c1-7a2b-7000-8000-0000000000c2"

    private func json(_ string: String) -> Data {
        string.data(using: .utf8)!
    }

    private func insertTank(_ id: String, name: String, volume: Int = 250,
                            revision: Int64, deleted: Int64 = 0) throws {
        try db.dbQueue.write { database in
            try database.execute(
                sql: "INSERT INTO tank (id, name, volume, revision, deleted) VALUES (?, ?, ?, ?, ?)",
                arguments: [id, name, volume, revision, deleted])
        }
    }

    private func tankRow(_ id: String) throws -> (name: String, revision: Int64, deleted: Int64)? {
        try db.dbQueue.read { database in
            guard let row = try Row.fetchOne(
                database, sql: "SELECT name, revision, deleted FROM tank WHERE id = ?",
                arguments: [id]) else { return nil }
            return (row["name"] as? String ?? "", row["revision"] as? Int64 ?? -1,
                    row["deleted"] as? Int64 ?? -1)
        }
    }

    private func outboxRecord(entityType: String, entityId: String, op: String,
                              baseRevision: Int64 = 0, localRevision: Int64 = 1,
                              status: String = "pending", error: String? = nil,
                              key: String) throws -> OutboxWriter.OutboxRecord {
        let record = OutboxWriter.OutboxRecord(
            id: UuidV7.new(),
            idempotencyKey: key,
            entityType: entityType,
            entityId: entityId,
            op: OutboxWriter.Op(rawValue: op)!,
            baseRevision: baseRevision,
            localRevision: localRevision,
            status: status,
            error: error)
        try db.dbQueue.write { try record.insert($0) }
        return record
    }

    private func outboxState(_ id: String) throws -> (status: String, error: String?, ackedAt: String?)? {
        try db.dbQueue.read { database in
            guard let row = try Row.fetchOne(
                database, sql: "SELECT status, error, acked_at FROM sync_outbox WHERE id = ?",
                arguments: [id]) else { return nil }
            return (row["status"] as? String ?? "", row["error"] as? String,
                    row["acked_at"] as? String)
        }
    }

    private func conflictRows() throws -> [Row] {
        try db.dbQueue.read { database in
            try Row.fetchAll(database, sql: "SELECT * FROM sync_conflict")
        }
    }

    private func payloadJSON(_ data: Data?) throws -> [String: Any]? {
        guard let data else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    // MARK: - ChangeApplier — create/update revision guard

    func testCreateAbsentIsApplied() throws {
        let applier = ChangeApplier(db: db)
        let change = SyncChange(seq: 1, op: "create", entityUuid: tankA, revision: 1,
                                payload: json(#"{"uuid":"\#(tankA)","name":"Reef Tank","volume":250}"#))
        let outcome = try db.dbQueue.write { try applier.apply(change, to: "tank", in: $0) }
        XCTAssertEqual(outcome, .applied)
        let row = try tankRow(tankA)
        XCTAssertEqual(row?.name, "Reef Tank")
        XCTAssertEqual(row?.revision, 1)
    }

    func testCreateExistingEqualRevisionIsSkipped() throws {
        try insertTank(tankA, name: "Local Name", revision: 1)
        let applier = ChangeApplier(db: db)
        let change = SyncChange(seq: 1, op: "create", entityUuid: tankA, revision: 1,
                                payload: json(#"{"uuid":"\#(tankA)","name":"Remote Name","volume":250}"#))
        let outcome = try db.dbQueue.write { try applier.apply(change, to: "tank", in: $0) }
        XCTAssertEqual(outcome, .skippedStale)
        let row = try tankRow(tankA)
        XCTAssertEqual(row?.name, "Local Name")   // zero silent overwrite
    }

    func testCreateExistingOlderRevisionIsApplied() throws {
        try insertTank(tankA, name: "Old Name", revision: 1)
        let applier = ChangeApplier(db: db)
        let change = SyncChange(seq: 1, op: "create", entityUuid: tankA, revision: 2,
                                payload: json(#"{"uuid":"\#(tankA)","name":"New Name","volume":300}"#))
        let outcome = try db.dbQueue.write { try applier.apply(change, to: "tank", in: $0) }
        XCTAssertEqual(outcome, .applied)
        let row = try tankRow(tankA)
        XCTAssertEqual(row?.name, "New Name")
        XCTAssertEqual(row?.revision, 2)
    }

    func testUpdateNewerIsApplied() throws {
        try insertTank(tankA, name: "Before", revision: 2)
        let applier = ChangeApplier(db: db)
        let change = SyncChange(seq: 1, op: "update", entityUuid: tankA, revision: 3,
                                payload: json(#"{"uuid":"\#(tankA)","name":"After","volume":250}"#))
        let outcome = try db.dbQueue.write { try applier.apply(change, to: "tank", in: $0) }
        XCTAssertEqual(outcome, .applied)
        let row = try tankRow(tankA)
        XCTAssertEqual(row?.name, "After")
        XCTAssertEqual(row?.revision, 3)
    }

    func testUpdateEqualRevisionIsSkipped() throws {
        // Idempotent re-serve of the same change (SC-003/US2 AS5): no overwrite, no duplicate.
        try insertTank(tankA, name: "Same", revision: 3)
        let applier = ChangeApplier(db: db)
        let change = SyncChange(seq: 1, op: "update", entityUuid: tankA, revision: 3,
                                payload: json(#"{"uuid":"\#(tankA)","name":"Resent","volume":250}"#))
        let outcome = try db.dbQueue.write { try applier.apply(change, to: "tank", in: $0) }
        XCTAssertEqual(outcome, .skippedStale)
        let row = try tankRow(tankA)
        XCTAssertEqual(row?.name, "Same")
    }

    func testUpdateOlderIsSkipped() throws {
        // The core zero-silent-overwrite case: a stale remote change must never
        // clobber a newer local state.
        try insertTank(tankA, name: "Local Newer", revision: 5)
        let applier = ChangeApplier(db: db)
        let change = SyncChange(seq: 1, op: "update", entityUuid: tankA, revision: 4,
                                payload: json(#"{"uuid":"\#(tankA)","name":"Remote Older","volume":250}"#))
        let outcome = try db.dbQueue.write { try applier.apply(change, to: "tank", in: $0) }
        XCTAssertEqual(outcome, .skippedStale)
        let row = try tankRow(tankA)
        XCTAssertEqual(row?.name, "Local Newer")
        XCTAssertEqual(row?.revision, 5)
    }

    func testUpdateAbsentIsApplied() throws {
        // An update for an entity we do not have locally is applied from the snapshot
        // (the change stream carries full documents; a missed create is absorbed).
        let applier = ChangeApplier(db: db)
        let change = SyncChange(seq: 1, op: "update", entityUuid: tankA, revision: 2,
                                payload: json(#"{"uuid":"\#(tankA)","name":"Late","volume":250}"#))
        let outcome = try db.dbQueue.write { try applier.apply(change, to: "tank", in: $0) }
        XCTAssertEqual(outcome, .applied)
        let row = try tankRow(tankA)
        XCTAssertEqual(row?.name, "Late")
        XCTAssertEqual(row?.revision, 2)
    }

    // MARK: - ChangeApplier — delete + pending-edit guard

    func testDeleteTombstonesWithoutPendingEdit() throws {
        try insertTank(tankA, name: "Doomed", revision: 3)
        let applier = ChangeApplier(db: db)
        let change = SyncChange(seq: 1, op: "delete", entityUuid: tankA, revision: 4, payload: nil)
        let outcome = try db.dbQueue.write { try applier.apply(change, to: "tank", in: $0) }
        XCTAssertEqual(outcome, .applied)
        let row = try tankRow(tankA)
        XCTAssertEqual(row?.deleted, 1)
        XCTAssertEqual(row?.name, "Doomed")   // row kept for the tombstone window
    }

    func testDeleteOlderThanLocalIsSkipped() throws {
        try insertTank(tankA, name: "Newer", revision: 5)
        let applier = ChangeApplier(db: db)
        let change = SyncChange(seq: 1, op: "delete", entityUuid: tankA, revision: 4, payload: nil)
        let outcome = try db.dbQueue.write { try applier.apply(change, to: "tank", in: $0) }
        XCTAssertEqual(outcome, .skippedStale)
        let row = try tankRow(tankA)
        XCTAssertEqual(row?.deleted, 0)
    }

    func testDeleteOfAbsentRowRecordsMarker() throws {
        // T060 (FR-018): the entity was never seen locally (created + deleted
        // before this device linked) — record the sync_tombstone marker so a
        // stale replay of an older change cannot resurrect it. No domain row.
        let applier = ChangeApplier(db: db)
        let change = SyncChange(seq: 1, op: "delete", entityUuid: tankA, revision: 2, payload: nil)
        let outcome = try db.dbQueue.write { try applier.apply(change, to: "tank", in: $0) }
        XCTAssertEqual(outcome, .applied)
        XCTAssertNil(try tankRow(tankA))   // nothing to tombstone, no domain row
        let marker = try db.dbQueue.read { database in
            try Row.fetchOne(
                database,
                sql: "SELECT local_revision FROM sync_tombstone WHERE entity_type = 'tank' AND entity_id = ?",
                arguments: [tankA])
        }
        XCTAssertEqual(marker?["local_revision"] as? Int64, 2)
    }

    func testDeleteBlockedByUnresolvedOutboxEntries() throws {
        // pending / sent / failed = unresolved local edit → blocked (C3 surfaces on push);
        // acked = server already has the edit → a newer delete legitimately wins.
        let cases: [(String, Bool)] = [("pending", true), ("sent", true), ("failed", true), ("acked", false)]
        for (index, (status, blocked)) in cases.enumerated() {
            let id = "0192f3c1-7a2b-7000-8000-0000000000d\(index)"
            try insertTank(id, name: "Tank \(status)", revision: 3)
            _ = try outboxRecord(entityType: "tank", entityId: id, op: "update",
                                 baseRevision: 3, localRevision: 4, status: status,
                                 key: "key-\(status)")
            let applier = ChangeApplier(db: db)
            let change = SyncChange(seq: Int64(index + 1), op: "delete", entityUuid: id,
                                    revision: 4, payload: nil)
            let outcome = try db.dbQueue.write { try applier.apply(change, to: "tank", in: $0) }
            let row = try tankRow(id)
            if blocked {
                XCTAssertEqual(outcome, .skippedLocalEdit, "status=\(status)")
                XCTAssertEqual(row?.deleted, 0, "status=\(status)")
            } else {
                XCTAssertEqual(outcome, .applied, "status=\(status)")
                XCTAssertEqual(row?.deleted, 1, "status=\(status)")
            }
        }
    }

    func testUpdateBlockedByPendingLocalEdit() throws {
        // Unpushed local edit + newer remote change = concurrent modification. The apply
        // must NOT silently overwrite the local edit — C2 surfaces on push instead.
        try insertTank(tankA, name: "Local Edit", revision: 3)
        _ = try outboxRecord(entityType: "tank", entityId: tankA, op: "update",
                             baseRevision: 3, localRevision: 4, key: "key-pending-edit")
        let applier = ChangeApplier(db: db)
        let change = SyncChange(seq: 1, op: "update", entityUuid: tankA, revision: 4,
                                payload: json(#"{"uuid":"\#(tankA)","name":"Remote Edit","volume":250}"#))
        let outcome = try db.dbQueue.write { try applier.apply(change, to: "tank", in: $0) }
        XCTAssertEqual(outcome, .skippedLocalEdit)
        let row = try tankRow(tankA)
        XCTAssertEqual(row?.name, "Local Edit")
    }

    func testCreateBlockedByPendingLocalDelete() throws {
        // A remote create must not resurrect an entity whose local delete is still
        // unresolved — the conflict surfaces on push (C3) for user resolution.
        try insertTank(tankA, name: "Gone", revision: 2, deleted: 1)
        _ = try outboxRecord(entityType: "tank", entityId: tankA, op: "delete",
                             baseRevision: 2, localRevision: 3, key: "key-pending-delete")
        let applier = ChangeApplier(db: db)
        let change = SyncChange(seq: 1, op: "create", entityUuid: tankA, revision: 3,
                                payload: json(#"{"uuid":"\#(tankA)","name":"Resurrected","volume":250}"#))
        let outcome = try db.dbQueue.write { try applier.apply(change, to: "tank", in: $0) }
        XCTAssertEqual(outcome, .skippedLocalEdit)
        let row = try tankRow(tankA)
        XCTAssertEqual(row?.deleted, 1)
    }

    func testUpdateResurrectsAckedDeletedRow() throws {
        // No unresolved local edit: a newer remote change legitimately resurrects.
        try insertTank(tankA, name: "Gone", revision: 2, deleted: 1)
        let applier = ChangeApplier(db: db)
        let change = SyncChange(seq: 1, op: "update", entityUuid: tankA, revision: 3,
                                payload: json(#"{"uuid":"\#(tankA)","name":"Back","volume":250}"#))
        let outcome = try db.dbQueue.write { try applier.apply(change, to: "tank", in: $0) }
        XCTAssertEqual(outcome, .applied)
        let row = try tankRow(tankA)
        XCTAssertEqual(row?.deleted, 0)
        XCTAssertEqual(row?.name, "Back")
    }

    // MARK: - ConflictHandler — accepted (C1 additive)

    func testAcceptedAcksOutboxWithoutConflictRow() throws {
        let record = try outboxRecord(entityType: "tank", entityId: tankA, op: "create",
                                      baseRevision: 0, localRevision: 1, key: "key-accept")
        let handler = ConflictHandler(db: db)
        let result = SyncPushResult(idempotencyKey: record.idempotencyKey, status: .accepted,
                                    serverRevision: 1, seq: 7, conflictClass: nil,
                                    conflictServerRevision: nil, conflictServerPayload: nil,
                                    conflictServerTombstone: nil, rejectionCode: nil,
                                    rejectionDetail: nil)
        let handled = try handler.handle(result, outbox: record)
        XCTAssertEqual(handled, .c1Additive)   // auto-merge — no user interaction (FR-034)

        let state = try outboxState(record.id)
        XCTAssertEqual(state?.status, "acked")
        XCTAssertNotNil(state?.ackedAt)
        XCTAssertEqual(try conflictRows().count, 0)   // C1 is never stored
    }

    // MARK: - ConflictHandler — C2 concurrent modification

    func testConflictC2PersistsBothVersions() throws {
        try insertTank(tankA, name: "Local Edit", revision: 3)
        let record = try outboxRecord(entityType: "tank", entityId: tankA, op: "update",
                                      baseRevision: 2, localRevision: 3, key: "key-c2")
        let serverDoc = json(#"{"uuid":"\#(tankA)","name":"Remote Edit","volume":250}"#)
        let handler = ConflictHandler(db: db)
        let result = SyncPushResult(idempotencyKey: record.idempotencyKey, status: .conflict,
                                    serverRevision: nil, seq: nil, conflictClass: "C2",
                                    conflictServerRevision: 4, conflictServerPayload: serverDoc,
                                    conflictServerTombstone: nil, rejectionCode: nil,
                                    rejectionDetail: nil)
        let handled = try handler.handle(result, outbox: record)
        XCTAssertEqual(handled, .c2ConcurrentModification)

        let rows = try conflictRows()
        XCTAssertEqual(rows.count, 1)
        let row = rows[0]
        XCTAssertEqual(row["class"] as? String, "C2")
        XCTAssertEqual(row["entity_type"] as? String, "tank")
        XCTAssertEqual(row["entity_id"] as? String, tankA)
        XCTAssertEqual(row["local_revision"] as? Int64, 3)   // record.localRevision
        XCTAssertEqual(row["remote_revision"] as? Int64, 4)  // server revision
        XCTAssertNil(row["resolved_at"] as? String)

        let localPayload = try payloadJSON((row["local_payload"] as? String).flatMap { $0.data(using: .utf8) })
        XCTAssertEqual(localPayload?["name"] as? String, "Local Edit")   // current domain row
        let remotePayload = try payloadJSON((row["remote_payload"] as? String).flatMap { $0.data(using: .utf8) })
        XCTAssertEqual(remotePayload?["name"] as? String, "Remote Edit") // server document

        let state = try outboxState(record.id)
        XCTAssertEqual(state?.status, "failed")
        XCTAssertEqual(state?.error, "conflict:C2")
    }

    func testConflictC2WithoutLocalRowStoresNullLocalPayload() throws {
        // Entity absent locally (e.g. created elsewhere, local edit lost) — still a C2 row.
        let record = try outboxRecord(entityType: "tank", entityId: tankB, op: "update",
                                      baseRevision: 1, localRevision: 2, key: "key-c2-norow")
        let handler = ConflictHandler(db: db)
        let result = SyncPushResult(idempotencyKey: record.idempotencyKey, status: .conflict,
                                    serverRevision: nil, seq: nil, conflictClass: "C2",
                                    conflictServerRevision: 3,
                                    conflictServerPayload: json(#"{"uuid":"\#(tankB)","name":"Remote","volume":30}"#),
                                    conflictServerTombstone: nil, rejectionCode: nil,
                                    rejectionDetail: nil)
        let handled = try handler.handle(result, outbox: record)
        XCTAssertEqual(handled, .c2ConcurrentModification)

        let rows = try conflictRows()
        XCTAssertEqual(rows.count, 1)
        XCTAssertNil(rows[0]["local_payload"] as? String)
    }

    // MARK: - ConflictHandler — C3 delete vs. edit

    func testConflictC3PersistsTombstoneMetadata() throws {
        try insertTank(tankA, name: "Local Edit", revision: 3)
        let record = try outboxRecord(entityType: "tank", entityId: tankA, op: "update",
                                      baseRevision: 2, localRevision: 3, key: "key-c3")
        let tombstone = json(#"{"deletedAt":"2026-11-11T10:00:00Z","revision":4}"#)
        let handler = ConflictHandler(db: db)
        let result = SyncPushResult(idempotencyKey: record.idempotencyKey, status: .conflict,
                                    serverRevision: nil, seq: nil, conflictClass: "C3",
                                    conflictServerRevision: 4, conflictServerPayload: nil,
                                    conflictServerTombstone: tombstone, rejectionCode: nil,
                                    rejectionDetail: nil)
        let handled = try handler.handle(result, outbox: record)
        XCTAssertEqual(handled, .c3DeleteVsEdit)

        let rows = try conflictRows()
        XCTAssertEqual(rows.count, 1)
        let row = rows[0]
        XCTAssertEqual(row["class"] as? String, "C3")
        let remotePayload = try payloadJSON((row["remote_payload"] as? String).flatMap { $0.data(using: .utf8) })
        XCTAssertEqual(remotePayload?["revision"] as? Int64, 4)   // tombstone metadata
        let localPayload = try payloadJSON((row["local_payload"] as? String).flatMap { $0.data(using: .utf8) })
        XCTAssertEqual(localPayload?["name"] as? String, "Local Edit")

        let state = try outboxState(record.id)
        XCTAssertEqual(state?.status, "failed")
        XCTAssertEqual(state?.error, "conflict:C3")
    }

    // MARK: - ConflictHandler — rejected (no conflict row)

    func testRejectedMarksOutboxFailedWithoutConflictRow() throws {
        let record = try outboxRecord(entityType: "tank", entityId: tankA, op: "update",
                                      baseRevision: 1, localRevision: 2, key: "key-reject")
        let handler = ConflictHandler(db: db)
        let result = SyncPushResult(idempotencyKey: record.idempotencyKey, status: .rejected,
                                    serverRevision: nil, seq: nil, conflictClass: nil,
                                    conflictServerRevision: nil, conflictServerPayload: nil,
                                    conflictServerTombstone: nil, rejectionCode: "VALIDATION_FAILED",
                                    rejectionDetail: "volume must be >= 0")
        let handled = try handler.handle(result, outbox: record)
        XCTAssertNil(handled)   // rejection is not a conflict class

        let state = try outboxState(record.id)
        XCTAssertEqual(state?.status, "failed")
        XCTAssertEqual(state?.error, "VALIDATION_FAILED: volume must be >= 0")
        XCTAssertEqual(try conflictRows().count, 0)
    }

    // MARK: - ConflictHandler — replay idempotency (FR-019/FR-029)

    func testConflictReplayDoesNotDuplicateOpenRow() throws {
        try insertTank(tankA, name: "Local Edit", revision: 3)
        let record = try outboxRecord(entityType: "tank", entityId: tankA, op: "update",
                                      baseRevision: 2, localRevision: 3, key: "key-replay")
        let handler = ConflictHandler(db: db)
        let result = SyncPushResult(idempotencyKey: record.idempotencyKey, status: .conflict,
                                    serverRevision: nil, seq: nil, conflictClass: "C2",
                                    conflictServerRevision: 4,
                                    conflictServerPayload: json(#"{"uuid":"\#(tankA)","name":"Remote Edit","volume":250}"#),
                                    conflictServerTombstone: nil, rejectionCode: nil,
                                    rejectionDetail: nil)
        _ = try handler.handle(result, outbox: record)
        _ = try handler.handle(result, outbox: record)   // re-sent batch replay

        let rows = try conflictRows()
        XCTAssertEqual(rows.count, 1)   // one OPEN conflict per entity — no duplicate row
    }

    func testNewConflictAfterResolutionGetsNewRow() throws {
        try insertTank(tankA, name: "Local Edit", revision: 3)
        let record = try outboxRecord(entityType: "tank", entityId: tankA, op: "update",
                                      baseRevision: 2, localRevision: 3, key: "key-resolve")
        let handler = ConflictHandler(db: db)
        let result = SyncPushResult(idempotencyKey: record.idempotencyKey, status: .conflict,
                                    serverRevision: nil, seq: nil, conflictClass: "C2",
                                    conflictServerRevision: 4,
                                    conflictServerPayload: json(#"{"uuid":"\#(tankA)","name":"Remote Edit","volume":250}"#),
                                    conflictServerTombstone: nil, rejectionCode: nil,
                                    rejectionDetail: nil)
        _ = try handler.handle(result, outbox: record)

        // User resolves the open conflict (T058 does this in production).
        try db.dbQueue.write { database in
            let id = try String.fetchOne(database, sql: "SELECT id FROM sync_conflict")!
            try database.execute(
                sql: "UPDATE sync_conflict SET resolved_at = ?, resolution = 'keep_local' WHERE id = ?",
                arguments: [ISO8601Timestamp.now(), id])
        }

        _ = try handler.handle(result, outbox: record)   // a fresh conflict after resolution

        let rows = try conflictRows()
        XCTAssertEqual(rows.count, 2)   // resolved row kept for history + one open row
        let open = rows.filter { $0["resolved_at"] as? String == nil }
        XCTAssertEqual(open.count, 1)
    }
}
