import Foundation
import GRDB

/// A domain model that can be built from a raw `Row` (the `init(row:)`
/// mapping used by the repositories). Conformance is declared in
/// `RowMappableConformance.swift`.
protocol RowMappable {
    init(row: Row)
}

/// Shared plumbing for the US1 domain repositories.
///
/// Repositories are synchronous, `Sendable` value types over one `AppDatabase`.
/// Every write goes through `OutboxWriter.apply`/`applyMany`, so the domain row
/// and its outbox record commit in ONE transaction (FR-003). Reads filter on
/// `deleted = 0` — tombstones stay in the database (FR-018).
enum RepoSupport {

    /// One row by id, or nil (tombstones included — callers decide).
    static func fetchOne<T: RowMappable>(_ db: AppDatabase, table: String, id: String) throws -> T? {
        try db.dbQueue.read { database in
            guard let row = try Row.fetchOne(database, sql: "SELECT * FROM \(table) WHERE id = ?",
                                             arguments: [id]) else { return nil }
            return T.init(row: row)
        }
    }

    /// Non-deleted rows, optionally filtered (`?` placeholders via `args`),
    /// ordered by `order` (UUIDv7 ids are time-ordered).
    static func fetchList<T: RowMappable>(_ db: AppDatabase, table: String,
                                          whereClause: String? = nil,
                                          args: StatementArguments = StatementArguments(),
                                          order: String) throws -> [T] {
        var sql = "SELECT * FROM \(table) WHERE deleted = 0"
        if let whereClause { sql += " AND (\(whereClause))" }
        sql += " ORDER BY \(order)"
        return try db.dbQueue.read { database in
            try Row.fetchAll(database, sql: sql, arguments: args).map(T.init(row:))
        }
    }

    /// Ids of a table matching `whereClause` — runs inside the caller's
    /// transaction (used by cascades).
    static func ids(_ db: Database, table: String, whereClause: String,
                    args: StatementArguments = StatementArguments()) throws -> [String] {
        try String.fetchAll(db, sql: "SELECT id FROM \(table) WHERE \(whereClause)", arguments: args)
    }

    /// Soft-tombstones one row inside the caller's transaction (deleted = 1,
    /// revision +1) and returns its outbox change.
    static func tombstone(_ db: Database, table: String, entityType: String, id: String) throws -> OutboxWriter.Change {
        let revision = try Int64.fetchOne(db, sql: "SELECT revision FROM \(table) WHERE id = ?",
                                        arguments: [id]) ?? 0
        try db.execute(sql: "UPDATE \(table) SET deleted = 1, revision = ?, local_updated_at = ? WHERE id = ?",
                       arguments: [revision + 1, ISO8601Timestamp.now(), id])
        return OutboxWriter.Change(entityType: entityType, entityId: id,
                                   baseRevision: revision, localRevision: revision + 1)
    }

    /// Supersedes *pending* outbox records for `ids` — only the tank cascade
    /// uses this: its tombstones are the latest local truth for every affected
    /// entity, so earlier pending changes of those entities must not be pushed.
    static func supersedePending(_ db: Database, ids: [String]) throws {
        guard !ids.isEmpty else { return }
        try db.execute(sql: "DELETE FROM sync_outbox WHERE status = 'pending' AND entity_id IN (\(inClause(ids)))",
                       arguments: StatementArguments(ids))
    }

    /// `IN (?, ?, …)` placeholder list for an id array.
    static func inClause(_ ids: [String]) -> String {
        ids.map { _ in "?" }.joined(separator: ",")
    }
}
