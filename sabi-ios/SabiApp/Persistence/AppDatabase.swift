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
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true)

        var config = Configuration()
        config.journalMode = .wal          // crash-safe concurrent read/write (R2)
        config.foreignKeysEnabled = true   // offline FK rules (data-model.md §1.2)
        dbQueue = try DatabaseQueue(path: fileURL.path, configuration: config)

        try SabiMigrations.migrate(dbQueue)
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
