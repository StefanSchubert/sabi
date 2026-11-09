import Foundation
import GRDB

/// Repository for fish stock and size history (US1, FR-001).
struct FishRepository: Sendable {

    let db: AppDatabase

    var outbox: OutboxWriter { OutboxWriter(db: db) }

    // MARK: - Stock writes

    /// Creates a fish in `tankId` (the offline FK is enforced by SQLite) and
    /// enqueues its outbox record atomically.
    func create(tankId: String, _ input: FishInput) throws -> Fish {
        try input.validate()
        let id = UuidV7.new()
        try outbox.apply(op: .create) { db in
            try db.execute(sql: """
                INSERT INTO fish_stock (id, tank_id, catalogue_ref, role, size, size_unit, inception_date,
                                        departure_record, revision, deleted, local_updated_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, NULL, 1, 0, ?)
                """, arguments: [id, tankId, input.catalogueRef, input.role, input.size,
                                 input.sizeUnit, input.inceptionDate, ISO8601Timestamp.now()])
            return OutboxWriter.Change(entityType: "fish_stock", entityId: id, baseRevision: 0, localRevision: 1)
        }
        return try fetch(id: id)!
    }

    /// Updates a fish (revision +1) and enqueues the change.
    func update(id: String, _ input: FishInput) throws -> Fish {
        try input.validate()
        try outbox.apply(op: .update) { db in
            guard let revision = try Int64.fetchOne(db, sql: "SELECT revision FROM fish_stock WHERE id = ? AND deleted = 0",
                                                  arguments: [id]) else {
                throw LocalStoreError.recordNotFound("fish_stock")
            }
            try db.execute(sql: """
                UPDATE fish_stock SET catalogue_ref = ?, role = ?, size = ?, size_unit = ?, inception_date = ?,
                                      revision = ?, local_updated_at = ?
                WHERE id = ?
                """, arguments: [input.catalogueRef, input.role, input.size, input.sizeUnit,
                                 input.inceptionDate, revision + 1, ISO8601Timestamp.now(), id])
            return OutboxWriter.Change(entityType: "fish_stock", entityId: id,
                                       baseRevision: revision, localRevision: revision + 1)
        }
        return try fetch(id: id)!
    }

    /// Deletes a fish and cascades to its size history (US1 AS4) — one
    /// outbox delete record per affected entity, in ONE transaction.
    func delete(id: String) throws {
        try outbox.applyMany(op: .delete) { db in
            guard let _ = try Int64.fetchOne(db, sql: "SELECT 1 FROM fish_stock WHERE id = ? AND deleted = 0",
                                           arguments: [id]) else {
                throw LocalStoreError.recordNotFound("fish_stock")
            }
            let sizeIds = try RepoSupport.ids(db, table: "fish_size_history",
                                              whereClause: "fish_id = ? AND deleted = 0", args: [id])
            var changes = [try RepoSupport.tombstone(db, table: "fish_stock", entityType: "fish_stock", id: id)]
            for sizeId in sizeIds {
                changes.append(try RepoSupport.tombstone(db, table: "fish_size_history",
                                                         entityType: "fish_size_history", id: sizeId))
            }
            return changes
        }
    }

    // MARK: - Size history (log-style entries, written immediately)

    /// Appends a size-history entry and enqueues its outbox record.
    func addSize(fishId: String, size: Int64, measuredAt: String) throws -> FishSizeEntry {
        guard size >= 0 else {
            throw LocalStoreError.validationFailure("fish: size must be >= 0")
        }
        let id = UuidV7.new()
        try outbox.apply(op: .create) { db in
            try db.execute(sql: """
                INSERT INTO fish_size_history (id, fish_id, size, measured_at, revision, deleted, local_updated_at)
                VALUES (?, ?, ?, ?, 1, 0, ?)
                """, arguments: [id, fishId, size, measuredAt, ISO8601Timestamp.now()])
            return OutboxWriter.Change(entityType: "fish_size_history", entityId: id, baseRevision: 0, localRevision: 1)
        }
        return try fetchSize(id: id)!
    }

    // MARK: - Reads (tombstones filtered)

    func fetchAll(tankId: String) throws -> [Fish] {
        try RepoSupport.fetchList(db, table: "fish_stock", whereClause: "tank_id = ?", args: [tankId], order: "id")
    }

    func fetch(id: String) throws -> Fish? {
        try RepoSupport.fetchOne(db, table: "fish_stock", id: id)
    }

    func sizeHistory(fishId: String) throws -> [FishSizeEntry] {
        try RepoSupport.fetchList(db, table: "fish_size_history", whereClause: "fish_id = ?",
                                  args: [fishId], order: "measured_at, id")
    }

    func fetchSize(id: String) throws -> FishSizeEntry? {
        try RepoSupport.fetchOne(db, table: "fish_size_history", id: id)
    }
}
