import Foundation
import GRDB

/// Owns the local SQLite database (GRDB, WAL) and its versioned migrations.
///
/// - **Forward-only** (research R13): the schema only ever moves forward,
///   mirroring the project's Flyway discipline. A failed migration leaves the
///   previous version intact — local data is never rolled back (FR-002/FR-008).
/// - **WAL journaling** (research R2): crash-safe concurrent read/write — the
///   UI reads while the sync engine writes, and a kill at any point leaves the
///   database intact (FR-002/FR-003).
final class AppDatabase: Sendable {

    let dbQueue: DatabaseQueue

    /// Opens (or creates) the database and applies all pending migrations.
    /// - Parameter path: explicit file path (tests); defaults to the app's
    ///   Application Support directory.
    init(path: String? = nil) throws {
        let fileURL: URL
        if let path {
            fileURL = URL(fileURLWithPath: path)
        } else {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            fileURL = base.appendingPathComponent("Sabi", isDirectory: true)
                .appendingPathComponent("sabi.sqlite")
        }
        // Best-effort: on unwritable storage the directory may not be creatable —
        // that case is handled by the read-only open fallback below.
        try? FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true)

        var config = Configuration()
        config.journalMode = .wal          // crash-safe concurrent read/write (R2)
        config.foreignKeysEnabled = true   // offline FK rules (data-model.md §1.2)
        let queue: DatabaseQueue
        do {
            let q = try DatabaseQueue(path: fileURL.path, configuration: config)
            try SabiMigrations.migrate(q)
            queue = q
        } catch {
            // Storage problems (read-only / exhausted): fall back to a read-only open so the
            // app still boots and shows existing data (AS7). Only writes fail — with the typed
            // storage error. Any other error surfaces as-is (mapped).
            guard LocalStoreErrorMapper.map(error) == .storageUnavailable else {
                throw LocalStoreErrorMapper.map(error)
            }
            var readOnlyConfig = Configuration()
            readOnlyConfig.readonly = true
            readOnlyConfig.foreignKeysEnabled = true
            do {
                let q = try DatabaseQueue(path: fileURL.path, configuration: readOnlyConfig)
                // SQLite marks the -wal file read-only when a read-only connection opens a
                // WAL database. Restore write permissions so a later read-write open (after
                // storage recovers) can rewrite the WAL instead of failing (AS7 recovery).
                let walPath = fileURL.path + "-wal"
                if FileManager.default.fileExists(atPath: walPath) {
                    try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: walPath)
                }
                // No-op when the schema is already in place; if the storage problem also
                // prevents applying migrations, it surfaces as .storageUnavailable.
                try SabiMigrations.migrate(q)
                queue = q
            } catch {
                throw LocalStoreErrorMapper.map(error)
            }
        }
        dbQueue = queue
    }

    /// Closes the database cleanly (WAL is checkpointed, `-wal` removed).
    /// Required for the simulated-restart tests (T022/T023) and safe shutdown.
    /// Closing is best-effort: a failure here must not mask the app's state.
    func close() {
        try? dbQueue.close()
    }

    deinit {
        try? dbQueue.close()
    }
}

extension AppDatabase {

    /// Live pending outbox count (US1 AS4 badge): the current count
    /// immediately, then one emission per change. The sync badge must follow a
    /// background drain in real time — a sync cycle can ack the queue at any
    /// moment, and no view event re-renders the list otherwise (a stale "1"
    /// badge after a successful sync).
    var pendingOutboxCount: ValueObservation<ValueReducers.Fetch<Int>> {
        // Same count definition as `OutboxWriter.pendingCount()` (the badge's
        // canonical source); raw SQL + explicit `Int` mirrors the proven
        // SyncEngine observation pattern.
        ValueObservation.tracking { database -> Int in
            try Int.fetchOne(
                database,
                sql: "SELECT COUNT(*) FROM sync_outbox WHERE status = 'pending'") ?? 0
        }
    }

    /// Live open-conflict count (T058 badge): the same `resolved_at IS NULL`
    /// definition as `ConflictResolver.openConflicts()`. A sync cycle can
    /// persist a conflict at any moment in the background — the badge must
    /// follow without a view re-appearance (same reasoning as the pending
    /// badge, US1 AS4).
    var openConflictCount: ValueObservation<ValueReducers.Fetch<Int>> {
        ValueObservation.tracking { database -> Int in
            try Int.fetchOne(
                database,
                sql: "SELECT COUNT(*) FROM sync_conflict WHERE resolved_at IS NULL") ?? 0
        }
    }

    /// Live tank list (US3 FR-018): a sync cycle can apply remote tank changes
    /// (create / update / tombstone) at any moment — the list must follow without
    /// a view re-appearance (same reasoning as the pending badge, US1 AS4).
    /// Same row definition as `TankRepository.fetchAll()` (tombstones excluded,
    /// UUIDv7 time order).
    var tankList: ValueObservation<ValueReducers.Fetch<[Tank]>> {
        ValueObservation.tracking { database -> [Tank] in
            try Row.fetchAll(database, sql: "SELECT * FROM tank WHERE deleted = 0 ORDER BY id")
                .map(Tank.init(row:))
        }
    }
}

/// The versioned, forward-only migration set for the local schema (R13).
///
/// Migrations are registered in order and applied idempotently at app start;
/// GRDB's MigrationManager bookkeeping is the local equivalent of Flyway's
/// `schema_version` table (data-model.md §1.1).
enum SabiMigrations {

    static func migrate(_ dbQueue: DatabaseQueue) throws {
        var migrator = DatabaseMigrator()
        DomainTablesMigration.register(into: &migrator)
        ReferenceTablesMigration.register(into: &migrator)
        SyncMetadataTablesMigration.register(into: &migrator)
        try migrator.migrate(dbQueue)
    }
}
