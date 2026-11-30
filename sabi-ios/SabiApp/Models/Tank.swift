import Foundation
import GRDB

/// A tank / aquarium (data-model.md §1.2).
///
/// Soft-deleted via `deleted = 1` (tombstone); `revision` is the per-entity
/// monotonic sync counter (R5). Lists filter on `deleted = 0`.
struct Tank: Identifiable, Sendable, Equatable {
    let id: String
    var name: String
    var volume: Int64?
    var sizeUnit: String?
    var waterType: String?
    var ecosystemType: String?
    var inceptionDate: String?
    var active: Int64
    var revision: Int64
    var deleted: Int64
    var localUpdatedAt: String?

    init(row: Row) {
        id = row["id"] as String
        name = row["name"] as String
        volume = row["volume"] as Int64?
        sizeUnit = row["size_unit"] as String?
        waterType = row["water_type"] as String?
        ecosystemType = row["ecosystem_type"] as String?
        inceptionDate = row["inception_date"] as String?
        active = (row["active"] as Int64?) ?? 1
        revision = (row["revision"] as Int64?) ?? 0
        deleted = (row["deleted"] as Int64?) ?? 0
        localUpdatedAt = row["local_updated_at"] as String?
    }

    static let databaseTableName = "tank"
}

/// Create/update input for a tank. Carries the FR-001 validation rules.
struct TankInput: Sendable {
    var name: String
    var volume: Int64?
    var sizeUnit: String?
    var waterType: String?
    var ecosystemType: String?
    var inceptionDate: String?

    init(
        name: String,
        volume: Int64? = nil,
        sizeUnit: String? = nil,
        waterType: String? = nil,
        ecosystemType: String? = nil,
        inceptionDate: String? = nil
    ) {
        self.name = name
        self.volume = volume
        self.sizeUnit = sizeUnit
        self.waterType = waterType
        self.ecosystemType = ecosystemType
        self.inceptionDate = inceptionDate
    }

    /// Throws `.validationFailure` when a domain rule (FR-001) is violated.
    func validate() throws {
        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw LocalStoreError.validationFailure("tank: name required")
        }
        if let volume, volume < 0 {
            throw LocalStoreError.validationFailure("tank: volume must be >= 0")
        }
    }

    /// The stored name (whitespace-trimmed; the raw input is never persisted).
    var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
