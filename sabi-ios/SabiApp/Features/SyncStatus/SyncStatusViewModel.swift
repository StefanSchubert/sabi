import Foundation
import GRDB
import Observation

/// Local store health for the status surface (FR-038).
enum LocalPersistence: Equatable, Sendable {
    case available
    /// The store could not be read (e.g. exhausted storage, read-only boot — AS7).
    case unavailable(String)
}

/// The sync status surface (US5, T065 / FR-038).
///
/// Every fact of FR-038 is its own, clearly labelled value:
/// local persistence, backend reachability, last successful sync, pending
/// changes, in-progress indicator, failed operations with human-readable
/// reasons, unresolved conflicts. **Reachability and synchronization
/// completeness are separate dimensions (FR-039):** a reachable backend does
/// NOT mean everything is synchronized, and pending changes are still counted
/// while the backend is unreachable.
///
/// "Last successful sync" merges BOTH sources (FR-038): this device's last
/// clean cycle (`engine.lastSuccess`) and the server-reported value (another
/// device may have synced later) — the MAX wins.
@MainActor @Observable
final class SyncStatusViewModel {

    /// One failed outbox operation (FR-038): the durable row with its reason.
    struct FailedOperation: Identifiable, Equatable, Sendable {
        let id: String
        let entityType: String
        /// `create` | `update` | `delete`.
        let op: String
        /// Human-readable, PII-free reason (FR-051) — the stored `error` text.
        let reason: String
    }

    // MARK: - Facts (each a separate, labelled value — FR-038)

    /// The sync engine whose cycle state the surface reports.
    let engine: SyncEngine
    /// Local store health (FR-038).
    private(set) var localPersistence: LocalPersistence = .available
    /// Backend reachability — a SEPARATE dimension from sync completeness (FR-039).
    private(set) var reachability: BackendConnectivity = .unknown
    /// MAX of the local last clean cycle and the server-reported value (FR-038).
    private(set) var lastSuccessfulSync: Date?
    /// Outbox records awaiting a sync round — counted even while offline (FR-039).
    private(set) var pendingLocalChanges: Int = 0
    /// True while a sync cycle runs (FR-038).
    private(set) var syncInProgress: Bool = false
    /// Human-readable reason of the last failed cycle — nil after a clean one.
    private(set) var lastFailureReason: String?
    /// Open conflicts (`resolved_at IS NULL`) — tapping the row opens the
    /// resolution view (US5 AS4).
    private(set) var openConflicts: [ConflictResolver.Conflict] = []
    /// Outbox rows the server rejected (status `failed`) with their reasons.
    private(set) var failedOperations: [FailedOperation] = []

    // MARK: - Dependencies (seams)

    @ObservationIgnored private let database: AppDatabase
    @ObservationIgnored private let connectivity: ConnectivityMonitor
    /// Server-side last sync (FR-038) — best-effort: nil when signed out or
    /// the request fails; the local value still shows then.
    @ObservationIgnored private let serverLastSync: @Sendable () async -> Date?

    /// - Parameters:
    ///   - database: the local store (outbox + conflicts).
    ///   - engine: the sync engine whose state the surface reports.
    ///   - connectivity: the shared backend-reachability monitor (FR-040).
    ///   - serverLastSync: server-reported last sync (best-effort, may be nil).
    init(
        database: AppDatabase,
        engine: SyncEngine,
        connectivity: ConnectivityMonitor,
        serverLastSync: @escaping @Sendable () async -> Date? = { nil }
    ) {
        self.database = database
        self.engine = engine
        self.connectivity = connectivity
        self.serverLastSync = serverLastSync
    }

    // MARK: - Refresh

    /// Re-reads all facts (idempotent — the view calls it on appear and after
    /// state changes). Never throws: a storage failure is reported as its own
    /// fact (`localPersistence = .unavailable`), not as a crash (FR-008).
    func refresh() async {
        do {
            // The read itself is the health check: a failing store cannot
            // report its own facts (AS7: read-only boot still boots). The
            // async read overload needs a Sendable result, and `Row`'s
            // Sendable conformance is unavailable — so the closure extracts
            // plain values, and the mapping to `FailedOperation` (a
            // MainActor-isolated nested type) happens here, on the main actor.
            let (pending, failedRows) = try await database.dbQueue.read { db -> (Int, [(String, String, String, String)]) in
                let count = try Int.fetchOne(
                    db, sql: "SELECT COUNT(*) FROM sync_outbox WHERE status IN ('pending','sent')") ?? 0
                let rows = try Row.fetchAll(
                    db, sql: "SELECT id, entity_type, op, error FROM sync_outbox WHERE status = 'failed' ORDER BY created_at")
                let failed = rows.map { row -> (String, String, String, String) in
                    // Explicit optional bindings: GRDB's subscript overloads
                    // make inline tuple inference too expensive for the compiler.
                    let id: String? = row["id"]
                    let entityType: String? = row["entity_type"]
                    let op: String? = row["op"]
                    let errorText: String? = row["error"]
                    return (id ?? "", entityType ?? "", op ?? "", errorText ?? "")
                }
                return (count, failed)
            }
            pendingLocalChanges = pending
            failedOperations = failedRows.map { row in
                FailedOperation(
                    id: row.0,
                    entityType: row.1,
                    op: row.2,
                    reason: row.3)
            }
            localPersistence = .available
        } catch {
            localPersistence = .unavailable(String(describing: error))
        }

        // Separate dimensions (FR-039): reachability from the probe, sync state
        // from the engine — never derived one from the other.
        reachability = connectivity.state
        syncInProgress = engine.isSyncing
        lastFailureReason = SyncFailureReason.text(
            lastError: engine.lastError,
            description: engine.lastErrorDescription)

        openConflicts = (try? ConflictResolver(db: database).openConflicts()) ?? []

        let serverLast = await serverLastSync()
        let localLast = engine.lastSuccess
        lastSuccessfulSync = [localLast, serverLast].compactMap { $0 }.max()
    }
}

/// Maps the engine's last error to the user-facing reason (FR-038/FR-032).
/// A protocol version mismatch is TERMINAL and actionable — the app must be
/// updated, retrying can never help — so it gets a dedicated localized
/// "app update required" message instead of the raw `SyncError` description.
/// Everything else passes the PII-free description through.
/// Deliberately nonisolated: a pure function, unit-testable off the main actor.
enum SyncFailureReason {

    static func text(lastError: (any Error)?, description: String?) -> String? {
        if let error = lastError as? SyncError, error == .versionMismatch {
            return String(localized: "syncStatus.updateRequired")
        }
        return description
    }
}

/// Parses the server's `lastSuccessfulSync` (FR-038) — ISO-8601 first, numeric
/// epoch seconds as fallback (Jackson serializes `Instant` either way).
enum SyncInstant {
    static func parse(_ raw: String?) -> Date? {
        guard let raw, !raw.isEmpty else { return nil }
        var formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: raw) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        if let date = formatter.date(from: raw) { return date }
        if let seconds = Double(raw) { return Date(timeIntervalSince1970: seconds) }
        return nil
    }
}
