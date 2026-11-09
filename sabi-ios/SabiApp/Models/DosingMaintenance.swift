import Foundation
import GRDB

/// A dosing of a product into a tank (data-model.md §1.2).
struct Dosing: Identifiable, Sendable {
    let id: String
    var tankId: String
    var product: String?
    var amount: Double?
    var unit: String?
    var dosedAt: String?
    var intervalMode: String?   // manual / automatic
    var intervalDays: Int64?
    var revision: Int64
    var deleted: Int64
    var localUpdatedAt: String?

    init(row: Row) {
        id = row["id"] as String
        tankId = row["tank_id"] as String
        product = row["product"] as String?
        amount = row["amount"] as Double?
        unit = row["unit"] as String?
        dosedAt = row["dosed_at"] as String?
        intervalMode = row["interval_mode"] as String?
        intervalDays = row["interval_days"] as Int64?
        revision = (row["revision"] as Int64?) ?? 0
        deleted = (row["deleted"] as Int64?) ?? 0
        localUpdatedAt = row["local_updated_at"] as String?
    }

    static let databaseTableName = "dosing"
}

/// Create/update input for a dosing.
struct DosingInput: Sendable {
    var product: String?
    var amount: Double?
    var unit: String?
    var dosedAt: String?
    var intervalMode: String?
    var intervalDays: Int64?

    init(
        product: String? = nil,
        amount: Double? = nil,
        unit: String? = nil,
        dosedAt: String? = nil,
        intervalMode: String? = nil,
        intervalDays: Int64? = nil
    ) {
        self.product = product
        self.amount = amount
        self.unit = unit
        self.dosedAt = dosedAt
        self.intervalMode = intervalMode
        self.intervalDays = intervalDays
    }

    /// Throws `.validationFailure` when a domain rule is violated.
    func validate() throws {
        if let amount, !amount.isFinite {
            throw LocalStoreError.validationFailure("dosing: amount must be finite")
        }
    }
}

/// A maintenance action on a tank (water change, …). The kind-specific fields
/// live in the JSON `details` column (data-model.md §1.2).
struct Maintenance: Identifiable, Sendable {
    let id: String
    var tankId: String
    var type: String?
    var occurredAt: String?
    var details: String?   // JSON: fields per maintenance kind
    var revision: Int64
    var deleted: Int64
    var localUpdatedAt: String?

    init(row: Row) {
        id = row["id"] as String
        tankId = row["tank_id"] as String
        type = row["type"] as String?
        occurredAt = row["occurred_at"] as String?
        details = row["details"] as String?
        revision = (row["revision"] as Int64?) ?? 0
        deleted = (row["deleted"] as Int64?) ?? 0
        localUpdatedAt = row["local_updated_at"] as String?
    }

    /// The free-text note stored in `details` (empty when absent).
    var note: String {
        LocalJSON.decodeObject(details)["note"] ?? ""
    }

    static let databaseTableName = "maintenance"
}

/// Create/update input for a maintenance action. The note is packed into the
/// JSON `details` column.
struct MaintenanceInput: Sendable {
    var type: String?
    var occurredAt: String?
    var note: String?

    init(
        type: String? = nil,
        occurredAt: String? = nil,
        note: String? = nil
    ) {
        self.type = type
        self.occurredAt = occurredAt
        self.note = note
    }

    /// JSON for `details`, or nil when there is no note.
    var detailsJSON: String? {
        LocalJSON.encodeObject(["note": note])
    }
}
