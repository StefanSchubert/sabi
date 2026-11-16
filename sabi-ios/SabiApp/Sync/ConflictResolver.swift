import Foundation
import GRDB

/// Resolves persisted sync conflicts (T058, FR-035/FR-036/FR-037).
///
/// A `sync_conflict` row persists BOTH versions until the user decides — no
/// universal last-write-wins (spec A5). The resolution is applied in ONE
/// transaction:
///
/// - **keep_local** — the user's version wins. The domain row is re-based on
///   the server revision (`revision = remoteRevision + 1`) and a FOLLOW-UP
///   outbox entry re-pushes it: `op=update` for a live row, `op=delete` when
///   the local row is tombstoned (a C3 whose delete lost the race). The server
///   accepts it because the base matches its current revision; for a
///   server-side tombstone the follow-up update is an explicit resurrection
///   (base == current against a tombstone).
/// - **keep_remote** — the server's state wins: a live document is applied to
///   the domain row at `remoteRevision`; tombstone metadata tombstones the row.
///   No push — the server already holds that state.
/// - **merge_fields** — the user's per-field selection (C2) is applied as a
///   full document at `remoteRevision + 1` and re-pushed like keep_local.
///
/// The outbox entry that produced the conflict (status `failed`, error
/// `conflict:<class>`) is moved to `acked` — it has served its purpose: the
/// change is either re-pushed (new entry) or discarded. Leaving it `failed`
/// would block every later remote change of the entity forever (ChangeApplier
/// treats failed entries as unresolved local edits, SC-005).
///
/// Replay safety: resolving an already-resolved conflict throws — the row is
/// history; a fresh conflict gets a new row (ConflictHandler).
struct ConflictResolver: Sendable {

    /// The user's decision — the `sync_conflict.resolution` values
    /// (data-model.md §1.4: `keep_local`, `keep_remote`, `field_merge:{…}`).
    enum ResolutionKind: String, Sendable {
        case keepLocal = "keep_local"
        case keepRemote = "keep_remote"
        /// Per-field selection (C2); stored as `field_merge:{…}`.
        case mergeFields = "merge_fields"
    }

    /// Failure of a resolution attempt.
    enum ResolutionError: LocalizedError, Equatable {
        case notFound(String)
        case alreadyResolved(String)
        case mergeDocumentRequired

        var errorDescription: String? {
            switch self {
            case .notFound: "This conflict no longer exists."
            case .alreadyResolved: "This conflict was already resolved."
            case .mergeDocumentRequired: "A field merge needs the merged document."
            }
        }
    }

    /// One persisted conflict (`sync_conflict` row) for the UI. C1 is never
    /// stored (auto-merged), so the class is always C2 or C3.
    struct Conflict: Identifiable, Equatable, Sendable {
        let id: String
        let conflictClass: ConflictClass
        let entityType: String
        let entityId: String
        /// The local version as its canonical document (camelCase JSON); nil
        /// when the row was absent at conflict time.
        let localPayload: Data?
        /// The server's current document — or the tombstone metadata
        /// (`{"deletedAt": …, "revision": N}`) when the server deleted it.
        let remotePayload: Data?
        let localRevision: Int64?
        let remoteRevision: Int64?
        let createdAt: String
        /// NULL until resolved (FR-037); set by `resolve`.
        let resolvedAt: String?

        /// True when `remotePayload` is tombstone metadata (the server deleted
        /// the entity) rather than a live document. A domain document always
        /// carries `uuid`; tombstone metadata never does.
        var remoteIsTombstone: Bool {
            guard let object = Self.jsonObject(remotePayload) else { return false }
            return object["deletedAt"] != nil && object["uuid"] == nil
        }

        /// Display name for the list: the entity's `name` field (local first,
        /// then server), falling back to the UUID. A tombstone remote payload
        /// carries no entity data — only the local document is inspected then.
        var displayName: String {
            let candidates = remoteIsTombstone ? [localPayload] : [localPayload, remotePayload]
            for payload in candidates {
                if let object = Self.jsonObject(payload), let name = object["name"] as? String, !name.isEmpty {
                    return name
                }
            }
            return entityId
        }

        static func jsonObject(_ data: Data?) -> [String: Any]? {
            guard let data else { return nil }
            return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        }
    }

    private let db: AppDatabase

    init(db: AppDatabase) {
        self.db = db
    }

    /// All OPEN conflicts (`resolved_at IS NULL`), oldest first — FR-037:
    /// unresolved conflicts are re-presented until resolved.
    func openConflicts() throws -> [Conflict] {
        try LocalStoreErrorMapper.map {
            try db.dbQueue.read { database in
                let rows = try Row.fetchAll(
                    database, sql: "SELECT * FROM sync_conflict WHERE resolved_at IS NULL ORDER BY created_at, id")
                return try rows.map { try Conflict(row: $0) }
            }
        }
    }

    /// One conflict by id (open or resolved) — for the detail screen.
    func conflict(id: String) throws -> Conflict? {
        try LocalStoreErrorMapper.map {
            try db.dbQueue.read { database in
                guard let row = try Row.fetchOne(
                    database, sql: "SELECT * FROM sync_conflict WHERE id = ?", arguments: [id]) else {
                    return nil
                }
                return try Conflict(row: row)
            }
        }
    }

    /// Resolves one conflict (see the type docs for the semantics).
    /// - Parameters:
    ///   - conflictId: the `sync_conflict` row to resolve.
    ///   - kind: the user's decision.
    ///   - mergedDocument: required for `.mergeFields` — the user's per-field
    ///     selection as a full canonical document (see `mergedDocument`).
    func resolve(conflictId: String, kind: ResolutionKind, mergedDocument: Data? = nil) throws {
        if kind == .mergeFields, mergedDocument == nil {
            throw ResolutionError.mergeDocumentRequired
        }
        do {
            try db.dbQueue.write { database in
                guard let row = try Row.fetchOne(
                    database, sql: "SELECT * FROM sync_conflict WHERE id = ?",
                    arguments: [conflictId]),
                    let conflict = try? Conflict(row: row) else {
                    throw ResolutionError.notFound(conflictId)
                }
                guard conflict.resolvedAt == nil else {
                    throw ResolutionError.alreadyResolved(conflictId)
                }
                try apply(conflict, kind: kind, mergedDocument: mergedDocument, in: database)
            }
        } catch let error as ResolutionError {
            // Typed resolution failure — passes through for the UI to react on
            // (e.g. alreadyResolved → reload the list, no error banner).
            throw error
        } catch {
            // Storage failure → the typed local-store error (data-model.md §4).
            throw LocalStoreErrorMapper.map(error)
        }
    }

    // MARK: - Resolution application (one transaction)

    private func apply(
        _ conflict: Conflict, kind: ResolutionKind, mergedDocument: Data?, in database: Database
    ) throws {
        let remoteRevision = conflict.remoteRevision ?? 0
        let applier = ChangeApplier(db: db)

        switch kind {
        case .keepLocal:
            if try isRowTombstoned(conflict, in: database) {
                // C3 whose delete lost the race: re-push the deletion (base =
                // the server's live revision → accepted at remoteRevision + 1).
                try bumpRevision(conflict, to: remoteRevision + 1, in: database)
                try enqueueFollowUp(conflict, op: .delete, baseRevision: remoteRevision, in: database)
            } else {
                // Re-base the user's document on the server revision. When the
                // row is absent (defensive — local_payload was stored at
                // conflict time), restore it from the stored document first.
                if try rowExists(conflict, in: database) == false, let local = conflict.localPayload {
                    try applier.applyResolvedDocument(
                        local, entityUuid: conflict.entityId,
                        revision: remoteRevision + 1, to: conflict.entityType, in: database)
                } else {
                    try bumpRevision(conflict, to: remoteRevision + 1, in: database)
                }
                try enqueueFollowUp(conflict, op: .update, baseRevision: remoteRevision, in: database)
            }
        case .keepRemote:
            if conflict.remoteIsTombstone {
                try applier.applyResolvedDeletion(
                    of: conflict.entityId, revision: remoteRevision, to: conflict.entityType, in: database)
            } else if let remote = conflict.remotePayload {
                try applier.applyResolvedDocument(
                    remote, entityUuid: conflict.entityId,
                    revision: remoteRevision, to: conflict.entityType, in: database)
            }
        case .mergeFields:
            guard let merged = mergedDocument else { throw ResolutionError.mergeDocumentRequired }
            try applier.applyResolvedDocument(
                merged, entityUuid: conflict.entityId,
                revision: remoteRevision + 1, to: conflict.entityType, in: database)
            try enqueueFollowUp(conflict, op: .update, baseRevision: remoteRevision, in: database)
        }

        try ackSupersededOutboxEntries(conflict, in: database)

        let resolution: String
        if kind == .mergeFields {
            // mergedDocument is already compact JSON (sorted keys) — no re-serialization.
            let mergedJSON = String(data: mergedDocument!, encoding: .utf8) ?? "{}"
            resolution = "field_merge:\(mergedJSON)"
        } else {
            resolution = kind.rawValue
        }
        try database.execute(
            sql: "UPDATE sync_conflict SET resolved_at = ?, resolution = ? WHERE id = ?",
            arguments: [ISO8601Timestamp.now(), resolution, conflict.id])
    }

    /// The follow-up push (a NEW logical change — fresh idempotency key, FR-029).
    private func enqueueFollowUp(
        _ conflict: Conflict, op: OutboxWriter.Op, baseRevision: Int64, in database: Database
    ) throws {
        let record = OutboxWriter.OutboxRecord(
            id: UuidV7.new(),
            idempotencyKey: UuidV7.new(),
            entityType: conflict.entityType,
            entityId: conflict.entityId,
            op: op,
            baseRevision: baseRevision,
            localRevision: baseRevision + 1)
        try record.insert(database)
    }

    /// Moves the conflict-producing outbox entries to `acked` (see type docs).
    /// Non-conflict failures of the same entity are left untouched.
    private func ackSupersededOutboxEntries(_ conflict: Conflict, in database: Database) throws {
        try database.execute(
            sql: """
                UPDATE sync_outbox SET status = 'acked', error = NULL, acked_at = ?
                WHERE entity_type = ? AND entity_id = ? AND status = 'failed' AND error LIKE 'conflict:%'
                """,
            arguments: [ISO8601Timestamp.now(), conflict.entityType, conflict.entityId])
    }

    // MARK: - Row state lookups (table name = canonical category, data-model.md §1.2)

    private func rowExists(_ conflict: Conflict, in database: Database) throws -> Bool {
        guard try database.tableExists(conflict.entityType) else { return false }
        let count = try Int.fetchOne(
            database, sql: "SELECT COUNT(*) FROM \(conflict.entityType) WHERE id = ?",
            arguments: [conflict.entityId]) ?? 0
        return count > 0
    }

    private func isRowTombstoned(_ conflict: Conflict, in database: Database) throws -> Bool {
        guard try database.tableExists(conflict.entityType) else { return false }
        let deleted = try Int64.fetchOne(
            database, sql: "SELECT deleted FROM \(conflict.entityType) WHERE id = ?",
            arguments: [conflict.entityId]) ?? 0
        return deleted == 1
    }

    private func bumpRevision(_ conflict: Conflict, to revision: Int64, in database: Database) throws {
        guard try database.tableExists(conflict.entityType) else { return }   // nothing to re-base
        try database.execute(
            sql: "UPDATE \(conflict.entityType) SET revision = ?, local_updated_at = ? WHERE id = ?",
            arguments: [revision, ISO8601Timestamp.now(), conflict.entityId])
    }

    // MARK: - Field merge (C2, FR-035)

    /// Builds the merged C2 document from the user's per-field selection:
    /// the LOCAL document as base; every field in `takeRemote` takes the
    /// server's value (absent on the server → key removed, absent = null).
    /// `uuid` is never merged — the surviving record keeps ONE stable identity
    /// on both clients (spec A5). Returns nil when either document is not a
    /// JSON object.
    static func mergedDocument(local: Data, remote: Data, takeRemote: Set<String>) -> Data? {
        guard var merged = Conflict.jsonObject(local), let remoteDoc = Conflict.jsonObject(remote) else { return nil }
        for field in takeRemote where field != "uuid" {
            if let value = remoteDoc[field] {
                merged[field] = value
            } else {
                merged.removeValue(forKey: field)
            }
        }
        return compactJSON(merged)
    }

    /// One field with different local/server values (C2 merge review, FR-035).
    struct FieldDiff: Identifiable, Equatable, Sendable {
        let field: String
        /// The value as display text; `—` when the field is absent on that side.
        let localValue: String
        let serverValue: String
        var id: String { field }

        /// Fields whose values differ between the two documents, sorted by name.
        /// `uuid` is never a merge candidate (single stable identity, spec A5).
        static func between(local: Data?, remote: Data?) -> [FieldDiff] {
            let localDoc = Conflict.jsonObject(local) ?? [:]
            let remoteDoc = Conflict.jsonObject(remote) ?? [:]
            return Set(localDoc.keys).union(remoteDoc.keys)
                .filter { $0 != "uuid" }
                .sorted()
                .map { field in
                    FieldDiff(field: field,
                              localValue: displayValue(localDoc[field]),
                              serverValue: displayValue(remoteDoc[field]))
                }
                .filter { $0.localValue != $0.serverValue }
        }

        /// A JSON value as human-readable text (strings unquoted, everything
        /// else compact JSON; absent → `—`).
        static func displayValue(_ value: Any?) -> String {
            switch value {
            case nil:
                return "—"
            case let bool as Bool:
                return bool ? "true" : "false"
            case let string as String:
                return string
            default:
                if let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed]) {
                    return String(data: data, encoding: .utf8) ?? ""
                }
                return "—"
            }
        }
    }

    static func compactJSON(_ object: [String: Any]?) -> Data? {
        guard let object else { return nil }
        return try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }
}

// MARK: - GRDB fetch (manual row mapping — `class` is a SQL keyword)

extension ConflictResolver.Conflict {
    init(row: Row) throws {
        self.id = row["id"]
        self.conflictClass = ConflictClass(rawValue: row["class"]) ?? .c2ConcurrentModification
        self.entityType = row["entity_type"]
        self.entityId = row["entity_id"]
        self.localPayload = Self.payloadData(row["local_payload"])
        self.remotePayload = Self.payloadData(row["remote_payload"])
        self.localRevision = row["local_revision"] as? Int64
        self.remoteRevision = row["remote_revision"] as? Int64
        self.createdAt = row["created_at"] ?? ""
        self.resolvedAt = row["resolved_at"] as? String
    }

    /// Payloads are stored as JSON text (data-model.md §1.4).
    private static func payloadData(_ value: Any?) -> Data? {
        guard let string = value as? String else { return nil }
        return string.data(using: .utf8)
    }
}
