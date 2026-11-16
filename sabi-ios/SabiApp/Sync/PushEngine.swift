import Foundation
import GRDB

/// The outcome of one push round (T056, FR-019/FR-029/FR-030 / SC-005).
/// Per-item results are already routed into local state (acked / conflict row /
/// failed) by the time this value is returned.
struct PushRoundResult: Sendable, Equatable {
    /// Items the server accepted — outbox entries moved to `acked` (C1 auto-merge).
    let accepted: Int
    /// Items that surfaced as conflicts C2/C3 — a `sync_conflict` row persists
    /// both versions for user resolution (FR-035/FR-036).
    let conflicts: Int
    /// Items the server rejected — outbox entries failed with `code: detail` (FR-038).
    let rejected: Int
    /// Items lost to a transport or validation failure — the batch was reverted
    /// to `pending` and retries in the next round with the SAME idempotency keys,
    /// so nothing is lost or duplicated (FR-029).
    let transportFailures: Int
}

/// Exponential backoff for the sync state machine (T059 schedules retries with
/// it): 1 s, 2 s, 4 s, … capped at 300 s. Pure function — unit-testable without
/// a clock (research R12: retries must not hammer the server).
enum PushBackoff {

    /// The delay before retry `attempt` (1-based): attempt 1 → 1 s, attempt 2 →
    /// 2 s, … capped at 300 s. Non-positive attempts behave like attempt 1.
    static func delay(forAttempt attempt: Int) -> TimeInterval {
        let exponent = max(0, attempt - 1)
        return min(pow(2.0, Double(exponent)), 300)
    }
}

/// Push engine (T056) — drains the durable outbox to the server.
///
/// One `pushPending` round:
/// 1. reclaims stale `sent` entries (crash after the mark-sent, before the
///    result arrived) — they retry with their stable idempotency keys (FR-029);
/// 2. takes the next FIFO batch (≤ `batchSize`, contract §8) of pending entries;
/// 3. builds the wire items: `delete` carries no payload (FR-027), create/update
///    carry the CURRENT domain row as its canonical camelCase document (FR-013);
///    a create/update whose row is gone fails the entry and stays out of the batch;
/// 4. marks the batch `sent` (attempts +1) and pushes it;
/// 5. a transport failure OR a malformed result list (count/key mismatch) reverts
///    the batch to `pending` and STOPS the round — remaining batches wait for the
///    next round, nothing is lost or duplicated;
/// 6. per-item results are routed to `ConflictHandler` (T057) and counted.
///
/// The engine is HTTP-free (`SyncPusher` seam) and stateless — the outbox IS the
/// state (A1). `Sendable`: the sync state machine may run it off the main actor.
struct PushEngine: Sendable {

    private let db: AppDatabase
    private let pusher: any SyncPusher
    private let batchSize: Int
    private let conflictHandler: ConflictHandler

    /// - Parameters:
    ///   - db: the local database (outbox + domain tables).
    ///   - pusher: the push endpoint (HTTP in production, scripted in tests).
    ///   - batchSize: maximum items per push batch (contract §8: ≤ 200).
    init(db: AppDatabase, pusher: any SyncPusher, batchSize: Int = 200) {
        self.db = db
        self.pusher = pusher
        self.batchSize = max(1, batchSize)
        self.conflictHandler = ConflictHandler(db: db)
    }

    /// Runs one push round, draining as many batches as possible until the outbox
    /// is empty or a transport failure stops the round. Per-item outcomes are
    /// counted in the result, never thrown; only local storage failures throw.
    func pushPending(deviceId: String) async throws -> PushRoundResult {
        var accepted = 0
        var conflicts = 0
        var rejected = 0
        var transportFailures = 0

        while true {
            let records = try nextBatch()
            guard !records.isEmpty else { break }

            // Build the wire items in batch order. A create/update whose domain
            // row is gone (or whose table does not exist) fails the entry and
            // stays out of the batch — defensive, never corrupts the round.
            var batch: [(record: OutboxWriter.OutboxRecord, item: SyncPushItem)] = []
            for record in records {
                if record.op == "delete" {
                    batch.append((record, Self.item(for: record, payload: nil)))
                } else if let payload = try currentDocument(of: record) {
                    batch.append((record, Self.item(for: record, payload: payload)))
                } else {
                    try markFailed(record, error: "domain row missing")
                }
            }
            guard !batch.isEmpty else { continue }

            // Mark the batch `sent` (attempts +1) before going over the wire.
            try markSent(batch.map(\.record))

            // Transport failure AND malformed result list are treated identically:
            // revert to `pending` (attempts kept), stop the round. The retry uses
            // the same idempotency keys, so the server de-duplicates (FR-029).
            // EXCEPT `.versionMismatch` (FR-032): no common protocol version is
            // TERMINAL — retrying can never help, so it propagates to the state
            // machine, which stops syncing and reports "app update required".
            let items = batch.map(\.item)
            let outcome: SyncPushOutcome
            do {
                outcome = try await pusher.push(deviceId: deviceId, items: items)
            } catch let error as SyncError where error == .versionMismatch {
                try revertToPending(batch.map(\.record))
                throw error
            } catch {
                try revertToPending(batch.map(\.record))
                transportFailures += items.count
                break
            }
            guard let results = Self.validatedResults(outcome, items: items) else {
                try revertToPending(batch.map(\.record))
                transportFailures += items.count
                break
            }

            // Route each per-item result into local state (acked / conflict row /
            // failed). `results` is in batch order (contract §3.4), so zip aligns.
            for (entry, result) in zip(batch, results) {
                try conflictHandler.handle(result, outbox: entry.record)
                switch result.status {
                case .accepted: accepted += 1
                case .conflict: conflicts += 1
                case .rejected: rejected += 1
                }
            }
        }

        return PushRoundResult(
            accepted: accepted, conflicts: conflicts, rejected: rejected,
            transportFailures: transportFailures)
    }

    // MARK: - Batch assembly

    /// The next FIFO batch of pushable entries (oldest first, UUIDv7 breaks
    /// timestamp ties). Reclaims stale `sent` rows first — a crash between the
    /// mark-sent and the result must not strand them (FR-029).
    private func nextBatch() throws -> [OutboxWriter.OutboxRecord] {
        try LocalStoreErrorMapper.map {
            try db.dbQueue.write { database in
                try database.execute(
                    sql: "UPDATE sync_outbox SET status = 'pending' WHERE status = 'sent'")
                return try OutboxWriter.OutboxRecord
                    .filter(Column("status") == "pending")
                    .order([Column("created_at"), Column("id")])
                    .limit(batchSize)
                    .fetchAll(database)
            }
        }
    }

    /// The current domain row as its canonical document (FR-013) — nil when the
    /// row or the table is absent.
    private func currentDocument(of record: OutboxWriter.OutboxRecord) throws -> Data? {
        try LocalStoreErrorMapper.map {
            try db.dbQueue.read { database in
                // Defensive: an unknown category has no local table (forward compatibility).
                guard try database.tableExists(record.entityType) else { return nil }
                guard let row = try Row.fetchOne(
                    database, sql: "SELECT * FROM \(record.entityType) WHERE id = ?",
                    arguments: [record.entityId]) else { return nil }
                return try DomainRowDocument.encode(table: record.entityType, row: row)
            }
        }
    }

    /// Maps an outbox record to its wire item (sync-protocol.md §3.3). The
    /// idempotency key is STABLE — every retry of this logical change re-sends
    /// it, which is what makes server-side de-duplication possible (FR-029).
    private static func item(
        for record: OutboxWriter.OutboxRecord, payload: Data?
    ) -> SyncPushItem {
        SyncPushItem(
            idempotencyKey: record.idempotencyKey,
            category: record.entityType,
            op: record.op,
            entityUuid: record.entityId,
            baseRevision: record.baseRevision,
            localRevision: record.localRevision,
            payload: payload)
    }

    /// A well-formed outcome has exactly one result per item, each addressed by
    /// an idempotency key of this batch. Anything else (short list, unknown keys)
    /// is treated as a transport failure — returns nil.
    private static func validatedResults(
        _ outcome: SyncPushOutcome, items: [SyncPushItem]
    ) -> [SyncPushResult]? {
        guard outcome.results.count == items.count else { return nil }
        let itemKeys = Set(items.map(\.idempotencyKey))
        guard outcome.results.allSatisfy({ itemKeys.contains($0.idempotencyKey) }) else {
            return nil
        }
        return outcome.results
    }

    // MARK: - Outbox transitions

    private func markSent(_ records: [OutboxWriter.OutboxRecord]) throws {
        try LocalStoreErrorMapper.map {
            try db.dbQueue.write { database in
                for record in records {
                    try database.execute(
                        sql: "UPDATE sync_outbox SET status = 'sent', attempts = attempts + 1 WHERE id = ?",
                        arguments: [record.id])
                }
            }
        }
    }

    /// Reverts a failed batch to `pending` — the attempts counter is kept, so
    /// the state machine can back off (T059) instead of hammering the server.
    private func revertToPending(_ records: [OutboxWriter.OutboxRecord]) throws {
        try LocalStoreErrorMapper.map {
            try db.dbQueue.write { database in
                for record in records {
                    try database.execute(
                        sql: "UPDATE sync_outbox SET status = 'pending' WHERE id = ?",
                        arguments: [record.id])
                }
            }
        }
    }

    private func markFailed(_ record: OutboxWriter.OutboxRecord, error: String) throws {
        try LocalStoreErrorMapper.map {
            try db.dbQueue.write { database in
                try database.execute(
                    sql: "UPDATE sync_outbox SET status = 'failed', error = ? WHERE id = ?",
                    arguments: [error, record.id])
            }
        }
    }
}
