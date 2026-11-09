import Foundation
import GRDB

/// Repository for aquarium events (US1, FR-001).
struct EventRepository: Sendable {

    let db: AppDatabase

    var outbox: OutboxWriter { OutboxWriter(db: db) }

    // MARK: - Writes

    /// Creates an event in `tankId` and enqueues its outbox record.
    func create(tankId: String, _ input: EventInput) throws -> AquariumEvent {
        let id = UuidV7.new()
        try outbox.apply(op: .create) { db in
            try db.execute(sql: """
                INSERT INTO aquarium_event (id, tank_id, event_type, description, occurred_at,
                                            revision, deleted, local_updated_at)
                VALUES (?, ?, ?, ?, ?, 1, 0, ?)
                """, arguments: [id, tankId, input.eventType, input.description, input.occurredAt,
                                 ISO8601Timestamp.now()])
            return OutboxWriter.Change(entityType: "aquarium_event", entityId: id, baseRevision: 0, localRevision: 1)
        }
        return try fetch(id: id)!
    }

    /// Updates an event (revision +1) and enqueues the change.
    func update(id: String, _ input: EventInput) throws -> AquariumEvent {
        try outbox.apply(op: .update) { db in
            guard let revision = try Int64.fetchOne(db, sql: "SELECT revision FROM aquarium_event WHERE id = ? AND deleted = 0",
                                                  arguments: [id]) else {
                throw LocalStoreError.recordNotFound("aquarium_event")
            }
            try db.execute(sql: """
                UPDATE aquarium_event SET event_type = ?, description = ?, occurred_at = ?,
                                          revision = ?, local_updated_at = ?
                WHERE id = ?
                """, arguments: [input.eventType, input.description, input.occurredAt,
                                 revision + 1, ISO8601Timestamp.now(), id])
            return OutboxWriter.Change(entityType: "aquarium_event", entityId: id,
                                       baseRevision: revision, localRevision: revision + 1)
        }
        return try fetch(id: id)!
    }

    /// Soft-tombstones an event and enqueues the delete.
    func delete(id: String) throws {
        try outbox.apply(op: .delete) { db in
            guard let revision = try Int64.fetchOne(db, sql: "SELECT revision FROM aquarium_event WHERE id = ? AND deleted = 0",
                                                  arguments: [id]) else {
                throw LocalStoreError.recordNotFound("aquarium_event")
            }
            try db.execute(sql: "UPDATE aquarium_event SET deleted = 1, revision = ?, local_updated_at = ? WHERE id = ?",
                           arguments: [revision + 1, ISO8601Timestamp.now(), id])
            return OutboxWriter.Change(entityType: "aquarium_event", entityId: id,
                                       baseRevision: revision, localRevision: revision + 1)
        }
    }

    // MARK: - Reads (tombstones filtered, chronological)

    func fetchAll(tankId: String) throws -> [AquariumEvent] {
        try RepoSupport.fetchList(db, table: "aquarium_event", whereClause: "tank_id = ?",
                                  args: [tankId], order: "occurred_at, id")
    }

    func fetch(id: String) throws -> AquariumEvent? {
        try RepoSupport.fetchOne(db, table: "aquarium_event", id: id)
    }
}
