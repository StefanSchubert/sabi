import Foundation
import GRDB

/// Repository for water measurements (US1, FR-001).
struct MeasurementRepository: Sendable {

    let db: AppDatabase

    var outbox: OutboxWriter { OutboxWriter(db: db) }

    // MARK: - Writes

    /// Creates a measurement in `tankId` and enqueues its outbox record.
    func create(tankId: String, _ input: MeasurementInput) throws -> Measurement {
        try input.validate()
        let id = UuidV7.new()
        try outbox.apply(op: .create) { db in
            try db.execute(sql: """
                INSERT INTO measurement (id, tank_id, parameter_ref, value, unit_ref, measured_at,
                                         revision, deleted, local_updated_at)
                VALUES (?, ?, ?, ?, ?, ?, 1, 0, ?)
                """, arguments: [id, tankId, input.parameterRef, input.value, input.unitRef,
                                 input.measuredAt, ISO8601Timestamp.now()])
            return OutboxWriter.Change(entityType: "measurement", entityId: id, baseRevision: 0, localRevision: 1)
        }
        return try fetch(id: id)!
    }

    /// Updates a measurement (revision +1) and enqueues the change.
    func update(id: String, _ input: MeasurementInput) throws -> Measurement {
        try input.validate()
        try outbox.apply(op: .update) { db in
            guard let revision = try Int64.fetchOne(db, sql: "SELECT revision FROM measurement WHERE id = ? AND deleted = 0",
                                                  arguments: [id]) else {
                throw LocalStoreError.recordNotFound("measurement")
            }
            try db.execute(sql: """
                UPDATE measurement SET parameter_ref = ?, value = ?, unit_ref = ?, measured_at = ?,
                                       revision = ?, local_updated_at = ?
                WHERE id = ?
                """, arguments: [input.parameterRef, input.value, input.unitRef, input.measuredAt,
                                 revision + 1, ISO8601Timestamp.now(), id])
            return OutboxWriter.Change(entityType: "measurement", entityId: id,
                                       baseRevision: revision, localRevision: revision + 1)
        }
        return try fetch(id: id)!
    }

    /// Soft-tombstones a measurement and enqueues the delete.
    func delete(id: String) throws {
        try outbox.apply(op: .delete) { db in
            guard let revision = try Int64.fetchOne(db, sql: "SELECT revision FROM measurement WHERE id = ? AND deleted = 0",
                                                  arguments: [id]) else {
                throw LocalStoreError.recordNotFound("measurement")
            }
            try db.execute(sql: "UPDATE measurement SET deleted = 1, revision = ?, local_updated_at = ? WHERE id = ?",
                           arguments: [revision + 1, ISO8601Timestamp.now(), id])
            return OutboxWriter.Change(entityType: "measurement", entityId: id,
                                       baseRevision: revision, localRevision: revision + 1)
        }
    }

    // MARK: - Reads (tombstones filtered, chronological)

    /// Measurements of a tank in chronological order (oldest first).
    func fetchAll(tankId: String) throws -> [Measurement] {
        try RepoSupport.fetchList(db, table: "measurement", whereClause: "tank_id = ?",
                                  args: [tankId], order: "measured_at, id")
    }

    func fetch(id: String) throws -> Measurement? {
        try RepoSupport.fetchOne(db, table: "measurement", id: id)
    }
}
