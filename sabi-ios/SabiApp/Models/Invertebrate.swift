import Foundation
import GRDB

/// An invertebrate in a tank (data-model.md §1.2).
/// `ecological_role` is a JSON array (multi-value); `catalogue_ref` is not an FK (FR-009).
struct Invertebrate: Identifiable, Sendable {
    let id: String
    var tankId: String
    var catalogueRef: String?
    var ecologicalRole: String?   // JSON array of role strings
    var departureRecord: String?  // JSON, NULL while present
    var revision: Int64
    var deleted: Int64
    var localUpdatedAt: String?

    init(row: Row) {
        id = row["id"] as String
        tankId = row["tank_id"] as String
        catalogueRef = row["catalogue_ref"] as String?
        ecologicalRole = row["ecological_role"] as String?
        departureRecord = row["departure_record"] as String?
        revision = (row["revision"] as Int64?) ?? 0
        deleted = (row["deleted"] as Int64?) ?? 0
        localUpdatedAt = row["local_updated_at"] as String?
    }

    /// The decoded ecological roles (empty when absent).
    var ecologicalRoles: [String] {
        LocalJSON.decodeStringArray(ecologicalRole)
    }

    static let databaseTableName = "invertebrate_stock"
}

/// Create/update input for an invertebrate. The departure date/note are packed
/// into the JSON `departure_record` column (NULL while present).
struct InvertebrateInput: Sendable {
    var catalogueRef: String?
    var ecologicalRole: [String]?
    var departureDate: String?
    var departureNote: String?

    init(
        catalogueRef: String? = nil,
        ecologicalRole: [String]? = nil,
        departureDate: String? = nil,
        departureNote: String? = nil
    ) {
        self.catalogueRef = catalogueRef
        self.ecologicalRole = ecologicalRole
        self.departureDate = departureDate
        self.departureNote = departureNote
    }

    /// JSON for `ecological_role`, or nil when empty.
    var ecologicalRoleJSON: String? {
        LocalJSON.encodeArray(ecologicalRole ?? [])
    }

    /// JSON for `departure_record`, or nil while present.
    var departureRecordJSON: String? {
        LocalJSON.encodeObject([
            "date": departureDate,
            "note": departureNote,
        ])
    }
}

/// A water-sensitivity range of an invertebrate (e.g. pH 8.0–8.4).
/// `parameter_ref` / `unit_ref` are logical references — no enforced FK (FR-009).
struct WaterSensitivity: Identifiable, Sendable {
    let id: String
    var invertebrateId: String
    var parameterRef: String?
    var minValue: Double?
    var maxValue: Double?
    var unitRef: String?
    var revision: Int64
    var deleted: Int64
    var localUpdatedAt: String?

    init(row: Row) {
        id = row["id"] as String
        invertebrateId = row["invertebrate_id"] as String
        parameterRef = row["parameter_ref"] as String?
        minValue = row["min_value"] as Double?
        maxValue = row["max_value"] as Double?
        unitRef = row["unit_ref"] as String?
        revision = (row["revision"] as Int64?) ?? 0
        deleted = (row["deleted"] as Int64?) ?? 0
        localUpdatedAt = row["local_updated_at"] as String?
    }

    static let databaseTableName = "invertebrate_water_sensitivity"
}
