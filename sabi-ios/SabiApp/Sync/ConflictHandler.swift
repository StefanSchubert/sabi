import Foundation
import GRDB

/// The sync conflict classes (sync-protocol.md §4, FR-033…FR-037).
/// `C1` (additive) is auto-merged and NEVER stored — only C2/C3 reach the
/// `sync_conflict` table (whose CHECK constraint allows exactly those).
enum ConflictClass: String, Sendable {
    case c1Additive = "C1"
    case c2ConcurrentModification = "C2"
    case c3DeleteVsEdit = "C3"
}

/// Routes one per-item push result into local state (T057, FR-034…FR-038):
/// - **accepted** (C1 additive) — the outbox entry is acked; NO conflict row.
///   Auto-merge, no user interaction (FR-034/FR-035).
/// - **conflict C2** (concurrent modification) — a `sync_conflict` row persists
///   BOTH versions: `local_payload` = the current domain row as its canonical
///   document (NULL when the row is absent), `remote_payload` = the server
///   document. The outbox entry fails with `conflict:C2`.
/// - **conflict C3** (delete vs. edit) — the `sync_conflict` row carries the
///   server tombstone metadata (or the live document, when a delete lost the
///   race) in `remote_payload`. The outbox entry fails with `conflict:C3`.
/// - **rejected** — NO conflict row; the outbox entry fails with `code: detail`
///   (FR-038). The user sees the machine-readable code in the sync UI.
///
/// Replay idempotency (FR-019/FR-029): re-handling the same conflict result
/// never duplicates the OPEN conflict row — one open conflict per entity. A
/// resolved row stays for history; a fresh conflict after resolution gets a
/// new row. Each `handle` runs in its own transaction, so the engine may call
/// it per item without nesting.
struct ConflictHandler: Sendable {

    private let db: AppDatabase

    init(db: AppDatabase) {
        self.db = db
    }

    /// Applies one per-item push result. Returns the conflict class that was
    /// handled (`.c1Additive` for an auto-merge, nil for a rejection).
    func handle(_ result: SyncPushResult, outbox record: OutboxWriter.OutboxRecord) throws -> ConflictClass? {
        try LocalStoreErrorMapper.map {
            try db.dbQueue.write { database in
                switch result.status {
                case .accepted:
                    try markAcked(database, record)
                    return ConflictClass.c1Additive
                case .conflict:
                    let cls = ConflictClass(rawValue: result.conflictClass ?? "") ?? .c2ConcurrentModification
                    try persistConflict(database, record, result, cls: cls)
                    return cls
                case .rejected:
                    try markFailed(database, record, error: Self.rejectionError(result))
                    return nil
                }
            }
        }
    }

    // MARK: - Outbox transitions

    private func markAcked(_ database: Database, _ record: OutboxWriter.OutboxRecord) throws {
        try database.execute(
            sql: "UPDATE sync_outbox SET status = 'acked', error = NULL, acked_at = ? WHERE id = ?",
            arguments: [ISO8601Timestamp.now(), record.id])
    }

    private func markFailed(
        _ database: Database, _ record: OutboxWriter.OutboxRecord, error: String
    ) throws {
        try database.execute(
            sql: "UPDATE sync_outbox SET status = 'failed', error = ? WHERE id = ?",
            arguments: [error, record.id])
    }

    /// Persists the conflict (at most one OPEN row per entity) and fails the
    /// outbox entry with `conflict:<class>`.
    private func persistConflict(
        _ database: Database,
        _ record: OutboxWriter.OutboxRecord,
        _ result: SyncPushResult,
        cls: ConflictClass
    ) throws {
        let openCount = try Int.fetchOne(
            database, sql: """
                SELECT COUNT(*) FROM sync_conflict
                WHERE entity_type = ? AND entity_id = ? AND resolved_at IS NULL
                """,
            arguments: [record.entityType, record.entityId]) ?? 0
        if openCount == 0 {
            // C3 carries the tombstone metadata; when a delete lost the race the
            // server attaches the live document instead — whichever is present.
            let remotePayload = (result.conflictServerTombstone ?? result.conflictServerPayload)
                .flatMap { String(data: $0, encoding: .utf8) }
            let localPayload = try DomainRowDocument
                .currentDocument(of: record.entityType, entityId: record.entityId, in: database)
                .flatMap { String(data: $0, encoding: .utf8) }
            try database.execute(
                sql: """
                    INSERT INTO sync_conflict (id, class, entity_type, entity_id, local_payload,
                                               remote_payload, local_revision, remote_revision, created_at)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                arguments: [UuidV7.new(), cls.rawValue, record.entityType, record.entityId,
                            localPayload, remotePayload, record.localRevision,
                            result.conflictServerRevision, ISO8601Timestamp.now()])
        }
        try markFailed(database, record, error: "conflict:\(cls.rawValue)")
    }

    /// `CODE: detail` — the machine-readable code keeps the sync UI actionable
    /// (FR-038); the detail is PII-free (FR-051).
    private static func rejectionError(_ result: SyncPushResult) -> String {
        let code = result.rejectionCode ?? "REJECTED"
        guard let detail = result.rejectionDetail, !detail.isEmpty else { return code }
        return "\(code): \(detail)"
    }
}
