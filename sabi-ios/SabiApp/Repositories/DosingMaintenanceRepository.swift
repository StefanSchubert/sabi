import Foundation
import GRDB

/// Repository for dosing and maintenance entries (US1, FR-001).
struct DosingMaintenanceRepository: Sendable {

    let db: AppDatabase

    var outbox: OutboxWriter { OutboxWriter(db: db) }

    // MARK: - Dosing

    /// Creates a dosing entry in `tankId` and enqueues its outbox record.
    func createDosing(tankId: String, _ input: DosingInput) throws -> Dosing {
        try input.validate()
        let id = UuidV7.new()
        try outbox.apply(op: .create) { db in
            try db.execute(sql: """
                INSERT INTO dosing (id, tank_id, product, amount, unit, dosed_at, interval_mode, interval_days,
                                    revision, deleted, local_updated_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, 1, 0, ?)
                """, arguments: [id, tankId, input.product, input.amount, input.unit, input.dosedAt,
                                 input.intervalMode, input.intervalDays, ISO8601Timestamp.now()])
            return OutboxWriter.Change(entityType: "dosing", entityId: id, baseRevision: 0, localRevision: 1)
        }
        return try fetchDosing(id: id)!
    }

    /// Updates a dosing entry (revision +1) and enqueues the change.
    func updateDosing(id: String, _ input: DosingInput) throws -> Dosing {
        try input.validate()
        try outbox.apply(op: .update) { db in
            guard let revision = try Int64.fetchOne(db, sql: "SELECT revision FROM dosing WHERE id = ? AND deleted = 0",
                                                  arguments: [id]) else {
                throw LocalStoreError.recordNotFound("dosing")
            }
            try db.execute(sql: """
                UPDATE dosing SET product = ?, amount = ?, unit = ?, dosed_at = ?, interval_mode = ?, interval_days = ?,
                                  revision = ?, local_updated_at = ?
                WHERE id = ?
                """, arguments: [input.product, input.amount, input.unit, input.dosedAt,
                                 input.intervalMode, input.intervalDays, revision + 1,
                                 ISO8601Timestamp.now(), id])
            return OutboxWriter.Change(entityType: "dosing", entityId: id,
                                       baseRevision: revision, localRevision: revision + 1)
        }
        return try fetchDosing(id: id)!
    }

    /// Soft-tombstones a dosing entry and enqueues the delete.
    func deleteDosing(id: String) throws {
        try outbox.apply(op: .delete) { db in
            guard let revision = try Int64.fetchOne(db, sql: "SELECT revision FROM dosing WHERE id = ? AND deleted = 0",
                                                  arguments: [id]) else {
                throw LocalStoreError.recordNotFound("dosing")
            }
            try db.execute(sql: "UPDATE dosing SET deleted = 1, revision = ?, local_updated_at = ? WHERE id = ?",
                           arguments: [revision + 1, ISO8601Timestamp.now(), id])
            return OutboxWriter.Change(entityType: "dosing", entityId: id,
                                       baseRevision: revision, localRevision: revision + 1)
        }
    }

    // MARK: - Maintenance

    /// Creates a maintenance entry in `tankId` and enqueues its outbox record.
    func createMaintenance(tankId: String, _ input: MaintenanceInput) throws -> Maintenance {
        let id = UuidV7.new()
        try outbox.apply(op: .create) { db in
            try db.execute(sql: """
                INSERT INTO maintenance (id, tank_id, type, occurred_at, details,
                                         revision, deleted, local_updated_at)
                VALUES (?, ?, ?, ?, ?, 1, 0, ?)
                """, arguments: [id, tankId, input.type, input.occurredAt, input.detailsJSON,
                                 ISO8601Timestamp.now()])
            return OutboxWriter.Change(entityType: "maintenance", entityId: id, baseRevision: 0, localRevision: 1)
        }
        return try fetchMaintenance(id: id)!
    }

    /// Updates a maintenance entry (revision +1) and enqueues the change.
    func updateMaintenance(id: String, _ input: MaintenanceInput) throws -> Maintenance {
        try outbox.apply(op: .update) { db in
            guard let revision = try Int64.fetchOne(db, sql: "SELECT revision FROM maintenance WHERE id = ? AND deleted = 0",
                                                  arguments: [id]) else {
                throw LocalStoreError.recordNotFound("maintenance")
            }
            try db.execute(sql: """
                UPDATE maintenance SET type = ?, occurred_at = ?, details = ?, revision = ?, local_updated_at = ?
                WHERE id = ?
                """, arguments: [input.type, input.occurredAt, input.detailsJSON, revision + 1,
                                 ISO8601Timestamp.now(), id])
            return OutboxWriter.Change(entityType: "maintenance", entityId: id,
                                       baseRevision: revision, localRevision: revision + 1)
        }
        return try fetchMaintenance(id: id)!
    }

    /// Soft-tombstones a maintenance entry and enqueues the delete.
    func deleteMaintenance(id: String) throws {
        try outbox.apply(op: .delete) { db in
            guard let revision = try Int64.fetchOne(db, sql: "SELECT revision FROM maintenance WHERE id = ? AND deleted = 0",
                                                  arguments: [id]) else {
                throw LocalStoreError.recordNotFound("maintenance")
            }
            try db.execute(sql: "UPDATE maintenance SET deleted = 1, revision = ?, local_updated_at = ? WHERE id = ?",
                           arguments: [revision + 1, ISO8601Timestamp.now(), id])
            return OutboxWriter.Change(entityType: "maintenance", entityId: id,
                                       baseRevision: revision, localRevision: revision + 1)
        }
    }

    // MARK: - Reads (tombstones filtered, chronological)

    func fetchAllDosing(tankId: String) throws -> [Dosing] {
        try RepoSupport.fetchList(db, table: "dosing", whereClause: "tank_id = ?",
                                  args: [tankId], order: "dosed_at, id")
    }

    func fetchAllMaintenance(tankId: String) throws -> [Maintenance] {
        try RepoSupport.fetchList(db, table: "maintenance", whereClause: "tank_id = ?",
                                  args: [tankId], order: "occurred_at, id")
    }

    func fetchDosing(id: String) throws -> Dosing? {
        try RepoSupport.fetchOne(db, table: "dosing", id: id)
    }

    func fetchMaintenance(id: String) throws -> Maintenance? {
        try RepoSupport.fetchOne(db, table: "maintenance", id: id)
    }
}
