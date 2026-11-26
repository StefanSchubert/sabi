import XCTest
import GRDB
@testable import SabiApp

/// Unit tests for the sync state machine (spec 008-native-ios-client, T059, A1/FR-016).
///
/// Pins the contract of `SyncEngine`:
/// - startup cycle: push (drain outbox) then pull; accepted items are acked
/// - local-only mode: no token → cycle skipped, `.idle`, nothing pushed (FR-014/FR-047)
/// - push transport failure → retryable, exponential backoff 1 s / 2 s / 4 s (R12)
/// - pull failure → retryable, checkpoint-based resume; a clean cycle pulls all categories
/// - triggers arriving while a cycle runs coalesce into exactly ONE extra cycle (FR-016)
/// - outbox count INCREASE → `.localChange` trigger (baseline and decreases do not fire)
/// - connectivity RESTORATION (transition to reachable) → `.connectivityRestored`;
///   the first probe is a baseline, not a restoration (FR-016/FR-040)
/// - `stop()` cancels a scheduled retry and returns to `.idle` (FR-023)
/// - `.versionMismatch` is TERMINAL: no retry, no backoff (FR-032)
/// - `runOnce` (T061): bounded single cycle for background refresh — no retry
///   backoff, coalesces with an in-flight cycle, clean true/false outcome (R9)
@MainActor
final class SyncEngineTests: XCTestCase {

    private var db: AppDatabase!
    private var tempDir: URL!
    /// Strong reference for `tearDown` (the engine owns long-running tasks).
    private var engine: SyncEngine?

    override func setUpWithError() throws {
        try super.setUpWithError()
        // Temp file (not :memory:) — WAL mode cannot be activated on in-memory DBs.
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sabi-syncengine-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        db = try AppDatabase(path: tempDir.appendingPathComponent("sabi.sqlite").path)
    }

    override func tearDownWithError() throws {
        engine?.stop()
        engine = nil
        db?.close()
        try? FileManager.default.removeItem(at: tempDir)
        db = nil
        try super.tearDownWithError()
    }

    // MARK: - Helpers

    private struct TestTimeout: Error {}

    /// Polls `condition` on the main actor until it holds or the timeout expires.
    private func waitUntil(
        _ condition: @MainActor () async -> Bool,
        timeout seconds: TimeInterval = 5
    ) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while true {
            if await condition() { return }
            if Date() > deadline { throw TestTimeout() }
            try await Task.sleep(for: .milliseconds(25))
        }
    }

    private func makeEngine(
        pusher: any SyncPusher,
        puller: any SyncPuller,
        token: @escaping @Sendable () async -> String? = { "Bearer test-token" },
        network: any NetworkChangeSource = NoopNetworkSource(),
        probe: @escaping @Sendable () async -> Bool = { true },
        sleep: @escaping @Sendable (TimeInterval) async -> Void = { _ in }
    ) -> SyncEngine {
        let engine = SyncEngine(
            db: db,
            pushEngine: PushEngine(db: db, pusher: pusher),
            pullEngine: InitialSyncEngine(puller: puller, db: db),
            tokenProvider: token,
            networkChanges: network,
            isBackendReachable: probe,
            categories: ["tank", "measurement"],
            sleepFn: sleep)
        self.engine = engine
        return engine
    }

    /// One durable outbox entry. `op = delete` needs no domain row (FR-027), so the
    /// push round stays independent of the local schema contents.
    private func insertOutboxRow(
        entityID: String = "0192f3c1-7a2b-7000-8000-0000000000a1",
        op: String = "delete"
    ) throws {
        try db.dbQueue.write { database in
            try database.execute(
                sql: """
                INSERT INTO sync_outbox (id, idempotency_key, entity_type, entity_id, op,
                                         base_revision, local_revision, status, attempts, created_at)
                VALUES (?, ?, 'tank', ?, ?, 0, 1, 'pending', 0, ?)
                """,
                arguments: [UuidV7.new(), UuidV7.new(), entityID, op, "2026-11-16T00:00:00Z"])
        }
    }

    private func outboxStatuses() async throws -> [String] {
        try await db.dbQueue.read { database in
            try Row.fetchAll(database, sql: "SELECT status FROM sync_outbox")
                .map { $0["status"] as! String }
        }
    }

    // MARK: - Seams (scripted server + clock)

    /// Scripted push endpoint: fails `failures` times with `error`, then accepts
    /// every item. Records every call (the outbox is only drained via the pusher).
    private actor ScriptedPusher: SyncPusher {
        var calls = 0
        var lastDeviceId: String?
        private var remainingFailures: Int
        private let failureError: SyncError

        init(failures: Int = 0, error: SyncError = .transport("scripted push failure")) {
            self.remainingFailures = failures
            self.failureError = error
        }

        func push(deviceId: String, items: [SyncPushItem]) async throws -> SyncPushOutcome {
            calls += 1
            lastDeviceId = deviceId
            if remainingFailures > 0 {
                remainingFailures -= 1
                throw failureError
            }
            return SyncPushOutcome(
                results: items.map { item in
                    SyncPushResult(idempotencyKey: item.idempotencyKey, status: .accepted,
                                   serverRevision: 1, seq: 1, conflictClass: nil,
                                   conflictServerRevision: nil, conflictServerPayload: nil,
                                   conflictServerTombstone: nil, rejectionCode: nil,
                                   rejectionDetail: nil)
                },
                cursor: 0)
        }
    }

    /// Scripted pull endpoint: fails `failures` times, then serves an empty complete
    /// page for every category (nothing to apply — the checkpoint bookkeeping is
    /// covered by `InitialSyncResumeTests`). Records the category of every call.
    private actor ScriptedPuller: SyncPuller {
        var calls = 0
        var categories: [String] = []
        private var remainingFailures: Int

        init(failures: Int = 0) {
            self.remainingFailures = failures
        }

        func pullChanges(category: String, cursor: Int64, limit: Int?) async throws -> SyncPullPage {
            calls += 1
            categories.append(category)
            if remainingFailures > 0 {
                remainingFailures -= 1
                throw SyncError.transport("scripted pull failure")
            }
            return SyncPullPage(category: category, changes: [], nextCursor: cursor, complete: true)
        }
    }

    /// Records the backoff delays instead of sleeping (R12: tests must not wait).
    private actor DelayRecorder {
        var delays: [TimeInterval] = []
        func record(_ seconds: TimeInterval) async {
            delays.append(seconds)
        }
    }

    /// A network-change source the test drives manually (`fireChange`).
    private final class ScriptedNetworkSource: NetworkChangeSource, @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: AsyncStream<Void>.Continuation?

        func changes() -> AsyncStream<Void> {
            let (stream, continuation) = AsyncStream.makeStream(of: Void.self)
            lock.lock()
            self.continuation = continuation
            lock.unlock()
            return stream
        }

        func fireChange() {
            lock.lock()
            let continuation = self.continuation
            lock.unlock()
            continuation?.yield(())
        }
    }

    /// A reachability probe whose result the test scripts — deterministic
    /// reachable/unreachable transitions without real network I/O (FR-040).
    private actor ScriptedProbe {
        var probes = 0
        private var reachable = true

        func setReachable(_ value: Bool) {
            reachable = value
        }

        func probe() async -> Bool {
            probes += 1
            return reachable
        }
    }

    /// Suspends the FIRST backoff wait until `release()` — lets a test observe the
    /// scheduled retry and then stop() it (AsyncStream ends on task cancellation,
    /// so `stop()` unblocks the wait even without an explicit release).
    private actor SleepGate {
        var waits = 0
        private var gate: AsyncStream<Void>.Continuation?

        func wait(_ seconds: TimeInterval) async {
            waits += 1
            guard waits == 1, !Task.isCancelled else { return }
            let (stream, continuation) = AsyncStream.makeStream(of: Void.self)
            gate = continuation
            for await _ in stream { break }   // suspended until release() or cancellation
        }

        func release() {
            let gate = self.gate
            self.gate = nil
            gate?.yield(())
            gate?.finish()
        }
    }

    /// No events — the connectivity watch ends immediately (default for tests that
    /// do not exercise the restoration trigger).
    private struct NoopNetworkSource: NetworkChangeSource {
        func changes() -> AsyncStream<Void> {
            let (stream, continuation) = AsyncStream.makeStream(of: Void.self)
            continuation.finish()
            return stream
        }
    }

    // MARK: - Startup cycle (push then pull)

    func testStartupCyclePushesThenPullsAndAcksAcceptedItems() async throws {
        try insertOutboxRow()
        let pusher = ScriptedPusher()
        let puller = ScriptedPuller()
        let engine = makeEngine(pusher: pusher, puller: puller)

        engine.start()
        try await waitUntil {
            if case .success = engine.state { return true } else { return false }
        }

        // Push drained the outbox through the scripted endpoint (device id passed).
        let calls = await pusher.calls
        XCTAssertEqual(calls, 1)
        let deviceId = await pusher.lastDeviceId
        XCTAssertNotNil(deviceId)

        // Accepted item is acked — the outbox is empty again.
        let statuses = try await outboxStatuses()
        XCTAssertEqual(statuses, ["acked"])

        // Pull ran for both categories (dependency order) and the state is clean.
        let pullCategories = await puller.categories
        XCTAssertEqual(pullCategories, ["tank", "measurement"])
        if case .success = engine.state {} else { XCTFail("expected .success, got \(engine.state)") }
        XCTAssertTrue(engine.lastTrigger == .startup)
        XCTAssertNotNil(engine.lastSuccess)
    }

    // MARK: - Local-only mode (FR-014 / FR-047)

    func testSignedOutStaysIdleAndNeverTouchesTheNetwork() async throws {
        try insertOutboxRow()
        let pusher = ScriptedPusher()
        let puller = ScriptedPuller()
        let engine = makeEngine(pusher: pusher, puller: puller, token: { nil })

        engine.start()
        // The startup cycle ran (lastTrigger set) but bailed out before any I/O.
        // Wait on BOTH: state is `.syncing` while the token provider suspends, and
        // only after the guard returns is it `.idle` again.
        try await waitUntil { engine.lastTrigger == .startup && engine.state == .idle }

        XCTAssertEqual(engine.state, .idle)
        let pushCalls = await pusher.calls
        let pullCalls = await puller.calls
        XCTAssertEqual(pushCalls, 0)
        XCTAssertEqual(pullCalls, 0)

        // The outbox is untouched — the change stays durable for the next session.
        let statuses = try await outboxStatuses()
        XCTAssertEqual(statuses, ["pending"])
    }

    // MARK: - Push transport failure → exponential backoff (R12)

    func testPushTransportFailureRetriesWithExponentialBackoff() async throws {
        try insertOutboxRow()
        let pusher = ScriptedPusher(failures: 3, error: .transport("offline"))
        let delays = DelayRecorder()
        let engine = makeEngine(
            pusher: pusher,
            puller: ScriptedPuller(),
            sleep: { await delays.record($0) })

        engine.start()
        try await waitUntil {
            if case .success = engine.state { return true } else { return false }
        }

        // Three failed rounds + one clean round.
        let calls = await pusher.calls
        XCTAssertEqual(calls, 4)

        // Backoff doubled every attempt: 1 s, 2 s, 4 s (R12 — no hammering).
        let recorded = await delays.delays
        XCTAssertEqual(recorded, [1, 2, 4])

        // The retry cleared the outbox.
        let statuses = try await outboxStatuses()
        XCTAssertEqual(statuses, ["acked"])
    }

    // MARK: - Pull failure → retry, checkpoint resume (FR-012)

    func testPullFailureRetriesAndCleanCyclePullsAllCategories() async throws {
        let pusher = ScriptedPusher()
        let puller = ScriptedPuller(failures: 1)
        let delays = DelayRecorder()
        let engine = makeEngine(
            pusher: pusher,
            puller: puller,
            sleep: { await delays.record($0) })

        engine.start()
        try await waitUntil {
            if case .success = engine.state { return true } else { return false }
        }

        // Cycle 1 died in the FIRST category (tank); cycle 2 pulled both, in
        // dependency order — the checkpoint resume is covered by InitialSyncResumeTests.
        let categories = await puller.categories
        XCTAssertEqual(categories, ["tank", "tank", "measurement"])
        let calls = await puller.calls
        XCTAssertEqual(calls, 3)

        // One retry with the base delay.
        let recorded = await delays.delays
        XCTAssertEqual(recorded, [1])

        // An empty outbox never calls the pusher.
        let pushCalls = await pusher.calls
        XCTAssertEqual(pushCalls, 0)
    }

    // MARK: - Trigger coalescing (FR-016)

    func testTriggersArrivingWhileACycleRunsCoalesceToOneExtraCycle() async throws {
        let pusher = ScriptedPusher()
        let puller = ScriptedPuller()
        let engine = makeEngine(pusher: pusher, puller: puller)

        engine.start()
        try await waitUntil {
            if case .success = engine.state { return true } else { return false }
        }

        // Two triggers back-to-back: the first starts a cycle, the second must
        // coalesce into it — exactly ONE extra cycle runs after, not two.
        engine.requestSync(.localChange)
        engine.requestSync(.userRequest)

        try await waitUntil { engine.lastTrigger == .userRequest }
        // The last (coalesced) cycle ran; the state settled back to success.
        try await waitUntil {
            if case .success = engine.state { return true } else { return false }
        }

        // 2 categories × 3 cycles (startup + localChange + userRequest) — no fourth.
        let calls = await puller.calls
        XCTAssertEqual(calls, 6)
        let pushCalls = await pusher.calls
        XCTAssertEqual(pushCalls, 0)   // empty outbox — nothing to push

        // Nothing further is scheduled.
        try await Task.sleep(for: .milliseconds(150))
        let callsAfter = await puller.calls
        XCTAssertEqual(callsAfter, 6)
    }

    // MARK: - Local-change trigger (outbox observation)

    func testOutboxIncreaseTriggersLocalChangeSync() async throws {
        let pusher = ScriptedPusher()
        let engine = makeEngine(pusher: pusher, puller: ScriptedPuller())

        engine.start()
        try await waitUntil {
            if case .success = engine.state { return true } else { return false }
        }

        // Empty outbox: the startup cycle never called the pusher, and the
        // observation baseline is 0.
        let callsAfterStartup = await pusher.calls
        XCTAssertEqual(callsAfterStartup, 0)

        // A NEW local change lands (count 0 → 1 — an INCREASE) → .localChange.
        try insertOutboxRow()
        try await waitUntil { engine.lastTrigger == .localChange }

        // The triggered cycle drained the entry.
        let statuses = try await outboxStatuses()
        XCTAssertEqual(statuses, ["acked"])
        let calls = await pusher.calls
        XCTAssertEqual(calls, 1)   // exactly ONE triggered cycle

        // The drain DECREASED the count (1 → 0): a decrease must not trigger
        // another cycle.
        try await Task.sleep(for: .milliseconds(250))
        let callsAfter = await pusher.calls
        XCTAssertEqual(callsAfter, 1)
    }

    // MARK: - Connectivity restoration (FR-016 / FR-040)

    func testConnectivityRestorationTriggersCycle() async throws {
        let source = ScriptedNetworkSource()
        let probe = ScriptedProbe()
        let engine = makeEngine(
            pusher: ScriptedPusher(),
            puller: ScriptedPuller(),
            network: source,
            probe: { await probe.probe() })

        engine.start()
        try await waitUntil {
            if case .success = engine.state { return true } else { return false }
        }

        // Event 1: the first probe is a BASELINE — no restoration trigger.
        source.fireChange()
        try await waitUntil { (await probe.probes) >= 1 }

        // The backend goes away: transition to unreachable — still no trigger.
        await probe.setReachable(false)
        source.fireChange()
        try await waitUntil { (await probe.probes) >= 2 }

        // The backend comes back: TRANSITION to reachable → restoration trigger.
        await probe.setReachable(true)
        source.fireChange()

        try await waitUntil { engine.lastTrigger == .connectivityRestored }
        // The trigger is recorded when the cycle STARTS — wait for it to
        // finish before asserting on the state (no race with .syncing).
        try await waitUntil {
            if case .success = engine.state { return true } else { return false }
        }

        let probes = await probe.probes
        XCTAssertEqual(probes, 3)
    }

    // MARK: - stop() (FR-023)

    func testStopCancelsScheduledRetryAndReturnsToIdle() async throws {
        try insertOutboxRow()
        let pusher = ScriptedPusher(failures: 10)   // never recovers
        let gate = SleepGate()
        let engine = makeEngine(
            pusher: pusher,
            puller: ScriptedPuller(),
            sleep: { await gate.wait($0) })

        engine.start()
        // The first round failed; a retry is scheduled and now suspended in the gate.
        try await waitUntil { engine.state == .partialFailure(attempt: 1) }

        engine.stop()
        await gate.release()   // no-op when cancellation already ended the wait

        XCTAssertEqual(engine.state, .idle)
        let calls = await pusher.calls
        XCTAssertEqual(calls, 1)   // the retry never ran

        // Nothing resurrects after stop: no new cycle, no state change.
        try await Task.sleep(for: .milliseconds(200))
        let callsAfter = await pusher.calls
        XCTAssertEqual(callsAfter, 1)
        XCTAssertEqual(engine.state, .idle)
    }

    // MARK: - Terminal failure (FR-032)

    func testVersionMismatchIsTerminalWithoutRetry() async throws {
        try insertOutboxRow()
        let pusher = ScriptedPusher(failures: 1, error: .versionMismatch)
        let delays = DelayRecorder()
        let engine = makeEngine(
            pusher: pusher,
            puller: ScriptedPuller(),
            sleep: { await delays.record($0) })

        engine.start()
        try await waitUntil { engine.state == .partialFailure(attempt: 1) }

        // Exactly ONE round — no retry, no backoff (the app must be updated).
        let calls = await pusher.calls
        XCTAssertEqual(calls, 1)
        let recorded = await delays.delays
        XCTAssertEqual(recorded, [])

        try await Task.sleep(for: .milliseconds(300))
        let callsAfter = await pusher.calls
        XCTAssertEqual(callsAfter, 1)
        XCTAssertEqual(engine.state, .partialFailure(attempt: 1))

        // The batch was reverted — nothing lost, it stays pending for a future
        // protocol-compatible session.
        let statuses = try await outboxStatuses()
        XCTAssertEqual(statuses, ["pending"])
    }

    // MARK: - Bounded single cycle `runOnce` (T061, R9)
    //
    // The `BGAppRefreshTask` glue (`BackgroundSync`) is a thin wrapper around
    // the system singleton and cannot be unit-tested; what it relies on is
    // this bounded contract: exactly ONE cycle, no retry backoff (the system
    // does not keep the process alive for it), coalescing with an in-flight
    // cycle, and a clean `true`/`false` outcome for `setTaskCompleted`.

    func testRunOnceCompletesCleanCycleAndReturnsTrue() async throws {
        try insertOutboxRow()
        let pusher = ScriptedPusher()
        let puller = ScriptedPuller()
        let engine = makeEngine(pusher: pusher, puller: puller)

        let ok = await engine.runOnce()

        XCTAssertTrue(ok)
        if case .success = engine.state {} else {
            XCTFail("expected .success, got \(engine.state)")
        }
        let pushCalls = await pusher.calls
        XCTAssertEqual(pushCalls, 1)
        let pullCalls = await puller.calls
        XCTAssertEqual(pullCalls, 2)   // both categories, dependency order
        XCTAssertTrue(engine.lastTrigger == .backgroundRefresh)
    }

    func testRunOnceFailureReturnsFalseAndSchedulesNoRetry() async throws {
        try insertOutboxRow()
        let pusher = ScriptedPusher(failures: 1)
        let gate = SleepGate()
        let engine = makeEngine(
            pusher: pusher,
            puller: ScriptedPuller(),
            sleep: { await gate.wait($0) })

        let ok = await engine.runOnce()

        XCTAssertFalse(ok)
        XCTAssertEqual(engine.state, .partialFailure(attempt: 1))
        // R9: no retry backoff is scheduled — the gate (the first backoff
        // wait) was never entered. The next run resumes via the checkpoint.
        let gateWaits = await gate.waits
        XCTAssertEqual(gateWaits, 0)

        // The batch was reverted to pending — nothing lost (FR-029).
        let statuses = try await outboxStatuses()
        XCTAssertEqual(statuses, ["pending"])
    }

    func testRunOnceCoalescesWithInFlightCycle() async throws {
        try insertOutboxRow()
        let pusher = GatedPusher()
        let puller = ScriptedPuller()
        let engine = makeEngine(pusher: pusher, puller: puller)

        engine.start()   // the startup cycle begins; its push suspends on the gate
        try await waitUntil { (await pusher.calls) == 1 }

        // A background refresh arrives mid-cycle: it must AWAIT the in-flight
        // cycle, not start a second one.
        let okTask = Task { await engine.runOnce() }
        await pusher.release()
        let ok = await okTask.value

        XCTAssertTrue(ok)
        let pushCalls = await pusher.calls
        XCTAssertEqual(pushCalls, 1)   // exactly ONE cycle ran
    }

    func testRunOnceLocalOnlyReturnsTrueWithoutIO() async throws {
        try insertOutboxRow()
        let pusher = ScriptedPusher()
        let puller = ScriptedPuller()
        let engine = makeEngine(pusher: pusher, puller: puller, token: { nil })

        let ok = await engine.runOnce()

        XCTAssertTrue(ok)   // local-only skip is a legitimate "done" (FR-014/FR-047)
        XCTAssertEqual(engine.state, .idle)
        let pushCalls = await pusher.calls
        XCTAssertEqual(pushCalls, 0)
        let pullCalls = await puller.calls
        XCTAssertEqual(pullCalls, 0)
        let statuses = try await outboxStatuses()
        XCTAssertEqual(statuses, ["pending"])   // the outbox stays durable
    }
}

/// Suspends every push call until `release()` — lets a test observe the
/// in-flight cycle state (the coalescing contract of `runOnce`, T061).
private actor GatedPusher: SyncPusher {
    var calls = 0
    private var gate: AsyncStream<Void>.Continuation?

    func push(deviceId: String, items: [SyncPushItem]) async throws -> SyncPushOutcome {
        calls += 1
        let (stream, continuation) = AsyncStream.makeStream(of: Void.self)
        gate = continuation
        for await _ in stream { break }   // suspended until release() or cancellation
        return SyncPushOutcome(
            results: items.map { item in
                SyncPushResult(idempotencyKey: item.idempotencyKey, status: .accepted,
                               serverRevision: 1, seq: 1, conflictClass: nil,
                               conflictServerRevision: nil, conflictServerPayload: nil,
                               conflictServerTombstone: nil, rejectionCode: nil,
                               rejectionDetail: nil)
            },
            cursor: 0)
    }

    func release() {
        let gate = self.gate
        self.gate = nil
        gate?.yield(())
        gate?.finish()
    }
}
