import Foundation
import GRDB

/// Repository for invertebrate stock and water sensitivity (US1, FR-001).
struct InvertebrateRepository: Sendable {

    let db: AppDatabase

    var outbox: OutboxWriter { OutboxWriter(db: db) }

    // MARK: - Stock writes

    /// Creates an invertebrate in `tankId` and enqueues its outbox record.
    func create(tankId: String, _ input: InvertebrateInput) throws -> Invertebrate {
        let id = UuidV7.new()
        try outbox.apply(op: .create) { db in
            try db.execute(sql: """
                INSERT INTO invertebrate_stock (id, tank_id, catalogue_ref, ecological_role, departure_record,
                                                revision, deleted, local_updated_at)
                VALUES (?, ?, ?, ?, ?, 1, 0, ?)
                """, arguments: [id, tankId, input.catalogueRef, input.ecologicalRoleJSON,
                                 input.departureRecordJSON, ISO8601Timestamp.now()])
            return OutboxWriter.Change(entityType: "invertebrate_stock", entityId: id, baseRevision: 0, localRevision: 1)
        }
        return try fetch(id: id)!
    }

    /// Updates an invertebrate (revision +1) and enqueues the change.
    func update(id: String, _ input: InvertebrateInput) throws -> Invertebrate {
        try outbox.apply(op: .update) { db in
            guard let revision = try Int64.fetchOne(db, sql: "SELECT revision FROM invertebrate_stock WHERE id = ? AND deleted = 0",
                                                  arguments: [id]) else {
                throw LocalStoreError.recordNotFound("invertebrate_stock")
            }
            try db.execute(sql: """
                UPDATE invertebrate_stock SET catalogue_ref = ?, ecological_role = ?, departure_record = ?,
                                               revision = ?, local_updated_at = ?
                WHERE id = ?
                """, arguments: [input.catalogueRef, input.ecologicalRoleJSON, input.departureRecordJSON,
                                 revision + 1, ISO8601Timestamp.now(), id])
            return OutboxWriter.Change(entityType: "invertebrate_stock", entityId: id,
                                       baseRevision: revision, localRevision: revision + 1)
        }
        return try fetch(id: id)!
    }

    /// Deletes an invertebrate and cascades to its water sensitivity (US1 AS4).
    func delete(id: String) throws {
        try outbox.applyMany(op: .delete) { db in
            guard let _ = try Int64.fetchOne(db, sql: "SELECT 1 FROM invertebrate_stock WHERE id = ? AND deleted = 0",
                                           arguments: [id]) else {
                throw LocalStoreError.recordNotFound("invertebrate_stock")
            }
            let sensitivityIds = try RepoSupport.ids(db, table: "invertebrate_water_sensitivity",
                                                     whereClause: "invertebrate_id = ? AND deleted = 0", args: [id])
            var changes = [try RepoSupport.tombstone(db, table: "invertebrate_stock",
                                                     entityType: "invertebrate_stock", id: id)]
            for sensitivityId in sensitivityIds {
                changes.append(try RepoSupport.tombstone(db, table: "invertebrate_water_sensitivity",
                                                         entityType: "invertebrate_water_sensitivity", id: sensitivityId))
            }
            return changes
        }
    }

    // MARK: - Water sensitivity (log-style entries, written immediately)

    /// Appends a water-sensitivity range and enqueues its outbox record.
    func addSensitivity(invertebrateId: String, parameterRef: String,
                        minValue: Double, maxValue: Double, unitRef: String?) throws -> WaterSensitivity {
        let id = UuidV7.new()
        try outbox.apply(op: .create) { db in
            try db.execute(sql: """
                INSERT INTO invertebrate_water_sensitivity (id, invertebrate_id, parameter_ref, min_value, max_value,
                                                            unit_ref, revision, deleted, local_updated_at)
                VALUES (?, ?, ?, ?, ?, ?, 1, 0, ?)
                """, arguments: [id, invertebrateId, parameterRef, minValue, maxValue, unitRef,
                                 ISO8601Timestamp.now()])
            return OutboxWriter.Change(entityType: "invertebrate_water_sensitivity", entityId: id,
                                       baseRevision: 0, localRevision: 1)
        }
        return try fetchSensitivity(id: id)!
    }

    // MARK: - Reads (tombstones filtered)

    func fetchAll(tankId: String) throws -> [Invertebrate] {
        try RepoSupport.fetchList(db, table: "invertebrate_stock", whereClause: "tank_id = ?", args: [tankId], order: "id")
    }

    func fetch(id: String) throws -> Invertebrate? {
        try RepoSupport.fetchOne(db, table: "invertebrate_stock", id: id)
    }

    func sensitivities(invertebrateId: String) throws -> [WaterSensitivity] {
        try RepoSupport.fetchList(db, table: "invertebrate_water_sensitivity", whereClause: "invertebrate_id = ?",
                                  args: [invertebrateId], order: "id")
    }

    func fetchSensitivity(id: String) throws -> WaterSensitivity? {
        try RepoSupport.fetchOne(db, table: "invertebrate_water_sensitivity", id: id)
    }
}
