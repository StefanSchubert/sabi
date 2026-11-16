import XCTest
import GRDB
@testable import SabiApp

/// Unit tests for the resumable initial sync engine (spec 008-native-ios-client, T037).
///
/// Pins the contract of `InitialSyncEngine` (T046) for FR-012 / US2 AS3/AS5:
/// - categories are processed in the given order (dependency order — parents before children)
/// - the pull cursor is read from `sync_checkpoint` (0 if absent); each pulled page is
///   applied in ONE transaction (upsert by entity id + checkpoint advance)
/// - an interrupted run resumes from the checkpoint — completed pages are NOT
///   re-downloaded (SC-003)
/// - a completed category is re-checked with one catch-up pull on re-run; the re-run
///   applies no duplicates (US2 AS5)
/// - an overlapping re-served page is absorbed by the upsert (no duplicates)
/// - `onProgress` fires after each applied page; the last event per category is `isComplete`
/// - a pull failure propagates as thrown; the checkpoint stays at the last fully applied page
///
/// Written FIRST: these tests fail until the sync wire types + engine (T046) exist.
/// Expected API:
/// ```swift
/// struct SyncChange   { seq: Int64, op: String, entityUuid: String, revision: Int64, payload: Data? }
/// struct SyncPullPage { category: String, changes: [SyncChange], nextCursor: Int64, complete: Bool }
/// struct SyncProgress { category: String, applied: Int64, total: Int64, isComplete: Bool }
/// protocol SyncPuller { func pullChanges(category: String, cursor: Int64, limit: Int?) async throws -> SyncPullPage }
/// InitialSyncEngine(puller:db:pageLimit: = 500).run(categories:totals:onProgress:) async throws
/// ```
final class InitialSyncResumeTests: XCTestCase {

    private var db: AppDatabase!
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        // Temp file (not :memory:) — WAL mode cannot be activated on in-memory DBs.
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sabi-sync-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        db = try AppDatabase(path: tempDir.appendingPathComponent("sabi.sqlite").path)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
        db = nil
        try super.tearDownWithError()
    }

    // MARK: - Fake data (canonical documents per sync-protocol.md §3.1)

    private let tankA = "0192f3c1-7a2b-7000-8000-0000000000a1"
    private let tankB = "0192f3c1-7a2b-7000-8000-0000000000a2"
    private let meas1 = "0192f3c1-7a2b-7000-8000-0000000000b1"
    private let meas2 = "0192f3c1-7a2b-7000-8000-0000000000b2"
    private let meas3 = "0192f3c1-7a2b-7000-8000-0000000000b3"

    /// Tanks first: `measurement.tank_id` is an enforced local FK — children must not be
    /// applied before their parent exists (dependency order).
    private var tankChanges: [SyncChange] {
        [
            SyncChange(seq: 1, op: "create", entityUuid: tankA, revision: 1,
                       payload: json(#"{"uuid":"\#(tankA)","name":"Reef Tank","volume":250}"#)),
            SyncChange(seq: 2, op: "create", entityUuid: tankB, revision: 1,
                       payload: json(#"{"uuid":"\#(tankB)","name":"Nano Tank","volume":30}"#)),
            // Same uuid, higher revision → upsert-update path.
            SyncChange(seq: 3, op: "update", entityUuid: tankA, revision: 2,
                       payload: json(#"{"uuid":"\#(tankA)","name":"Reef Tank 2.0","volume":250}"#)),
        ]
    }

    private var measurementChanges: [SyncChange] {
        [
            SyncChange(seq: 4, op: "create", entityUuid: meas1, revision: 1,
                       payload: json(#"{"uuid":"\#(meas1)","tankId":"\#(tankA)","parameterRef":"ph","value":8.2,"measuredAt":"2026-11-01T08:00:00Z"}"#)),
            SyncChange(seq: 5, op: "create", entityUuid: meas2, revision: 1,
                       payload: json(#"{"uuid":"\#(meas2)","tankId":"\#(tankB)","parameterRef":"ph","value":8.0,"measuredAt":"2026-11-01T08:05:00Z"}"#)),
            SyncChange(seq: 6, op: "create", entityUuid: meas3, revision: 1,
                       payload: json(#"{"uuid":"\#(meas3)","tankId":"\#(tankA)","parameterRef":"salinity","value":35.0,"measuredAt":"2026-11-02T08:00:00Z"}"#)),
        ]
    }

    private var serverChanges: [String: [SyncChange]] {
        ["tank": tankChanges, "measurement": measurementChanges]
    }

    private var totals: [String: Int64] { ["tank": 3, "measurement": 3] }

    private func json(_ string: String) -> Data {
        string.data(using: .utf8)!
    }

    // MARK: - Helpers

    private func count(_ table: String) throws -> Int {
        try db.dbQueue.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \(table)") ?? -1
        }
    }

    private func checkpoint(_ category: String) throws -> Int64? {
        try db.dbQueue.read { db in
            try Row.fetchOne(db, sql: "SELECT cursor FROM sync_checkpoint WHERE category = ?",
                             arguments: [category])?["cursor"] as? Int64
        }
    }

    private func tankRow(_ id: String) throws -> Row? {
        try db.dbQueue.read { db in
            try Row.fetchOne(db, sql: "SELECT * FROM tank WHERE id = ?", arguments: [id])
        }
    }

    private func measurementRow(_ id: String) throws -> Row? {
        try db.dbQueue.read { db in
            try Row.fetchOne(db, sql: "SELECT * FROM measurement WHERE id = ?", arguments: [id])
        }
    }

    // MARK: - Fakes

    private enum ScriptedPullError: Error, Equatable { case network }

    /// A scripted stand-in for the pull endpoint: holds the full per-category change log
    /// (ascending `seq`) and slices it by the requested cursor — exactly like the real
    /// server (`cursor` = last acknowledged, strict `>`; contracts/sync-api.md). Every
    /// call is recorded so tests can assert what was (re-)downloaded. `@unchecked Sendable`
    /// because the engine may run off-main (T047) while tests drive it from one thread.
    private final class ScriptedPuller: SyncPuller, @unchecked Sendable {
        struct Call: Equatable { let category: String; let cursor: Int64 }

        private(set) var calls: [Call] = []
        private let changes: [String: [SyncChange]]
        private let failAfterSuccessfulCalls: Int?
        private var successfulCalls = 0

        init(changes: [String: [SyncChange]], failAfterSuccessfulCalls: Int? = nil) {
            self.changes = changes
            self.failAfterSuccessfulCalls = failAfterSuccessfulCalls
        }

        func pullChanges(category: String, cursor: Int64, limit: Int?) async throws -> SyncPullPage {
            calls.append(Call(category: category, cursor: cursor))
            if let failAfter = failAfterSuccessfulCalls, successfulCalls >= failAfter {
                throw ScriptedPullError.network
            }
            successfulCalls += 1
            let remaining = (changes[category] ?? []).filter { $0.seq > cursor }
            let pageLimit = limit ?? 500
            let page = Array(remaining.prefix(pageLimit))
            guard let last = page.last else {
                // Nothing left for this category: empty, complete page (catch-up result).
                return SyncPullPage(category: category, changes: [], nextCursor: cursor, complete: true)
            }
            return SyncPullPage(category: category, changes: page, nextCursor: last.seq,
                                complete: remaining.count <= pageLimit)
        }
    }

    /// Always serves the same complete page regardless of the requested cursor — simulates
    /// a server re-serving an already-acked range (overlap).
    private struct FixedPagePuller: SyncPuller {
        private let page: SyncPullPage
        init(page: SyncPullPage) { self.page = page }
        func pullChanges(category: String, cursor: Int64, limit: Int?) async throws -> SyncPullPage { page }
    }

    // MARK: - Happy path

    func testHappyPathAppliesAllCategoriesInDependencyOrder() async throws {
        let puller = ScriptedPuller(changes: serverChanges)
        try await InitialSyncEngine(puller: puller, db: db, pageLimit: 2)
            .run(categories: ["tank", "measurement"], totals: totals)

        // All rows applied, FKs intact (tanks before measurements).
        XCTAssertEqual(try count("tank"), 2)
        XCTAssertEqual(try count("measurement"), 3)

        // The update op (seq 3, rev 2) overwrote the create for tank A.
        let rowA = try tankRow(tankA)
        XCTAssertEqual(rowA?["name"] as? String, "Reef Tank 2.0")
        XCTAssertEqual(rowA?["revision"] as? Int64, 2)

        // A measurement references its tank by UUID (offline FK).
        let rowM1 = try measurementRow(meas1)
        XCTAssertEqual(rowM1?["tank_id"] as? String, tankA)
        XCTAssertEqual(rowM1?["parameter_ref"] as? String, "ph")
        XCTAssertEqual(rowM1?["value"] as? Double, 8.2)

        // Checkpoints advanced to the last seq of each category.
        XCTAssertEqual(try checkpoint("tank"), 3)
        XCTAssertEqual(try checkpoint("measurement"), 6)

        // Exact pull sequence: tanks first (dependency order), paged with pageLimit 2.
        XCTAssertEqual(puller.calls, [
            .init(category: "tank", cursor: 0),
            .init(category: "tank", cursor: 2),
            .init(category: "measurement", cursor: 0),
            .init(category: "measurement", cursor: 5),
        ])
    }

    // MARK: - Interruption & resume (FR-012, SC-003)

    func testInterruptedRunResumesFromCheckpointWithoutReDownload() async throws {
        // Run 1: the network dies after 3 successful pulls — tanks complete, first
        // measurement page applied, second in flight.
        let puller1 = ScriptedPuller(changes: serverChanges, failAfterSuccessfulCalls: 3)
        let engine = InitialSyncEngine(puller: puller1, db: db, pageLimit: 2)
        do {
            try await engine.run(categories: ["tank", "measurement"], totals: totals)
            XCTFail("expected the puller's network error to propagate")
        } catch {
            XCTAssertEqual(error as? ScriptedPullError, .network)   // puller's error propagates
        }

        // State after the interruption: everything up to the last fully applied page is durable.
        XCTAssertEqual(try count("tank"), 2)
        XCTAssertEqual(try count("measurement"), 2)      // meas3 was never downloaded
        XCTAssertEqual(try checkpoint("tank"), 3)
        XCTAssertEqual(try checkpoint("measurement"), 5) // last fully applied page

        // Run 2 (network recovered): resumes from the checkpoints — completed parts
        // are NOT re-downloaded.
        let puller2 = ScriptedPuller(changes: serverChanges)
        try await InitialSyncEngine(puller: puller2, db: db, pageLimit: 2)
            .run(categories: ["tank", "measurement"], totals: totals)

        XCTAssertEqual(puller2.calls, [
            .init(category: "tank", cursor: 3),          // catch-up pull — nothing new
            .init(category: "measurement", cursor: 5),   // resume from checkpoint, NOT 0
        ])

        XCTAssertEqual(try count("tank"), 2)             // no duplicates
        XCTAssertEqual(try count("measurement"), 3)      // meas3 arrived exactly once
        XCTAssertEqual(try checkpoint("measurement"), 6)
    }

    // MARK: - Re-run idempotency (US2 AS5)

    func testCompletedRunIsIdempotentOnReRun() async throws {
        try await InitialSyncEngine(puller: ScriptedPuller(changes: serverChanges), db: db, pageLimit: 2)
            .run(categories: ["tank", "measurement"], totals: totals)

        // Re-run: one catch-up pull per category, both empty + complete → nothing applied.
        let puller = ScriptedPuller(changes: serverChanges)
        try await InitialSyncEngine(puller: puller, db: db, pageLimit: 2)
            .run(categories: ["tank", "measurement"], totals: totals)

        XCTAssertEqual(puller.calls, [
            .init(category: "tank", cursor: 3),
            .init(category: "measurement", cursor: 6),
        ])
        XCTAssertEqual(try count("tank"), 2)             // unchanged — no duplicates
        XCTAssertEqual(try count("measurement"), 3)      // unchanged
        XCTAssertEqual(try checkpoint("tank"), 3)        // unchanged
        XCTAssertEqual(try checkpoint("measurement"), 6) // unchanged
    }

    // MARK: - Overlap absorption

    func testOverlappingReServedPageIsAbsorbedWithoutDuplicates() async throws {
        let page = SyncPullPage(category: "tank",
                                changes: [tankChanges[0], tankChanges[1]],   // seq 1 + 2
                                nextCursor: 2, complete: true)

        try await InitialSyncEngine(puller: FixedPagePuller(page: page), db: db)
            .run(categories: ["tank"])
        XCTAssertEqual(try count("tank"), 2)

        // Re-run: the same page is served again for cursor 2 — the upsert by id absorbs it.
        try await InitialSyncEngine(puller: FixedPagePuller(page: page), db: db)
            .run(categories: ["tank"])
        XCTAssertEqual(try count("tank"), 2)             // still exactly 2 rows
    }

    // MARK: - Progress reporting

    func testProgressEventsFollowCategoryOrderAndCompleteLast() async throws {
        var events: [SyncProgress] = []
        try await InitialSyncEngine(puller: ScriptedPuller(changes: serverChanges), db: db, pageLimit: 2)
            .run(categories: ["tank", "measurement"], totals: totals) { events.append($0) }

        // One event per applied page (cumulative `applied` within the run); the last
        // event per category reports `isComplete` from the page's `complete` flag.
        XCTAssertEqual(events, [
            SyncProgress(category: "tank", applied: 2, total: 3, isComplete: false),
            SyncProgress(category: "tank", applied: 3, total: 3, isComplete: true),
            SyncProgress(category: "measurement", applied: 2, total: 3, isComplete: false),
            SyncProgress(category: "measurement", applied: 3, total: 3, isComplete: true),
        ])
    }
}
