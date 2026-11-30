import Foundation
import GRDB
import Observation

/// The sync state machine (T059, spec A1 / FR-016).
///
/// `idle → syncing → success | partialFailure → retry with backoff`.
/// Triggers (FR-016): app startup, relevant local data changes, explicit user
/// request, and restoration of backend connectivity. Consecutive failures
/// retry with exponential backoff (1 s, 2 s, 4 s, … capped at 300 s — R12:
/// retries must not hammer the server); a clean cycle resets the streak.
///
/// **The engine never blocks the UI (FR-006):** every cycle is a structured
/// concurrency task that suspends on I/O (network, SQLite), so the main actor
/// stays responsive for the whole round. **It is safe to terminate at any
/// point (FR-023):** `stop()` cancels the running cycle, any scheduled retry,
/// and both observation tasks; local data is never touched by a stop.
///
/// Local-only mode (FR-014/FR-047): when no usable token exists, a cycle is
/// skipped without any state change beyond returning to `.idle` — local data
/// and the outbox stay untouched.
@MainActor @Observable
final class SyncEngine {

    // MARK: - State

    /// The state machine's states (spec A1).
    enum State: Equatable, Sendable {
        /// No cycle running, nothing scheduled.
        case idle
        /// A cycle is running (push then pull).
        case syncing
        /// The last cycle completed without retryable failures.
        case success(lastSync: Date)
        /// The last cycle had retryable failures; `attempt` is the 1-based
        /// failure streak driving the exponential backoff.
        case partialFailure(attempt: Int)
    }

    /// What caused a sync cycle (FR-016). Retries are internal to the state
    /// machine and not a trigger.
    enum Trigger: Equatable, Sendable {
        case startup
        case localChange
        case userRequest
        case connectivityRestored
        /// Opportunistic background refresh (T061, R9) — the system ran the
        /// `BGAppRefreshTask`; bounded to ONE cycle, no backoff (R9).
        case backgroundRefresh
    }

    /// Current state — drives the sync status UI (FR-038).
    private(set) var state: State = .idle
    /// Last fully successful cycle (nil until the first clean round).
    private(set) var lastSuccess: Date?
    /// What caused the most recent cycle (diagnostics, FR-038).
    private(set) var lastTrigger: Trigger?
    /// Human-readable description of the last cycle error — PII-free by
    /// construction: `SyncError` carries only status codes and machine-readable
    /// strings, local store errors are typed messages (FR-051). Nil after a
    /// clean cycle.
    private(set) var lastErrorDescription: String?
    /// The typed error of the last failed cycle (nil after a clean cycle).
    /// Lets the UI distinguish actionable terminal states — e.g.
    /// `SyncError.versionMismatch` (FR-032) → "app update required" — from
    /// retryable transport failures without parsing `lastErrorDescription`.
    private(set) var lastError: (any Error)?

    /// Convenience for the UI: true while a cycle is running.
    var isSyncing: Bool { state == .syncing }

    // MARK: - Dependencies (seams — HTTP-free, scripted in tests)

    @ObservationIgnored private let db: AppDatabase
    /// Push phase: drains the durable outbox (T056).
    @ObservationIgnored private let pushEngine: PushEngine
    /// Pull phase: checkpoint-based incremental catch-up (T046 — the same
    /// resumable engine as the initial sync; the checkpoint makes a re-run
    /// incremental, FR-012).
    @ObservationIgnored private let pullEngine: InitialSyncEngine
    /// Resolves the Bearer token per cycle (already `Bearer `-prefixed, FR-046);
    /// nil = stay local-only (FR-014/FR-047).
    @ObservationIgnored private let tokenProvider: @Sendable () async -> String?
    /// Network-path change notifications (FR-016: connectivity restoration).
    @ObservationIgnored private let networkChanges: any NetworkChangeSource
    /// Probes reachability of the ACTUAL backend host, dual-stack (FR-040).
    @ObservationIgnored private let isBackendReachable: @Sendable () async -> Bool
    /// Data categories in dependency order — parents before children, because
    /// local FKs are enforced (data-model.md §1.2).
    @ObservationIgnored private let categories: [String]
    /// Ack endpoint (R6, T066) — advances the server-side knowledge of this
    /// device's pull position after a successful pull. Nil = no acks (tests,
    /// and the engine stays fully functional: acks only drive pruning/purge).
    @ObservationIgnored private let ackSender: (any SyncAckSender)?
    /// Backoff sleep — injectable so tests record the delays instead of waiting
    /// (R12). Production sleeps on the cooperative pool.
    @ObservationIgnored private let sleepFn: @Sendable (TimeInterval) async -> Void

    // MARK: - Runtime

    @ObservationIgnored private var cycleTask: Task<Void, Never>?
    /// Monotonic cycle identity — a superseded cycle's deferred cleanup must
    /// not touch the shared slots of its successor (stop() + start() race).
    @ObservationIgnored private var cycleID = 0
    @ObservationIgnored private var retryTask: Task<Void, Never>?
    @ObservationIgnored private var outboxTask: Task<Void, Never>?
    @ObservationIgnored private var connectivityTask: Task<Void, Never>?
    /// A trigger that arrived while a cycle was running — exactly one extra
    /// cycle runs after the current one, no matter how many triggers coalesce.
    @ObservationIgnored private var pendingTrigger: Trigger?
    /// Consecutive failed cycles — drives the backoff, resets on success.
    @ObservationIgnored private var failureStreak = 0
    /// Backend reachable on the last probe — the trigger fires only on the
    /// TRANSITION to reachable (FR-016: *restoration* of connectivity).
    @ObservationIgnored private var wasReachable = false
    /// Whether the first probe already ran — the startup probe is a baseline,
    /// not a restoration (the `.startup` trigger covers the first sync).
    @ObservationIgnored private var hasProbed = false
    /// Pending/sent outbox count on the last observation — a trigger fires only
    /// on an INCREASE (the baseline and post-push decreases are not changes).
    @ObservationIgnored private var lastOutboxCount: Int?
    /// The client-generated device identity (UUIDv7, `device_profile`).
    @ObservationIgnored private var deviceId: String?

    /// Production backoff sleep (R12); tests inject a recorder instead.
    static let defaultSleep: @Sendable (TimeInterval) async -> Void = { delay in
        try? await Task.sleep(for: .seconds(delay))
    }

    /// - Parameters:
    ///   - db: the local database (outbox, checkpoints, device identity).
    ///   - pushEngine: the outbox drain (T056) — HTTP-free via `SyncPusher`.
    ///   - pullEngine: the resumable change-pull (T046) — HTTP-free via `SyncPuller`.
    ///   - tokenProvider: resolves the Bearer token per cycle (FR-047).
    ///   - networkChanges: network-path change source (NWPathMonitor in production).
    ///   - isBackendReachable: backend-host reachability probe (FR-040).
    ///   - categories: pull categories in dependency order.
    ///   - ackSender: the ack endpoint (R6) — best-effort after each pull.
    ///   - sleepFn: backoff sleep (injectable for tests).
    init(
        db: AppDatabase,
        pushEngine: PushEngine,
        pullEngine: InitialSyncEngine,
        tokenProvider: @escaping @Sendable () async -> String?,
        networkChanges: any NetworkChangeSource,
        isBackendReachable: @escaping @Sendable () async -> Bool,
        categories: [String],
        ackSender: (any SyncAckSender)? = nil,
        sleepFn: @escaping @Sendable (TimeInterval) async -> Void = SyncEngine.defaultSleep
    ) {
        self.db = db
        self.pushEngine = pushEngine
        self.pullEngine = pullEngine
        self.tokenProvider = tokenProvider
        self.networkChanges = networkChanges
        self.isBackendReachable = isBackendReachable
        self.categories = categories
        self.ackSender = ackSender
        self.sleepFn = sleepFn
    }

    // MARK: - Lifecycle (FR-016 / FR-023)

    /// Starts the engine (idempotent): resolves the device identity, observes
    /// local outbox changes, watches connectivity, and runs the startup cycle.
    /// Never blocks the UI (FR-006).
    func start() {
        guard outboxTask == nil else { return }   // already started

        do {
            deviceId = try DeviceIdentity.deviceId(in: db)
        } catch {
            // Storage failure (e.g. exhausted, read-only boot — AS7): the engine
            // stays idle; local data remains fully usable (FR-014).
            return
        }

        startOutboxObservation()
        startConnectivityTask()
        requestSync(.startup)
    }

    /// Stops the engine (FR-023): cancels the running cycle, any scheduled
    /// retry, and both observation tasks; state returns to `.idle`. Local data
    /// and the outbox are untouched — a later `start()` resumes where it left
    /// off (checkpoints + outbox are durable).
    func stop() {
        cycleTask?.cancel()
        retryTask?.cancel()
        outboxTask?.cancel()
        connectivityTask?.cancel()
        cycleTask = nil
        retryTask = nil
        outboxTask = nil
        connectivityTask = nil
        // Invalidate any in-flight cycle: its deferred cleanup must not start
        // a new cycle after the engine is stopped.
        cycleID += 1
        pendingTrigger = nil
        failureStreak = 0
        wasReachable = false
        hasProbed = false
        lastOutboxCount = nil
        state = .idle
    }

    // MARK: - Triggers (FR-016)

    /// Requests a sync cycle — explicit user request by default. Coalesces
    /// with an in-flight cycle: triggers arriving while a cycle runs result in
    /// exactly ONE extra cycle after it, no matter how many arrive.
    func requestSync(_ trigger: Trigger = .userRequest) {
        E2EDebug.log("requestSync(\(trigger)) running=\(isCycleRunning)")
        if isCycleRunning {
            pendingTrigger = trigger
        } else {
            startCycle(trigger)
        }
    }

    /// Runs exactly ONE sync cycle and returns when it finishes (T061) — for
    /// callers with a bounded execution budget: the background refresh task,
    /// where the system does not keep the process alive for backoff (R9).
    /// Coalesces with an in-flight cycle: if one is already running (e.g. the
    /// startup cycle of a background launch), it is awaited instead of
    /// starting a second one. No retry is scheduled on failure — the
    /// checkpoint makes the next run resume exactly where this one stopped
    /// (FR-012). Returns `true` when the cycle completed cleanly or was
    /// legitimately skipped (local-only mode), `false` on failure.
    @discardableResult
    func runOnce() async -> Bool {
        if let running = cycleTask, !running.isCancelled {
            await running.value   // coalesce: the in-flight cycle IS the work
        } else {
            cycleID += 1
            let id = cycleID
            // Direct assignment (as in startCycle): the property's type guides
            // the Task inference — a `let` would infer Task<()?, Never>.
            cycleTask = Task { [weak self] in
                await self?.runCycle(.backgroundRefresh, id: id, scheduleRetryOnFailure: false)
            }
            await cycleTask?.value
        }
        if case .partialFailure = state { return false }
        return true   // success, or local-only skip (.idle) — the run achieved its goal
    }

    private var isCycleRunning: Bool {
        cycleTask.map { !$0.isCancelled } ?? false
    }

    private func startCycle(_ trigger: Trigger) {
        // An explicit trigger preempts a pending backoff wait (the user asked
        // for a sync NOW — do not make them wait out the delay).
        retryTask?.cancel()
        retryTask = nil
        cycleID += 1
        let id = cycleID
        cycleTask = Task { [weak self] in
            await self?.runCycle(trigger, id: id)
        }
    }

    // MARK: - The cycle (push, then pull)

    private func runCycle(
        _ trigger: Trigger, id: Int, scheduleRetryOnFailure: Bool = true
    ) async {
        defer {
            // Only the CURRENT cycle manages the shared slots — a superseded
            // task (stop() + start() race) must not clobber the new one.
            if cycleID == id {
                cycleTask = nil
                if let pending = pendingTrigger {
                    pendingTrigger = nil
                    startCycle(pending)
                }
            }
        }

        do { try Task.checkCancellation() } catch { return }

        state = .syncing
        lastTrigger = trigger
        E2EDebug.log("runCycle start: \(trigger) id=\(id)")

        // FR-014/FR-047: no usable token → stay local-only, nothing to sync.
        guard await tokenProvider() != nil else {
            state = .idle
            E2EDebug.log("runCycle: no token → local-only skip")
            return
        }

        do { try Task.checkCancellation() } catch { return }
        if deviceId == nil {
            // Lazy resolution (T061): `runOnce` may run without a prior
            // `start()` — the background task can be the very first cycle.
            // Storage failure (AS7) → stay local-only, data untouched.
            deviceId = try? DeviceIdentity.deviceId(in: db)
        }
        guard let deviceId else { state = .idle; return }

        do {
            // Push FIRST: local changes go out before the catch-up pull, so the
            // server's change stream already contains them when we pull (the
            // device never re-applies its own changes as "remote").
            let push = try await pushEngine.pushPending(deviceId: deviceId)

            do { try Task.checkCancellation() } catch { return }

            // Pull: checkpoint-based, so this is the incremental catch-up. A
            // failure keeps the checkpoint at the last fully applied page —
            // the retry resumes exactly there (FR-012).
            try await pullEngine.run(categories: categories)

            // R6 (T066): acknowledge the downloaded changes — best-effort.
            // A failure here only defers pruning/purge, it never fails the cycle.
            await acknowledgePull(deviceId: deviceId)

            if push.transportFailures > 0 {
                // The batch was reverted to `pending` and retries with its stable
                // idempotency keys (FR-029) — retryable.
                failRetryable(SyncError.transport("push transport failure"), schedule: scheduleRetryOnFailure)
            } else {
                succeed()
            }
        } catch let error as SyncError where error == .versionMismatch {
            // FR-032: no common protocol version — TERMINAL, no retry. The app
            // must be updated; hammering the server would change nothing.
            guard !Task.isCancelled else { return }   // stop() owns the state now
            failureStreak += 1
            lastErrorDescription = String(describing: error)
            lastError = error
            state = .partialFailure(attempt: failureStreak)
        } catch {
            guard !Task.isCancelled else { return }   // stop() owns the state now (FR-023)
            failRetryable(error, schedule: scheduleRetryOnFailure)
        }
    }

    private func succeed() {
        failureStreak = 0
        lastErrorDescription = nil
        lastError = nil
        let now = Date()
        lastSuccess = now
        state = .success(lastSync: now)
        // e2e (T090): the local measurement count right after a successful
        // cycle — the UI tests read this from e2e-debug.log as pull proof
        // (the simulator test target cannot run the sqlite3 CLI itself).
        let count = try? db.dbQueue.read { database in
            try Int.fetchOne(database, sql: "SELECT COUNT(*) FROM measurement WHERE deleted = 0")
        }
        E2EDebug.log("runCycle SUCCEEDED (lastSync=\(now), localMeasurements=\(count ?? -1))")
    }

    // MARK: - Ack (R6)

    /// Advances the server-side knowledge of this device's pull position
    /// (R6, T066): one cursor per category from the local checkpoints.
    /// Best-effort — a storage or transport failure is logged and swallowed:
    /// the cycle has already succeeded, and acks only drive change-log pruning
    /// and the tombstone purge. The next cycle re-sends the same cursors; the
    /// server's GREATEST upsert makes that idempotent.
    private func acknowledgePull(deviceId: String) async {
        guard let ackSender else { return }
        let cursors: [String: Int64]
        do {
            cursors = try await db.dbQueue.read { database in
                var result: [String: Int64] = [:]
                let rows = try Row.fetchAll(
                    database, sql: "SELECT category, cursor FROM sync_checkpoint")
                for row in rows {
                    if let category = row["category"] as? String,
                       let cursor = row["cursor"] as? Int64 {
                        result[category] = cursor
                    }
                }
                return result
            }
        } catch {
            E2EDebug.log("ack: checkpoint read failed (non-fatal): \(error)")
            return
        }
        guard !cursors.isEmpty else { return }
        do {
            _ = try await ackSender.ack(deviceId: deviceId, categories: cursors)
        } catch {
            E2EDebug.log("ack failed (non-fatal): \(error)")
        }
    }

    private func failRetryable(_ error: Error, schedule: Bool = true) {
        failureStreak += 1
        lastErrorDescription = String(describing: error)
        lastError = error
        state = .partialFailure(attempt: failureStreak)
        E2EDebug.log("runCycle FAILED (retryable, attempt=\(failureStreak)): \(error)")
        if schedule {
            scheduleRetry()
        }
    }

    // MARK: - Retry with backoff (R12)

    private func scheduleRetry() {
        retryTask?.cancel()
        let delay = PushBackoff.delay(forAttempt: failureStreak)
        retryTask = Task { [weak self] in
            await self?.sleepFn(delay)
            guard let self, !Task.isCancelled else { return }
            self.retryTask = nil
            if !self.isCycleRunning {
                self.startCycle(.userRequest)
            }
        }
    }

    // MARK: - Local-change trigger (outbox observation)

    private func startOutboxObservation() {
        guard outboxTask == nil else { return }
        let observation = ValueObservation.tracking { database -> Int in
            try Int.fetchOne(
                database,
                sql: "SELECT COUNT(*) FROM sync_outbox WHERE status IN ('pending','sent')") ?? 0
        }
        let values = observation.values(in: db.dbQueue)
        outboxTask = Task { [weak self] in
            do {
                for try await count in values {
                    guard let self else { break }
                    self.handleOutboxChange(count)
                }
            } catch {
                // Storage error during observation — the engine keeps running;
                // the next trigger re-syncs. Nothing is lost (outbox is durable).
            }
        }
    }

    private func handleOutboxChange(_ count: Int) {
        if let last = lastOutboxCount, count > last {
            requestSync(.localChange)
        }
        lastOutboxCount = count
    }

    // MARK: - Connectivity-restoration trigger (FR-016 / FR-040)

    private func startConnectivityTask() {
        guard connectivityTask == nil else { return }
        let source = networkChanges
        let probe = isBackendReachable
        connectivityTask = Task { [weak self] in
            for await _ in source.changes() {
                guard let self, !Task.isCancelled else { break }
                let reachable = await probe()
                if self.hasProbed, reachable, !self.wasReachable {
                    // TRANSITION to reachable — restoration of connectivity.
                    self.requestSync(.connectivityRestored)
                }
                self.hasProbed = true
                self.wasReachable = reachable
            }
        }
    }
}
