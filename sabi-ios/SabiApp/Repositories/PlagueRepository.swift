import Foundation
import GRDB

/// Repository for plague records and treatments (US1, FR-001).
struct PlagueRepository: Sendable {

    let db: AppDatabase

    var outbox: OutboxWriter { OutboxWriter(db: db) }

    // MARK: - Plague writes

    /// Creates a plague record in `tankId` and enqueues its outbox record.
    func create(tankId: String, _ input: PlagueInput) throws -> PlagueRecord {
        try input.validate()
        let id = UuidV7.new()
        try outbox.apply(op: .create) { db in
            try db.execute(sql: """
                INSERT INTO plague_record (id, tank_id, plague_type, status, observed_at,
                                           revision, deleted, local_updated_at)
                VALUES (?, ?, ?, ?, ?, 1, 0, ?)
                """, arguments: [id, tankId, input.trimmedType, input.status, input.observedAt,
                                 ISO8601Timestamp.now()])
            return OutboxWriter.Change(entityType: "plague_record", entityId: id, baseRevision: 0, localRevision: 1)
        }
        return try fetch(id: id)!
    }

    /// Updates a plague record (revision +1) and enqueues the change.
    func update(id: String, _ input: PlagueInput) throws -> PlagueRecord {
        try input.validate()
        try outbox.apply(op: .update) { db in
            guard let revision = try Int64.fetchOne(db, sql: "SELECT revision FROM plague_record WHERE id = ? AND deleted = 0",
                                                  arguments: [id]) else {
                throw LocalStoreError.recordNotFound("plague_record")
            }
            try db.execute(sql: """
                UPDATE plague_record SET plague_type = ?, status = ?, observed_at = ?, revision = ?, local_updated_at = ?
                WHERE id = ?
                """, arguments: [input.trimmedType, input.status, input.observedAt, revision + 1,
                                 ISO8601Timestamp.now(), id])
            return OutboxWriter.Change(entityType: "plague_record", entityId: id,
                                       baseRevision: revision, localRevision: revision + 1)
        }
        return try fetch(id: id)!
    }

    /// Deletes a plague record and cascades to its treatments (US1 AS4).
    func delete(id: String) throws {
        try outbox.applyMany(op: .delete) { db in
            guard let _ = try Int64.fetchOne(db, sql: "SELECT 1 FROM plague_record WHERE id = ? AND deleted = 0",
                                           arguments: [id]) else {
                throw LocalStoreError.recordNotFound("plague_record")
            }
            let treatmentIds = try RepoSupport.ids(db, table: "treatment",
                                                   whereClause: "plague_id = ? AND deleted = 0", args: [id])
            var changes = [try RepoSupport.tombstone(db, table: "plague_record",
                                                     entityType: "plague_record", id: id)]
            for treatmentId in treatmentIds {
                changes.append(try RepoSupport.tombstone(db, table: "treatment",
                                                         entityType: "treatment", id: treatmentId))
            }
            return changes
        }
    }

    // MARK: - Treatments (log-style entries, written immediately)

    /// Appends a treatment to a plague record and enqueues its outbox record.
    func addTreatment(plagueId: String, remedy: String, appliedAt: String) throws -> Treatment {
        let id = UuidV7.new()
        try outbox.apply(op: .create) { db in
            try db.execute(sql: """
                INSERT INTO treatment (id, plague_id, remedy, applied_at, revision, deleted, local_updated_at)
                VALUES (?, ?, ?, ?, 1, 0, ?)
                """, arguments: [id, plagueId, remedy, appliedAt, ISO8601Timestamp.now()])
            return OutboxWriter.Change(entityType: "treatment", entityId: id, baseRevision: 0, localRevision: 1)
        }
        return try fetchTreatment(id: id)!
    }

    // MARK: - Reads (tombstones filtered, chronological)

    func fetchAll(tankId: String) throws -> [PlagueRecord] {
        try RepoSupport.fetchList(db, table: "plague_record", whereClause: "tank_id = ?",
                                  args: [tankId], order: "observed_at, id")
    }

    func fetch(id: String) throws -> PlagueRecord? {
        try RepoSupport.fetchOne(db, table: "plague_record", id: id)
    }

    func treatments(plagueId: String) throws -> [Treatment] {
        try RepoSupport.fetchList(db, table: "treatment", whereClause: "plague_id = ?",
                                  args: [plagueId], order: "applied_at, id")
    }

    func fetchTreatment(id: String) throws -> Treatment? {
        try RepoSupport.fetchOne(db, table: "treatment", id: id)
    }
}
