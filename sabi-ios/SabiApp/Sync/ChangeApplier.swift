import Foundation
import GRDB

/// Shared change applier with the R5 revision guard — the single place where
/// remote changes land in local tables, used by `InitialSyncEngine` (US2) and
/// the US3 sync engine. Zero silent overwrites (SC-005):
///
/// - **create/update** — applied only when the local row is absent or strictly
///   older (`change.revision > row.revision`); an equal or older remote change
///   is skipped (idempotent re-serve, stale replay). A full-snapshot upsert
///   also resurrects tombstoned rows (`deleted = 0`). When the row is absent
///   because a propagated deletion physically removed it, an equal or older
///   change is skipped against the `sync_tombstone` marker (T060) — only a
///   strictly newer change resurrects (explicit resurrection, T100).
/// - **delete** — tombstones (`deleted = 1`, row kept for the tombstone window,
///   FR-027) only when the local row exists and is not newer than the delete,
///   adopting the delete's revision so a stale replay of an older update can
///   never resurrect it. Every applied delete records a `sync_tombstone`
///   marker (data-model.md §1.4) that survives physical removal and guards
///   stale replays; a delete of an absent row records the marker only.
/// - **unresolved local edits** — any `pending`/`sent`/`failed` outbox entry for
///   the entity blocks EVERY remote op (`.skippedLocalEdit`): the concurrent
///   modification surfaces as C2/C3 on push for user resolution instead of
///   being silently lost. `acked` entries never block — the server already has
///   that edit, so a newer remote change legitimately wins.
struct ChangeApplier: Sendable {

    /// The outcome of applying one change.
    enum Outcome: Equatable, Sendable {
        /// The change was written (upsert or tombstone).
        case applied
        /// Skipped because the remote change is not newer (stale/equal revision,
        /// or a re-applied delete). Local state untouched.
        case skippedStale
        /// Skipped because an unresolved local edit exists — the conflict will
        /// surface on push (C2/C3) for user resolution. Local state untouched.
        case skippedLocalEdit
    }

    private let db: AppDatabase

    init(db: AppDatabase) {
        self.db = db
    }

    /// Applies one change to its category table. The canonical wire category
    /// names ARE the local table names (data-model.md §1.2). Must run inside
    /// the caller's transaction (the engine applies a whole page at once, R4).
    func apply(_ change: SyncChange, to category: String, in database: Database) throws -> Outcome {
        // Unpushed local edit + any remote op = concurrent modification. Block
        // BEFORE touching the row — C2/C3 surfaces on push instead (SC-005).
        if try hasUnresolvedLocalEdit(of: category, entityUuid: change.entityUuid, in: database) {
            return .skippedLocalEdit
        }
        switch change.op {
        case "delete":
            return try applyDelete(change, to: category, in: database)
        case "create", "update":
            return try applyUpsert(change, to: category, in: database)
        default:
            // Unknown op from the server: skip rather than corrupt local state.
            return .skippedStale
        }
    }

    // MARK: - Ops

    private func applyUpsert(
        _ change: SyncChange, to category: String, in database: Database
    ) throws -> Outcome {
        guard change.payload != nil else { return .skippedStale }   // defensive: nothing to apply
        let localRevision = try localRevision(of: category, entityUuid: change.entityUuid, in: database)
        if let localRevision, change.revision <= localRevision {
            return .skippedStale   // equal or older — never clobber newer local state
        }
        // Row absent: a propagated deletion may have physically removed it. An
        // equal or older change must not resurrect (T060); a strictly newer one
        // is an explicit resurrection and applies below.
        if localRevision == nil,
           let tombstoneRevision = try tombstoneRevision(of: category, entityUuid: change.entityUuid, in: database),
           change.revision <= tombstoneRevision {
            return .skippedStale
        }
        try upsert(change, to: category, in: database)
        return .applied
    }

    private func applyDelete(
        _ change: SyncChange, to category: String, in database: Database
    ) throws -> Outcome {
        // FR-027: delete carries no payload — tombstone the row. Physical removal
        // happens once all checkpoints pass it (data-model.md §1.4, TombstoneSweeper).
        let local = try localRowState(of: category, entityUuid: change.entityUuid, in: database)
        if let local {
            guard change.revision >= local.revision else { return .skippedStale }   // local is newer — C3 on push
            // Idempotent re-serve: the row is already tombstoned at this (or a
            // newer) revision — nothing to do, the marker stays as recorded.
            if local.deleted && change.revision <= local.revision {
                return .skippedStale
            }
            // Adopt the delete's revision (R5): a stale replay of an older update
            // must never resurrect the tombstone (SC-005).
            try database.execute(
                sql: "UPDATE \(category) SET deleted = 1, revision = ?, local_updated_at = ? WHERE id = ?",
                arguments: [change.revision, ISO8601Timestamp.now(), change.entityUuid])
        } else if let tombstoneRevision = try tombstoneRevision(
            of: category, entityUuid: change.entityUuid, in: database),
            change.revision <= tombstoneRevision {
            return .skippedStale   // already tombstoned — idempotent re-apply
        }
        // Record the propagated deletion (marker survives physical removal).
        try recordTombstone(change, to: category, in: database)
        return .applied
    }

    // MARK: - Lookups

    private func localRevision(
        of category: String, entityUuid: String, in database: Database
    ) throws -> Int64? {
        try Row.fetchOne(
            database, sql: "SELECT revision FROM \(category) WHERE id = ?",
            arguments: [entityUuid])?["revision"] as? Int64
    }

    /// The local row's revision and tombstone flag, if the row exists (T060).
    private func localRowState(
        of category: String, entityUuid: String, in database: Database
    ) throws -> (revision: Int64, deleted: Bool)? {
        try Row.fetchOne(
            database, sql: "SELECT revision, deleted FROM \(category) WHERE id = ?",
            arguments: [entityUuid]).map { row in
            (row["revision"] as? Int64 ?? 0, (row["deleted"] as? Int64) == 1)
        }
    }

    /// The revision recorded in the propagated-deletion marker, if any (T060).
    private func tombstoneRevision(
        of category: String, entityUuid: String, in database: Database
    ) throws -> Int64? {
        try Row.fetchOne(
            database,
            sql: "SELECT local_revision FROM sync_tombstone WHERE entity_type = ? AND entity_id = ?",
            arguments: [category, entityUuid])?["local_revision"] as? Int64
    }

    /// Records a propagated deletion in `sync_tombstone` (data-model.md §1.4):
    /// the marker survives physical removal of the domain row, guards stale
    /// replays, and mirrors the server retention for display (R6). Wire metadata
    /// is optional — missing values fall back to local apply time + the default
    /// retention. Must run inside the caller's transaction.
    private func recordTombstone(_ change: SyncChange, to category: String, in database: Database) throws {
        let deletedAt = ISO8601Timestamp.normalized(change.tombstone?.deletedAt) ?? ISO8601Timestamp.now()
        let retentionDays = change.tombstone?.retentionDays ?? SyncTombstoneInfo.defaultRetentionDays
        try database.execute(
            sql: """
                INSERT INTO sync_tombstone (entity_type, entity_id, deleted_at, local_revision, expires_at)
                VALUES (?, ?, ?, ?, ?)
                ON CONFLICT (entity_type, entity_id) DO UPDATE SET
                    deleted_at = excluded.deleted_at,
                    local_revision = excluded.local_revision,
                    expires_at = excluded.expires_at
                """,
            arguments: [category, change.entityUuid, deletedAt, change.revision,
                        ISO8601Timestamp.adding(days: retentionDays, to: deletedAt)])
    }

    /// True when an UNRESOLVED local edit exists for the entity. `acked` entries
    /// never block (the server already has that edit); `pending`/`sent`/`failed`
    /// do — the push will surface the conflict (C2/C3) for user resolution.
    private func hasUnresolvedLocalEdit(
        of category: String, entityUuid: String, in database: Database
    ) throws -> Bool {
        let count = try Int.fetchOne(
            database, sql: """
                SELECT COUNT(*) FROM sync_outbox
                WHERE entity_type = ? AND entity_id = ? AND status IN ('pending', 'sent', 'failed')
                """,
            arguments: [category, entityUuid]) ?? 0
        return count > 0
    }

    // MARK: - Resolved-conflict application (T058)

    /// Applies a RESOLVED document — the user explicitly decided, so the R5
    /// revision guard and the unresolved-edit block do NOT apply: unconditional
    /// upsert at the given revision (keeps a single stable UUID, spec A5).
    /// Used by `ConflictResolver` for keep_remote, merge_fields and the
    /// keep_local row restore. Must run inside the caller's transaction.
    func applyResolvedDocument(
        _ payload: Data, entityUuid: String, revision: Int64, to category: String, in database: Database
    ) throws {
        try upsertDocument(payload, entityUuid: entityUuid, revision: revision, to: category, in: database)
    }

    /// Applies a RESOLVED deletion — tombstones the row unconditionally and
    /// adopts the server revision, so the local state matches the server's
    /// tombstone exactly (a later remote change at revision + 1 still applies).
    /// A delete of an absent row is a no-op. Must run inside the caller's transaction.
    func applyResolvedDeletion(
        of entityUuid: String, revision: Int64, to category: String, in database: Database
    ) throws {
        guard try localRevision(of: category, entityUuid: entityUuid, in: database) != nil else { return }
        try database.execute(
            sql: "UPDATE \(category) SET deleted = 1, revision = ?, local_updated_at = ? WHERE id = ?",
            arguments: [revision, ISO8601Timestamp.now(), entityUuid])
    }

    // MARK: - Payload mapping (camelCase → snake_case, FR-013)

    /// Upserts a full entity snapshot: payload keys (camelCase) map to the table's
    /// snake_case columns; unknown keys are skipped (forward compatibility). The sync
    /// column set is engine-managed, never taken from the payload (R5). `deleted`
    /// resets to 0 — a newer remote change legitimately resurrects (US3).
    private func upsert(_ change: SyncChange, to category: String, in database: Database) throws {
        try upsertDocument(
            change.payload, entityUuid: change.entityUuid, revision: change.revision,
            to: category, in: database)
    }

    private func upsertDocument(
        _ payload: Data?, entityUuid: String, revision: Int64, to category: String, in database: Database
    ) throws {
        guard let payload else { return }   // defensive: nothing to apply

        let tableColumns = Set(try database.columns(in: category).map(\.name))
        var columns = ["id", "revision", "deleted", "local_updated_at"]
        var values: [any DatabaseValueConvertible] = [
            entityUuid, revision, 0, ISO8601Timestamp.now()]

        if let object = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] {
            for (key, rawValue) in object where key != "uuid" {
                let column = Self.snakeCase(key)
                guard column != "id",
                      tableColumns.contains(column),
                      !Self.engineManagedColumns.contains(column) else { continue }
                if let value = Self.databaseValue(for: rawValue) {
                    columns.append(column)
                    values.append(value)
                }
            }
        }

        let setClause = columns.dropFirst().map { "\($0) = excluded.\($0)" }.joined(separator: ", ")
        try database.execute(
            sql: """
                INSERT INTO \(category) (\(columns.joined(separator: ", ")))
                VALUES (\(Array(repeating: "?", count: columns.count).joined(separator: ", ")))
                ON CONFLICT (id) DO UPDATE SET \(setClause)
                """,
            arguments: StatementArguments(values))
    }

    /// Sync columns managed by the engine — never taken from a payload (R5).
    private static let engineManagedColumns: Set<String> = ["revision", "deleted", "local_updated_at"]

    /// Maps a camelCase payload key to its snake_case column name
    /// (`tankId` → `tank_id`, `measuredAt` → `measured_at`).
    private static func snakeCase(_ key: String) -> String {
        var result = ""
        for (index, character) in key.enumerated() {
            if character.isUppercase {
                if index > 0 { result += "_" }
                result.append(character.lowercased())
            } else {
                result.append(character)
            }
        }
        return result
    }

    /// Converts a JSON value to a SQLite-bound value: whole numbers → INTEGER,
    /// fractional → REAL, booleans → 0/1 (the local schema stores flags as INTEGER),
    /// nested objects/arrays → compact JSON text (JSON columns). JSON `null` maps to
    /// `nil` — the column is left untouched (create: default, update: previous value).
    private static func databaseValue(for json: Any) -> (any DatabaseValueConvertible)? {
        switch json {
        case let bool as Bool:
            return Int64(bool ? 1 : 0)
        case let int as Int:
            return Int64(int)
        case let double as Double:
            if double.isFinite, double == double.rounded(), abs(double) < 9_007_199_254_740_992,
               let whole = Int64(exactly: double) {
                return whole   // whole number → INTEGER column
            }
            return double
        case let string as String:
            return string
        default:
            if let data = try? JSONSerialization.data(withJSONObject: json, options: [.fragmentsAllowed]) {
                return String(data: data, encoding: .utf8)
            }
            return nil
        }
    }
}
