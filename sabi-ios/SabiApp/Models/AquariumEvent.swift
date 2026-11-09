import Foundation
import GRDB

/// An aquarium event (observation, note, …) in a tank's timeline.
struct AquariumEvent: Identifiable, Sendable {
    let id: String
    var tankId: String
    var eventType: String?
    var description: String?
    var occurredAt: String?
    var revision: Int64
    var deleted: Int64
    var localUpdatedAt: String?

    init(row: Row) {
        id = row["id"] as String
        tankId = row["tank_id"] as String
        eventType = row["event_type"] as String?
        description = row["description"] as String?
        occurredAt = row["occurred_at"] as String?
        revision = (row["revision"] as Int64?) ?? 0
        deleted = (row["deleted"] as Int64?) ?? 0
        localUpdatedAt = row["local_updated_at"] as String?
    }

    static let databaseTableName = "aquarium_event"
}

/// Create/update input for an aquarium event.
struct EventInput: Sendable {
    var eventType: String?
    var description: String?
    var occurredAt: String?

    init(
        eventType: String? = nil,
        description: String? = nil,
        occurredAt: String? = nil
    ) {
        self.eventType = eventType
        self.description = description
        self.occurredAt = occurredAt
    }
}
