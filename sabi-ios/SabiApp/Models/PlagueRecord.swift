import Foundation
import GRDB

/// A plague / disease record for a tank (data-model.md §1.2).
struct PlagueRecord: Identifiable, Sendable {
    let id: String
    var tankId: String
    var plagueType: String
    var status: String?
    var observedAt: String?
    var revision: Int64
    var deleted: Int64
    var localUpdatedAt: String?

    init(row: Row) {
        id = row["id"] as String
        tankId = row["tank_id"] as String
        plagueType = row["plague_type"] as String
        status = row["status"] as String?
        observedAt = row["observed_at"] as String?
        revision = (row["revision"] as Int64?) ?? 0
        deleted = (row["deleted"] as Int64?) ?? 0
        localUpdatedAt = row["local_updated_at"] as String?
    }

    static let databaseTableName = "plague_record"
}

/// Create/update input for a plague record. Carries the FR-001 validation rules.
struct PlagueInput: Sendable {
    var plagueType: String
    var status: String?
    var observedAt: String?

    init(
        plagueType: String,
        status: String? = nil,
        observedAt: String? = nil
    ) {
        self.plagueType = plagueType
        self.status = status
        self.observedAt = observedAt
    }

    /// Throws `.validationFailure` when a domain rule (FR-001) is violated.
    func validate() throws {
        if plagueType.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw LocalStoreError.validationFailure("plague: type required")
        }
    }

    /// The stored plague type (whitespace-trimmed).
    var trimmedType: String {
        plagueType.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// A treatment applied against a plague record (log-style entry).
struct Treatment: Identifiable, Sendable {
    let id: String
    var plagueId: String
    var remedy: String?
    var appliedAt: String?
    var revision: Int64
    var deleted: Int64
    var localUpdatedAt: String?

    init(row: Row) {
        id = row["id"] as String
        plagueId = row["plague_id"] as String
        remedy = row["remedy"] as String?
        appliedAt = row["applied_at"] as String?
        revision = (row["revision"] as Int64?) ?? 0
        deleted = (row["deleted"] as Int64?) ?? 0
        localUpdatedAt = row["local_updated_at"] as String?
    }

    static let databaseTableName = "treatment"
}
