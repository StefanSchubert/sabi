import Foundation

/// Production bridge: `SyncClient` (HTTP) → the engine's HTTP-free seams
/// (`SyncPusher` / `SyncPuller`, T059). Tests never touch this file — they
/// script the seams directly.

// MARK: - Categories

/// The 14 wire categories in dependency order (data-model.md §1.2) — parents
/// before children, because local FKs are enforced: a child change cannot be
/// applied before its parent's row exists locally. Wire category = local table
/// name (FR-013); the server maps `tank` → `aquarium`.
enum SyncCategories {

    static let all = [
        "tank",
        "fish_stock",
        "fish_size_history",
        "coral_stock",
        "coral_growth_history",
        "coral_polyp_condition",
        "invertebrate_stock",
        "invertebrate_water_sensitivity",
        "measurement",
        "aquarium_event",
        "dosing",
        "maintenance",
        "plague_record",
        "treatment",
    ]
}

// MARK: - Session cache (FR-032)

/// Caches the negotiated sync session — one device per process, so a single
/// slot suffices. Protocol version negotiation (`POST /session`) runs ONCE, on
/// the first push or pull; the version does not change under a running app
/// (sync-protocol.md §2). `actor`: shared across the push and pull seams, which
/// may run concurrently off the main actor (FR-006).
actor SyncSessionCache {

    /// Protocol versions this client implements (sync-protocol.md §2) — from
    /// `AppConfig`, so DEBUG builds can advertise a different set to exercise
    /// the 426 / "update required" path (FR-032, T089).
    static var supportedProtocolVersions: [String] { AppConfig.syncProtocolVersions }

    private var session: SyncSession?

    /// The negotiated session, running `POST /session` on first use.
    func session(for client: SyncClient, deviceId: String) async throws -> SyncSession {
        if let session { return session }
        let negotiated = try await client.startSession(
            deviceId: deviceId,
            supportedProtocolVersions: Self.supportedProtocolVersions)
        session = negotiated
        return negotiated
    }
}

// MARK: - Seams

/// `SyncPusher` over HTTP — the push phase of a sync cycle (T059).
struct ClientPusher: SyncPusher {

    let client: SyncClient
    let sessionCache: SyncSessionCache

    func push(deviceId: String, items: [SyncPushItem]) async throws -> SyncPushOutcome {
        let session = try await sessionCache.session(for: client, deviceId: deviceId)
        return try await client.push(session: session, deviceId: deviceId, items: items)
    }
}

/// `SyncPuller` over HTTP — the pull phase of a sync cycle (T059). `deviceId`
/// is fixed at construction: one local store = one device (R6).
struct ClientPuller: SyncPuller {

    let client: SyncClient
    let sessionCache: SyncSessionCache
    let deviceId: String

    func pullChanges(category: String, cursor: Int64, limit: Int?) async throws -> SyncPullPage {
        let session = try await sessionCache.session(for: client, deviceId: deviceId)
        return try await client.pullChanges(
            session: session, category: category, cursor: cursor, limit: limit)
    }
}

/// `SyncAckSender` over HTTP (R6, T066) — the engine calls this after a
/// successful pull to advance the server-side knowledge of this device's
/// position. Best-effort at the call site: a failure only defers pruning and
/// the purge, it never fails the cycle.
struct ClientAckSender: SyncAckSender {

    let client: SyncClient
    let sessionCache: SyncSessionCache

    func ack(deviceId: String, categories: [String: Int64]) async throws -> Bool {
        let session = try await sessionCache.session(for: client, deviceId: deviceId)
        return try await client.ack(session: session, deviceId: deviceId, categories: categories)
    }
}
