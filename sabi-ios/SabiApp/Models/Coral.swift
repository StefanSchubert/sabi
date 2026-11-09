import Foundation
import GRDB

/// A coral in a tank (data-model.md §1.2). `catalogue_ref` is not an FK (FR-009).
struct Coral: Identifiable, Sendable {
    let id: String
    var tankId: String
    var catalogueRef: String?
    var growthState: String?
    var polypCondition: String?
    var departureRecord: String?   // JSON, NULL while present
    var revision: Int64
    var deleted: Int64
    var localUpdatedAt: String?

    init(row: Row) {
        id = row["id"] as String
        tankId = row["tank_id"] as String
        catalogueRef = row["catalogue_ref"] as String?
        growthState = row["growth_state"] as String?
        polypCondition = row["polyp_condition"] as String?
        departureRecord = row["departure_record"] as String?
        revision = (row["revision"] as Int64?) ?? 0
        deleted = (row["deleted"] as Int64?) ?? 0
        localUpdatedAt = row["local_updated_at"] as String?
    }

    static let databaseTableName = "coral_stock"
}

/// Create/update input for a coral. The departure date/note are packed into
/// the JSON `departure_record` column (NULL while the coral is present).
struct CoralInput: Sendable {
    var catalogueRef: String?
    var growthState: String?
    var polypCondition: String?
    var departureDate: String?
    var departureNote: String?

    init(
        catalogueRef: String? = nil,
        growthState: String? = nil,
        polypCondition: String? = nil,
        departureDate: String? = nil,
        departureNote: String? = nil
    ) {
        self.catalogueRef = catalogueRef
        self.growthState = growthState
        self.polypCondition = polypCondition
        self.departureDate = departureDate
        self.departureNote = departureNote
    }

    /// JSON for `departure_record`, or nil while the coral is present.
    var departureRecordJSON: String? {
        LocalJSON.encodeObject([
            "date": departureDate,
            "note": departureNote,
        ])
    }
}

/// One growth observation in the coral's growth history (log-style entry).
struct CoralGrowthEntry: Identifiable, Sendable {
    let id: String
    var coralId: String
    var growth: Double?
    var data: String?
    var recordedAt: String?
    var revision: Int64
    var deleted: Int64
    var localUpdatedAt: String?

    init(row: Row) {
        id = row["id"] as String
        coralId = row["coral_id"] as String
        growth = row["growth"] as Double?
        data = row["data"] as String?
        recordedAt = row["recorded_at"] as String?
        revision = (row["revision"] as Int64?) ?? 0
        deleted = (row["deleted"] as Int64?) ?? 0
        localUpdatedAt = row["local_updated_at"] as String?
    }

    static let databaseTableName = "coral_growth_history"
}

/// One polyp-condition observation (log-style entry).
struct CoralPolypEntry: Identifiable, Sendable {
    let id: String
    var coralId: String
    var conditionState: String?
    var data: String?
    var recordedAt: String?
    var revision: Int64
    var deleted: Int64
    var localUpdatedAt: String?

    init(row: Row) {
        id = row["id"] as String
        coralId = row["coral_id"] as String
        conditionState = row["condition_state"] as String?
        data = row["data"] as String?
        recordedAt = row["recorded_at"] as String?
        revision = (row["revision"] as Int64?) ?? 0
        deleted = (row["deleted"] as Int64?) ?? 0
        localUpdatedAt = row["local_updated_at"] as String?
    }

    static let databaseTableName = "coral_polyp_condition"
}
