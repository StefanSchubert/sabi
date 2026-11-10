import Foundation
import GRDB

/// Resumable initial-sync engine (FR-012, US2 AS3/AS5 — T046).
///
/// Pulls the remote change stream category by category, in the given order
/// (dependency order — parents before children, because local FKs are enforced),
/// and applies each page in ONE local transaction: upsert by entity id +
/// checkpoint advance to the page's `nextCursor` (R4). Because the checkpoint
/// advances only inside the apply transaction, an interrupted run resumes at
/// the last fully applied page — completed pages are never re-downloaded (SC-003).
/// A completed category is re-checked with one catch-up pull on re-run, and the
/// upsert absorbs overlapping ranges, so a re-run applies no duplicates (US2 AS5).
/// A pull failure propagates as thrown; the checkpoint stays where it was.
struct InitialSyncEngine {

    private let puller: any SyncPuller
    private let db: AppDatabase
    private let pageLimit: Int

    /// - Parameters:
    ///   - puller: the change-pull endpoint (HTTP in production, scripted in tests).
    ///   - db: the local database.
    ///   - pageLimit: pull page size (server default 500, cap 2000 — sync-protocol.md §4).
    init(puller: any SyncPuller, db: AppDatabase, pageLimit: Int = 500) {
        self.puller = puller
        self.db = db
        self.pageLimit = pageLimit
    }

    /// Runs the initial sync for `categories` in the given (dependency) order.
    /// - Parameters:
    ///   - categories: data categories, parents before children (e.g. `tank` before
    ///     `measurement`) — local FKs are enforced, children cannot apply first.
    ///   - totals: per-category change count for progress reporting (0 when unknown).
    ///   - onProgress: fires after each applied page; the last event per category
    ///     carries `isComplete` (from the page's `complete` flag).
    /// - Throws: a puller error propagates as-is; the checkpoint stays at the last
    ///   fully applied page, so a later run resumes there (FR-012).
    func run(
        categories: [String],
        totals: [String: Int64] = [:],
        onProgress: ((SyncProgress) -> Void)? = nil
    ) throws {
        for category in categories {
            try runCategory(category, total: totals[category] ?? 0, onProgress: onProgress)
        }
    }

    // MARK: - Per-category pull loop

    private func runCategory(
        _ category: String,
        total: Int64,
        onProgress: ((SyncProgress) -> Void)?
    ) throws {
        var cursor = try readCheckpoint(category)
        var applied: Int64 = 0
        while true {
            let page = try puller.pullChanges(category: category, cursor: cursor, limit: pageLimit)
            applied += Int64(try applyPage(page, to: category))
            cursor = page.nextCursor
            onProgress?(SyncProgress(
                category: category,
                applied: applied,
                total: total,
                isComplete: page.complete))
            // An empty page has nothing further to apply; the server signals it with
            // `complete`, and a non-complete empty page would loop (defensive).
            if page.complete || page.changes.isEmpty { break }
        }
    }

    // MARK: - Local application (one transaction per page)

    /// Applies one page in ONE transaction (R4): upserts by entity id + checkpoint
    /// advance. Any failure rolls back the whole page — no partial application, and
    /// the checkpoint stays at the last fully applied page (FR-012).
    private func applyPage(_ page: SyncPullPage, to category: String) throws -> Int {
        try LocalStoreErrorMapper.map {
            try db.dbQueue.write { database in
                for change in page.changes {
                    try apply(change, to: category, in: database)
                }
                try advanceCheckpoint(category, cursor: page.nextCursor, in: database)
            }
            return page.changes.count
        }
    }

    /// Applies one change to its category table. The canonical wire category names
    /// ARE the local table names (data-model.md §1.2), so no name mapping is needed.
    private func apply(_ change: SyncChange, to category: String, in database: Database) throws {
        switch change.op {
        case "delete":
            // FR-027: delete carries no payload — tombstone the row. Physical removal
            // happens once all checkpoints pass it (data-model.md §1.4).
            try database.execute(
                sql: "UPDATE \(category) SET deleted = 1, local_updated_at = ? WHERE id = ?",
                arguments: [ISO8601Timestamp.now(), change.entityUuid])
        case "create", "update":
            // Full-snapshot upsert by id — absorbs overlapping re-served ranges.
            try upsert(change, to: category, in: database)
        default:
            // Unknown op from the server: skip rather than corrupt local state.
            break
        }
    }

    /// Upserts a full entity snapshot: payload keys (camelCase) map to the table's
    /// snake_case columns; unknown keys are skipped (forward compatibility). The sync
    /// column set is engine-managed, never taken from the payload (R5).
    private func upsert(_ change: SyncChange, to category: String, in database: Database) throws {
        guard let payload = change.payload else { return }   // defensive: nothing to apply

        let tableColumns = Set(try database.columns(in: category).map(\.name))
        var columns = ["id", "revision", "deleted", "local_updated_at"]
        var values: [any DatabaseValueConvertible] = [
            change.entityUuid, change.revision, 0, ISO8601Timestamp.now()]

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

    /// Advances (or creates) the pull checkpoint for `category` — inside the page's
    /// transaction, so cursor and applied rows commit together (R4). `local_cursor`
    /// is owned by the push side and left untouched here.
    private func advanceCheckpoint(_ category: String, cursor: Int64, in database: Database) throws {
        try database.execute(
            sql: """
                INSERT INTO sync_checkpoint (category, cursor, local_cursor, updated_at)
                VALUES (?, ?, 0, ?)
                ON CONFLICT (category) DO UPDATE SET
                    cursor = excluded.cursor,
                    updated_at = excluded.updated_at
                """,
            arguments: [category, cursor, ISO8601Timestamp.now()])
    }

    /// The pull cursor for `category` (R4): last acked server change-sequence,
    /// 0 when the category has never been pulled.
    private func readCheckpoint(_ category: String) throws -> Int64 {
        try db.dbQueue.read { database in
            try Row.fetchOne(
                database,
                sql: "SELECT cursor FROM sync_checkpoint WHERE category = ?",
                arguments: [category])?["cursor"] as? Int64 ?? 0
        }
    }

    // MARK: - Payload mapping (camelCase → snake_case, FR-013)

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
