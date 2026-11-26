import XCTest
import GRDB
@testable import SabiApp

/// Unit tests for the sync status surface (spec 008-native-ios-client, T063,
/// FR-038 / FR-039 / FR-040, US5 AS1–AS5).
///
/// Pins the core rule of the status surface: **reachability and synchronization
/// completeness are separate dimensions** (FR-039) — a reachable backend does
/// NOT mean all changes are synchronized, and pending local changes are still
/// counted while offline. Every fact of FR-038 (local persistence, reachability,
/// last successful sync, pending count, in-progress indicator, failed operations
/// with human-readable reasons, unresolved conflicts) is exposed as its own,
/// clearly labelled value.
@MainActor
final class StatusSeparationTests: XCTestCase {

    private var db: AppDatabase!
    private var tempDir: URL!
    /// Strong reference (the engine owns long-running tasks).
    private var engine: SyncEngine?

    override func setUpWithError() throws {
        try super.setUpWithError()
        // Temp file (not :memory:) — WAL mode cannot be activated on in-memory DBs.
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sabi-status-\(UUID().uuidString)", isDirectory: true)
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

    // MARK: - FR-039: reachability and pending changes are separate dimensions

    func testReachableBackendWithPendingChangesReportsBothFacts() async throws {
        // US5 AS2: reachable backend + pending local changes — both facts visible.
        try insertPendingOutboxRows(count: 3)

        let model = makeModel(probeResults: [true])
        await model.refresh()

        XCTAssertEqual(model.reachability, .reachable)
        XCTAssertEqual(model.pendingLocalChanges, 3)
    }

    func testReachableBackendWithZeroPendingDoesNotConflateTheDimensions() async throws {
        // FR-039 in the other direction: "reachable" must NOT be read as
        // "everything synchronized" — the pending count is its own fact (0 here).
        let model = makeModel(probeResults: [true])
        await model.refresh()

        XCTAssertEqual(model.reachability, .reachable)
        XCTAssertEqual(model.pendingLocalChanges, 0)
    }

    func testUnreachableBackendStillReportsPendingChanges() async throws {
        // Offline: the pending changes are still counted — nothing is lost,
        // and reachability is reported as its own (unreachable) fact.
        try insertPendingOutboxRows(count: 2)

        let model = makeModel(probeResults: [false])
        await model.refresh()

        XCTAssertEqual(model.reachability, .unreachable)
        XCTAssertEqual(model.pendingLocalChanges, 2)
    }

    // MARK: - FR-038 / US5 AS1: every fact is a separate, labelled value

    func testLocalPersistenceIsReportedForAHealthyStore() async throws {
        let model = makeModel(probeResults: [true])
        await model.refresh()

        XCTAssertEqual(model.localPersistence, .available)
    }

    func testFailedCycleShowsHumanReadableReasonAndChangesStayPending() async throws {
        // US5 AS3: a failed sync is shown with a human-readable reason, and the
        // failed changes REMAIN PENDING (not lost). A push transport failure
        // reverts the batch to `pending` — the outbox is durable (FR-029).
        try insertPendingOutboxRows(count: 1)

        // The engine normalizes push transport failures to one stable,
        // human-readable, PII-free message (FR-051) — the surface shows it.
        let model = makeModel(
            probeResults: [true],
            pusher: ScriptedPusher(failures: 10_000))
        model.engine.start()

        try await waitUntil {
            if case .partialFailure = self.engine?.state ?? .idle { return true }
            return false
        }
        await model.refresh()

        // Human-readable reason (PII-free — FR-051), not a raw stack trace.
        XCTAssertNotNil(model.lastFailureReason)
        XCTAssertTrue(model.lastFailureReason?.contains("push transport failure") == true,
                      "reason should be human-readable: \(String(describing: model.lastFailureReason))")
        // The failed change is still pending — not lost.
        XCTAssertEqual(model.pendingLocalChanges, 1)
    }

    func testFailedOutboxEntriesAreListedWithReasons() async throws {
        // FR-038: failed operations with human-readable reasons — the outbox
        // rows that were rejected (status `failed`) are listed individually.
        try await db.dbQueue.write { database in
            try database.execute(
                sql: """
                INSERT INTO sync_outbox (id, idempotency_key, entity_type, entity_id, op,
                                         base_revision, local_revision, status, attempts, error, created_at)
                VALUES (?, ?, 'tank', ?, 'update', 3, 4, 'failed', 2,
                        'SYNC_REVISION_MISMATCH: base revision 3 != server revision 4', ?)
                """,
                arguments: [UuidV7.new(), UuidV7.new(), UuidV7.new(), "2026-11-16T00:00:00Z"])
        }

        let model = makeModel(probeResults: [true])
        await model.refresh()

        XCTAssertEqual(model.failedOperations.count, 1)
        let operation = try XCTUnwrap(model.failedOperations.first)
        XCTAssertEqual(operation.entityType, "tank")
        XCTAssertEqual(operation.op, "update")
        XCTAssertTrue(operation.reason.contains("SYNC_REVISION_MISMATCH"))
    }

    func testOpenConflictsAreListedAndResolvedOnesAreNot() async throws {
        // US5 AS4: unresolved conflicts are listed (tapping opens the resolution
        // view — covered by the UI test); resolved conflicts are history.
        try await db.dbQueue.write { database in
            try database.execute(
                sql: """
                INSERT INTO sync_conflict (id, class, entity_type, entity_id, local_payload,
                                           remote_payload, local_revision, remote_revision, created_at)
                VALUES ('conflict-open', 'C2', 'fish', 'fish-1', '{"name":"Clown A"}',
                        '{"name":"Clown B"}', 2, 3, '2026-11-16T00:00:00Z')
                """)
            try database.execute(
                sql: """
                INSERT INTO sync_conflict (id, class, entity_type, entity_id, local_payload,
                                           remote_payload, local_revision, remote_revision, created_at, resolved_at, resolution)
                VALUES ('conflict-done', 'C3', 'fish', 'fish-2', '{"name":"Clown C"}',
                        '{"deletedAt":"2026-11-15T00:00:00Z","revision":4}', 2, 4,
                        '2026-11-15T00:00:00Z', '2026-11-15T01:00:00Z', 'keep_remote')
                """)
        }

        let model = makeModel(probeResults: [true])
        await model.refresh()

        XCTAssertEqual(model.openConflicts.count, 1)
        XCTAssertEqual(model.openConflicts.first?.id, "conflict-open")
    }

    func testLastSuccessfulSyncMergesLocalAndServerFacts() async throws {
        // FR-038: "when did the last successful synchronization happen" — the
        // status surface reports the MAX of this device's last clean cycle and
        // the server-reported value (another device may have synced later).
        let box = ServerLastSyncBox()
        let model = makeModel(probeResults: [true], lastSync: { box.current })
        model.engine.start()

        // A clean cycle (empty outbox, empty pull) sets the local last success.
        try await waitUntil {
            if case .success = self.engine?.state ?? .idle { return true }
            return false
        }
        await model.refresh()
        let localSuccess = try XCTUnwrap(engine?.lastSuccess)
        XCTAssertEqual(model.lastSuccessfulSync, localSuccess)

        // The server reports a LATER sync (another device) → the max wins.
        let later = localSuccess.addingTimeInterval(3600)
        box.set(later)
        await model.refresh()
        XCTAssertEqual(model.lastSuccessfulSync, later)
    }

    func testSyncInProgressIndicatorTracksARunningCycle() async throws {
        // FR-038: in-progress synchronization indicator — true while a cycle
        // runs, false after it completes.
        let puller = GatedPuller()
        let model = makeModel(probeResults: [true], puller: puller)
        model.engine.start()

        // The cycle is in flight (push done, pull blocked on the gate). Sync
        // on the engine's LIVE state — the VM fact is a snapshot read by
        // refresh(), not a live binding.
        try await waitUntil { model.engine.isSyncing }
        await model.refresh()
        XCTAssertTrue(model.syncInProgress)

        await puller.release()
        try await waitUntil { !model.engine.isSyncing }
        await model.refresh()
        XCTAssertFalse(model.syncInProgress)
        if case .success = model.engine.state {} else {
            XCTFail("cycle should complete cleanly, state: \(model.engine.state)")
        }
    }

    // MARK: - FR-040 / US5 AS5: dual-stack, no false "offline" on the surface

    func testDualStackIPv6OnlyPathIsReachableOnTheStatusSurface() async throws {
        // "localhost" resolves to BOTH 127.0.0.1 and ::1 — only the IPv6 path
        // has a listener. The status surface must report reachable (the working
        // path), never a false "offline" (FR-040).
        let listener = LoopbackListener()
        try listener.startIPv6()
        defer { listener.stop() }

        let prober = TCPBackendProber(host: "localhost", port: Int(listener.port), timeout: 2)
        let monitor = ConnectivityMonitor(
            prober: prober, networkChanges: SilentChangeSource(), debounce: .milliseconds(50))
        monitor.start()
        defer { monitor.stop() }

        let model = makeModel(monitor: monitor)
        try await waitUntil { monitor.state == .reachable }
        await model.refresh()

        XCTAssertEqual(model.reachability, .reachable)
    }

    // MARK: - Helpers

    private func insertPendingOutboxRows(count: Int) throws {
        try db.dbQueue.write { database in
            for _ in 0..<count {
                try database.execute(
                    sql: """
                    INSERT INTO sync_outbox (id, idempotency_key, entity_type, entity_id, op,
                                             base_revision, local_revision, status, attempts, created_at)
                    VALUES (?, ?, 'tank', ?, 'delete', 0, 1, 'pending', 0, ?)
                    """,
                    arguments: [UuidV7.new(), UuidV7.new(), UuidV7.new(), "2026-11-16T00:00:00Z"])
            }
        }
    }

    private func makeModel(
        probeResults: [Bool] = [true],
        pusher: any SyncPusher = ScriptedPusher(),
        puller: any SyncPuller = ScriptedPuller(),
        monitor: ConnectivityMonitor? = nil,
        lastSync: @escaping @Sendable () async -> Date? = { nil }
    ) -> SyncStatusViewModel {
        let engine = SyncEngine(
            db: db,
            pushEngine: PushEngine(db: db, pusher: pusher),
            pullEngine: InitialSyncEngine(puller: puller, db: db),
            tokenProvider: { "Bearer test-token" },
            networkChanges: SilentChangeSource(),
            isBackendReachable: { true },
            categories: ["tank", "measurement"],
            sleepFn: { _ in })
        self.engine = engine

        let connectivity: ConnectivityMonitor
        if let monitor {
            connectivity = monitor
        } else {
            connectivity = ConnectivityMonitor(
                prober: ScriptedProber(results: probeResults),
                networkChanges: SilentChangeSource(),
                debounce: .milliseconds(50))
            connectivity.start()
        }

        return SyncStatusViewModel(
            database: db,
            engine: engine,
            connectivity: connectivity,
            serverLastSync: lastSync)
    }

    private struct TestTimeout: Error {}

    private func waitUntil(_ condition: @MainActor () async -> Bool,
                           timeout seconds: Double = 10) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while true {
            if await condition() { return }
            if Date() > deadline { throw TestTimeout() }
            try await Task.sleep(for: .milliseconds(25))
        }
    }

    // MARK: - Seams (scripted probe + server)

    /// Pops scripted results (defaults to true when exhausted). An actor: the
    /// probe is async, so isolation replaces the lock (NSLock is unavailable
    /// in async contexts).
    private actor ScriptedProber: BackendProber {
        private var results: [Bool]

        init(results: [Bool]) { self.results = results }

        func probe() async -> Bool {
            return results.isEmpty ? true : results.removeFirst()
        }
    }

    /// A change source that never emits and never ends — the monitor's first
    /// probe is the only one that runs (deterministic tests, no re-probes).
    private final class SilentChangeSource: NetworkChangeSource, @unchecked Sendable {
        private let stream: AsyncStream<Void>
        /// Retained for the lifetime of the source → the stream never ends.
        private let held: AsyncStream<Void>.Continuation

        init() {
            let (stream, continuation) = AsyncStream.makeStream(of: Void.self)
            self.stream = stream
            self.held = continuation
        }

        func changes() -> AsyncStream<Void> { stream }
    }

    /// Thread-safe holder for the server-reported last sync (test seam).
    private final class ServerLastSyncBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Date?

        var current: Date? {
            lock.lock()
            defer { lock.unlock() }
            return value
        }

        func set(_ date: Date?) {
            lock.lock()
            value = date
            lock.unlock()
        }
    }

    /// Scripted push endpoint (same shape as `SyncEngineTests.ScriptedPusher`).
    private actor ScriptedPusher: SyncPusher {
        private var remainingFailures: Int
        private let failureError: SyncError

        init(failures: Int = 0, error: SyncError = .transport("scripted push failure")) {
            self.remainingFailures = failures
            self.failureError = error
        }

        func push(deviceId: String, items: [SyncPushItem]) async throws -> SyncPushOutcome {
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

    /// Scripted pull endpoint serving an empty complete page (nothing to apply).
    private actor ScriptedPuller: SyncPuller {
        func pullChanges(category: String, cursor: Int64, limit: Int?) async throws -> SyncPullPage {
            SyncPullPage(category: category, changes: [], nextCursor: cursor, complete: true)
        }
    }

    /// A puller that blocks every call on a one-shot gate until `release()`
    /// (same AsyncStream pattern as `SyncProgressViewModelTests.GatedPuller`).
    private actor GatedPuller: SyncPuller {
        private var released = false
        private var gate: AsyncStream<Void>.Continuation?

        func release() {
            released = true
            let gate = self.gate
            self.gate = nil
            gate?.yield(())
            gate?.finish()
        }

        func pullChanges(category: String, cursor: Int64, limit: Int?) async throws -> SyncPullPage {
            if !released {
                let (stream, continuation) = AsyncStream.makeStream(of: Void.self)
                gate = continuation
                for await _ in stream { break }   // suspended until release()
            }
            return SyncPullPage(category: category, changes: [], nextCursor: cursor, complete: true)
        }
    }
}
