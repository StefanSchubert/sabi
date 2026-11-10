import XCTest
import GRDB
@testable import SabiApp

/// Unit tests for the initial-sync progress UI model (spec 008-native-ios-client,
/// T047, FR-012 / US2 AS2).
///
/// Pins the contract between `InitialSyncEngine` and the progress UI:
/// - the overall state machine (idle → inProgress → completed / failed);
/// - per-category rows with applied/total counts, appearing in run order;
/// - progress is visible WHILE the sync runs (the engine runs off-main, FR-006);
/// - `start` is a no-op while a run is in progress (resume goes via checkpoint);
/// - a failed run can be retried and completes.
@MainActor
final class SyncProgressViewModelTests: XCTestCase {

    private var db: AppDatabase!
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sabi-progress-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        db = try AppDatabase(path: tempDir.appendingPathComponent("sabi.sqlite").path)
    }

    override func tearDownWithError() throws {
        db?.close()
        try? FileManager.default.removeItem(at: tempDir)
        db = nil
        try super.tearDownWithError()
    }

    // MARK: - Helpers

    private func change(_ seq: Int64, _ uuid: String, revision: Int64 = 1) -> SyncChange {
        SyncChange(seq: seq, op: "create", entityUuid: uuid, revision: revision,
                   payload: Data(#"{"name":"x"}"#.utf8))
    }

    private func makeModel(puller: any SyncPuller, pageLimit: Int = 500) -> SyncProgressViewModel {
        SyncProgressViewModel(engine: InitialSyncEngine(puller: puller, db: db, pageLimit: pageLimit))
    }

    private struct TestTimeout: Error {}

    /// Polls `condition` on the main actor until it holds or the timeout expires.
    private func waitUntil(_ condition: @MainActor () -> Bool,
                           timeout seconds: Double = 5) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            if Date() > deadline { throw TestTimeout() }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    // MARK: - State machine (FR-012)

    func testInitialModelIsIdleWithNoCategories() {
        let model = makeModel(puller: ScriptedPuller(changes: [:]))
        XCTAssertEqual(model.state, .idle)
        XCTAssertTrue(model.categories.isEmpty)
    }

    func testCompletedRunReportsPerCategoryCountsAndOrder() async throws {
        // Measurement rows carry a full snapshot: the local FK `tank_id → tank`
        // is enforced, and tanks are pulled first (dependency order).
        let measurementChange: (Int64, String) -> SyncChange = { seq, uuid in
            SyncChange(seq: seq, op: "create", entityUuid: uuid, revision: 1,
                       payload: Data(#"{"uuid":"\#(uuid)","tankId":"t-1","parameterRef":"ph","value":8.2,"measuredAt":"2026-11-01T08:00:00Z"}"#.utf8))
        }
        let puller = ScriptedPuller(changes: [
            "tank": [change(1, "t-1"), change(2, "t-2")],
            "measurement": [measurementChange(3, "m-1"), measurementChange(4, "m-2"), measurementChange(5, "m-3")],
        ])
        let model = makeModel(puller: puller)

        model.start(categories: ["tank", "measurement"],
                    totals: ["tank": 2, "measurement": 3])

        try await waitUntil { model.state == .completed }

        XCTAssertEqual(model.categories.map(\.category), ["tank", "measurement"])
        let tank = try XCTUnwrap(model.categories.first { $0.category == "tank" })
        XCTAssertEqual(tank.applied, 2)
        XCTAssertEqual(tank.total, 2)
        XCTAssertTrue(tank.isComplete)
        let measurement = try XCTUnwrap(model.categories.first { $0.category == "measurement" })
        XCTAssertEqual(measurement.applied, 3)
        XCTAssertEqual(measurement.total, 3)
        XCTAssertTrue(measurement.isComplete)

        // The engine actually applied the rows (progress reflects real state).
        let tankCount = try await db.dbQueue.read { d in
            try Int.fetchOne(d, sql: "SELECT COUNT(*) FROM tank")!
        }
        XCTAssertEqual(tankCount, 2)
    }

    func testProgressIsVisibleWhileTheRunIsInFlight() async throws {
        // 4 changes, page size 2 → the first pull yields 2 rows (applied = 2),
        // the second pull is gated until the test has observed the partial state.
        let changes = [change(1, "t-1"), change(2, "t-2"), change(3, "t-3"), change(4, "t-4")]
        let puller = GatedPuller(changes: ["tank": changes], blockAfterCall: 1)
        let model = makeModel(puller: puller, pageLimit: 2)

        model.start(categories: ["tank"], totals: ["tank": 4])

        // The run is in progress AND the first page's progress is already visible
        // — the UI never waits for the whole run to finish (FR-012/FR-006).
        try await waitUntil {
            model.state == .inProgress &&
            (model.categories.first(where: { $0.category == "tank" })?.applied ?? 0) >= 2
        }
        let partial = try XCTUnwrap(model.categories.first { $0.category == "tank" })
        XCTAssertEqual(partial.applied, 2)
        XCTAssertFalse(partial.isComplete)

        // Release the gate — the run completes with the full count.
        puller.release()
        try await waitUntil { model.state == .completed }
        let final = try XCTUnwrap(model.categories.first { $0.category == "tank" })
        XCTAssertEqual(final.applied, 4)
        XCTAssertTrue(final.isComplete)
    }

    func testPullFailureMovesTheModelToFailed() async throws {
        let puller = FailingPuller()
        let model = makeModel(puller: puller)

        model.start(categories: ["tank"])

        try await waitUntil { model.state == .failed }
    }

    func testStartWhileInProgressIsANoOp() async throws {
        let puller = GatedPuller(changes: ["tank": [change(1, "t-1")]], blockAfterCall: 0)
        let model = makeModel(puller: puller)

        model.start(categories: ["tank"])
        try await waitUntil { model.state == .inProgress }

        // A second start (e.g. user re-tapping) must not restart or reset the run.
        model.start(categories: ["measurement"], totals: ["measurement": 99])

        puller.release()
        try await waitUntil { model.state == .completed }

        // Only the first run's category exists — the ignored start had no effect.
        XCTAssertEqual(model.categories.map(\.category), ["tank"])
    }

    func testFailedRunCanBeRetried() async throws {
        let puller = FailOncePuller(changes: ["tank": [change(1, "t-1")]])
        let model = makeModel(puller: puller)

        model.start(categories: ["tank"])
        try await waitUntil { model.state == .failed }

        // Retry: the engine resumes at the checkpoint (nothing applied yet → 0).
        model.start(categories: ["tank"], totals: ["tank": 1])
        try await waitUntil { model.state == .completed }
        let tankCount = try await db.dbQueue.read { d in
            try Int.fetchOne(d, sql: "SELECT COUNT(*) FROM tank")!
        }
        XCTAssertEqual(tankCount, 1)
    }

    // MARK: - Scripted pullers

    /// Serves per-category change logs sliced by cursor (like the real server).
    private final class ScriptedPuller: SyncPuller, @unchecked Sendable {
        private let changes: [String: [SyncChange]]

        init(changes: [String: [SyncChange]]) {
            self.changes = changes
        }

        func pullChanges(category: String, cursor: Int64, limit: Int?) throws -> SyncPullPage {
            let pageLimit = limit ?? 500
            let remaining = (changes[category] ?? []).filter { $0.seq > cursor }
            let page = Array(remaining.prefix(pageLimit))
            guard let last = page.last else {
                return SyncPullPage(category: category, changes: [], nextCursor: cursor, complete: true)
            }
            return SyncPullPage(category: category, changes: page, nextCursor: last.seq,
                                complete: remaining.count <= pageLimit)
        }
    }

    /// Gates the pull once `blockAfterCall` pulls have completed, until `release()`.
    /// The gate is created on the puller side at the moment it engages, so a test
    /// can observe the mid-run state and then unblock deterministically (the gate
    /// is one-shot: after `release()` no further pull blocks).
    private final class GatedPuller: SyncPuller, @unchecked Sendable {
        private let changes: [String: [SyncChange]]
        private let blockAfterCall: Int
        private let lock = NSLock()
        private var completedCalls = 0
        private var released = false
        private var gate: DispatchSemaphore?

        init(changes: [String: [SyncChange]], blockAfterCall: Int) {
            self.changes = changes
            self.blockAfterCall = blockAfterCall
        }

        func release() {
            lock.lock()
            released = true
            let gate = self.gate ?? DispatchSemaphore(value: 0)
            self.gate = gate
            lock.unlock()
            gate.signal()
        }

        func pullChanges(category: String, cursor: Int64, limit: Int?) throws -> SyncPullPage {
            lock.lock()
            let shouldGate = !released && completedCalls >= blockAfterCall
            if shouldGate {
                let gate = self.gate ?? DispatchSemaphore(value: 0)
                self.gate = gate
                lock.unlock()
                gate.wait()   // blocks the background executor, never the main actor
                lock.lock()
            }
            completedCalls += 1
            lock.unlock()

            let pageLimit = limit ?? 500
            let remaining = (changes[category] ?? []).filter { $0.seq > cursor }
            let page = Array(remaining.prefix(pageLimit))
            guard let last = page.last else {
                return SyncPullPage(category: category, changes: [], nextCursor: cursor, complete: true)
            }
            return SyncPullPage(category: category, changes: page, nextCursor: last.seq,
                                complete: remaining.count <= pageLimit)
        }
    }

    /// Always throws — simulates a network failure on the first pull.
    private struct FailingPuller: SyncPuller {
        func pullChanges(category: String, cursor: Int64, limit: Int?) throws -> SyncPullPage {
            throw TestTimeout()
        }
    }

    /// Throws on the first pull only — simulates a transient failure.
    private final class FailOncePuller: SyncPuller, @unchecked Sendable {
        private let changes: [String: [SyncChange]]
        private var failed = false

        init(changes: [String: [SyncChange]]) {
            self.changes = changes
        }

        func pullChanges(category: String, cursor: Int64, limit: Int?) throws -> SyncPullPage {
            if !failed {
                failed = true
                throw TestTimeout()
            }
            let pageLimit = limit ?? 500
            let remaining = (changes[category] ?? []).filter { $0.seq > cursor }
            let page = Array(remaining.prefix(pageLimit))
            guard let last = page.last else {
                return SyncPullPage(category: category, changes: [], nextCursor: cursor, complete: true)
            }
            return SyncPullPage(category: category, changes: page, nextCursor: last.seq,
                                complete: remaining.count <= pageLimit)
        }
    }
}
