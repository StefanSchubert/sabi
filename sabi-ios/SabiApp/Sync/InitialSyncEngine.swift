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
    ) async throws {
        for category in categories {
            try await runCategory(category, total: totals[category] ?? 0, onProgress: onProgress)
        }
        // Every category is caught up — the checkpoints have passed all applied
        // tombstones, so propagated deletions are physically removed
        // (data-model.md §1.4). Children first: local FKs are enforced (NO ACTION).
        // A pull failure above skips this pass — flagged rows stay, the next run sweeps.
        try LocalStoreErrorMapper.map {
            try db.dbQueue.write { database in
                try TombstoneSweeper.sweep(categories: categories, in: database)
            }
        }
    }

    // MARK: - Per-category pull loop

    private func runCategory(
        _ category: String,
        total: Int64,
        onProgress: ((SyncProgress) -> Void)?
    ) async throws {
        var cursor = try readCheckpoint(category)
        var applied: Int64 = 0
        while true {
            let page = try await puller.pullChanges(category: category, cursor: cursor, limit: pageLimit)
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

    /// Applies one page in ONE transaction (R4): every change goes through the shared
    /// `ChangeApplier` (revision guard, tombstone semantics — the same code path the
    /// US3 sync engine uses), then the checkpoint advances. Any failure rolls back the
    /// whole page — no partial application, and the checkpoint stays at the last fully
    /// applied page (FR-012). Progress counts the changes in the page, not the applied
    /// outcomes: overlapping re-served ranges are absorbed as `skippedStale` (US2 AS5).
    private func applyPage(_ page: SyncPullPage, to category: String) throws -> Int {
        let applier = ChangeApplier(db: db)
        return try LocalStoreErrorMapper.map {
            try db.dbQueue.write { database in
                for change in page.changes {
                    _ = try applier.apply(change, to: category, in: database)
                }
                try advanceCheckpoint(category, cursor: page.nextCursor, in: database)
            }
            return page.changes.count
        }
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
}
