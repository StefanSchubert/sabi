import XCTest
@testable import SabiApp

/// Unit tests for the sync client (spec 008-native-ios-client, T043).
///
/// Pins contracts/sync-api.md against a scripted backend:
/// - session negotiation (426 `SYNC_VERSION_MISMATCH` → `.versionMismatch`, FR-032);
/// - changes pull (query params, `X-Sabi-Sync-Version` header, ascending-seq page
///   mapping onto the engine's `SyncPullPage`, FR-028);
/// - push (≤ 200 items, per-item idempotency keys in the body, per-item
///   accepted/conflict/rejected outcomes — partial failure is a normal 200);
/// - ack (category → cursor map) and status (server-side state, FR-038/FR-039);
/// - auth: Bearer token on every request; no token → `.notSignedIn` and NO
///   request is sent (FR-047/FR-049); 401/403 → `.unauthorized` (re-auth prompt).
/// - problem JSON `code` is surfaced in `.serverError`; no PII anywhere (FR-051).
final class SyncClientTests: XCTestCase {

    private let baseURL = URL(string: "https://sabi-project.net/sabi")!
    private let token = "Bearer test-token"

    private var transport: ScriptedAuthTransport!
    private var client: SyncClient!

    /// A negotiated session used by the post-session endpoints.
    private let session = SyncSession(
        negotiatedProtocolVersion: "1.0",
        serverTime: nil,
        categories: [],
        backlogPerCategory: [:])

    override func setUpWithError() throws {
        try super.setUpWithError()
        transport = ScriptedAuthTransport()
        client = SyncClient(
            baseURL: baseURL,
            transport: transport,
            tokenProvider: { [token] in token })
    }

    // MARK: - Session (FR-032)

    func testStartSessionNegotiatesVersionAndDecodesState() async throws {
        let payload = #"""
        {
          "negotiatedProtocolVersion": "1.0",
          "serverTime": "2026-11-07T12:00:00Z",
          "categories": [
            { "category": "measurement", "serverCursor": 48211, "pendingRemoteChanges": 37 },
            { "category": "tank", "serverCursor": 12, "pendingRemoteChanges": 0 }
          ],
          "backlogPerCategory": { "measurement": 37, "tank": 0 }
        }
        """#
        transport.respond(with: .init(status: 200, data: Data(payload.utf8)))

        let result = try await client.startSession(
            deviceId: "device-uuid", supportedProtocolVersions: ["1.1", "1.0"])

        XCTAssertEqual(result.negotiatedProtocolVersion, "1.0")
        XCTAssertEqual(result.serverTime, "2026-11-07T12:00:00Z")
        XCTAssertEqual(result.categories.count, 2)
        XCTAssertEqual(result.categories[0].category, "measurement")
        XCTAssertEqual(result.categories[0].serverCursor, 48211)
        XCTAssertEqual(result.categories[0].pendingRemoteChanges, 37)
        XCTAssertEqual(result.backlogPerCategory["measurement"], 37)

        // Request shape: POST to the session endpoint, Bearer token, device id +
        // supported versions in the body; NO X-Sabi-Sync-Version yet (not negotiated).
        let request = try XCTUnwrap(transport.lastRequest)
        XCTAssertEqual(request.url?.absoluteString, "https://sabi-project.net/sabi/api/v1/sync/session")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), token)
        XCTAssertNil(request.value(forHTTPHeaderField: "X-Sabi-Sync-Version"))
        let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: request.httpBody!) as? [String: Any])
        XCTAssertEqual(body["deviceId"] as? String, "device-uuid")
        XCTAssertEqual(body["supportedProtocolVersions"] as? [String], ["1.1", "1.0"])
    }

    func testStartSession426IsVersionMismatch() async {
        let problem = #"{"status":426,"title":"Upgrade Required","code":"SYNC_VERSION_MISMATCH","detail":"No common protocol version"}"#
        transport.respond(with: .init(status: 426, data: Data(problem.utf8)))

        do {
            _ = try await client.startSession(deviceId: "d", supportedProtocolVersions: ["0.9"])
            XCTFail("expected SyncError")
        } catch {
            XCTAssertEqual(error as? SyncError, .versionMismatch)
        }
    }

    func testStartSession401And403AreUnauthorized() async {
        transport.respond(with: .init(status: 401, data: Data()))
        await assertSyncError(.unauthorized, client: client) {
            try await $0.startSession(deviceId: "d", supportedProtocolVersions: ["1.0"])
        }

        transport.respond(with: .init(status: 403, data: Data()))
        await assertSyncError(.unauthorized, client: client) {
            try await $0.startSession(deviceId: "d", supportedProtocolVersions: ["1.0"])
        }
    }

    func testStartSessionUndecodable200IsInvalidResponse() async {
        transport.respond(with: .init(status: 200, data: Data("not-json".utf8)))
        do {
            _ = try await client.startSession(deviceId: "d", supportedProtocolVersions: ["1.0"])
            XCTFail("expected SyncError")
        } catch {
            guard case .invalidResponse = error as? SyncError else {
                return XCTFail("expected .invalidResponse, got \(error)")
            }
        }
    }

    // MARK: - Changes pull (FR-028)

    func testPullChangesSendsQueryAndVersionHeaderAndDecodesPage() async throws {
        let payload = #"""
        {
          "category": "measurement",
          "changes": [
            { "seq": 48212, "op": "create", "entityUuid": "uuid-a", "revision": 3,
              "payload": { "uuid": "uuid-a", "value": 25.5, "active": true } },
            { "seq": 48213, "op": "delete", "entityUuid": "uuid-b", "revision": 7,
              "tombstone": { "deletedAt": "2026-11-07T11:58:00Z", "retentionDays": 180 } }
          ],
          "nextCursor": 48213,
          "complete": false
        }
        """#
        transport.respond(with: .init(status: 200, data: Data(payload.utf8)))

        let page = try await client.pullChanges(
            session: session, category: "measurement", cursor: 48211, limit: 500)

        // Page maps onto the engine's wire type (T046 consumes it directly).
        XCTAssertEqual(page.category, "measurement")
        XCTAssertEqual(page.nextCursor, 48213)
        XCTAssertFalse(page.complete)
        XCTAssertEqual(page.changes.count, 2)

        let create = page.changes[0]
        XCTAssertEqual(create.seq, 48212)
        XCTAssertEqual(create.op, "create")
        XCTAssertEqual(create.entityUuid, "uuid-a")
        XCTAssertEqual(create.revision, 3)
        // The payload is preserved opaquely as a JSON document.
        let payloadObject = try XCTUnwrap(
            create.payload.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] })
        XCTAssertEqual(payloadObject["value"] as? Double, 25.5)
        XCTAssertEqual(payloadObject["active"] as? Bool, true)

        // FR-027: delete carries a tombstone, never a payload.
        let delete = page.changes[1]
        XCTAssertEqual(delete.op, "delete")
        XCTAssertNil(delete.payload)

        // Request shape: query params + the negotiated version header.
        let request = try XCTUnwrap(transport.lastRequest)
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), token)
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Sabi-Sync-Version"), "1.0")
        let url = try XCTUnwrap(request.url)
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        XCTAssertEqual(components?.path, "/sabi/api/v1/sync/changes")
        let query = components?.queryItems ?? []
        XCTAssertTrue(query.contains(URLQueryItem(name: "category", value: "measurement")))
        XCTAssertTrue(query.contains(URLQueryItem(name: "cursor", value: "48211")))
        XCTAssertTrue(query.contains(URLQueryItem(name: "limit", value: "500")))
    }

    func testPullChangesWithoutTokenIsNotSignedInAndSendsNothing() async {
        let offline = SyncClient(
            baseURL: baseURL, transport: transport, tokenProvider: { nil })

        do {
            _ = try await offline.pullChanges(session: session, category: "tank")
            XCTFail("expected SyncError")
        } catch {
            XCTAssertEqual(error as? SyncError, .notSignedIn)
        }
        // Stay local-only: no request left the device (FR-047).
        XCTAssertNil(transport.lastRequest)
    }

    func testPullChangesMapsTransportFailure() async {
        let token = self.token
        let failing = SyncClient(
            baseURL: baseURL, transport: FailingTransport(), tokenProvider: { token })

        do {
            _ = try await failing.pullChanges(session: session, category: "tank")
            XCTFail("expected SyncError")
        } catch {
            guard case .transport = error as? SyncError else {
                return XCTFail("expected .transport, got \(error)")
            }
        }
    }

    // MARK: - Push (FR-021/FR-030)

    func testPushSendsBatchAndDecodesPerItemResults() async throws {
        let payload = #"""
        {
          "results": [
            { "idempotencyKey": "key-1", "status": "accepted", "serverRevision": 1, "seq": 48220 },
            { "idempotencyKey": "key-2", "status": "conflict",
              "conflict": { "class": "C2", "serverRevision": 6,
                            "serverPayload": { "uuid": "uuid-c", "name": "Remote" } } },
            { "idempotencyKey": "key-3", "status": "rejected",
              "code": "VALIDATION_FAILED", "detail": "value out of range" }
          ],
          "cursor": 48220
        }
        """#
        transport.respond(with: .init(status: 200, data: Data(payload.utf8)))

        let items = [
            SyncPushItem(idempotencyKey: "key-1", category: "measurement", op: "create",
                         entityUuid: "uuid-a", baseRevision: 0, localRevision: 1,
                         payload: Data(#"{"uuid":"uuid-a","value":25}"#.utf8)),
            SyncPushItem(idempotencyKey: "key-2", category: "tank", op: "update",
                         entityUuid: "uuid-b", baseRevision: 4, localRevision: 5,
                         payload: Data(#"{"uuid":"uuid-b","name":"Local"}"#.utf8)),
            SyncPushItem(idempotencyKey: "key-3", category: "tank", op: "delete",
                         entityUuid: "uuid-c", baseRevision: 4, localRevision: 5,
                         payload: nil)]

        // Partial failure is a normal 200 — the call succeeds, per-item status decides.
        let outcome = try await client.push(session: session, deviceId: "device-uuid", items: items)

        XCTAssertEqual(outcome.cursor, 48220)
        XCTAssertEqual(outcome.results.count, 3)

        let accepted = outcome.results[0]
        XCTAssertEqual(accepted.status, .accepted)
        XCTAssertEqual(accepted.serverRevision, 1)
        XCTAssertEqual(accepted.seq, 48220)

        let conflict = outcome.results[1]
        XCTAssertEqual(conflict.status, .conflict)
        XCTAssertEqual(conflict.conflictClass, "C2")
        XCTAssertEqual(conflict.conflictServerRevision, 6)
        let serverPayload = try XCTUnwrap(
            conflict.conflictServerPayload.flatMap {
                try? JSONSerialization.jsonObject(with: $0) as? [String: Any] })
        XCTAssertEqual(serverPayload["name"] as? String, "Remote")

        let rejected = outcome.results[2]
        XCTAssertEqual(rejected.status, .rejected)
        XCTAssertEqual(rejected.rejectionCode, "VALIDATION_FAILED")
        XCTAssertEqual(rejected.rejectionDetail, "value out of range")

        // Request shape: device id + per-item idempotency keys in the body;
        // delete omits the payload (FR-027); version header present.
        let request = try XCTUnwrap(transport.lastRequest)
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Sabi-Sync-Version"), "1.0")
        let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: request.httpBody!) as? [String: Any])
        XCTAssertEqual(body["deviceId"] as? String, "device-uuid")
        let batch = try XCTUnwrap(body["batch"] as? [[String: Any]])
        XCTAssertEqual(batch.count, 3)
        XCTAssertEqual(batch[0]["idempotencyKey"] as? String, "key-1")
        XCTAssertEqual(batch[0]["op"] as? String, "create")
        XCTAssertEqual(batch[0]["baseRevision"] as? Int64, 0)
        XCTAssertNotNil(batch[0]["payload"])
        XCTAssertNil(batch[2]["payload"], "delete must not carry a payload")
    }

    func testPushRejectsBatchOver200Items() async {
        let items = (1...201).map { index in
            SyncPushItem(idempotencyKey: "key-\(index)", category: "measurement", op: "create",
                         entityUuid: "uuid-\(index)", baseRevision: 0, localRevision: 1, payload: nil)
        }

        do {
            _ = try await client.push(session: session, deviceId: "d", items: items)
            XCTFail("expected SyncError")
        } catch {
            XCTAssertEqual(error as? SyncError, .batchTooLarge(201))
        }
        XCTAssertNil(transport.lastRequest, "over-cap batch must not be sent")
    }

    func testPush403IsUnauthorized() async {
        transport.respond(with: .init(status: 403, data: Data()))
        let session = self.session
        await assertSyncError(.unauthorized, client: client) {
            try await $0.push(session: session, deviceId: "d", items: [
                SyncPushItem(idempotencyKey: "k", category: "tank", op: "create",
                             entityUuid: "u", baseRevision: 0, localRevision: 1, payload: nil)])
        }
    }

    // MARK: - Ack (R6)

    func testAckSendsCategoryCursorsAndDecodesAcknowledged() async throws {
        transport.respond(with: .init(status: 200, data: Data(#"{"acknowledged":true}"#.utf8)))

        let acknowledged = try await client.ack(
            session: session, deviceId: "device-uuid",
            categories: ["measurement": 48213, "tank": 12])

        XCTAssertTrue(acknowledged)
        let request = try XCTUnwrap(transport.lastRequest)
        XCTAssertEqual(request.url?.absoluteString, "https://sabi-project.net/sabi/api/v1/sync/ack")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Sabi-Sync-Version"), "1.0")
        let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: request.httpBody!) as? [String: Any])
        XCTAssertEqual(body["deviceId"] as? String, "device-uuid")
        let categories = try XCTUnwrap(body["categories"] as? [String: Int64])
        XCTAssertEqual(categories["measurement"], 48213)
        XCTAssertEqual(categories["tank"], 12)
    }

    // MARK: - Status (FR-038/FR-039)

    func testStatusDecodesServerState() async throws {
        let payload = #"""
        {
          "lastSuccessfulSync": "2026-11-07T11:45:00Z",
          "remotePendingPerCategory": { "measurement": 37 },
          "openConflicts": 2,
          "protocolVersion": "1.0"
        }
        """#
        transport.respond(with: .init(status: 200, data: Data(payload.utf8)))

        let status = try await client.status(session: session)

        XCTAssertEqual(status.lastSuccessfulSync, "2026-11-07T11:45:00Z")
        XCTAssertEqual(status.remotePendingPerCategory["measurement"], 37)
        XCTAssertEqual(status.openConflicts, 2)
        XCTAssertEqual(status.protocolVersion, "1.0")
        let request = try XCTUnwrap(transport.lastRequest)
        XCTAssertEqual(request.url?.absoluteString, "https://sabi-project.net/sabi/api/v1/sync/status")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Sabi-Sync-Version"), "1.0")
    }

    // MARK: - Error mapping

    func testServerErrorCarriesProblemCode() async {
        let problem = #"{"status":500,"title":"Internal Server Error","code":"SYNC_INTERNAL","detail":"boom"}"#
        transport.respond(with: .init(status: 500, data: Data(problem.utf8)))

        do {
            _ = try await client.status(session: session)
            XCTFail("expected SyncError")
        } catch {
            XCTAssertEqual(error as? SyncError, .serverError(500, code: "SYNC_INTERNAL"))
        }
    }

    // MARK: - Reference refresh (FR-009)

    func testReferenceSendsKindAndSinceRevisionWithVersionHeader() async throws {
        let payload = #"""
        {
          "entries": [
            { "uuid": "u-1", "name": "Celsius", "symbol": "°C", "serverRevision": 1700000000 },
            { "uuid": "u-2", "name": null, "symbol": "%", "serverRevision": 1700000001 }
          ],
          "complete": true
        }
        """#
        transport.respond(with: .init(status: 200, data: Data(payload.utf8)))

        let page = try await client.reference(session: session, kind: "unit", sinceRevision: 1699999999)

        XCTAssertEqual(page.entries.count, 2)
        XCTAssertTrue(page.complete)
        let request = try XCTUnwrap(transport.lastRequest)
        XCTAssertEqual(request.url?.absoluteString,
                       "https://sabi-project.net/sabi/api/v1/sync/reference?kind=unit&sinceRevision=1699999999")
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), token)
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Sabi-Sync-Version"), "1.0")
    }

    func testReference401IsUnauthorized() async {
        transport.respond(with: .init(status: 401, data: Data()))
        let session = self.session
        await assertSyncError(.unauthorized, client: client) {
            try await $0.reference(session: session, kind: "unit")
        }
    }

    func testReferenceUndecodable200IsInvalidResponse() async {
        transport.respond(with: .init(status: 200, data: Data("not-json".utf8)))
        do {
            _ = try await client.reference(session: session, kind: "unit")
            XCTFail("expected SyncError")
        } catch {
            guard case .invalidResponse = error as? SyncError else {
                return XCTFail("expected .invalidResponse, got \(error)")
            }
        }
    }

    // MARK: - Token renewal (sliding TTL, FR-047)

    /// Records the `(sent, renewed)` pairs the client forwards to the refresher.
    private final class RenewalRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var recorded: [(String, String)] = []

        var calls: [(String, String)] {
            lock.lock(); defer { lock.unlock() }
            return recorded
        }

        func record(_ sent: String, _ renewed: String) {
            lock.lock(); defer { lock.unlock() }
            recorded.append((sent, renewed))
        }
    }

    private func clientWithRefresher(_ recorder: RenewalRecorder) -> SyncClient {
        let token = self.token
        return SyncClient(
            baseURL: baseURL,
            transport: transport,
            tokenProvider: { token },
            tokenRefresher: recorder.record)
    }

    /// A minimal decodable 200 session payload.
    private let renewalSessionPayload = Data(#"{"negotiatedProtocolVersion":"1"}"#.utf8)

    func testRenewedTokenIn200ResponseIsForwardedToRefresher() async throws {
        let recorder = RenewalRecorder()
        transport.respond(with: .init(
            status: 200, data: renewalSessionPayload,
            headers: ["Authorization": "Bearer renewed-token"]))

        _ = try await clientWithRefresher(recorder)
            .startSession(deviceId: "d", supportedProtocolVersions: ["1.0"])

        // (tokenSent, tokenRenewed) — the wiring persists only if the stored
        // credential still matches `tokenSent`.
        let calls = recorder.calls
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls.first?.0, token)
        XCTAssertEqual(calls.first?.1, "Bearer renewed-token")
    }

    func testEchoedTokenDoesNotTriggerRefresher() async {
        let recorder = RenewalRecorder()
        // The backend re-issues per request, but within the same second the
        // JWT (exp granularity) can be byte-identical — an echo is a no-op.
        transport.respond(with: .init(
            status: 200, data: renewalSessionPayload,
            headers: ["Authorization": token]))

        _ = try? await clientWithRefresher(recorder)
            .startSession(deviceId: "d", supportedProtocolVersions: ["1.0"])

        XCTAssertEqual(recorder.calls.count, 0)
    }

    func testErrorResponseDoesNotTriggerRefresher() async {
        let recorder = RenewalRecorder()
        transport.respond(with: .init(
            status: 401, data: Data(),
            headers: ["Authorization": "Bearer renewed-token"]))

        let client = clientWithRefresher(recorder)
        await assertSyncError(.unauthorized, client: client) {
            try await $0.startSession(deviceId: "d", supportedProtocolVersions: ["1.0"])
        }

        // A 401 response must never persist a token — the session is unusable.
        XCTAssertEqual(recorder.calls.count, 0)
    }

    func testMissingHeaderDoesNotTriggerRefresher() async throws {
        let recorder = RenewalRecorder()
        transport.respond(with: .init(status: 200, data: renewalSessionPayload))

        _ = try await clientWithRefresher(recorder)
            .startSession(deviceId: "d", supportedProtocolVersions: ["1.0"])

        XCTAssertEqual(recorder.calls.count, 0)
    }

    // MARK: - Helpers

    private func assertSyncError(
        _ expected: SyncError,
        client: SyncClient,
        file: StaticString = #filePath, line: UInt = #line,
        _ call: @Sendable (SyncClient) async throws -> Void
    ) async {
        do {
            try await call(client)
            XCTFail("expected \(expected)", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? SyncError, expected, file: file, line: line)
        }
    }

    private struct FailingTransport: AuthTransport {
        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            throw URLError(.notConnectedToInternet)
        }
    }
}
