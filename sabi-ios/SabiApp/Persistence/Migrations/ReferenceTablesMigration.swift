import Foundation
import GRDB

/// Migration 002 — reference data tables (data-model.md §1.3).
///
/// Reference data is **read-only locally** and refreshed from the server via
/// `/api/v1/sync/reference` (FR-009). Instead of the sync column set these
/// tables carry `server_revision` for refresh comparison. No outbox records
/// are ever enqueued for reference data.
enum ReferenceTablesMigration {

    static func register(into migrator: inout DatabaseMigrator) {
        migrator.registerMigration("002-reference-tables") { db in
            try createUnit(in: db)
            try createParameter(in: db)
            try createCatalogueTables(in: db)
        }
    }

    private static func createUnit(in db: Database) throws {
        try db.create(table: "unit") { t in
            t.primaryKey("id", .text)
            t.column("name", .text)
            t.column("symbol", .text)
            addServerRevision(to: t)
        }
    }

    private static func createParameter(in db: Database) throws {
        try db.create(table: "parameter") { t in
            t.primaryKey("id", .text)
            t.column("name", .text)
            // `unit_ref` is a logical reference only — no enforced FK, because
            // reference categories may be refreshed in any order (FR-009).
            t.column("unit_ref", .text)
            addServerRevision(to: t)
        }
    }

    private static func createCatalogueTables(in db: Database) throws {
        // Community catalogue entries; read-only in the app (spec Assumptions).
        for table in ["catalogue_fish", "catalogue_coral", "catalogue_invertebrate"] {
            try db.create(table: table) { t in
                t.primaryKey("id", .text)
                // i18n name fields (5 supported languages).
                t.column("name_de", .text)
                t.column("name_en", .text)
                t.column("name_es", .text)
                t.column("name_fr", .text)
                t.column("name_it", .text)
                // Taxonomy (representative detail; full fields follow the
                // canonical catalogue entities at implementation time).
                t.column("scientific_name", .text)
                t.column("taxonomy", .text)                          // JSON: remaining taxonomy fields
                addServerRevision(to: t)
            }
        }
    }

    private static func addServerRevision(to t: TableDefinition) {
        t.column("server_revision", .integer)                       // refresh comparison (FR-009)
    }
}
