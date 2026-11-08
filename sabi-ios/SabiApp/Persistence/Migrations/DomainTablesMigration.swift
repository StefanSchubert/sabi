import Foundation
import GRDB

/// Migration 001 — canonical domain tables (data-model.md §1.2).
///
/// Every synchronized table carries the **sync column set** (R5):
/// `revision` (per-entity monotonic counter), `deleted` (tombstone flag) and
/// `local_updated_at` (informational only — never used for conflict detection).
///
/// Offline FK rule: local FKs are enforced (`PRAGMA foreign_keys=ON` in
/// AppDatabase), but `catalogue_ref` is intentionally **not** an FK — reference
/// data may not be downloaded yet (FR-009, offline-first).
enum DomainTablesMigration {

    static func register(into migrator: inout DatabaseMigrator) {
        migrator.registerMigration("001-domain-tables") { db in
            try createTank(in: db)
            try createFishStock(in: db)
            try createCoralStock(in: db)
            try createInvertebrateStock(in: db)
            try createMeasurement(in: db)
            try createAquariumEvent(in: db)
            try createDosing(in: db)
            try createMaintenance(in: db)
            try createPlagueRecord(in: db)
        }
    }

    // MARK: - Tables

    private static func createTank(in db: Database) throws {
        try db.create(table: "tank") { t in
            t.primaryKey("id", .text)
            t.column("name", .text).notNull()                       // FR-001: name required
            t.column("volume", .integer)                            // ≥ 0 when present (FR-001)
            t.column("size_unit", .text)
            t.column("water_type", .text)
            t.column("ecosystem_type", .text)
            t.column("inception_date", .text)
            t.column("active", .integer).notNull().defaults(to: 1)
            addSyncColumns(to: t)
        }
    }

    private static func createFishStock(in db: Database) throws {
        try db.create(table: "fish_stock") { t in
            t.primaryKey("id", .text)
            t.column("tank_id", .text).notNull().references("tank") // offline FK (FR-001)
            t.column("catalogue_ref", .text)                        // nullable: valid offline (FR-009)
            t.column("role", .text)
            t.column("size", .integer)                              // ≥ 0 (FR-001)
            t.column("size_unit", .text)
            t.column("inception_date", .text)
            t.column("departure_record", .text)                     // JSON, NULL while present
            addSyncColumns(to: t)
        }

        try db.create(table: "fish_size_history") { t in
            t.primaryKey("id", .text)
            t.column("fish_id", .text).notNull().references("fish_stock")
            t.column("size", .integer).notNull()                    // ≥ 0 (FR-001)
            t.column("measured_at", .text)
            addSyncColumns(to: t)
        }
    }

    private static func createCoralStock(in db: Database) throws {
        try db.create(table: "coral_stock") { t in
            t.primaryKey("id", .text)
            t.column("tank_id", .text).notNull().references("tank")
            t.column("catalogue_ref", .text)
            t.column("growth_state", .text)
            t.column("polyp_condition", .text)
            t.column("departure_record", .text)                     // JSON, NULL while present
            addSyncColumns(to: t)
        }

        try db.create(table: "coral_growth_history") { t in
            t.primaryKey("id", .text)
            t.column("coral_id", .text).notNull().references("coral_stock")
            t.column("growth", .real)                               // representative domain field
            t.column("data", .text)                                 // JSON: remaining domain fields
            t.column("recorded_at", .text)
            addSyncColumns(to: t)
        }

        try db.create(table: "coral_polyp_condition") { t in
            t.primaryKey("id", .text)
            t.column("coral_id", .text).notNull().references("coral_stock")
            t.column("condition_state", .text)                      // representative domain field
            t.column("data", .text)                                 // JSON: remaining domain fields
            t.column("recorded_at", .text)
            addSyncColumns(to: t)
        }
    }

    private static func createInvertebrateStock(in db: Database) throws {
        try db.create(table: "invertebrate_stock") { t in
            t.primaryKey("id", .text)
            t.column("tank_id", .text).notNull().references("tank")
            t.column("catalogue_ref", .text)
            t.column("ecological_role", .text)                      // JSON array (multi-value)
            t.column("departure_record", .text)                     // JSON, NULL while present
            addSyncColumns(to: t)
        }

        try db.create(table: "invertebrate_water_sensitivity") { t in
            t.primaryKey("id", .text)
            t.column("invertebrate_id", .text).notNull().references("invertebrate_stock")
            t.column("parameter_ref", .text)                        // → reference `parameter` (no FK: FR-009)
            t.column("min_value", .real)
            t.column("max_value", .real)
            t.column("unit_ref", .text)                             // → reference `unit` (no FK: FR-009)
            addSyncColumns(to: t)
        }
    }

    private static func createMeasurement(in db: Database) throws {
        try db.create(table: "measurement") { t in
            t.primaryKey("id", .text)
            t.column("tank_id", .text).notNull().references("tank")
            t.column("parameter_ref", .text).notNull()              // → reference `parameter`
            t.column("value", .real).notNull()                      // must be finite (FR-001)
            t.column("unit_ref", .text)                             // → reference `unit` (no FK: FR-009)
            t.column("measured_at", .text).notNull()                // required (FR-001)
            addSyncColumns(to: t)
        }

        // Highest-volume table — indexes dimensioned for the 50,000 rows/user ceiling:
        // chart queries (tank + parameter over time) and sync pulls by revision.
        try db.create(index: "measurement_tank_param_time", on: "measurement",
                      columns: ["tank_id", "parameter_ref", "measured_at"])
        try db.create(index: "measurement_revision", on: "measurement", columns: ["revision"])
    }

    private static func createAquariumEvent(in db: Database) throws {
        try db.create(table: "aquarium_event") { t in
            t.primaryKey("id", .text)
            t.column("tank_id", .text).notNull().references("tank")
            t.column("event_type", .text)
            t.column("description", .text)
            t.column("occurred_at", .text)
            addSyncColumns(to: t)
        }
    }

    private static func createDosing(in db: Database) throws {
        try db.create(table: "dosing") { t in
            t.primaryKey("id", .text)
            t.column("tank_id", .text).notNull().references("tank")
            t.column("product", .text)
            t.column("amount", .real)
            t.column("unit", .text)
            t.column("dosed_at", .text)
            t.column("interval_mode", .text)                        // manual / automatic
            t.column("interval_days", .integer)
            addSyncColumns(to: t)
        }
    }

    private static func createMaintenance(in db: Database) throws {
        try db.create(table: "maintenance") { t in
            t.primaryKey("id", .text)
            t.column("tank_id", .text).notNull().references("tank")
            t.column("type", .text)                                 // water change / activated carbon / …
            t.column("occurred_at", .text)
            t.column("details", .text)                              // JSON: fields per maintenance kind
            addSyncColumns(to: t)
        }
    }

    private static func createPlagueRecord(in db: Database) throws {
        try db.create(table: "plague_record") { t in
            t.primaryKey("id", .text)
            t.column("tank_id", .text).notNull().references("tank")
            t.column("plague_type", .text).notNull()
            t.column("status", .text)
            t.column("observed_at", .text)
            addSyncColumns(to: t)
        }

        try db.create(table: "treatment") { t in
            t.primaryKey("id", .text)
            t.column("plague_id", .text).notNull().references("plague_record")
            t.column("remedy", .text)
            t.column("applied_at", .text)
            addSyncColumns(to: t)
        }
    }

    // MARK: - Sync column set (R5)

    /// The standard sync column set for every synchronized domain table.
    private static func addSyncColumns(to t: TableDefinition) {
        t.column("revision", .integer).notNull().defaults(to: 0)    // per-entity monotonic counter
        t.column("deleted", .integer).notNull().defaults(to: 0)     // tombstone flag
        t.column("local_updated_at", .text)                         // informational only (R5)
    }
}
