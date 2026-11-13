import XCTest
import GRDB
@testable import SabiApp

/// Unit tests for the push engine + idempotency (spec 008-native-ios-client, T051).
///
/// Pins the contract of `PushEngine` (T056) for FR-019/FR-029/FR-030 / SC-005:
/// - consumes the durable outbox in FIFO order, batches of ≤ 200 (500 pending → [200, 200, 100])
/// - every pushed item carries the outbox record's STABLE idempotency key (FR-029) —
///   re-sent batches after a transport failure use the SAME keys, so the server de-duplicates
/// - `op=delete` items carry no payload (FR-027); create/update payloads are the current
///   domain row as a camelCase JSON document (FR-013)
/// - transport failure mid-batch: the batch reverts to `pending`, `attempts` +1, the round
///   STOPS (remaining batches wait for the next round); nothing is lost or duplicated
/// - per-item results are routed to `ConflictHandler` (T057): accepted → acked,
///   conflict → `sync_conflict` + failed, rejected → failed with code:detail
/// - a short/malformed result list (fewer results than items) is treated as a transport
///   failure for the whole batch — never partial application
/// - entries stuck in `sent` (crash mid-push) are reclaimed to `pending` at round start
/// - `PushBackoff.delay(forAttempt:)` is a pure exponential 1s/2s/4s/… capped at 300s
///
/// Written FIRST: these tests fail until `PushEngine` + `SyncPusher` + `PushBackoff`
/// (T056) exist. Expected API:
/// ```swift
/// protocol SyncPusher: Sendable {
///     func push(deviceId: String, items: [SyncPushItem]) async throws -> SyncPushOutcome
/// }
///
/// struct PushRoundResult: Sendable, Equatable {
///     let accepted: Int          // acked entries (C1)
///     let conflicts: Int         // persisted C2/C3
///     let rejected: Int          // server rejections
///     let transportFailures: Int // entries reverted after a failed send
/// }
///
/// struct PushEngine {
///     init(db: AppDatabase, pusher: any SyncPusher, batchSize: Int = 200)
///     func pushPending(deviceId: String) async throws -> PushRoundResult
/// }
///
/// enum PushBackoff { static func delay(forAttempt attempt: Int) -> TimeInterval }
/// ```
final class IdempotencyTests: XCTestCase {

    private var db: AppDatabase!
    private var tempDir: URL!
    private var outbox: OutboxWriter!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sabi-idempotency-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        db = try AppDatabase(path: tempDir.appendingPathComponent("sabi.sqlite").path)
        outbox = OutboxWriter(db: db)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
        db = nil
        outbox = nil
        try super.tearDownWithError()
    }

    // MARK: - Fake data + scripted pusher

    private let tankA = "0192f3c1-7a2b-7000-8000-0000000000e1"

    /// Scripted `SyncPusher` — records every batch it receives; the handler decides
    /// the outcome (or throws to simulate a transport failure). `@unchecked Sendable`:
    /// all mutable state is guarded by the lock (scoped `withLock` — safe in async
    /// contexts, where bare `lock()`/`unlock()` are unavailable).
    final class ScriptedPusher: SyncPusher, @unchecked Sendable {
        private let handler: @Sendable (String, [SyncPushItem]) async throws -> SyncPushOutcome
        private let lock = NSLock()
        private var _received: [(deviceId: String, items: [SyncPushItem])] = []

        init(handler: @escaping @Sendable (String, [SyncPushItem]) async throws -> SyncPushOutcome) {
            self.handler = handler
        }

        var received: [(deviceId: String, items: [SyncPushItem])] {
            lock.withLock { _received }
        }

        func push(deviceId: String, items: [SyncPushItem]) async throws -> SyncPushOutcome {
            lock.withLock { _received.append((deviceId, items)) }
            return try await handler(deviceId, items)
        }
    }

    /// Thread-safe call counter for `@Sendable` pusher closures — a bare local
    /// `var` may not be mutated in concurrently-executing code under Swift 6.
    final class CallCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var _count = 0

        /// The 1-based number of this call.
        func increment() -> Int { lock.withLock { _count += 1; return _count } }

        var count: Int { lock.withLock { _count } }
    }

    /// All-accepted outcome for the given batch (results in batch order). Static:
    /// the `@Sendable` pusher closures must not capture the (non-Sendable) test case.
    private static func acceptedOutcome(for items: [SyncPushItem], seqBase: Int64 = 1) -> SyncPushOutcome {
        let results = items.enumerated().map { index, item in
            SyncPushResult(idempotencyKey: item.idempotencyKey, status: .accepted,
                           serverRevision: item.localRevision, seq: seqBase + Int64(index),
                           conflictClass: nil, conflictServerRevision: nil,
                           conflictServerPayload: nil, conflictServerTombstone: nil,
                           rejectionCode: nil, rejectionDetail: nil)
        }
        return SyncPushOutcome(results: results, cursor: seqBase + Int64(items.count) - 1)
    }

    private func insertTank(_ id: String, name: String, volume: Int = 250,
                            revision: Int64 = 1, deleted: Int64 = 0) throws {
        try db.dbQueue.write { database in
            try database.execute(
                sql: "INSERT INTO tank (id, name, volume, revision, deleted) VALUES (?, ?, ?, ?, ?)",
                arguments: [id, name, volume, revision, deleted])
        }
    }

    /// Enqueues a create for `tankA` through the PRODUCTION outbox path (domain row +
    /// outbox record in one transaction — A1).
    private func enqueueTankCreate(key: String) throws -> OutboxWriter.OutboxRecord {
        var stored: OutboxWriter.OutboxRecord?
        try db.dbQueue.write { database in
            try database.execute(
                sql: "INSERT INTO tank (id, name, volume, revision, deleted) VALUES (?, ?, ?, ?, ?)",
                arguments: [tankA, "Reef Tank", 250, 1, 0])
            let record = OutboxWriter.OutboxRecord(
                id: UuidV7.new(), idempotencyKey: key, entityType: "tank", entityId: tankA,
                op: .create, baseRevision: 0, localRevision: 1)
            try record.insert(database)
            stored = record
        }
        return stored!
    }

    /// Bulk-seeds `n` measurement domain rows + pending outbox records in ONE transaction
    /// (fast path for batch-size tests).
    private func seedMeasurements(_ n: Int, keyPrefix: String) throws {
        try db.dbQueue.write { database in
            for index in 0..<n {
                let id = "0192f3c1-7a2b-7000-8000-\(String(format: "%012d", index))"
                try database.execute(
                    sql: "INSERT INTO measurement (id, tank_id, parameter_ref, value, measured_at, revision, deleted) VALUES (?, ?, 'ph', 8.0, '2026-11-01T08:00:00Z', 1, 0)",
                    arguments: [id, tankA])
                let record = OutboxWriter.OutboxRecord(
                    id: UuidV7.new(), idempotencyKey: "\(keyPrefix)-\(index)",
                    entityType: "measurement", entityId: id, op: .create,
                    baseRevision: 0, localRevision: 1)
                try record.insert(database)
            }
        }
    }

    private func outboxStates() throws -> [(status: String, attempts: Int, key: String, error: String?)] {
        try db.dbQueue.read { database in
            try Row.fetchAll(database, sql: """
                SELECT status, attempts, idempotency_key, error FROM sync_outbox
                ORDER BY created_at, id
                """).map { ($0["status"] as? String ?? "", Int($0["attempts"] as? Int64 ?? -1),
                            $0["idempotency_key"] as? String ?? "", $0["error"] as? String) }
        }
    }

    /// Pins `created_at` of the given outbox entries (idempotency key → timestamp)
    /// so FIFO order is deterministic regardless of wall-clock ties.
    private func pinCreatedAt(_ pins: [(String, String)]) throws {
        try db.dbQueue.write { database in
            for (key, stamp) in pins {
                try database.execute(
                    sql: "UPDATE sync_outbox SET created_at = ? WHERE idempotency_key = ?",
                    arguments: [stamp, key])
            }
        }
    }

    // MARK: - Sync seeding helpers (GRDB in sync context → sync overload)
    //
    // These are deliberately NOT async: inside an async method the compiler
    // resolves `dbQueue.write` to the async overload (the sync one is marked
    // @_disfavoredOverload), which requires `await`, a @Sendable closure and a
    // Sendable result. Sync helpers keep the plain sync overload and may capture
    // test state freely.

    /// Seeds an update + a delete outbox entry for `tankA` (tombstoned row).
    private func seedUpdateAndDeleteForTankA() throws {
        try db.dbQueue.write { database in
            try database.execute(sql: "UPDATE tank SET name = 'Edited', revision = 2 WHERE id = ?",
                                 arguments: [tankA])
            let update = OutboxWriter.OutboxRecord(
                id: UuidV7.new(), idempotencyKey: "key-update", entityType: "tank", entityId: tankA,
                op: .update, baseRevision: 1, localRevision: 2)
            try update.insert(database)
            try database.execute(sql: "UPDATE tank SET deleted = 1, revision = 3 WHERE id = ?",
                                 arguments: [tankA])
            let delete = OutboxWriter.OutboxRecord(
                id: UuidV7.new(), idempotencyKey: "key-delete", entityType: "tank", entityId: tankA,
                op: .delete, baseRevision: 2, localRevision: 3)
            try delete.insert(database)
        }
    }

    /// Enqueues a tank update outbox entry (the domain row already exists).
    private func enqueueTankUpdate(key: String, baseRevision: Int64, localRevision: Int64) throws {
        try db.dbQueue.write { database in
            let record = OutboxWriter.OutboxRecord(
                id: UuidV7.new(), idempotencyKey: key, entityType: "tank", entityId: tankA,
                op: .update, baseRevision: baseRevision, localRevision: localRevision)
            try record.insert(database)
        }
    }

    /// Simulates a crash mid-push: the entry is stuck in `sent`.
    private func markSentByKey(_ key: String) throws {
        try db.dbQueue.write { database in
            try database.execute(sql: "UPDATE sync_outbox SET status = 'sent' WHERE idempotency_key = ?",
                                 arguments: [key])
        }
    }

    /// A pending create whose domain row does not exist (corruption scenario).
    private func enqueueGhostCreate() throws {
        try db.dbQueue.write { database in
            let ghost = OutboxWriter.OutboxRecord(
                id: UuidV7.new(), idempotencyKey: "key-ghost", entityType: "tank",
                entityId: "0192f3c1-7a2b-7000-8000-0000000000ff", op: .create,
                baseRevision: 0, localRevision: 1)
            try ghost.insert(database)
        }
    }

    /// Seeds the three routing records: accepted / conflict (C2) / rejected.
    private func seedRoutingRecords() throws {
        try db.dbQueue.write { database in
            let accepted = OutboxWriter.OutboxRecord(
                id: UuidV7.new(), idempotencyKey: "key-acc", entityType: "tank", entityId: tankA,
                op: .update, baseRevision: 1, localRevision: 2)
            try accepted.insert(database)
            let update = OutboxWriter.OutboxRecord(
                id: UuidV7.new(), idempotencyKey: "key-c2", entityType: "tank", entityId: tankA,
                op: .update, baseRevision: 2, localRevision: 3)
            try update.insert(database)
            let rejected = OutboxWriter.OutboxRecord(
                id: UuidV7.new(), idempotencyKey: "key-rej", entityType: "tank", entityId: tankA,
                op: .update, baseRevision: 3, localRevision: 4)
            try rejected.insert(database)
        }
    }

    private func conflictClass(of entityId: String) throws -> String? {
        try db.dbQueue.read { database in
            let row = try Row.fetchOne(database, sql: "SELECT class FROM sync_conflict WHERE entity_id = ?",
                                       arguments: [entityId])
            return row?["class"] as? String
        }
    }

    private func outboxError(forKey key: String) throws -> String? {
        try db.dbQueue.read { database in
            let row = try Row.fetchOne(database, sql: "SELECT error FROM sync_outbox WHERE idempotency_key = ?",
                                       arguments: [key])
            return row?["error"] as? String
        }
    }

    // MARK: - Empty outbox

    func testEmptyOutboxMakesNoPushCall() async throws {
        let pusher = ScriptedPusher { _, _ in XCTFail("must not be called"); throw SyncError.transport("no") }
        let engine = PushEngine(db: db, pusher: pusher)
        let result = try await engine.pushPending(deviceId: "device-1")
        XCTAssertEqual(result, PushRoundResult(accepted: 0, conflicts: 0, rejected: 0, transportFailures: 0))
        XCTAssertTrue(pusher.received.isEmpty)
    }

    // MARK: - Stable idempotency keys + payload rules

    func testPendingEntriesPushedInFifoOrderWithStableKeys() async throws {
        let create = try enqueueTankCreate(key: "key-create")
        // An update + a delete for the same entity (tombstoned row, payload nil).
        try seedUpdateAndDeleteForTankA()
        // Deterministic FIFO: pin created_at explicitly — millisecond ties would fall
        // back to UUIDv7 id order, which is random within the same millisecond.
        try pinCreatedAt([("key-create", "2026-11-01T08:00:00.001Z"),
                          ("key-update", "2026-11-01T08:00:00.002Z"),
                          ("key-delete", "2026-11-01T08:00:00.003Z")])

        let pusher = ScriptedPusher { _, items in IdempotencyTests.acceptedOutcome(for: items) }
        let engine = PushEngine(db: db, pusher: pusher)
        let result = try await engine.pushPending(deviceId: "device-1")

        XCTAssertEqual(pusher.received.count, 1)
        let items = pusher.received[0].items
        XCTAssertEqual(pusher.received[0].deviceId, "device-1")
        XCTAssertEqual(items.map(\.idempotencyKey), ["key-create", "key-update", "key-delete"])
        XCTAssertEqual(items[0].entityUuid, tankA)
        XCTAssertEqual(items[0].op, "create")
        XCTAssertNotNil(items[0].payload)   // create carries the domain document
        let doc = try XCTUnwrap(JSONSerialization.jsonObject(with: items[0].payload!) as? [String: Any])
        XCTAssertEqual(doc["name"] as? String, "Edited")   // current row state (camelCase keys)
        XCTAssertNil(items[2].payload)                     // delete carries no payload (FR-027)
        XCTAssertEqual(result.accepted, 3)

        // All entries acked after the round.
        let states = try outboxStates()
        XCTAssertEqual(states.map(\.status), ["acked", "acked", "acked"])
        XCTAssertEqual(states.map(\.attempts), [1, 1, 1])   // one send attempt each
        _ = create
    }

    func testRetryAfterTransportFailureReusesIdempotencyKeys() async throws {
        _ = try enqueueTankCreate(key: "key-stable")
        let calls = CallCounter()
        let pusher = ScriptedPusher { _, items in
            if calls.increment() == 1 { throw SyncError.transport("network down") }
            return IdempotencyTests.acceptedOutcome(for: items)
        }
        let engine = PushEngine(db: db, pusher: pusher)

        _ = try await engine.pushPending(deviceId: "device-1")   // attempt 1 — transport failure
        let result = try await engine.pushPending(deviceId: "device-1")   // attempt 2

        XCTAssertEqual(pusher.received.count, 2)
        XCTAssertEqual(pusher.received[0].items.map(\.idempotencyKey),
                       pusher.received[1].items.map(\.idempotencyKey))   // SAME keys (FR-029)
        XCTAssertEqual(result.accepted, 1)

        let states = try outboxStates()
        XCTAssertEqual(states.count, 1)   // no duplicate entry was created
        XCTAssertEqual(states[0].status, "acked")
        XCTAssertEqual(states[0].attempts, 2)   // two send attempts, one logical change
    }

    // MARK: - Batch size (contract §8: ≤ 200)

    func testFiveHundredPendingSplitIntoBatchesOfTwoHundred() async throws {
        try insertTank(tankA, name: "Reef Tank")
        try seedMeasurements(500, keyPrefix: "m")

        let pusher = ScriptedPusher { _, items in IdempotencyTests.acceptedOutcome(for: items) }
        let engine = PushEngine(db: db, pusher: pusher)   // default batchSize 200
        let result = try await engine.pushPending(deviceId: "device-1")

        XCTAssertEqual(pusher.received.map(\.items.count), [200, 200, 100])
        XCTAssertEqual(result.accepted, 500)
        let states = try outboxStates()
        XCTAssertEqual(states.count, 500)   // one outbox entry per measurement; the tank row has none
        XCTAssertEqual(Set(states.map(\.status)), ["acked"])
    }

    // MARK: - Transport failure semantics (protocol §7)

    func testTransportFailureRevertsBatchAndStopsRound() async throws {
        try insertTank(tankA, name: "Reef Tank")
        try seedMeasurements(450, keyPrefix: "t")   // batches would be [200, 200, 50]

        let calls = CallCounter()
        let pusher = ScriptedPusher { _, items in
            if calls.increment() == 2 { throw SyncError.transport("mid-round drop") }
            return IdempotencyTests.acceptedOutcome(for: items)
        }
        let engine = PushEngine(db: db, pusher: pusher)
        let result = try await engine.pushPending(deviceId: "device-1")

        XCTAssertEqual(calls.count, 2)   // round stopped — the third batch waits for next time
        XCTAssertEqual(result.accepted, 200)
        XCTAssertEqual(result.transportFailures, 200)

        let states = try outboxStates()
        let failedBatch = states.filter { $0.attempts == 1 && $0.status == "pending" }
        let untouched = states.filter { $0.attempts == 0 && $0.status == "pending" }
        XCTAssertEqual(failedBatch.count, 200)   // reverted, will retry with the same keys
        XCTAssertEqual(untouched.count, 50)      // never attempted
    }

    func testShortResultListTreatsWholeBatchAsTransportFailure() async throws {
        _ = try enqueueTankCreate(key: "key-a")
        try enqueueTankUpdate(key: "key-b", baseRevision: 1, localRevision: 2)

        // Malformed response: one result for two items — never partial-apply.
        let pusher = ScriptedPusher { _, items in
            let one = SyncPushResult(idempotencyKey: items[0].idempotencyKey, status: .accepted,
                                     serverRevision: 1, seq: 1, conflictClass: nil,
                                     conflictServerRevision: nil, conflictServerPayload: nil,
                                     conflictServerTombstone: nil, rejectionCode: nil,
                                     rejectionDetail: nil)
            return SyncPushOutcome(results: [one], cursor: 1)
        }
        let engine = PushEngine(db: db, pusher: pusher)
        let result = try await engine.pushPending(deviceId: "device-1")

        XCTAssertEqual(result.transportFailures, 2)
        let states = try outboxStates()
        XCTAssertEqual(states.map(\.status).sorted(), ["pending", "pending"])
        XCTAssertEqual(states.map(\.attempts), [1, 1])
    }

    // MARK: - Crash recovery (stale `sent` entries)

    func testStaleSentEntriesAreReclaimedAndPushed() async throws {
        _ = try enqueueTankCreate(key: "key-crash")
        // Simulate a crash mid-push: the entry is stuck in `sent`.
        try markSentByKey("key-crash")

        let pusher = ScriptedPusher { _, items in IdempotencyTests.acceptedOutcome(for: items) }
        let engine = PushEngine(db: db, pusher: pusher)
        let result = try await engine.pushPending(deviceId: "device-1")

        XCTAssertEqual(result.accepted, 1)
        let states = try outboxStates()
        XCTAssertEqual(states[0].status, "acked")   // reclaimed → pushed → acked
    }

    // MARK: - Defensive: missing domain row

    func testMissingDomainRowFailsEntryWithoutPushingIt() async throws {
        // A pending create whose domain row is gone (corruption) must not be pushed —
        // it is marked failed and excluded from the batch.
        try enqueueGhostCreate()

        let pusher = ScriptedPusher { _, _ in XCTFail("must not be called"); throw SyncError.transport("no") }
        let engine = PushEngine(db: db, pusher: pusher)
        let result = try await engine.pushPending(deviceId: "device-1")

        XCTAssertEqual(result, PushRoundResult(accepted: 0, conflicts: 0, rejected: 0, transportFailures: 0))
        XCTAssertTrue(pusher.received.isEmpty)
        let states = try outboxStates()
        XCTAssertEqual(states[0].status, "failed")
    }

    // MARK: - Per-item result routing (wiring to ConflictHandler, T057)

    func testPerItemResultsRoutedToConflictHandler() async throws {
        try insertTank(tankA, name: "Local Edit", revision: 3)
        try seedRoutingRecords()
        // Deterministic FIFO order [accepted, conflict, rejected] — the scripted pusher
        // assigns outcomes by item position.
        try pinCreatedAt([("key-acc", "2026-11-01T08:00:00.001Z"),
                          ("key-c2", "2026-11-01T08:00:00.002Z"),
                          ("key-rej", "2026-11-01T08:00:00.003Z")])

        // Local copy: the @Sendable handler closure must not capture the test case.
        let tankId = tankA
        let pusher = ScriptedPusher { _, items in
            let results: [SyncPushResult] = [
                SyncPushResult(idempotencyKey: items[0].idempotencyKey, status: .accepted,
                               serverRevision: 3, seq: 10, conflictClass: nil,
                               conflictServerRevision: nil, conflictServerPayload: nil,
                               conflictServerTombstone: nil, rejectionCode: nil,
                               rejectionDetail: nil),
                SyncPushResult(idempotencyKey: items[1].idempotencyKey, status: .conflict,
                               serverRevision: nil, seq: nil, conflictClass: "C2",
                               conflictServerRevision: 4,
                               conflictServerPayload: #"{"uuid":"\#(tankId)","name":"Remote Edit"}"#.data(using: .utf8),
                               conflictServerTombstone: nil, rejectionCode: nil, rejectionDetail: nil),
                SyncPushResult(idempotencyKey: items[2].idempotencyKey, status: .rejected,
                               serverRevision: nil, seq: nil, conflictClass: nil,
                               conflictServerRevision: nil, conflictServerPayload: nil,
                               conflictServerTombstone: nil, rejectionCode: "VALIDATION_FAILED",
                               rejectionDetail: "size must be >= 0"),
            ]
            return SyncPushOutcome(results: results, cursor: 10)
        }
        let engine = PushEngine(db: db, pusher: pusher)
        let result = try await engine.pushPending(deviceId: "device-1")

        XCTAssertEqual(result.accepted, 1)
        XCTAssertEqual(result.conflicts, 1)
        XCTAssertEqual(result.rejected, 1)

        let states = try outboxStates()
        let byKey = Dictionary(uniqueKeysWithValues: states.map { ($0.key, $0) })
        XCTAssertEqual(byKey["key-c2"]?.status, "failed")
        XCTAssertEqual(byKey["key-c2"]?.error, "conflict:C2")   // set by ConflictHandler
        let c2 = try conflictClass(of: tankA)
        XCTAssertEqual(c2, "C2")   // conflict persisted
        let rej = try outboxError(forKey: "key-rej")
        XCTAssertEqual(rej, "VALIDATION_FAILED: size must be >= 0")
    }

    // MARK: - Backoff (pure function, protocol §7)

    func testBackoffDelaysAreExponentialCappedAt300() {
        let expected: [(Int, TimeInterval)] = [
            (1, 1), (2, 2), (3, 4), (4, 8), (5, 16), (6, 32),
            (7, 64), (8, 128), (9, 256), (10, 300), (11, 300),
        ]
        for (attempt, delay) in expected {
            XCTAssertEqual(PushBackoff.delay(forAttempt: attempt), delay, "attempt \(attempt)")
        }
    }
}
