import Foundation
import GRDB

/// Repository for tanks (US1, FR-001).
struct TankRepository: Sendable {

    let db: AppDatabase

    var outbox: OutboxWriter { OutboxWriter(db: db) }

    // MARK: - Writes (each commits domain row + outbox record atomically, FR-003)

    /// Creates a tank (revision 0 → 1) and enqueues its outbox record.
    func create(_ input: TankInput) throws -> Tank {
        try input.validate()
        let id = UuidV7.new()
        try outbox.apply(op: .create) { db in
            try db.execute(sql: """
                INSERT INTO tank (id, name, volume, size_unit, water_type, ecosystem_type, inception_date,
                                  active, revision, deleted, local_updated_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, 1, 1, 0, ?)
                """, arguments: [id, input.trimmedName, input.volume, input.sizeUnit,
                                 input.waterType, input.ecosystemType, input.inceptionDate,
                                 ISO8601Timestamp.now()])
            return OutboxWriter.Change(entityType: "tank", entityId: id, baseRevision: 0, localRevision: 1)
        }
        return try fetch(id: id)!
    }

    /// Updates a tank (revision +1) and enqueues the change.
    func update(id: String, _ input: TankInput) throws -> Tank {
        try input.validate()
        try outbox.apply(op: .update) { db in
            guard let revision = try Int64.fetchOne(db, sql: "SELECT revision FROM tank WHERE id = ? AND deleted = 0",
                                                  arguments: [id]) else {
                throw LocalStoreError.recordNotFound("tank")
            }
            try db.execute(sql: """
                UPDATE tank SET name = ?, volume = ?, size_unit = ?, water_type = ?, ecosystem_type = ?,
                                inception_date = ?, revision = ?, local_updated_at = ?
                WHERE id = ?
                """, arguments: [input.trimmedName, input.volume, input.sizeUnit, input.waterType,
                                 input.ecosystemType, input.inceptionDate, revision + 1,
                                 ISO8601Timestamp.now(), id])
            return OutboxWriter.Change(entityType: "tank", entityId: id,
                                       baseRevision: revision, localRevision: revision + 1)
        }
        return try fetch(id: id)!
    }

    /// Deletes a tank and **all** of its children and grandchildren in ONE
    /// atomic transaction (US1 AS4): every affected row is soft-tombstoned
    /// (deleted = 1, revision +1) and one outbox record per affected entity is
    /// enqueued with op = delete.
    ///
    /// The cascade supersedes *pending* outbox records of the affected
    /// entities — the tombstones are the latest local truth for them.
    func delete(id: String) throws {
        try outbox.applyMany(op: .delete) { db in
            guard try Int64.fetchOne(db, sql: "SELECT 1 FROM tank WHERE id = ? AND deleted = 0",
                                   arguments: [id]) != nil else {
                throw LocalStoreError.recordNotFound("tank")
            }

            // Direct children (non-deleted only — already-tombstoned rows keep
            // their own outbox records).
            let fishIds = try RepoSupport.ids(db, table: "fish_stock", whereClause: "tank_id = ? AND deleted = 0", args: [id])
            let coralIds = try RepoSupport.ids(db, table: "coral_stock", whereClause: "tank_id = ? AND deleted = 0", args: [id])
            let invertebrateIds = try RepoSupport.ids(db, table: "invertebrate_stock", whereClause: "tank_id = ? AND deleted = 0", args: [id])
            let measurementIds = try RepoSupport.ids(db, table: "measurement", whereClause: "tank_id = ? AND deleted = 0", args: [id])
            let eventIds = try RepoSupport.ids(db, table: "aquarium_event", whereClause: "tank_id = ? AND deleted = 0", args: [id])
            let dosingIds = try RepoSupport.ids(db, table: "dosing", whereClause: "tank_id = ? AND deleted = 0", args: [id])
            let maintenanceIds = try RepoSupport.ids(db, table: "maintenance", whereClause: "tank_id = ? AND deleted = 0", args: [id])
            let plagueIds = try RepoSupport.ids(db, table: "plague_record", whereClause: "tank_id = ? AND deleted = 0", args: [id])

            // Grandchildren of the affected direct children.
            let sizeIds = fishIds.isEmpty ? [] : try RepoSupport.ids(db, table: "fish_size_history",
                whereClause: "fish_id IN (\(RepoSupport.inClause(fishIds))) AND deleted = 0", args: StatementArguments(fishIds))
            let growthIds = coralIds.isEmpty ? [] : try RepoSupport.ids(db, table: "coral_growth_history",
                whereClause: "coral_id IN (\(RepoSupport.inClause(coralIds))) AND deleted = 0", args: StatementArguments(coralIds))
            let polypIds = coralIds.isEmpty ? [] : try RepoSupport.ids(db, table: "coral_polyp_condition",
                whereClause: "coral_id IN (\(RepoSupport.inClause(coralIds))) AND deleted = 0", args: StatementArguments(coralIds))
            let sensitivityIds = invertebrateIds.isEmpty ? [] : try RepoSupport.ids(db, table: "invertebrate_water_sensitivity",
                whereClause: "invertebrate_id IN (\(RepoSupport.inClause(invertebrateIds))) AND deleted = 0", args: StatementArguments(invertebrateIds))
            let treatmentIds = plagueIds.isEmpty ? [] : try RepoSupport.ids(db, table: "treatment",
                whereClause: "plague_id IN (\(RepoSupport.inClause(plagueIds))) AND deleted = 0", args: StatementArguments(plagueIds))

            // Supersede pending outbox rows of every affected entity.
            let affected = [id] + fishIds + coralIds + invertebrateIds + measurementIds + eventIds
                + dosingIds + maintenanceIds + plagueIds + sizeIds + growthIds + polypIds
                + sensitivityIds + treatmentIds
            try RepoSupport.supersedePending(db, ids: affected)

            // Tombstone every affected row; one outbox change per entity.
            var changes: [OutboxWriter.Change] = []
            for (table, entityType, ids) in [
                ("tank", "tank", [id]),
                ("fish_stock", "fish_stock", fishIds),
                ("coral_stock", "coral_stock", coralIds),
                ("invertebrate_stock", "invertebrate_stock", invertebrateIds),
                ("measurement", "measurement", measurementIds),
                ("aquarium_event", "aquarium_event", eventIds),
                ("dosing", "dosing", dosingIds),
                ("maintenance", "maintenance", maintenanceIds),
                ("plague_record", "plague_record", plagueIds),
                ("fish_size_history", "fish_size_history", sizeIds),
                ("coral_growth_history", "coral_growth_history", growthIds),
                ("coral_polyp_condition", "coral_polyp_condition", polypIds),
                ("invertebrate_water_sensitivity", "invertebrate_water_sensitivity", sensitivityIds),
                ("treatment", "treatment", treatmentIds),
            ] {
                for entityId in ids {
                    changes.append(try RepoSupport.tombstone(db, table: table, entityType: entityType, id: entityId))
                }
            }
            return changes
        }
    }

    // MARK: - Reads (tombstones filtered)

    func fetchAll() throws -> [Tank] {
        try RepoSupport.fetchList(db, table: "tank", order: "id")
    }

    func fetch(id: String) throws -> Tank? {
        try RepoSupport.fetchOne(db, table: "tank", id: id)
    }
}
