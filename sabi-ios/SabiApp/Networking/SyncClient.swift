import Foundation

/// Sync client (T043) — the versioned sync REST API (contracts/sync-api.md).
///
/// Stateless over the shared `AuthTransport` seam: every call resolves the Bearer
/// token via `tokenProvider` (production wires `TokenManager.ensureToken(online:)`;
/// FR-049: the server always resolves the acting user from the JWT) and every call
/// after session negotiation sends `X-Sabi-Sync-Version` (FR-032).
///
/// Endpoints:
/// - `POST api/v1/sync/session` — protocol version negotiation; 426 → `.versionMismatch`
/// - `GET  api/v1/sync/changes` — paginated pull (cursor + limit, ascending `seq`)
/// - `POST api/v1/sync/push`    — batch ≤ 200 items, per-item accepted/conflict/rejected
/// - `POST api/v1/sync/ack`     — advance this device's pull position (R6)
/// - `GET  api/v1/sync/status`  — server-side sync state (FR-038/FR-039)
/// - `GET  api/v1/sync/reference` — read-only reference refresh (FR-009)
///
/// Errors are problem JSON (`application/problem+json`) with a machine-readable
/// `code`; the client maps them to typed, PII-free failures (FR-051). Idempotency
/// is per push item (`idempotencyKey` in the body — FR-019/FR-029).
/// `pullChanges` returns the engine's `SyncPullPage`, so an adapter can bridge
/// directly to `InitialSyncEngine`'s `SyncPuller` seam.
struct SyncClient: Sendable {

    static let syncVersionHeader = "X-Sabi-Sync-Version"
    /// Push batch cap (sync-protocol.md §8) — keeps the partial-failure blast radius small.
    static let maxPushBatchSize = 200

    /// Backend base URL including the `/sabi` context path.
    let baseURL: URL
    let transport: any AuthTransport
    /// Resolves the Bearer token for a call (already prefixed, FR-046); nil = stay local-only.
    let tokenProvider: @Sendable () async -> String?
    /// Receives the backend's re-issued Bearer token (sliding TTL, FR-047):
    /// the server re-issues the JWT on every authenticated 2xx response, and
    /// this closure persists it so a long-lived session outlives the token TTL
    /// (mirrors the webclient). Called with `(tokenSent, tokenRenewed)` — the
    /// sent-token argument lets the wiring drop stale responses after sign-out.
    /// Optional: tests and local-only runs omit it.
    let tokenRefresher: (@Sendable (String, String) -> Void)?

    init(
        baseURL: URL,
        transport: any AuthTransport,
        tokenProvider: @escaping @Sendable () async -> String?,
        tokenRefresher: (@Sendable (String, String) -> Void)? = nil
    ) {
        self.baseURL = baseURL
        self.transport = transport
        self.tokenProvider = tokenProvider
        self.tokenRefresher = tokenRefresher
    }

    // MARK: - Session (FR-032)

    /// Negotiates the protocol version and returns the server's per-category
    /// cursors + backlog. 426 (`SYNC_VERSION_MISMATCH`) → `.versionMismatch`:
    /// the caller must stop syncing and show "app update required" (FR-032).
    func startSession(deviceId: String, supportedProtocolVersions: [String]) async throws -> SyncSession {
        let body = try JSONSerialization.data(withJSONObject: [
            "deviceId": deviceId,
            "supportedProtocolVersions": supportedProtocolVersions])
        let request = try await authorizedRequest(
            url: baseURL.appendingPathComponent("api/v1/sync/session"),
            method: "POST", version: nil, body: body)

        let (data, response) = try await send(request)
        try checkStatus(response, data: data)

        struct SessionDTO: Decodable {
            let negotiatedProtocolVersion: String
            let serverTime: String?
            let categories: [CategoryDTO]?
            let backlogPerCategory: [String: Int64]?

            struct CategoryDTO: Decodable {
                let category: String
                let serverCursor: Int64
                let pendingRemoteChanges: Int64
            }
        }
        do {
            let dto = try JSONDecoder().decode(SessionDTO.self, from: data)
            return SyncSession(
                negotiatedProtocolVersion: dto.negotiatedProtocolVersion,
                serverTime: dto.serverTime,
                categories: dto.categories?.map {
                    SyncCategoryStatus(
                        category: $0.category,
                        serverCursor: $0.serverCursor,
                        pendingRemoteChanges: $0.pendingRemoteChanges)
                } ?? [],
                backlogPerCategory: dto.backlogPerCategory ?? [:])
        } catch {
            throw SyncError.invalidResponse("session response not decodable")
        }
    }

    // MARK: - Changes pull (FR-028)

    /// Pulls one page of remote changes for `category` strictly after `cursor`
    /// (ascending `seq`; idempotent re-pull). `limit` nil → server default 500
    /// (cap 2000). Returns the engine's `SyncPullPage` directly.
    func pullChanges(
        session: SyncSession,
        category: String,
        cursor: Int64 = 0,
        limit: Int? = nil
    ) async throws -> SyncPullPage {
        var items = [
            URLQueryItem(name: "category", value: category),
            URLQueryItem(name: "cursor", value: String(cursor))]
        if let limit { items.append(URLQueryItem(name: "limit", value: String(limit))) }
        guard var components = URLComponents(
            url: baseURL.appendingPathComponent("api/v1/sync/changes"),
            resolvingAgainstBaseURL: false) else {
            throw SyncError.transport("invalid URL")
        }
        components.queryItems = items
        guard let url = components.url else { throw SyncError.transport("invalid URL") }

        let request = try await authorizedRequest(
            url: url, method: "GET", version: session.negotiatedProtocolVersion, body: nil)
        let (data, response) = try await send(request)
        try checkStatus(response, data: data)

        struct ChangeDTO: Decodable {
            let seq: Int64
            let op: String
            let entityUuid: String
            let revision: Int64
            /// Opaque entity document; absent for `op=delete` (FR-027).
            let payload: JSONValue?
            /// Tombstone metadata for `op=delete` (sync-protocol.md §3.2) —
            /// optional on the wire until the server attaches it (FR-027).
            let tombstone: TombstoneDTO?

            struct TombstoneDTO: Decodable {
                let deletedAt: String?
                let retentionDays: Int?
            }
        }
        struct ChangesDTO: Decodable {
            let category: String
            let changes: [ChangeDTO]
            let nextCursor: Int64
            let complete: Bool
        }
        do {
            let dto = try JSONDecoder().decode(ChangesDTO.self, from: data)
            return SyncPullPage(
                category: dto.category,
                changes: dto.changes.map { change in
                    SyncChange(
                        seq: change.seq,
                        op: change.op,
                        entityUuid: change.entityUuid,
                        revision: change.revision,
                        payload: change.payload?.data(),
                        tombstone: change.tombstone.map {
                            SyncTombstoneInfo(
                                deletedAt: $0.deletedAt,
                                retentionDays: $0.retentionDays ?? SyncTombstoneInfo.defaultRetentionDays)
                        })
                },
                nextCursor: dto.nextCursor,
                complete: dto.complete)
        } catch {
            throw SyncError.invalidResponse("changes response not decodable")
        }
    }

    // MARK: - Push (FR-021/FR-030)

    /// Pushes up to 200 outbox entries. Always HTTP 200 on success — per-item
    /// status conveys the outcome (partial failure is normal, not an error).
    func push(session: SyncSession, deviceId: String, items: [SyncPushItem]) async throws -> SyncPushOutcome {
        guard items.count <= Self.maxPushBatchSize else {
            throw SyncError.batchTooLarge(items.count)
        }
        var batch = [[String: Any]]()
        for item in items {
            var json: [String: Any] = [
                "idempotencyKey": item.idempotencyKey,
                "category": item.category,
                "op": item.op,
                "entityUuid": item.entityUuid,
                "baseRevision": item.baseRevision,
                "localRevision": item.localRevision]
            if let payload = item.payload {
                json["payload"] = try JSONSerialization.jsonObject(with: payload)
            }
            batch.append(json)
        }
        let body = try JSONSerialization.data(withJSONObject: [
            "deviceId": deviceId, "batch": batch])

        let request = try await authorizedRequest(
            url: baseURL.appendingPathComponent("api/v1/sync/push"),
            method: "POST", version: session.negotiatedProtocolVersion, body: body)
        let (data, response) = try await send(request)
        try checkStatus(response, data: data)

        struct ConflictDTO: Decodable {
            let conflictClass: String?
            let serverRevision: Int64?
            let serverPayload: JSONValue?
            let serverTombstone: JSONValue?

            enum CodingKeys: String, CodingKey {
                case conflictClass = "class"
                case serverRevision, serverPayload, serverTombstone
            }
        }
        struct ResultDTO: Decodable {
            let idempotencyKey: String
            let status: String
            let serverRevision: Int64?
            let seq: Int64?
            let conflict: ConflictDTO?
            let code: String?
            let detail: String?
        }
        struct PushResponseDTO: Decodable {
            let results: [ResultDTO]
            let cursor: Int64
        }
        do {
            let dto = try JSONDecoder().decode(PushResponseDTO.self, from: data)
            return SyncPushOutcome(
                results: dto.results.map { result in
                    SyncPushResult(
                        idempotencyKey: result.idempotencyKey,
                        status: SyncPushResult.Status(rawValue: result.status) ?? .rejected,
                        serverRevision: result.serverRevision,
                        seq: result.seq,
                        conflictClass: result.conflict?.conflictClass,
                        conflictServerRevision: result.conflict?.serverRevision,
                        conflictServerPayload: result.conflict?.serverPayload?.data(),
                        conflictServerTombstone: result.conflict?.serverTombstone?.data(),
                        rejectionCode: result.code,
                        rejectionDetail: result.detail)
                },
                cursor: dto.cursor)
        } catch {
            throw SyncError.invalidResponse("push response not decodable")
        }
    }

    // MARK: - Ack (R6)

    /// Advances the server-side knowledge of this device's pull position per
    /// category (enables change-log pruning + tombstone ack-gated purge).
    @discardableResult
    func ack(session: SyncSession, deviceId: String, categories: [String: Int64]) async throws -> Bool {
        let body = try JSONSerialization.data(withJSONObject: [
            "deviceId": deviceId,
            "categories": categories])
        let request = try await authorizedRequest(
            url: baseURL.appendingPathComponent("api/v1/sync/ack"),
            method: "POST", version: session.negotiatedProtocolVersion, body: body)

        let (data, response) = try await send(request)
        try checkStatus(response, data: data)

        struct AckDTO: Decodable { let acknowledged: Bool }
        do {
            return try JSONDecoder().decode(AckDTO.self, from: data).acknowledged
        } catch {
            throw SyncError.invalidResponse("ack response not decodable")
        }
    }

    // MARK: - Status (FR-038/FR-039)

    /// Server-side sync state only — reachability is a separate client-side fact
    /// (FR-039, T049).
    func status(session: SyncSession) async throws -> SyncStatus {
        let request = try await authorizedRequest(
            url: baseURL.appendingPathComponent("api/v1/sync/status"),
            method: "GET", version: session.negotiatedProtocolVersion, body: nil)

        let (data, response) = try await send(request)
        try checkStatus(response, data: data)

        struct StatusDTO: Decodable {
            let lastSuccessfulSync: String?
            let remotePendingPerCategory: [String: Int64]?
            let openConflicts: Int64
            let protocolVersion: String
        }
        do {
            let dto = try JSONDecoder().decode(StatusDTO.self, from: data)
            return SyncStatus(
                lastSuccessfulSync: dto.lastSuccessfulSync,
                remotePendingPerCategory: dto.remotePendingPerCategory ?? [:],
                openConflicts: dto.openConflicts,
                protocolVersion: dto.protocolVersion)
        } catch {
            throw SyncError.invalidResponse("status response not decodable")
        }
    }

    // MARK: - Reference refresh (FR-009)

    /// Refreshes one reference kind strictly newer than `sinceRevision`
    /// (contracts/sync-api.md §reference). Single page — the reference data is
    /// small enough that `complete` is always true. Entries are opaque documents
    /// carrying their own `uuid` + `serverRevision`; the caller maps them onto
    /// the local reference tables (ReferenceRefresher).
    func reference(
        session: SyncSession,
        kind: String,
        sinceRevision: Int64 = 0
    ) async throws -> SyncReferencePage {
        let items = [
            URLQueryItem(name: "kind", value: kind),
            URLQueryItem(name: "sinceRevision", value: String(sinceRevision))]
        guard var components = URLComponents(
            url: baseURL.appendingPathComponent("api/v1/sync/reference"),
            resolvingAgainstBaseURL: false) else {
            throw SyncError.transport("invalid URL")
        }
        components.queryItems = items
        guard let url = components.url else { throw SyncError.transport("invalid URL") }

        let request = try await authorizedRequest(
            url: url, method: "GET", version: session.negotiatedProtocolVersion, body: nil)
        let (data, response) = try await send(request)
        try checkStatus(response, data: data)

        do {
            return try JSONDecoder().decode(SyncReferencePage.self, from: data)
        } catch {
            throw SyncError.invalidResponse("reference response not decodable")
        }
    }

    // MARK: - Merge review (US4)

    /// Detects suspected duplicates for the account-linking merge review
    /// (contracts/sync-api.md §merge). No session/version header — the review
    /// runs before the device's first negotiated sync session (like `startSession`).
    func mergeCandidates(deviceId: String) async throws -> MergeCandidatesResponse {
        let body = try JSONSerialization.data(withJSONObject: ["deviceId": deviceId])
        let request = try await authorizedRequest(
            url: baseURL.appendingPathComponent("api/v1/sync/merge/candidates"),
            method: "POST", version: nil, body: body)

        let (data, response) = try await send(request)
        try checkStatus(response, data: data)

        struct CandidateDTO: Decodable {
            let localEntityUuid: String
            let serverEntityUuid: String
            let entityType: String
            let similarity: String
            let localSnapshot: JSONValue?
            let serverSnapshot: JSONValue?
        }
        struct CandidatesDTO: Decodable {
            let candidates: [CandidateDTO]
        }
        do {
            let dto = try JSONDecoder().decode(CandidatesDTO.self, from: data)
            return MergeCandidatesResponse(
                candidates: dto.candidates.map { candidate in
                    MergeCandidate(
                        localEntityUuid: candidate.localEntityUuid,
                        serverEntityUuid: candidate.serverEntityUuid,
                        entityType: candidate.entityType,
                        similarity: candidate.similarity,
                        localSnapshot: candidate.localSnapshot,
                        serverSnapshot: candidate.serverSnapshot)
                })
        } catch {
            throw SyncError.invalidResponse("merge candidates response not decodable")
        }
    }

    /// Applies the user's merge decisions verbatim (contracts/sync-api.md §merge).
    /// No session/version header (see `mergeCandidates`). Per-resolution `applied`
    /// flag; the response carries the remaining open conflicts (server recount).
    func mergeResolve(deviceId: String, resolutions: [MergeResolution]) async throws -> MergeResolveResponse {
        var bodyResolutions = [[String: Any]]()
        for resolution in resolutions {
            var json: [String: Any] = [
                "localEntityUuid": resolution.localEntityUuid,
                "serverEntityUuid": resolution.serverEntityUuid,
                "decision": resolution.decision.rawValue]
            // Omitted for the other decisions (the server ignores it there).
            if !resolution.fieldMerges.isEmpty {
                json["fieldMerges"] = resolution.fieldMerges
            }
            bodyResolutions.append(json)
        }
        let body = try JSONSerialization.data(withJSONObject: [
            "deviceId": deviceId, "resolutions": bodyResolutions])

        let request = try await authorizedRequest(
            url: baseURL.appendingPathComponent("api/v1/sync/merge/resolve"),
            method: "POST", version: nil, body: body)

        let (data, response) = try await send(request)
        try checkStatus(response, data: data)

        struct ResultDTO: Decodable {
            let localEntityUuid: String?
            let serverEntityUuid: String?
            let decision: String?
            let applied: Bool
            let detail: String?
        }
        struct ResolveDTO: Decodable {
            let results: [ResultDTO]
            let openConflicts: Int64
        }
        do {
            let dto = try JSONDecoder().decode(ResolveDTO.self, from: data)
            return MergeResolveResponse(
                results: dto.results.map { result in
                    MergeResolutionResult(
                        localEntityUuid: result.localEntityUuid,
                        serverEntityUuid: result.serverEntityUuid,
                        decision: result.decision,
                        applied: result.applied,
                        detail: result.detail)
                },
                openConflicts: dto.openConflicts)
        } catch {
            throw SyncError.invalidResponse("merge resolve response not decodable")
        }
    }

    // MARK: - Plumbing

    private func authorizedRequest(
        url: URL, method: String, version: String?, body: Data?
    ) async throws -> URLRequest {
        // Resolved per request so token renewal (T041) is picked up without
        // re-creating the client. nil → stay local-only (FR-047).
        guard let token = await tokenProvider() else { throw SyncError.notSignedIn }
        var request = URLRequest(url: url)
        request.httpMethod = method
        // The token already carries the `Bearer ` prefix (FR-046).
        request.setValue(token, forHTTPHeaderField: "Authorization")
        if let version { request.setValue(version, forHTTPHeaderField: Self.syncVersionHeader) }
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return request
    }

    private func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        do {
            let result = try await transport.send(request)
            // Sliding TTL (FR-047): the backend re-issues the JWT on every
            // authenticated 2xx response (JWTAuthorizationFilter). Persist it
            // so long sessions outlive the token TTL; the sent-token argument
            // lets the wiring reject a late response after sign-out/re-sign-in.
            if result.1.statusCode == 200,
               let sent = request.value(forHTTPHeaderField: "Authorization"),
               let renewed = result.1.value(forHTTPHeaderField: "Authorization"),
               renewed != sent {
                tokenRefresher?(sent, renewed)
            }
            return result
        } catch let error as SyncError {
            throw error
        } catch {
            // URLError & co. — description is PII-free (host, code, reason).
            throw SyncError.transport(String(describing: error))
        }
    }

    /// Maps non-2xx to typed errors; parses the problem JSON `code` (PII-free, FR-051).
    private func checkStatus(_ response: HTTPURLResponse, data: Data) throws {
        switch response.statusCode {
        case 200:
            return
        case 401, 403:
            // 401 = invalid Bearer token; 403 = the server-wide convention for a
            // missing/unresolved token (WebSecurityConfig) — both mean the session
            // is unusable: pause sync, prompt re-authentication (FR-047).
            throw SyncError.unauthorized
        case 426:
            // No common protocol version → stop syncing, "app update required" (FR-032).
            throw SyncError.versionMismatch
        default:
            let code = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["code"] as? String
            throw SyncError.serverError(response.statusCode, code: code)
        }
    }
}

// MARK: - Wire types (contracts/sync-api.md, sync-protocol.md)

/// The negotiated sync session (`POST /session` response).
struct SyncSession: Sendable, Equatable {
    /// Highest mutually supported protocol version — sent as `X-Sabi-Sync-Version`
    /// on all subsequent requests (FR-032).
    let negotiatedProtocolVersion: String
    /// Server time for display/diagnostics only — never used for conflicts (FR-031).
    let serverTime: String?
    /// Per-category server cursors + backlog.
    let categories: [SyncCategoryStatus]
    /// Backlog per category (category → pending remote changes).
    let backlogPerCategory: [String: Int64]
}

/// Per-category cursor and backlog entry (session response).
struct SyncCategoryStatus: Sendable, Equatable {
    let category: String
    /// Server change-sequence cursor (0 when empty).
    let serverCursor: Int64
    /// Remote changes this device has not pulled yet.
    let pendingRemoteChanges: Int64
}

/// One outbox entry to push (sync-protocol.md §3.3). `payload` is nil for
/// `op=delete` (FR-027) — the wire omits it.
struct SyncPushItem: Sendable, Equatable {
    let idempotencyKey: String
    let category: String
    /// `create` | `update` | `delete`.
    let op: String
    let entityUuid: String
    /// Revision the change was based on (0 for creates).
    let baseRevision: Int64
    /// Client-local counter; informational only (not used by the server).
    let localRevision: Int64
    /// Opaque entity document; nil for delete.
    let payload: Data?
}

/// Per-item push outcome (sync-protocol.md §3.4). Fields not applicable to the
/// status are nil.
struct SyncPushResult: Sendable, Equatable {
    enum Status: String, Sendable, Equatable {
        case accepted, conflict, rejected
    }

    let idempotencyKey: String
    let status: Status
    /// Server-assigned revision (accepted).
    let serverRevision: Int64?
    /// Change-log sequence of the emitted change (accepted).
    let seq: Int64?
    /// `C2` (concurrent modification) | `C3` (delete vs. edit) — conflict.
    let conflictClass: String?
    /// Server-side revision of the entity (conflict).
    let conflictServerRevision: Int64?
    /// Server's current document (C2) / tombstone metadata (C3) — conflict.
    let conflictServerPayload: Data?
    let conflictServerTombstone: Data?
    /// Machine-readable rejection code (rejected), e.g. `VALIDATION_FAILED`.
    let rejectionCode: String?
    /// Human-readable detail without PII (rejected, FR-051).
    let rejectionDetail: String?
}

/// The outcome of a push batch — always HTTP 200; partial failure is normal
/// (per-item ack, FR-021/FR-030).
struct SyncPushOutcome: Sendable, Equatable {
    /// Per-item outcomes in batch order.
    let results: [SyncPushResult]
    /// Highest change-log sequence emitted by this push.
    let cursor: Int64
}

/// Server-side sync state (`GET /status`, FR-038/FR-039).
struct SyncStatus: Sendable, Equatable {
    /// ISO-8601 UTC; nil when never synced.
    let lastSuccessfulSync: String?
    /// Pending remote changes per category.
    let remotePendingPerCategory: [String: Int64]
    /// Open conflicts awaiting user resolution.
    let openConflicts: Int64
    /// Currently negotiated protocol version.
    let protocolVersion: String
}

/// One reference-refresh page (`GET /reference`, FR-009). Entries are opaque
/// documents (uuid + serverRevision); the client maps them column by column.
struct SyncReferencePage: Decodable, Sendable {
    let entries: [JSONValue]
    /// Always true for reference data (single page, no cursors).
    let complete: Bool
}

/// Typed sync failures — never carries PII (FR-051).
enum SyncError: Error, Equatable {
    /// No usable token (signed out, or expired offline with no renewal path) —
    /// stay local-only; local data and outbox untouched (FR-047).
    case notSignedIn
    /// 401/403 — the server rejected the token (expired/invalid) → pause sync,
    /// prompt re-authentication on reconnect (FR-047).
    case unauthorized
    /// 426 — no common protocol version → "app update required", stop syncing (FR-032).
    case versionMismatch
    /// Other non-2xx — the problem JSON's machine-readable `code`, if present.
    case serverError(Int, code: String?)
    /// 2xx with an undecodable body — backend contract violation.
    case invalidResponse(String)
    /// More than 200 items in one push batch (sync-protocol.md §8).
    case batchTooLarge(Int)
    /// Network/transport failure (offline, TLS, timeout).
    case transport(String)
}

/// A JSON value of arbitrary shape — opaque entity documents (FR-013) are
/// decoded into this and re-serialized to `Data` for the engine. Unknown/extra
/// fields are preserved (forward compatibility, sync-protocol.md §3.1).
enum JSONValue: Decodable, Sendable, Equatable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let bool = try? container.decode(Bool.self) {
            self = .bool(bool)
        } else if let number = try? container.decode(Double.self) {
            self = .number(number)
        } else if let string = try? container.decode(String.self) {
            self = .string(string)
        } else if let array = try? container.decode([JSONValue].self) {
            self = .array(array)
        } else if let object = try? container.decode([String: JSONValue].self) {
            self = .object(object)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container, debugDescription: "unsupported JSON value")
        }
    }

    /// Re-serializes to compact JSON (the engine re-parses it column by column).
    func data() -> Data? {
        guard let object = jsonObject else { return nil }
        return try? JSONSerialization.data(
            withJSONObject: object, options: [.fragmentsAllowed])
    }

    private var jsonObject: Any? {
        switch self {
        case .null:
            return NSNull()
        case .bool(let value):
            return value
        case .number(let value):
            return value
        case .string(let value):
            return value
        case .array(let values):
            return values.map { $0.jsonObject ?? NSNull() }
        case .object(let values):
            return values.mapValues { $0.jsonObject ?? NSNull() }
        }
    }
}
