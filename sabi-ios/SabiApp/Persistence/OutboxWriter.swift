import Foundation
import GRDB

/// Durable outbox writer (A1) — the atomicity guarantee of offline-first.
///
/// **Every local domain write and its `sync_outbox` row commit in one SQLite
/// transaction** (data-model.md §1.4, invariant 1; FR-003/FR-004). A failed
/// write leaves no partial state: if the domain change or the outbox insert
/// fails, the whole transaction rolls back.
///
/// The idempotency key is stable per *logical* change (FR-029): callers mint
/// one key per logical operation and pass the same key on every retry, so the
/// server can de-duplicate pushes. Omitting the key mints a fresh one.
struct OutboxWriter: Sendable {

    /// Logical operation recorded in the outbox (contract sync-api.md).
    enum Op: String, Sendable {
        case create, update, delete
    }

    /// The result of a domain write: what to enqueue in the outbox.
    struct Change: Sendable {
        let entityType: String      // e.g. "tank", "measurement"
        let entityId: String        // UUIDv7
        let baseRevision: Int64     // revision the change was based on (R5)
        let localRevision: Int64    // new revision after the change
    }

    /// One row in `sync_outbox` (data-model.md §1.4).
    struct OutboxRecord: FetchableRecord, PersistableRecord, Codable, Sendable {
        var id: String
        var idempotencyKey: String
        var entityType: String
        var entityId: String
        var op: String
        var baseRevision: Int64
        var localRevision: Int64
        var payloadRef: String?
        var status: String
        var attempts: Int
        var error: String?
        var createdAt: String
        var ackedAt: String?

        init(
            id: String,
            idempotencyKey: String,
            entityType: String,
            entityId: String,
            op: Op,
            baseRevision: Int64,
            localRevision: Int64,
            payloadRef: String? = nil,
            status: String = "pending",
            attempts: Int = 0,
            error: String? = nil,
            createdAt: String = ISO8601Timestamp.now(),
            ackedAt: String? = nil
        ) {
            self.id = id
            self.idempotencyKey = idempotencyKey
            self.entityType = entityType
            self.entityId = entityId
            self.op = op.rawValue
            self.baseRevision = baseRevision
            self.localRevision = localRevision
            self.payloadRef = payloadRef
            self.status = status
            self.attempts = attempts
            self.error = error
            self.createdAt = createdAt
            self.ackedAt = ackedAt
        }

        static let databaseTableName = "sync_outbox"

        /// GRDB maps CodingKey `stringValue` to column names — the table uses
        /// snake_case (data-model.md §1.4), so map explicitly.
        enum CodingKeys: String, CodingKey {
            case id
            case idempotencyKey = "idempotency_key"
            case entityType = "entity_type"
            case entityId = "entity_id"
            case op
            case baseRevision = "base_revision"
            case localRevision = "local_revision"
            case payloadRef = "payload_ref"
            case status
            case attempts
            case error
            case createdAt = "created_at"
            case ackedAt = "acked_at"
        }
    }

    private let db: AppDatabase

    init(db: AppDatabase) {
        self.db = db
    }

    /// Writes a domain change and enqueues its outbox record **in one transaction**.
    /// - Parameters:
    ///   - op: the logical operation.
    ///   - idempotencyKey: stable key for this logical change (FR-029). Pass the
    ///     same key on retries; omit to mint a fresh one.
    ///   - write: performs the domain write inside the transaction and returns
    ///     the change to enqueue. Throwing rolls back *everything*.
    func apply(
        op: Op,
        idempotencyKey: String? = nil,
        _ write: (Database) throws -> Change
    ) throws {
        try applyMany(op: op, idempotencyKey: idempotencyKey) { database in
            [try write(database)]
        }
    }

    /// Writes a domain change that touches **several entities** (cascade) and
    /// enqueues one outbox record per entity — still in ONE transaction.
    ///
    /// Idempotency keys (FR-029): the first change keeps the base key
    /// (`idempotencyKey`, or a freshly minted one); every further change gets
    /// the deterministic key `"<baseKey>/<entityType>/<entityId>"`, so a retry
    /// of the same logical operation produces the same key set.
    func applyMany(
        op: Op,
        idempotencyKey: String? = nil,
        _ write: (Database) throws -> [Change]
    ) throws {
        // Minted once per logical change — the caller reuses this key on retries.
        let baseKey = idempotencyKey ?? UuidV7.new()
        // Storage failures (read-only / exhausted disk) surface as the typed
        // error; the transaction rolls back, no partial state (AS7).
        try LocalStoreErrorMapper.map {
            try db.dbQueue.write { database in
                let changes = try write(database)
                for (index, change) in changes.enumerated() {
                    let key = index == 0
                        ? baseKey
                        : "\(baseKey)/\(change.entityType)/\(change.entityId)"
                    let record = OutboxRecord(
                        id: UuidV7.new(),
                        idempotencyKey: key,
                        entityType: change.entityType,
                        entityId: change.entityId,
                        op: op,
                        baseRevision: change.baseRevision,
                        localRevision: change.localRevision)
                    try record.insert(database)
                }
            }
        }
    }

    /// Number of outbox records awaiting a sync round.
    func pendingCount() throws -> Int {
        try db.dbQueue.read { database in
            try OutboxRecord.filter(Column("status") == "pending").fetchCount(database)
        }
    }

    /// Pending records in FIFO order (oldest first), capped at `limit`.
    /// Default 200 = one sync push batch (contract sync-api.md).
    func pendingRecords(limit: Int = 200) throws -> [OutboxRecord] {
        try db.dbQueue.read { database in
            try OutboxRecord
                .filter(Column("status") == "pending")
                .order([Column("created_at"), Column("id")])   // FIFO; UUIDv7 breaks timestamp ties
                .limit(limit)
                .fetchAll(database)
        }
    }
}
