import Foundation
import GRDB

/// A fish in a tank (data-model.md §1.2). `catalogue_ref` is intentionally
/// **not** an FK — reference data may not be downloaded yet (FR-009).
struct Fish: Identifiable, Sendable {
    let id: String
    var tankId: String
    var catalogueRef: String?
    var role: String?
    var size: Int64?
    var sizeUnit: String?
    var inceptionDate: String?
    var departureRecord: String?   // JSON, NULL while present
    var revision: Int64
    var deleted: Int64
    var localUpdatedAt: String?

    init(row: Row) {
        id = row["id"] as String
        tankId = row["tank_id"] as String
        catalogueRef = row["catalogue_ref"] as String?
        role = row["role"] as String?
        size = row["size"] as Int64?
        sizeUnit = row["size_unit"] as String?
        inceptionDate = row["inception_date"] as String?
        departureRecord = row["departure_record"] as String?
        revision = (row["revision"] as Int64?) ?? 0
        deleted = (row["deleted"] as Int64?) ?? 0
        localUpdatedAt = row["local_updated_at"] as String?
    }

    static let databaseTableName = "fish_stock"
}

/// Create/update input for a fish. Carries the FR-001 validation rules.
struct FishInput: Sendable {
    var catalogueRef: String?
    var role: String?
    var size: Int64?
    var sizeUnit: String?
    var inceptionDate: String?

    init(
        catalogueRef: String? = nil,
        role: String? = nil,
        size: Int64? = nil,
        sizeUnit: String? = nil,
        inceptionDate: String? = nil
    ) {
        self.catalogueRef = catalogueRef
        self.role = role
        self.size = size
        self.sizeUnit = sizeUnit
        self.inceptionDate = inceptionDate
    }

    /// Throws `.validationFailure` when a domain rule (FR-001) is violated.
    func validate() throws {
        if let size, size < 0 {
            throw LocalStoreError.validationFailure("fish: size must be >= 0")
        }
    }
}

/// One size measurement in the fish's size history (log-style entry).
struct FishSizeEntry: Identifiable, Sendable {
    let id: String
    var fishId: String
    var size: Int64
    var measuredAt: String?
    var revision: Int64
    var deleted: Int64
    var localUpdatedAt: String?

    init(row: Row) {
        id = row["id"] as String
        fishId = row["fish_id"] as String
        size = (row["size"] as Int64?) ?? 0
        measuredAt = row["measured_at"] as String?
        revision = (row["revision"] as Int64?) ?? 0
        deleted = (row["deleted"] as Int64?) ?? 0
        localUpdatedAt = row["local_updated_at"] as String?
    }

    static let databaseTableName = "fish_size_history"
}
