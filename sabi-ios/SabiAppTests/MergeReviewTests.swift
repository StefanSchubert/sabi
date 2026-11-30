import XCTest
import GRDB
@testable import SabiApp

/// Unit tests for the account-linking merge review (spec 008-native-ios-client,
/// T067 / US4). The local-first user links an account with existing server data;
/// nothing may be silently overwritten on either side.
///
/// Pins the `MergeReviewViewModel` flow against a scripted backend:
/// - AS1: empty server → local changes are uploaded, NO review, link activated;
/// - AS2: disjoint data → no candidates, union summary, link activated;
/// - sync trigger: the `onLinkActivated` hook fires exactly when the link becomes
///   `active` (no-candidates path, or after a successful resolve) — never on
///   failure or cancel; the app wires it to the first normal sync cycle (AS2/AS5);
/// - AS3: suspected duplicates presented with BOTH versions; the user's decisions
///   are sent verbatim to `POST /merge/resolve` and the link activates on success;
/// - AS4: a `merge_fields` decision carries its field selectors on the wire — the
///   surviving record keeps ONE stable identity (the local UUID) on both clients;
/// - AS6: cancel → link `cancelled`, sync stays disabled (gate closed), local data
///   untouched, and no resolve request is sent;
/// - failures (transport / server error) keep the link in `pending_merge` — retryable.
///
/// The pre-link push runs through the REAL `PushEngine` (scripted `SyncPusher`
/// seam), so outbox routing (acked / pending) is production code.
@MainActor
final class MergeReviewTests: XCTestCase {

    private let baseURL = URL(string: "https://sabi-project.net/sabi")!
    private let deviceId = "0192f3c1-7a2b-7000-8000-0000000000aa"

    private var tempDir: URL!
    private var db: AppDatabase!
    private var transport: ScriptedAuthTransport!
    private var pusher: ScriptedPusher!
    private var viewModel: MergeReviewViewModel!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("merge-review-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        db = try AppDatabase(path: tempDir.appendingPathComponent("sabi.sqlite").path)
        transport = ScriptedAuthTransport()
        let client = SyncClient(
            baseURL: baseURL,
            transport: transport,
            tokenProvider: { "Bearer test-token" })
        pusher = ScriptedPusher { _, items in Self.acceptedOutcome(for: items) }
        viewModel = MergeReviewViewModel(
            client: client,
            pushEngine: PushEngine(db: db, pusher: pusher),
            database: db,
            deviceId: deviceId)
        // The sign-in flow creates the link (T071); the review starts from it.
        try AccountLink.createIfNeeded(deviceId: deviceId, userId: 42, in: db)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
        db = nil
        transport = nil
        pusher = nil
        viewModel = nil
        try super.tearDownWithError()
    }

    // MARK: - Fixtures

    /// Scripted `SyncPusher` — records every batch; the handler decides the outcome.
    /// (Pattern: IdempotencyTests.) `@unchecked Sendable`: all state is lock-guarded.
    final private class ScriptedPusher: SyncPusher, @unchecked Sendable {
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

    /// All-accepted outcome for the given batch (results in batch order). Static +
    /// nonisolated: the `@Sendable` pusher closures must not capture the
    /// (non-Sendable) test case, and they run outside the main actor.
    nonisolated private static func acceptedOutcome(for items: [SyncPushItem], seqBase: Int64 = 1) -> SyncPushOutcome {
        let results = items.enumerated().map { index, item in
            SyncPushResult(idempotencyKey: item.idempotencyKey, status: .accepted,
                           serverRevision: item.localRevision, seq: seqBase + Int64(index),
                           conflictClass: nil, conflictServerRevision: nil,
                           conflictServerPayload: nil, conflictServerTombstone: nil,
                           rejectionCode: nil, rejectionDetail: nil)
        }
        return SyncPushOutcome(results: results, cursor: seqBase + Int64(items.count) - 1)
    }

    /// Seeds a tank domain row + a pending outbox create (production path, one transaction).
    private func enqueueTank(_ tankId: String, name: String) throws {
        try db.dbQueue.write { database in
                try database.execute(
                    sql: "INSERT INTO tank (id, name, volume, revision, deleted) VALUES (?, ?, ?, 1, 0)",
                    arguments: [tankId, name, 250])
                let record = OutboxWriter.OutboxRecord(
                    id: UuidV7.new(), idempotencyKey: "tank-\(tankId)",
                    entityType: "tank", entityId: tankId, op: .create,
                    baseRevision: 0, localRevision: 1)
                try record.insert(database)
            }
        }

    private func enqueueMeasurement(_ measurementId: String, tankId: String) throws {
        try db.dbQueue.write { database in
                try database.execute(
                    sql: """
                        INSERT INTO measurement (id, tank_id, parameter_ref, value, measured_at, revision, deleted)
                        VALUES (?, ?, 'ph', 8.0, '2026-11-01T08:00:00Z', 1, 0)
                        """,
                    arguments: [measurementId, tankId])
                let record = OutboxWriter.OutboxRecord(
                    id: UuidV7.new(), idempotencyKey: "meas-\(measurementId)",
                    entityType: "measurement", entityId: measurementId, op: .create,
                    baseRevision: 0, localRevision: 1)
                try record.insert(database)
            }
        }

    private func outboxStates() throws -> [String] {
        try db.dbQueue.read { database in
                try Row.fetchAll(
                    database, sql: "SELECT status FROM sync_outbox ORDER BY idempotency_key"
                ).map { $0["status"] as? String ?? "" }
            }
        }

    private func linkState() throws -> AccountLink.State? {
        try AccountLink.state(deviceId: deviceId, in: db)
    }

    /// The candidates wire fixture: one tank pair + one fish pair, both snapshots.
    private static let candidatesFixture = #"""
    {
        "candidates": [
          { "localEntityUuid": "0192f3c1-7a2b-7000-8000-0000000000b2",
            "serverEntityUuid": "0192f3c1-7a2b-7000-8000-0000000000b1",
            "entityType": "fish_stock", "similarity": "species+tankName",
            "localSnapshot": { "tankId": "0192f3c1-7a2b-7000-8000-0000000000a3", "role": "Clownfish" },
            "serverSnapshot": { "tankId": "0192f3c1-7a2b-7000-8000-0000000000a1", "role": "clownfish" } },
          { "localEntityUuid": "0192f3c1-7a2b-7000-8000-0000000000a2",
            "serverEntityUuid": "0192f3c1-7a2b-7000-8000-0000000000a1",
            "entityType": "tank", "similarity": "tankName",
            "localSnapshot": { "name": "Reef", "volume": 400 },
            "serverSnapshot": { "name": "Reef", "volume": 200 } }
        ]
      }
    """#

    private static let resolveAppliedFixture = #"""
    {
      "results": [
        { "localEntityUuid": "0192f3c1-7a2b-7000-8000-0000000000a2",
          "serverEntityUuid": "0192f3c1-7a2b-7000-8000-0000000000a1",
          "decision": "keep_local", "applied": true },
        { "localEntityUuid": "0192f3c1-7a2b-7000-8000-0000000000b2",
          "serverEntityUuid": "0192f3c1-7a2b-7000-8000-0000000000b1",
          "decision": "keep_both", "applied": true }
      ],
      "openConflicts": 0
    }
    """#

    // MARK: - AS1: empty server → upload without review

    func testEmptyServerUploadsLocalDataWithoutReview() async throws {
        try enqueueTank("0192f3c1-7a2b-7000-8000-0000000000a1", name: "Reef")
        try enqueueMeasurement("0192f3c1-7a2b-7000-8000-0000000000c1",
                               tankId: "0192f3c1-7a2b-7000-8000-0000000000a1")
        transport.respond(with: .init(status: 200, data: Data(#"{"candidates": []}"#.utf8)))

        await viewModel.start()

        // No review — the link is activated directly (AS1).
        XCTAssertEqual(viewModel.phase, .done)
        XCTAssertNil(viewModel.failureDescription)
        let summary = try XCTUnwrap(viewModel.summary)
        XCTAssertEqual(summary.uploaded, 2)
        XCTAssertEqual(summary.merged, 0)
        XCTAssertEqual(summary.openConflicts, 0)
        // The local changes were pushed through the real outbox (acked).
        XCTAssertEqual(pusher.received.reduce(0) { $0 + $1.items.count }, 2)
        let states = try outboxStates()
        XCTAssertEqual(states, ["acked", "acked"])
        // The account link is active → the sync engine may now run its normal cycle.
        XCTAssertEqual(try linkState(), .active)
        XCTAssertTrue(try SyncGate.isOpen(deviceId: deviceId, in: db))
    }

    // MARK: - AS2: disjoint data → union summary, no review

    func testDisjointDataActivatesWithUnionSummary() async throws {
        // Local side: one tank, two measurements. Server side (scripted): different
        // entities only — detection returns nothing.
        try enqueueTank("0192f3c1-7a2b-7000-8000-0000000000a1", name: "Reef")
        try enqueueMeasurement("0192f3c1-7a2b-7000-8000-0000000000c1",
                               tankId: "0192f3c1-7a2b-7000-8000-0000000000a1")
        try enqueueMeasurement("0192f3c1-7a2b-7000-8000-0000000000c2",
                               tankId: "0192f3c1-7a2b-7000-8000-0000000000a1")
        transport.respond(with: .init(status: 200, data: Data(#"{"candidates": []}"#.utf8)))

        await viewModel.start()

        // Both data sets are combined by the following sync cycle (push + pull);
        // the review surface reports what was uploaded and that nothing was merged.
        XCTAssertEqual(viewModel.phase, .done)
        let summary = try XCTUnwrap(viewModel.summary)
        XCTAssertEqual(summary.uploaded, 3)
        XCTAssertEqual(summary.merged, 0)
        XCTAssertEqual(viewModel.candidates, [])
        XCTAssertEqual(try linkState(), .active)
    }

    // MARK: - onLinkActivated hook (US4 AS2/AS5: sign-in alone triggers the sync)

    /// Counter box — the VM's hook is an ESCAPING closure and cannot capture an
    /// `inout` parameter. Everything runs on the main actor (VM + tests), so no
    /// synchronization is needed.
    final private class ActivationCounter {
        var count = 0
    }

    /// Builds a VM wired to a counter — the same seams as setUp, plus the hook.
    private func makeCountingViewModel() -> (vm: MergeReviewViewModel, counter: ActivationCounter) {
        let counter = ActivationCounter()
        let vm = MergeReviewViewModel(
            client: SyncClient(baseURL: baseURL, transport: transport,
                               tokenProvider: { "Bearer test-token" }),
            pushEngine: PushEngine(db: db, pusher: pusher),
            database: db, deviceId: deviceId,
            onLinkActivated: { counter.count += 1 })
        return (vm, counter)
    }

    func testNoCandidatesActivationFiresOnLinkActivated() async throws {
        let (vm, counter) = makeCountingViewModel()
        try enqueueTank("0192f3c1-7a2b-7000-8000-0000000000a1", name: "Reef")
        transport.respond(with: .init(status: 200, data: Data(#"{"candidates": []}"#.utf8)))

        await vm.start()

        // Nothing to merge — the link activates directly and fires the hook ONCE,
        // which is what kicks off the first normal sync cycle (US4 AS2).
        XCTAssertEqual(vm.phase, .done)
        XCTAssertEqual(counter.count, 1)
    }

    func testConfirmActivationFiresOnLinkActivated() async throws {
        let (vm, counter) = makeCountingViewModel()
        transport.respond(with: .init(status: 200, data: Data(Self.candidatesFixture.utf8)))

        await vm.start()
        XCTAssertEqual(vm.phase, .reviewing)
        // The review phase does NOT activate the link — no hook yet.
        XCTAssertEqual(counter.count, 0)

        transport.respond(with: .init(status: 200, data: Data(Self.resolveAppliedFixture.utf8)))
        await vm.confirm([
            MergeResolution(localEntityUuid: "0192f3c1-7a2b-7000-8000-0000000000a2",
                            serverEntityUuid: "0192f3c1-7a2b-7000-8000-0000000000a1",
                            decision: .keepLocal),
            MergeResolution(localEntityUuid: "0192f3c1-7a2b-7000-8000-0000000000b2",
                            serverEntityUuid: "0192f3c1-7a2b-7000-8000-0000000000b1",
                            decision: .keepBoth),
        ])

        // The hook fires exactly once — after the successful resolve (AS4).
        XCTAssertEqual(vm.phase, .done)
        XCTAssertEqual(counter.count, 1)
    }

    func testOnLinkActivatedDoesNotFireOnFailureOrCancel() async throws {
        let (vm, counter) = makeCountingViewModel()

        // Failure path: the link stays pending_merge — no activation, no hook.
        transport.respond(with: .init(
            status: 403,
            data: Data(#"{"code": "SYNC_UNKNOWN_DEVICE", "detail": "unknown device"}"#.utf8)))
        await vm.start()
        XCTAssertEqual(vm.phase, .failed)
        XCTAssertEqual(counter.count, 0)

        // Cancel path: the review is abandoned — sync stays disabled (AS6).
        transport.respond(with: .init(status: 200, data: Data(Self.candidatesFixture.utf8)))
        await vm.start()
        XCTAssertEqual(vm.phase, .reviewing)
        vm.cancel()
        XCTAssertEqual(counter.count, 0)
    }

    // MARK: - AS3: duplicates presented with both versions, decisions sent verbatim

    func testDuplicatesPresentedWithBothVersionsAndDecisionsSent() async throws {
        transport.respond(with: .init(status: 200, data: Data(Self.candidatesFixture.utf8)))

        await viewModel.start()

        // Both suspected duplicates are shown with both versions (AS3).
        XCTAssertEqual(viewModel.phase, .reviewing)
        XCTAssertEqual(viewModel.candidates.count, 2)
        let tank = try XCTUnwrap(viewModel.candidates.first { $0.entityType == "tank" })
        XCTAssertEqual(tank.localEntityUuid, "0192f3c1-7a2b-7000-8000-0000000000a2")
        XCTAssertEqual(tank.serverEntityUuid, "0192f3c1-7a2b-7000-8000-0000000000a1")
        XCTAssertEqual(tank.similarity, "tankName")
        guard case .object(let local) = tank.localSnapshot,
              case .number(let volume) = local["volume"] else {
            return XCTFail("local snapshot missing")
        }
        XCTAssertEqual(volume, 400)
        guard case .object(let server) = tank.serverSnapshot,
              case .number(let serverVolume) = server["volume"] else {
            return XCTFail("server snapshot missing")
        }
        XCTAssertEqual(serverVolume, 200)

        // The user decides: keep the local tank, keep both fish.
        transport.respond(with: .init(status: 200, data: Data(Self.resolveAppliedFixture.utf8)))
        await viewModel.confirm([
            MergeResolution(localEntityUuid: tank.localEntityUuid,
                            serverEntityUuid: tank.serverEntityUuid,
                            decision: .keepLocal),
            MergeResolution(localEntityUuid: "0192f3c1-7a2b-7000-8000-0000000000b2",
                            serverEntityUuid: "0192f3c1-7a2b-7000-8000-0000000000b1",
                            decision: .keepBoth),
        ])

        XCTAssertEqual(viewModel.phase, .done)
        let summary = try XCTUnwrap(viewModel.summary)
        XCTAssertEqual(summary.merged, 2)
        XCTAssertEqual(summary.openConflicts, 0)
        XCTAssertEqual(try linkState(), .active)

        // The wire request carries deviceId + the decisions verbatim (AS3).
        let body = try resolveRequestBody()
        XCTAssertEqual(body["deviceId"] as? String, deviceId)
        let resolutions = try XCTUnwrap(body["resolutions"] as? [[String: Any]])
        XCTAssertEqual(resolutions.count, 2)
        XCTAssertEqual(resolutions[0]["decision"] as? String, "keep_local")
        XCTAssertEqual(resolutions[0]["localEntityUuid"] as? String, tank.localEntityUuid)
        XCTAssertEqual(resolutions[1]["decision"] as? String, "keep_both")
    }

    // MARK: - AS4: merge_fields carries the field selectors; one stable identity

    func testMergeFieldsDecisionCarriesFieldMerges() async throws {
        transport.respond(with: .init(status: 200, data: Data(Self.candidatesFixture.utf8)))
        await viewModel.start()
        XCTAssertEqual(viewModel.phase, .reviewing)

        transport.respond(with: .init(status: 200, data: Data(Self.resolveAppliedFixture.utf8)))
        await viewModel.confirm([
            MergeResolution(localEntityUuid: "0192f3c1-7a2b-7000-8000-0000000000a2",
                            serverEntityUuid: "0192f3c1-7a2b-7000-8000-0000000000a1",
                            decision: .mergeFields,
                            fieldMerges: ["volume": "remote", "name": "local"]),
            MergeResolution(localEntityUuid: "0192f3c1-7a2b-7000-8000-0000000000b2",
                            serverEntityUuid: "0192f3c1-7a2b-7000-8000-0000000000b1",
                            decision: .keepBoth),
        ])

        XCTAssertEqual(viewModel.phase, .done)
        let body = try resolveRequestBody()
        let resolutions = try XCTUnwrap(body["resolutions"] as? [[String: Any]])
        let mergeFields = try XCTUnwrap(resolutions.first { $0["decision"] as? String == "merge_fields" })
        let fieldMerges = try XCTUnwrap(mergeFields["fieldMerges"] as? [String: String])
        XCTAssertEqual(fieldMerges, ["volume": "remote", "name": "local"])
        // The survivor is the LOCAL uuid — one stable identity on both clients (AS4).
        XCTAssertEqual(mergeFields["localEntityUuid"] as? String, "0192f3c1-7a2b-7000-8000-0000000000a2")
        XCTAssertEqual(try linkState(), .active)
    }

    // MARK: - AS6: cancel → sync disabled, local data untouched

    func testCancelDisablesSyncAndLeavesLocalDataUntouched() async throws {
        try enqueueTank("0192f3c1-7a2b-7000-8000-0000000000a1", name: "Reef")
        transport.respond(with: .init(status: 200, data: Data(Self.candidatesFixture.utf8)))
        await viewModel.start()
        XCTAssertEqual(viewModel.phase, .reviewing)

        viewModel.cancel()

        // Sync stays disabled (AS6): the link is cancelled and the gate is closed.
        XCTAssertEqual(viewModel.phase, .cancelled)
        XCTAssertEqual(try linkState(), .cancelled)
        XCTAssertFalse(try SyncGate.isOpen(deviceId: deviceId, in: db))
        // Local data untouched: the pending change is still queued (not acked, not lost).
        let states = try outboxStates()
        XCTAssertEqual(states, ["pending"])
        // No resolve request was sent — the last call is still the candidates fetch.
        let path = transport.lastRequest?.url?.path ?? ""
        XCTAssertTrue(path.contains("/merge/candidates"), "unexpected last request: \(path)")
    }

    func testCancelledLinkCanBeRearmedForRetry() async throws {
        viewModel.cancel()
        XCTAssertEqual(try linkState(), .cancelled)

        try AccountLink.rearm(deviceId: deviceId, in: db)

        XCTAssertEqual(try linkState(), .pendingMerge)
        XCTAssertFalse(try SyncGate.isOpen(deviceId: deviceId, in: db))
    }

    // MARK: - Failures keep the link pending_merge (retryable)

    func testStartFailureKeepsLinkPending() async throws {
        transport.respond(with: .init(
            status: 403,
            data: Data(#"{"code": "SYNC_UNKNOWN_DEVICE", "detail": "unknown device"}"#.utf8)))

        await viewModel.start()

        XCTAssertEqual(viewModel.phase, .failed)
        XCTAssertFalse(viewModel.failureDescription?.isEmpty ?? true)
        XCTAssertEqual(try linkState(), .pendingMerge)
        XCTAssertFalse(try SyncGate.isOpen(deviceId: deviceId, in: db))
    }

    func testResolveServerErrorKeepsLinkPending() async throws {
        transport.respond(with: .init(status: 200, data: Data(Self.candidatesFixture.utf8)))
        await viewModel.start()
        XCTAssertEqual(viewModel.phase, .reviewing)

        transport.respond(with: .init(
            status: 500,
            data: Data(#"{"code": "INTERNAL_ERROR", "detail": "boom"}"#.utf8)))
        await viewModel.confirm([
            MergeResolution(localEntityUuid: "0192f3c1-7a2b-7000-8000-0000000000a2",
                            serverEntityUuid: "0192f3c1-7a2b-7000-8000-0000000000a1",
                            decision: .keepLocal),
        ])

        // The activation only happens after a successful resolve (AS4).
        XCTAssertEqual(viewModel.phase, .failed)
        XCTAssertEqual(try linkState(), .pendingMerge)
    }

    func testStartStopsWhenPreLinkPushFails() async throws {
        // The outbox is non-empty but the push transport fails — detection must NOT
        // run against a stale server state (the local changes are still pending).
        let failingPusher = ScriptedPusher { _, _ in throw SyncError.transport("offline") }
        viewModel = MergeReviewViewModel(
            client: SyncClient(baseURL: baseURL, transport: transport,
                               tokenProvider: { "Bearer test-token" }),
            pushEngine: PushEngine(db: db, pusher: failingPusher),
            database: db, deviceId: deviceId)
        try enqueueTank("0192f3c1-7a2b-7000-8000-0000000000a1", name: "Reef")
        transport.respond(with: .init(status: 200, data: Data(#"{"candidates": []}"#.utf8)))

        await viewModel.start()

        XCTAssertEqual(viewModel.phase, .failed)
        XCTAssertEqual(try linkState(), .pendingMerge)
        // The candidates endpoint was never called.
        let path = transport.lastRequest?.url?.path ?? ""
        XCTAssertFalse(path.contains("/merge/candidates"), "candidates must not be fetched: \(path)")
        // The change was reverted to pending — nothing lost (FR-029).
        XCTAssertEqual(try outboxStates(), ["pending"])
    }

    // MARK: - Sync gate (US4 AS6 + backward compatibility)

    func testGateIsClosedForPendingMergeLink() throws {
        // setUp created the link as pending_merge.
        XCTAssertEqual(try linkState(), .pendingMerge)
        XCTAssertFalse(try SyncGate.isOpen(deviceId: deviceId, in: db))
    }

    func testGateIsOpenForLegacySessionsWithoutLinkRow() throws {
        // A session from before the linking feature has no account_link row — its
        // sync must keep working (backward compatibility, SC-006).
        let freshDb = try AppDatabase(path: tempDir.appendingPathComponent("legacy.sqlite").path)
        XCTAssertTrue(try SyncGate.isOpen(deviceId: deviceId, in: freshDb))
    }

    func testSignOutRemovesTheLink() async throws {
        // Sign-out unlinks the account: the row is gone, and a re-sign-in starts
        // the linking flow (pending_merge → review) from scratch.
        try AccountLink.delete(deviceId: deviceId, in: db)

        XCTAssertNil(try linkState())
    }

    // MARK: - AccountLink.userId (PII-free identity, T071)

    func testUserIdIsDeterministicAndDistinct() {
        // The JWT has no numeric user-id claim — the link stores a deterministic,
        // PII-free 64-bit derivation of the email (FNV-1a).
        let alice = AccountLink.userId(forEmail: "alice@example.com")
        XCTAssertEqual(alice, AccountLink.userId(forEmail: "alice@example.com"))
        XCTAssertNotEqual(alice, AccountLink.userId(forEmail: "bob@example.com"))
    }

    // MARK: - Helpers

    /// Decodes the last recorded request body (the resolve call).
    private func resolveRequestBody() throws -> [String: Any] {
        let request = try XCTUnwrap(transport.lastRequest)
        let path = request.url?.path ?? ""
        XCTAssertTrue(path.contains("/merge/resolve"), "expected /merge/resolve, got \(path)")
        let body = try XCTUnwrap(request.httpBody)
        return try JSONSerialization.jsonObject(with: body) as? [String: Any] ?? [:]
    }
}
