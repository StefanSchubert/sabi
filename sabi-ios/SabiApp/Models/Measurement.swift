import Foundation
import GRDB

/// A water measurement of a tank (data-model.md §1.2).
/// `parameter_ref` / `unit_ref` are logical references — no enforced FK (FR-009).
struct Measurement: Identifiable, Sendable {
    let id: String
    var tankId: String
    var parameterRef: String
    var value: Double
    var unitRef: String?
    var measuredAt: String
    var revision: Int64
    var deleted: Int64
    var localUpdatedAt: String?

    init(row: Row) {
        id = row["id"] as String
        tankId = row["tank_id"] as String
        parameterRef = row["parameter_ref"] as String
        value = (row["value"] as Double?) ?? 0
        unitRef = row["unit_ref"] as String?
        measuredAt = row["measured_at"] as String
        revision = (row["revision"] as Int64?) ?? 0
        deleted = (row["deleted"] as Int64?) ?? 0
        localUpdatedAt = row["local_updated_at"] as String?
    }

    static let databaseTableName = "measurement"
}

/// Create/update input for a measurement. Carries the FR-001 validation rules.
struct MeasurementInput: Sendable {
    var parameterRef: String
    var value: Double
    var unitRef: String?
    var measuredAt: String

    init(
        parameterRef: String,
        value: Double,
        unitRef: String? = nil,
        measuredAt: String
    ) {
        self.parameterRef = parameterRef
        self.value = value
        self.unitRef = unitRef
        self.measuredAt = measuredAt
    }

    /// Throws `.validationFailure` when a domain rule (FR-001) is violated.
    func validate() throws {
        guard value.isFinite else {
            throw LocalStoreError.validationFailure("measurement: value must be finite")
        }
    }
}
