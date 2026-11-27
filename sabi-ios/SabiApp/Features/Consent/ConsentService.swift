import Foundation
import GRDB

/// The consent scopes (data-model.md §1.1 `consent_record.scope`).
enum ConsentScope: String, Sendable {
    /// Contribution to the Sabi Open Science project (FR-053) — a separate,
    /// explicit opt-in that is never conflated with registration or sync.
    case openScience = "open_science"
}

/// Consent workflow errors (FR-052/FR-053). Thrown by the service itself —
/// NOT through `LocalStoreErrorMapper` — so callers can distinguish a
/// rejected consent (policy) from a storage failure.
enum ConsentError: LocalizedError, Equatable {
    /// Granting consent in local-only mode (S0): no linked account, so there
    /// is nothing to contribute (AS1: local-only requests no consent).
    case notLinked

    var errorDescription: String? {
        switch self {
        case .notLinked:
            return "Open-science consent requires a linked account"
        }
    }
}

/// One row in `consent_record` (data-model.md §1.1) — a consent grant for one
/// scope. `revoked_at` NULL = active (FR-052/FR-053); a revocation is an
/// UPDATE, never a delete — the grant history stays auditable.
struct ConsentRecord: FetchableRecord, PersistableRecord, Codable, Sendable {
    var id: String
    var scope: String
    var grantedAt: String
    var revokedAt: String?
    var metadata: String?

    static let databaseTableName = "consent_record"

    /// The wire category (FR-013: wire category = local table name) — the
    /// push engine drains these rows like any other domain change, and the
    /// server upserts them into `sync_consent` (data-model.md §1.1).
    static let entityType = "consent_record"

    init(
        id: String,
        scope: String,
        grantedAt: String,
        revokedAt: String? = nil,
        metadata: String? = nil
    ) {
        self.id = id
        self.scope = scope
        self.grantedAt = grantedAt
        self.revokedAt = revokedAt
        self.metadata = metadata
    }

    /// GRDB maps CodingKeys to column names — the table uses snake_case
    /// (data-model.md §1.1), so map explicitly (same pattern as OutboxRecord).
    enum CodingKeys: String, CodingKey {
        case id, scope, metadata
        case grantedAt = "granted_at"
        case revokedAt = "revoked_at"
    }

    /// The active (unrevoked) record for a scope — the most recent grant wins.
    static func fetchActive(in database: Database, scope: String) throws -> ConsentRecord? {
        try fetchOne(database, sql: """
            SELECT * FROM consent_record
            WHERE scope = ? AND revoked_at IS NULL
            ORDER BY granted_at DESC, id DESC
            LIMIT 1
            """, arguments: [scope])
    }

    /// All records for a scope, most recent first (grant history).
    static func fetchAll(in database: Database, scope: String) throws -> [ConsentRecord] {
        try fetchAll(database, sql: """
            SELECT * FROM consent_record
            WHERE scope = ?
            ORDER BY granted_at DESC, id DESC
            """, arguments: [scope])
    }
}

/// Open-science consent (US7, T080) — the explicit, revocable opt-in to
/// contribute aquarium data to the Sabi Open Science project (FR-053).
///
/// **Semantics** (three strictly separated states, FR-052):
/// - `grant` requires a linked account (privacy tier S1 or S2) — in local-only
///   mode (S0) it throws `ConsentError.notLinked`; the app never prompts for
///   consent there (AS1). Granting is idempotent: an active consent is
///   returned unchanged, no second row, no second outbox record.
/// - `revoke` sets `revoked_at` on the active record (immediate local effect,
///   AS4) and is a no-op without an active consent.
/// - Both writes commit in ONE transaction with the privacy-tier change
///   (S1 → S2 / S2 → S1, T083) and enqueue their `sync_outbox` record — the
///   consent reaches the server's `sync_consent` via the normal push path
///   (data-model.md §1.1), durably, even if the app dies before the next sync.
/// - Sync itself NEVER requires or implies a consent (FR-052/AS2): the push
///   engine drains whatever is in the outbox, independent of the tier.
struct ConsentService: Sendable {

    /// What a grant covers — the full synced dataset (plain-language text
    /// lives in the UI, FR-054); the JSON is the machine-readable record.
    static let metadataPayload = #"{"schemaVersion":1,"dataCategories":"all"}"#

    private let db: AppDatabase

    init(db: AppDatabase) {
        self.db = db
    }

    /// Grants the consent for `scope` (idempotent). Throws
    /// `ConsentError.notLinked` in local-only mode (S0). Returns the active
    /// record — a pre-existing one when it was already granted.
    @discardableResult
    func grant(scope: ConsentScope = .openScience) throws -> ConsentRecord {
        let deviceId = try DeviceIdentity.deviceId(in: db)
        // Policy guard BEFORE the write (typed error, not a storage failure):
        // local-only mode never requests or accepts open-science consent.
        let state = try PrivacyStateManager.current(deviceId: deviceId, in: db)
        guard state == .s1 || state == .s2 else { throw ConsentError.notLinked }
        // Idempotent: an active consent is returned unchanged (no second row,
        // no second outbox record).
        if let existing = try activeConsent(for: scope) { return existing }

        let record = ConsentRecord(
            id: UuidV7.new(),
            scope: scope.rawValue,
            grantedAt: ISO8601Timestamp.now(),
            revokedAt: nil,
            metadata: Self.metadataPayload)
        try OutboxWriter(db: db).apply(op: .create) { database in
            try record.insert(database)
            // S1 → S2 atomically with the consent row (T083).
            try PrivacyStateManager.setInTransaction(database, deviceId: deviceId, to: .s2)
            return OutboxWriter.Change(
                entityType: ConsentRecord.entityType, entityId: record.id,
                baseRevision: 0, localRevision: 1)
        }
        return record
    }

    /// Revokes the active consent for `scope` (idempotent no-op without one).
    /// The revocation takes effect immediately locally and is enqueued as an
    /// `update` for the same entity — the server upserts `sync_consent`.
    @discardableResult
    func revoke(scope: ConsentScope = .openScience) throws -> ConsentRecord? {
        guard let active = try activeConsent(for: scope) else { return nil }
        let deviceId = try DeviceIdentity.deviceId(in: db)
        let revokedAt = ISO8601Timestamp.now()
        try OutboxWriter(db: db).apply(op: .update) { database in
            try database.execute(
                sql: "UPDATE consent_record SET revoked_at = ? WHERE id = ?",
                arguments: [revokedAt, active.id])
            // S2 → S1 atomically with the revocation (T083).
            try PrivacyStateManager.setInTransaction(database, deviceId: deviceId, to: .s1)
            return OutboxWriter.Change(
                entityType: ConsentRecord.entityType, entityId: active.id,
                baseRevision: 1, localRevision: 2)
        }
        var updated = active
        updated.revokedAt = revokedAt
        return updated
    }

    /// Unlink hook (T083): revokes the active open-science consent when the
    /// account is unlinked (S* → S0). A re-link must start WITHOUT an implicit
    /// contribution — the user grants again explicitly (FR-053). No-op without
    /// an active consent. Local domain data is never touched (FR-048).
    static func revokeActiveOnUnlink(in db: AppDatabase) throws {
        _ = try ConsentService(db: db).revoke()
    }

    /// The active (unrevoked) consent for `scope`, if any.
    func activeConsent(for scope: ConsentScope = .openScience) throws -> ConsentRecord? {
        try LocalStoreErrorMapper.map {
            try db.dbQueue.read { database in
                try ConsentRecord.fetchActive(in: database, scope: scope.rawValue)
            }
        }
    }

    /// All consent records for `scope`, most recent first (grant history).
    func records(for scope: ConsentScope = .openScience) throws -> [ConsentRecord] {
        try LocalStoreErrorMapper.map {
            try db.dbQueue.read { database in
                try ConsentRecord.fetchAll(in: database, scope: scope.rawValue)
            }
        }
    }
}
