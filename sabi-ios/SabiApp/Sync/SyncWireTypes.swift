import Foundation

/// Wire types of the sync change stream (contracts/sync-api.md, sync-protocol.md §3).
///
/// These mirror the server DTOs `SyncChangesResponseTo` / `SyncChangeTo`
/// (sabi-boundary) for `GET /api/v1/sync/changes`. Payloads are opaque JSON
/// documents — full entity snapshots with camelCase keys (FR-013); the sync
/// engine maps them onto the local tables. Decoding the HTTP JSON body is the
/// puller's responsibility (T043); these types are what the engine consumes.

/// One change in a user's per-category change stream (a `sync_change_log` row).
struct SyncChange: Sendable, Equatable {
    /// `sync_change_log.id` — the cursor value (R4), monotonic per user.
    let seq: Int64
    /// `create` | `update` | `delete`.
    let op: String
    /// UUIDv7 of the affected entity.
    let entityUuid: String
    /// Per-entity monotonic revision counter (R5).
    let revision: Int64
    /// Full entity snapshot; `nil` for delete ops (FR-027).
    let payload: Data?
    /// Tombstone metadata for `op=delete` (sync-protocol.md §3.2); `nil` for
    /// create/update and when the server omits it (the client falls back to
    /// local apply time + default retention, R6). `var` (not `let`) so the
    /// memberwise init offers it as an optional parameter (SE-0242 — a `let`
    /// constant with a default value is NOT part of the memberwise init).
    var tombstone: SyncTombstoneInfo? = nil
}

/// Tombstone metadata carried by `op=delete` changes (sync-protocol.md §3.2, FR-027).
struct SyncTombstoneInfo: Sendable, Equatable {
    /// Server retention default (R6 / Q2) — used when the wire metadata is absent.
    static let defaultRetentionDays = 180

    /// Server deletion time (ISO-8601 UTC); `nil` when the server omitted it.
    let deletedAt: String?
    /// Server retention in days (default 180, R6 / Q2).
    let retentionDays: Int
}

/// One page of a category pull (`SyncChangesResponseTo`).
struct SyncPullPage: Sendable, Equatable {
    let category: String
    let changes: [SyncChange]
    /// Last seq of this page; 0 when the page is empty.
    let nextCursor: Int64
    /// True when no further changes exist for the category.
    let complete: Bool
}

/// Progress report for the sync UI (T047): cumulative per category within a run.
struct SyncProgress: Sendable, Equatable {
    let category: String
    /// Changes applied for this category so far in the current run.
    let applied: Int64
    /// Expected change count for the category (server count at run start).
    let total: Int64
    /// From the page's `complete` flag — true on the category's last event.
    let isComplete: Bool
}

/// Abstraction over the change-pull endpoint — keeps HTTP concerns out of the
/// engine and lets tests script the server (T037). `Sendable`: the engine may
/// run off the main actor (FR-006), so the puller must be shareable across
/// executors (stateless HTTP client or single-threaded test script).
protocol SyncPuller: Sendable {
    /// Pulls one page of changes for `category` strictly after `cursor`
    /// (contracts/sync-api.md: cursor = last acknowledged seq, strict `>`).
    /// `async`: the production bridge is URLSession (T059) — a sync seam
    /// could not express it.
    func pullChanges(category: String, cursor: Int64, limit: Int?) async throws -> SyncPullPage
}

/// Abstraction over the push endpoint (T056) — same seam as `SyncPuller`:
/// `PushEngine` stays HTTP-free, tests script the server. The production
/// adapter bridges `SyncClient.push(session:deviceId:items:)` (T059 wires it
/// into the sync state machine).
protocol SyncPusher: Sendable {
    /// Pushes one batch (≤ 200 items, contract §8). Transport failures throw
    /// (`SyncError.transport`); per-item outcomes arrive in `results`.
    func push(deviceId: String, items: [SyncPushItem]) async throws -> SyncPushOutcome
}

/// Abstraction over the ack endpoint (R6, T066) — same seam discipline:
/// `SyncEngine` stays HTTP-free. The production adapter bridges
/// `SyncClient.ack(session:deviceId:categories:)` behind the session cache.
protocol SyncAckSender: Sendable {
    /// Advances the server-side knowledge of this device's pull position per
    /// category (drives change-log pruning + the tombstone ack-gated purge).
    /// The cursors are forward-only on the server (GREATEST upsert), so a
    /// re-sent ack is an idempotent no-op.
    func ack(deviceId: String, categories: [String: Int64]) async throws -> Bool
}
