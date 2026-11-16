import XCTest
import GRDB
@testable import SabiApp

/// Unit tests for conflict resolution (spec 008-native-ios-client, T058,
/// FR-035/FR-036/FR-037). Pins the contract of `ConflictResolver`:
///
/// - **keep_local** — domain row re-based to `remoteRevision + 1`, follow-up
///   outbox entry with a FRESH idempotency key (`op=update` for a live row,
///   `op=delete` when the local row is tombstoned); absent row restored from
///   the stored `local_payload` first.
/// - **keep_remote** — remote document applied at `remoteRevision` (no push);
///   tombstone metadata tombstones the row at `remoteRevision`.
/// - **merge_fields** — merged document at `remoteRevision + 1` + follow-up
///   update push; resolution column = `field_merge:{…}`.
/// - The conflict-producing outbox entry (`failed`, `conflict:<class>`) is
///   moved to `acked` — leaving it failed would block every later remote
///   change of the entity forever (SC-005). Non-conflict failures stay failed.
/// - Replay safety: resolving an already-resolved conflict throws; unknown ids
///   throw. `openConflicts` lists only open rows, oldest first (FR-037).
final class ConflictResolverTests: XCTestCase {

    private var db: AppDatabase!
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        // Temp file (not :memory:) — WAL mode cannot be activated on in-memory DBs.
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sabi-conflict-resolver-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        db = try AppDatabase(path: tempDir.appendingPathComponent("sabi.sqlite").path)
    }

    override func tearDownWithError() throws {
        // Close BEFORE unlinking: deleting the file while the queue is open trips
        // SQLite's "vnode unlinked while in use" integrity warning.
        db.close()
        db = nil
        try? FileManager.default.removeItem(at: tempDir)
        try super.tearDownWithError()
    }

    // MARK: - Fake data

    private let tankA = "0192f3c1-7a2b-7000-8000-0000000001c1"
    private let tankB = "0192f3c1-7a2b-7000-8000-0000000001c2"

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

    private func insertConflict(
        id: String, cls: String, entityType: String = "tank", entityId: String,
        localPayload: String?, remotePayload: String?,
        localRevision: Int64, remoteRevision: Int64, createdAt: String
    ) throws {
        try db.dbQueue.write { database in
            try database.execute(
                sql: """
                    INSERT INTO sync_conflict (id, class, entity_type, entity_id, local_payload,
                                               remote_payload, local_revision, remote_revision, created_at)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                arguments: [id, cls, entityType, entityId, localPayload, remotePayload,
                            localRevision, remoteRevision, createdAt])
        }
    }

    private func outboxRecord(
        entityType: String, entityId: String, op: String,
        baseRevision: Int64 = 0, localRevision: Int64 = 1,
        status: String = "pending", error: String? = nil, key: String
    ) throws -> OutboxWriter.OutboxRecord {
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

    private func outboxRows(entityType: String, entityId: String) throws -> [Row] {
        try db.dbQueue.read { database in
            try Row.fetchAll(
                database, sql: """
                    SELECT * FROM sync_outbox WHERE entity_type = ? AND entity_id = ?
                    ORDER BY created_at, id
                    """,
                arguments: [entityType, entityId])
        }
    }

    private func conflictRow(_ id: String) throws -> Row? {
        try db.dbQueue.read { database in
            try Row.fetchOne(database, sql: "SELECT * FROM sync_conflict WHERE id = ?",
                             arguments: [id])
        }
    }

    private func resolver() -> ConflictResolver {
        ConflictResolver(db: db)
    }

    // MARK: - keep_local

    func testKeepLocalLiveRowRebasesAndEnqueuesUpdatePush() throws {
        // C2: local edit (revision 6, base 5) vs. server at revision 5.
        try insertTank(tankA, name: "Local Name", revision: 6)
        let failed = try outboxRecord(entityType: "tank", entityId: tankA, op: "update",
                                      baseRevision: 5, localRevision: 6,
                                      status: "failed", error: "conflict:C2", key: "key-original")
        try insertConflict(id: "cf-1", cls: "C2", entityId: tankA,
                           localPayload: #"{"uuid":"\#(tankA)","name":"Local Name","volume":250}"#,
                           remotePayload: #"{"uuid":"\#(tankA)","name":"Server Name","volume":250}"#,
                           localRevision: 6, remoteRevision: 5, createdAt: "2026-11-16T10:00:00Z")

        try resolver().resolve(conflictId: "cf-1", kind: .keepLocal)

        // Row re-based to remoteRevision + 1, content untouched.
        let row = try tankRow(tankA)
        XCTAssertEqual(row?.name, "Local Name")
        XCTAssertEqual(row?.revision, 6)   // 5 + 1
        XCTAssertEqual(row?.deleted, 0)

        // Follow-up push: NEW entry, FRESH idempotency key, base = server revision.
        let rows = try outboxRows(entityType: "tank", entityId: tankA)
        XCTAssertEqual(rows.count, 2)
        let followUp = rows.first { $0["idempotency_key"] as? String != "key-original" }!
        XCTAssertEqual(followUp["op"] as? String, "update")
        XCTAssertEqual(followUp["base_revision"] as? Int64, 5)
        XCTAssertEqual(followUp["local_revision"] as? Int64, 6)
        XCTAssertEqual(followUp["status"] as? String, "pending")

        // The conflict-producing entry is acked (no longer blocks remote ops).
        let original = rows.first { $0["id"] as? String == failed.id }!
        XCTAssertEqual(original["status"] as? String, "acked")
        XCTAssertNil(original["error"] as? String)

        // Conflict row resolved.
        let conflict = try conflictRow("cf-1")!
        XCTAssertNotNil(conflict["resolved_at"] as? String)
        XCTAssertEqual(conflict["resolution"] as? String, "keep_local")
    }

    func testKeepLocalTombstonedRowEnqueuesDeletePush() throws {
        // C3 whose delete lost the race: local row tombstoned, server holds a
        // live document at revision 4.
        try insertTank(tankA, name: "Gone", revision: 5, deleted: 1)
        try outboxRecord(entityType: "tank", entityId: tankA, op: "delete",
                         baseRevision: 4, localRevision: 5,
                         status: "failed", error: "conflict:C3", key: "key-del")
        try insertConflict(id: "cf-2", cls: "C3", entityId: tankA,
                           localPayload: nil,
                           remotePayload: #"{"uuid":"\#(tankA)","name":"Server Name","volume":250}"#,
                           localRevision: 5, remoteRevision: 4, createdAt: "2026-11-16T10:00:00Z")

        try resolver().resolve(conflictId: "cf-2", kind: .keepLocal)

        // Re-push the deletion against the server's live revision.
        let row = try tankRow(tankA)
        XCTAssertEqual(row?.deleted, 1)
        XCTAssertEqual(row?.revision, 5)   // 4 + 1
        let rows = try outboxRows(entityType: "tank", entityId: tankA)
        let followUp = rows.first { $0["idempotency_key"] as? String != "key-del" }!
        XCTAssertEqual(followUp["op"] as? String, "delete")
        XCTAssertEqual(followUp["base_revision"] as? Int64, 4)
    }

    func testKeepLocalRestoresAbsentRowFromStoredPayload() throws {
        // Defensive path: the domain row is gone, but the conflict stored the
        // local document at conflict time — restore it before re-pushing.
        try outboxRecord(entityType: "tank", entityId: tankA, op: "update",
                         baseRevision: 3, localRevision: 4,
                         status: "failed", error: "conflict:C2", key: "key-restore")
        try insertConflict(id: "cf-3", cls: "C2", entityId: tankA,
                           localPayload: #"{"uuid":"\#(tankA)","name":"Stored Name","volume":250}"#,
                           remotePayload: #"{"uuid":"\#(tankA)","name":"Server Name","volume":250}"#,
                           localRevision: 4, remoteRevision: 3, createdAt: "2026-11-16T10:00:00Z")

        try resolver().resolve(conflictId: "cf-3", kind: .keepLocal)

        let row = try tankRow(tankA)
        XCTAssertEqual(row?.name, "Stored Name")
        XCTAssertEqual(row?.revision, 4)   // 3 + 1
        XCTAssertEqual(row?.deleted, 0)
    }

    // MARK: - keep_remote

    func testKeepRemoteAppliesServerDocumentWithoutPush() throws {
        try insertTank(tankA, name: "Local Name", revision: 6)
        try outboxRecord(entityType: "tank", entityId: tankA, op: "update",
                         baseRevision: 5, localRevision: 6,
                         status: "failed", error: "conflict:C2", key: "key-kr")
        try insertConflict(id: "cf-4", cls: "C2", entityId: tankA,
                           localPayload: #"{"uuid":"\#(tankA)","name":"Local Name","volume":250}"#,
                           remotePayload: #"{"uuid":"\#(tankA)","name":"Server Name","volume":300}"#,
                           localRevision: 6, remoteRevision: 7, createdAt: "2026-11-16T10:00:00Z")

        try resolver().resolve(conflictId: "cf-4", kind: .keepRemote)

        // Server document adopted at the server revision — no follow-up push.
        let row = try tankRow(tankA)
        XCTAssertEqual(row?.name, "Server Name")
        XCTAssertEqual(row?.revision, 7)
        XCTAssertEqual(row?.deleted, 0)
        let rows = try outboxRows(entityType: "tank", entityId: tankA)
        XCTAssertEqual(rows.count, 1)   // only the acked original
        XCTAssertEqual(rows.first?["status"] as? String, "acked")
    }

    func testKeepRemoteTombstoneTombstonesLocalRow() throws {
        // C3: the server deleted the entity (tombstone metadata, no uuid).
        try insertTank(tankA, name: "Local Name", revision: 6)
        try outboxRecord(entityType: "tank", entityId: tankA, op: "update",
                         baseRevision: 5, localRevision: 6,
                         status: "failed", error: "conflict:C3", key: "key-kt")
        try insertConflict(id: "cf-5", cls: "C3", entityId: tankA,
                           localPayload: #"{"uuid":"\#(tankA)","name":"Local Name","volume":250}"#,
                           remotePayload: #"{"deletedAt":"2026-11-16T09:00:00Z","revision":8}"#,
                           localRevision: 6, remoteRevision: 8, createdAt: "2026-11-16T10:00:00Z")

        try resolver().resolve(conflictId: "cf-5", kind: .keepRemote)

        // Tombstoned at the server revision — local matches the server exactly.
        let row = try tankRow(tankA)
        XCTAssertEqual(row?.deleted, 1)
        XCTAssertEqual(row?.revision, 8)
    }

    // MARK: - merge_fields (C2)

    func testMergeFieldsAppliesSelectionAndPushes() throws {
        try insertTank(tankA, name: "Local Name", revision: 6)
        try outboxRecord(entityType: "tank", entityId: tankA, op: "update",
                         baseRevision: 5, localRevision: 6,
                         status: "failed", error: "conflict:C2", key: "key-mf")
        try insertConflict(id: "cf-6", cls: "C2", entityId: tankA,
                           localPayload: #"{"uuid":"\#(tankA)","name":"Local Name","volume":250}"#,
                           remotePayload: #"{"uuid":"\#(tankA)","name":"Server Name","volume":300}"#,
                           localRevision: 6, remoteRevision: 5, createdAt: "2026-11-16T10:00:00Z")

        let merged = ConflictResolver.mergedDocument(
            local: json(#"{"uuid":"\#(tankA)","name":"Local Name","volume":250}"#),
            remote: json(#"{"uuid":"\#(tankA)","name":"Server Name","volume":300}"#),
            takeRemote: ["volume"])!

        try resolver().resolve(conflictId: "cf-6", kind: .mergeFields, mergedDocument: merged)

        let row = try tankRow(tankA)
        XCTAssertEqual(row?.name, "Local Name")   // unselected field stays local
        XCTAssertEqual(row?.revision, 6)          // 5 + 1
        let rows = try outboxRows(entityType: "tank", entityId: tankA)
        let followUp = rows.first { $0["idempotency_key"] as? String != "key-mf" }!
        XCTAssertEqual(followUp["op"] as? String, "update")
        let conflict = try conflictRow("cf-6")!
        XCTAssertEqual((conflict["resolution"] as? String)?.hasPrefix("field_merge:"), true)
    }

    func testMergeFieldsRequiresDocument() throws {
        try insertConflict(id: "cf-7", cls: "C2", entityId: tankA,
                           localPayload: #"{}"#, remotePayload: #"{}"#,
                           localRevision: 1, remoteRevision: 1, createdAt: "2026-11-16T10:00:00Z")
        XCTAssertThrowsError(try resolver().resolve(conflictId: "cf-7", kind: .mergeFields)) {
            XCTAssertEqual($0 as? ConflictResolver.ResolutionError, .mergeDocumentRequired)
        }
    }

    // MARK: - Replay safety & lookups

    func testResolvingTwiceThrowsAlreadyResolved() throws {
        try insertTank(tankA, name: "Name", revision: 2)
        try outboxRecord(entityType: "tank", entityId: tankA, op: "update",
                         baseRevision: 1, localRevision: 2,
                         status: "failed", error: "conflict:C2", key: "key-twice")
        try insertConflict(id: "cf-8", cls: "C2", entityId: tankA,
                           localPayload: #"{}"#, remotePayload: #"{}"#,
                           localRevision: 2, remoteRevision: 1, createdAt: "2026-11-16T10:00:00Z")

        try resolver().resolve(conflictId: "cf-8", kind: .keepLocal)
        XCTAssertThrowsError(try resolver().resolve(conflictId: "cf-8", kind: .keepRemote)) {
            XCTAssertEqual($0 as? ConflictResolver.ResolutionError, .alreadyResolved("cf-8"))
        }
    }

    func testResolvingUnknownIdThrowsNotFound() throws {
        XCTAssertThrowsError(try resolver().resolve(conflictId: "nope", kind: .keepLocal)) {
            XCTAssertEqual($0 as? ConflictResolver.ResolutionError, .notFound("nope"))
        }
    }

    func testOpenConflictsListsOnlyOpenRowsOldestFirst() throws {
        try insertConflict(id: "cf-old", cls: "C2", entityId: tankA,
                           localPayload: nil, remotePayload: #"{}"#,
                           localRevision: 1, remoteRevision: 1, createdAt: "2026-11-16T08:00:00Z")
        try insertConflict(id: "cf-new", cls: "C3", entityId: tankB,
                           localPayload: nil, remotePayload: #"{}"#,
                           localRevision: 1, remoteRevision: 1, createdAt: "2026-11-16T09:00:00Z")
        // A resolved row is history — never re-presented (FR-037).
        try insertConflict(id: "cf-done", cls: "C2", entityId: tankB,
                           localPayload: nil, remotePayload: #"{}"#,
                           localRevision: 1, remoteRevision: 1, createdAt: "2026-11-16T07:00:00Z")
        try db.dbQueue.write { database in
            try database.execute(
                sql: "UPDATE sync_conflict SET resolved_at = ?, resolution = 'keep_local' WHERE id = ?",
                arguments: ["2026-11-16T08:30:00Z", "cf-done"])
        }

        let open = try resolver().openConflicts()
        XCTAssertEqual(open.map(\.id), ["cf-old", "cf-new"])
        XCTAssertEqual(open.first?.conflictClass, .c2ConcurrentModification)

        // The detail lookup finds open AND resolved rows.
        let done = try resolver().conflict(id: "cf-done")
        XCTAssertEqual(done?.resolvedAt, "2026-11-16T08:30:00Z")
    }

    func testNonConflictFailedEntriesAreNotAcked() throws {
        try insertTank(tankA, name: "Name", revision: 2)
        try outboxRecord(entityType: "tank", entityId: tankA, op: "update",
                         baseRevision: 1, localRevision: 2,
                         status: "failed", error: "conflict:C2", key: "key-c")
        let other = try outboxRecord(entityType: "tank", entityId: tankA, op: "update",
                                     baseRevision: 1, localRevision: 2,
                                     status: "failed", error: "SYNC_BASE_REVISION_IN_FUTURE: ahead",
                                     key: "key-other")
        try insertConflict(id: "cf-9", cls: "C2", entityId: tankA,
                           localPayload: #"{}"#, remotePayload: #"{}"#,
                           localRevision: 2, remoteRevision: 1, createdAt: "2026-11-16T10:00:00Z")

        try resolver().resolve(conflictId: "cf-9", kind: .keepLocal)

        let rows = try outboxRows(entityType: "tank", entityId: tankA)
        let otherRow = rows.first { $0["id"] as? String == other.id }!
        XCTAssertEqual(otherRow["status"] as? String, "failed")   // untouched
    }

    // MARK: - Merged document & field diff helpers

    func testMergedDocumentNeverMergesUuid() throws {
        let merged = ConflictResolver.mergedDocument(
            local: json(#"{"uuid":"local-uuid","name":"Local"}"#),
            remote: json(#"{"uuid":"remote-uuid","name":"Server"}"#),
            takeRemote: ["name", "uuid"])!
        let object = try JSONSerialization.jsonObject(with: merged) as? [String: Any]
        XCTAssertEqual(object?["uuid"] as? String, "local-uuid")   // single stable identity (A5)
        XCTAssertEqual(object?["name"] as? String, "Server")
    }

    func testMergedDocumentRemovesFieldAbsentOnServer() throws {
        let merged = ConflictResolver.mergedDocument(
            local: json(#"{"uuid":"u","name":"Local","note":"keep me"}"#),
            remote: json(#"{"uuid":"u","name":"Server"}"#),   // no "note"
            takeRemote: ["note"])!
        let object = try JSONSerialization.jsonObject(with: merged) as? [String: Any]
        XCTAssertNil(object?["note"])   // absent on the server → key removed (absent = null)
        XCTAssertEqual(object?["name"] as? String, "Local")
    }

    func testFieldDiffDetectsDifferencesAndExcludesUuid() throws {
        let diffs = ConflictResolver.FieldDiff.between(
            local: json(#"{"uuid":"u","name":"Local","volume":100}"#),
            remote: json(#"{"uuid":"u-other","name":"Local","volume":200,"note":"new"}"#))
        // "name" is identical → not a diff; "uuid" is never a candidate (A5).
        XCTAssertEqual(diffs.map(\.field), ["note", "volume"])
        let volume = diffs.first { $0.field == "volume" }!
        XCTAssertEqual(volume.localValue, "100")
        XCTAssertEqual(volume.serverValue, "200")
        let note = diffs.first { $0.field == "note" }!
        XCTAssertEqual(note.localValue, "—")   // absent locally
    }

    func testConflictRemoteIsTombstone() throws {
        // The model derives it from the payloads — verify the shape contract:
        // tombstone metadata has `deletedAt` and no `uuid`; a live document has `uuid`.
        let tombstoneConflict = makeConflict(
            remotePayload: #"{"deletedAt":"2026-11-16T09:00:00Z","revision":8}"#)
        let liveConflict = makeConflict(remotePayload: #"{"uuid":"u","name":"Live"}"#)
        XCTAssertTrue(tombstoneConflict.remoteIsTombstone)
        XCTAssertFalse(liveConflict.remoteIsTombstone)
    }

    private func makeConflict(remotePayload: String) -> ConflictResolver.Conflict {
        ConflictResolver.Conflict(
            id: "test", conflictClass: .c3DeleteVsEdit, entityType: "tank",
            entityId: tankA, localPayload: json(#"{"uuid":"\#(tankA)","name":"Local"}"#),
            remotePayload: json(remotePayload), localRevision: 2, remoteRevision: 8,
            createdAt: "2026-11-16T10:00:00Z", resolvedAt: nil)
    }
}
