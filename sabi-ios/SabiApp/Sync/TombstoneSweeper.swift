import Foundation
import GRDB

/// Physical removal of propagated deletions (T060, data-model.md §1.4,
/// sync-protocol.md §5.4): once the local checkpoint has passed a tombstone,
/// the flagged domain row is physically removed. The `sync_tombstone` marker
/// stays — it guards stale replays of older changes and mirrors the server
/// retention for display (R6).
///
/// Runs in REVERSE dependency order (children before parents): local FKs are
/// enforced without ON DELETE CASCADE, so a parent row cannot go while flagged
/// children still reference it. Locally-initiated tombstones (outbox pending)
/// never have a marker row and are untouched. Must run inside the caller's
/// transaction, after every category's checkpoint has advanced.
struct TombstoneSweeper: Sendable {

    /// Physically removes remote-tombstoned rows of `categories` (reverse
    /// order). `categories` must be a complete dependency set — every
    /// descendant of every listed category included (production passes all 14,
    /// `SyncCategories.all`).
    static func sweep(categories: [String], in database: Database) throws {
        // Fast path: no propagated deletions → no table scans.
        let markers = try Int.fetchOne(database, sql: "SELECT COUNT(*) FROM sync_tombstone") ?? 0
        guard markers > 0 else { return }
        for category in categories.reversed() where try database.tableExists(category) {
            try database.execute(
                sql: """
                    DELETE FROM \(category)
                    WHERE deleted = 1 AND EXISTS (
                        SELECT 1 FROM sync_tombstone s
                        WHERE s.entity_type = ? AND s.entity_id = \(category).id)
                    """,
                arguments: [category])
        }
    }
}
