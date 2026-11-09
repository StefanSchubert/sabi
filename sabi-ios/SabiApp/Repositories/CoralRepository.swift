import Foundation
import GRDB

/// Repository for coral stock, growth history and polyp condition (US1, FR-001).
struct CoralRepository: Sendable {

    let db: AppDatabase

    var outbox: OutboxWriter { OutboxWriter(db: db) }

    // MARK: - Stock writes

    /// Creates a coral in `tankId` and enqueues its outbox record atomically.
    func create(tankId: String, _ input: CoralInput) throws -> Coral {
        let id = UuidV7.new()
        try outbox.apply(op: .create) { db in
            try db.execute(sql: """
                INSERT INTO coral_stock (id, tank_id, catalogue_ref, growth_state, polyp_condition,
                                         departure_record, revision, deleted, local_updated_at)
                VALUES (?, ?, ?, ?, ?, ?, 1, 0, ?)
                """, arguments: [id, tankId, input.catalogueRef, input.growthState,
                                 input.polypCondition, input.departureRecordJSON, ISO8601Timestamp.now()])
            return OutboxWriter.Change(entityType: "coral_stock", entityId: id, baseRevision: 0, localRevision: 1)
        }
        return try fetch(id: id)!
    }

    /// Updates a coral (revision +1) and enqueues the change.
    func update(id: String, _ input: CoralInput) throws -> Coral {
        try outbox.apply(op: .update) { db in
            guard let revision = try Int64.fetchOne(db, sql: "SELECT revision FROM coral_stock WHERE id = ? AND deleted = 0",
                                                  arguments: [id]) else {
                throw LocalStoreError.recordNotFound("coral_stock")
            }
            try db.execute(sql: """
                UPDATE coral_stock SET catalogue_ref = ?, growth_state = ?, polyp_condition = ?, departure_record = ?,
                                       revision = ?, local_updated_at = ?
                WHERE id = ?
                """, arguments: [input.catalogueRef, input.growthState, input.polypCondition,
                                 input.departureRecordJSON, revision + 1, ISO8601Timestamp.now(), id])
            return OutboxWriter.Change(entityType: "coral_stock", entityId: id,
                                       baseRevision: revision, localRevision: revision + 1)
        }
        return try fetch(id: id)!
    }

    /// Deletes a coral and cascades to its growth + polyp history (US1 AS4).
    func delete(id: String) throws {
        try outbox.applyMany(op: .delete) { db in
            guard let _ = try Int64.fetchOne(db, sql: "SELECT 1 FROM coral_stock WHERE id = ? AND deleted = 0",
                                           arguments: [id]) else {
                throw LocalStoreError.recordNotFound("coral_stock")
            }
            let growthIds = try RepoSupport.ids(db, table: "coral_growth_history",
                                                whereClause: "coral_id = ? AND deleted = 0", args: [id])
            let polypIds = try RepoSupport.ids(db, table: "coral_polyp_condition",
                                               whereClause: "coral_id = ? AND deleted = 0", args: [id])
            var changes = [try RepoSupport.tombstone(db, table: "coral_stock", entityType: "coral_stock", id: id)]
            for growthId in growthIds {
                changes.append(try RepoSupport.tombstone(db, table: "coral_growth_history",
                                                         entityType: "coral_growth_history", id: growthId))
            }
            for polypId in polypIds {
                changes.append(try RepoSupport.tombstone(db, table: "coral_polyp_condition",
                                                         entityType: "coral_polyp_condition", id: polypId))
            }
            return changes
        }
    }

    // MARK: - Growth / polyp history (log-style entries, written immediately)

    /// Appends a growth-history entry and enqueues its outbox record.
    func addGrowth(coralId: String, growth: Double, recordedAt: String) throws -> CoralGrowthEntry {
        let id = UuidV7.new()
        try outbox.apply(op: .create) { db in
            try db.execute(sql: """
                INSERT INTO coral_growth_history (id, coral_id, growth, data, recorded_at,
                                                  revision, deleted, local_updated_at)
                VALUES (?, ?, ?, NULL, ?, 1, 0, ?)
                """, arguments: [id, coralId, growth, recordedAt, ISO8601Timestamp.now()])
            return OutboxWriter.Change(entityType: "coral_growth_history", entityId: id, baseRevision: 0, localRevision: 1)
        }
        return try fetchGrowth(id: id)!
    }

    /// Appends a polyp-condition entry and enqueues its outbox record.
    func addPolyp(coralId: String, conditionState: String, recordedAt: String) throws -> CoralPolypEntry {
        let id = UuidV7.new()
        try outbox.apply(op: .create) { db in
            try db.execute(sql: """
                INSERT INTO coral_polyp_condition (id, coral_id, condition_state, data, recorded_at,
                                                   revision, deleted, local_updated_at)
                VALUES (?, ?, ?, NULL, ?, 1, 0, ?)
                """, arguments: [id, coralId, conditionState, recordedAt, ISO8601Timestamp.now()])
            return OutboxWriter.Change(entityType: "coral_polyp_condition", entityId: id, baseRevision: 0, localRevision: 1)
        }
        return try fetchPolyp(id: id)!
    }

    // MARK: - Reads (tombstones filtered)

    func fetchAll(tankId: String) throws -> [Coral] {
        try RepoSupport.fetchList(db, table: "coral_stock", whereClause: "tank_id = ?", args: [tankId], order: "id")
    }

    func fetch(id: String) throws -> Coral? {
        try RepoSupport.fetchOne(db, table: "coral_stock", id: id)
    }

    func growthHistory(coralId: String) throws -> [CoralGrowthEntry] {
        try RepoSupport.fetchList(db, table: "coral_growth_history", whereClause: "coral_id = ?",
                                  args: [coralId], order: "recorded_at, id")
    }

    func polypHistory(coralId: String) throws -> [CoralPolypEntry] {
        try RepoSupport.fetchList(db, table: "coral_polyp_condition", whereClause: "coral_id = ?",
                                  args: [coralId], order: "recorded_at, id")
    }

    func fetchGrowth(id: String) throws -> CoralGrowthEntry? {
        try RepoSupport.fetchOne(db, table: "coral_growth_history", id: id)
    }

    func fetchPolyp(id: String) throws -> CoralPolypEntry? {
        try RepoSupport.fetchOne(db, table: "coral_polyp_condition", id: id)
    }
}
