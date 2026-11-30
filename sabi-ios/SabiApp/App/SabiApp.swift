import SwiftUI

/// Sabi — offline-first aquarium data manager with bidirectional synchronization.
///
/// Entry point. The app boots the local persistence layer (GRDB, WAL) and wires
/// the feature roots. The sync engine is trigger-based (FR-016) and never blocks
/// the UI (FR-006).
@main
struct SabiApp: App {
    @State private var env = AppEnvironment()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(env)
                // T061 (R9): ask the system for an opportunistic background
                // refresh when the app leaves the foreground.
                .onChange(of: scenePhase) { _, phase in
                    if phase == .background {
                        env.scheduleBackgroundSync()
                    }
                }
        }
    }
}

/// Boots the local store exactly once and exposes it to the view tree.
///
/// `db` is nil when the database could not be opened at all — the root then
/// shows a clear error screen instead of a broken UI (AS7: storage exhaustion
/// still boots, because `AppDatabase` falls back to a read-only open).
@MainActor @Observable
final class AppEnvironment {

    /// The local store, or nil when boot failed (see `bootError`).
    private(set) var db: AppDatabase?
    /// The typed boot failure, when `db` is nil.
    private(set) var bootError: LocalStoreError?

    /// Account + sign-in state (US2). Signing in is optional — the app is
    /// local-only by default and stays fully usable when signed out (FR-014).
    let account: AccountViewModel

    /// The sync engine (US3, T059) — trigger-based (FR-016), never blocks the
    /// UI (FR-006). Nil when the local store could not be opened.
    private(set) var syncEngine: SyncEngine?

    /// Shared backend-reachability monitor (FR-040, US5) — the status surface
    /// reads its state; the engine's restoration trigger probes the same host.
    private(set) var connectivityMonitor: ConnectivityMonitor?

    /// Server-side last sync for the status surface (FR-038) — best-effort:
    /// nil when signed out or the request fails; the local value still shows.
    private(set) var serverLastSync: (@Sendable () async -> Date?)?

    /// The sync client (US4) — shared by the engine AND the merge review, so
    /// both resolve tokens through the same (gated) provider.
    private(set) var syncClient: SyncClient?
    /// The negotiated-session cache (FR-032) — shared by the push/pull seams.
    private(set) var sessionCache: SyncSessionCache?

    /// Token lifecycle (FR-047) — also gates background-sync scheduling.
    private let tokenManager: TokenManager

    init() {
        #if DEBUG
        Self.resetLocalStoreIfRequested()
        #endif
        // Local mirror of `db`: the stored property may not be READ until all
        // stored properties are initialized (the account VM needs it below).
        var openedDatabase: AppDatabase?
        do {
            let database = try AppDatabase()
            // Best-effort: seeding must not block a read-only boot (AS7).
            try? ReferenceSeeder.seed(database)
            openedDatabase = database
            E2EDebug.log("boot: db opened")
        } catch {
            bootError = LocalStoreErrorMapper.map(error)
            E2EDebug.log("boot FAILED: \(error)")
        }
        db = openedDatabase
        #if DEBUG
        Self.runDeviceMoveHooks(openedDatabase)   // T075: -ExportTo / -ImportFrom
        #endif
        tokenManager = TokenManager(store: CredentialStore())
        account = AccountViewModel(
            tokenManager: tokenManager,
            authClient: AuthClient(baseURL: AppConfig.backendBaseURL, transport: URLSessionTransport()),
            google: UnconfiguredGoogleIdTokenProvider(),
            database: openedDatabase)

        // Sync engine (FR-016): the token provider captures the TokenManager
        // VALUE (Sendable) — it resolves/renews the Bearer token per cycle;
        // nil = stay local-only, local data untouched (FR-014/FR-047).
        // US4 AS6: the gate blocks sync while a merge review is pending or
        // cancelled; a DB failure stays local-only. Legacy sessions (no link
        // row) stay open (SC-006).
        if let db, let deviceId = try? DeviceIdentity.deviceId(in: db) {
            // Capture the TokenManager VALUE (Sendable) — it resolves/renews
            // the Bearer token per cycle; nil = stay local-only (FR-014/FR-047).
            let tokenManager = self.tokenManager
            let client = SyncClient(
                baseURL: AppConfig.backendBaseURL,
                transport: URLSessionTransport(),
                tokenProvider: {
                    guard (try? SyncGate.isOpen(deviceId: deviceId, in: db)) == true else { return nil }
                    return await tokenManager.ensureToken(online: true)
                },
                // Sliding TTL (FR-047): the backend re-issues the JWT on every
                // authenticated response — persist it (mirrors the webclient) so
                // a long-lived session outlives the token TTL. The sentWith guard
                // drops late responses after sign-out/re-sign-in.
                tokenRefresher: { sent, renewed in
                    tokenManager.applyRenewedToken(renewed, sentWith: sent)
                })
            let sessionCache = SyncSessionCache()
            syncClient = client
            self.sessionCache = sessionCache
            let prober = TCPBackendProber.forBackend()
            // US5: the status surface reads the shared monitor; the engine's
            // restoration trigger probes the SAME host (FR-040, one prober).
            let monitor = ConnectivityMonitor(
                prober: prober, networkChanges: NWPathMonitorSource())
            monitor.start()
            connectivityMonitor = monitor
            syncEngine = SyncEngine(
                db: db,
                pushEngine: PushEngine(db: db, pusher: ClientPusher(client: client, sessionCache: sessionCache)),
                pullEngine: InitialSyncEngine(
                    puller: ClientPuller(client: client, sessionCache: sessionCache, deviceId: deviceId),
                    db: db),
                tokenProvider: {
                    guard (try? SyncGate.isOpen(deviceId: deviceId, in: db)) == true else { return nil }
                    return await tokenManager.ensureToken(online: true)
                },
                networkChanges: NWPathMonitorSource(),
                isBackendReachable: { await prober.probe() },
                categories: SyncCategories.all,
                ackSender: ClientAckSender(client: client, sessionCache: sessionCache))
            // FR-038: the status surface merges this device's last clean cycle
            // with the server-reported value (another device may be ahead).
            let statusClient = client
            let statusSessionCache = sessionCache
            serverLastSync = { [tokenManager] in
                guard await tokenManager.ensureToken(online: true) != nil else { return nil }
                do {
                    let session = try await statusSessionCache.session(for: statusClient, deviceId: deviceId)
                    let status = try await statusClient.status(session: session)
                    return SyncInstant.parse(status.lastSuccessfulSync)
                } catch {
                    return nil   // best-effort: the local value still shows
                }
            }
            syncEngine?.start()
            // T061 (R9): opportunistic background refresh — degrades to
            // foreground triggers when the system does not run the task.
            if let syncEngine {
                BackgroundSync.register(engine: syncEngine)
            }
            E2EDebug.log("boot: sync engine started (deviceId=\(deviceId))")
        } else {
            E2EDebug.log("boot: NO SYNC ENGINE (db=\(db != nil))")
        }
    }

    /// T061 (R9): asks the system for an opportunistic background refresh.
    /// Only meaningful with a stored session — signed-out runs would no-op
    /// and waste a system slot. Submission is best-effort: the FR-016
    /// foreground triggers keep the data fresh regardless.
    func scheduleBackgroundSync() {
        guard tokenManager.credentials != nil else { return }
        BackgroundSync.schedule()
    }

    /// US4 (T072): builds the merge review view model for this device — nil
    /// when the store, the device identity, or the sync client is unavailable.
    /// The VM stays engine-free: it invokes its `onLinkActivated` hook the moment
    /// the link becomes `active`, and this factory wires that hook to the first
    /// normal sync cycle (`SyncEngine.requestSync(.userRequest)`) — so sign-in
    /// alone triggers the initial sync (US4 AS2), no manual "continue" tap needed.
    ///
    /// The review gets its OWN, ungated token provider. It is part of the
    /// LINKING flow — it is what moves the link `pending_merge` → `active` — so
    /// it must be able to authenticate (pre-link push, detection, resolve) even
    /// while the link is `pending_merge`. The shared client's provider is gated
    /// by `SyncGate`, which is closed exactly in that state; reusing it would
    /// deadlock the review (`notSignedIn` → `.failed`, retry forever). The sync
    /// engine keeps the shared, gated client, so `pending_merge` still blocks
    /// background sync (US4 AS6).
    func makeMergeReviewViewModel() -> MergeReviewViewModel? {
        guard let db, let deviceId = try? DeviceIdentity.deviceId(in: db),
              let client = syncClient, let sessionCache else { return nil }
        let tokenManager = self.tokenManager
        let reviewClient = SyncClient(
            baseURL: client.baseURL,
            transport: client.transport,
            tokenProvider: { await tokenManager.ensureToken(online: true) },
            tokenRefresher: client.tokenRefresher)
        return MergeReviewViewModel(
            client: reviewClient,
            pushEngine: PushEngine(db: db, pusher: ClientPusher(client: reviewClient, sessionCache: sessionCache)),
            database: db,
            deviceId: deviceId,
            onLinkActivated: { [weak self] in
                // The link just became `active` — start the first normal sync
                // cycle now, so sign-in alone converges the local state (US4 AS2).
                self?.syncEngine?.requestSync(.userRequest)
            })
    }

    /// US7 (T081): builds the consent view model for this device — nil when
    /// the store is unavailable. The VM is main-actor bound; consent writes
    /// are UI-driven and serialized.
    func makeConsentViewModel() -> ConsentViewModel? {
        guard let db else { return nil }
        return ConsentViewModel(service: ConsentService(db: db))
    }

    /// Stops the sync engine (FR-023) and closes the database cleanly
    /// (WAL checkpointed, `-wal` removed).
    func shutdown() {
        syncEngine?.stop()
        db?.close()
    }

    /// Test-only hook: when the app is launched with `-ResetLocalStore`, wipe
    /// the local store (including WAL side files) before it is opened. UI tests
    /// use this to guarantee a deterministic, empty starting state per test
    /// class — XCUI has no public API to uninstall the app under test.
    /// Only compiled into debug builds; never active in release.
    static func resetLocalStoreIfRequested() {
        guard CommandLine.arguments.contains("-ResetLocalStore") else { return }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.removeItem(at: base.appendingPathComponent("Sabi", isDirectory: true))
    }

    /// Test-only device-move hooks (T075): XCUI cannot move files between app
    /// instances, so the tests transfer the export file through absolute paths
    /// in the simulator's shared filesystem:
    /// - `-ExportTo <path>`: export the current local store to `path`.
    /// - `-ImportFrom <path>`: import that file into the (fresh) local store
    ///   and persist the per-category outcome — `ExportView` displays it for
    ///   verification (US6 AS2).
    /// DEBUG only — never active in release builds.
    static func runDeviceMoveHooks(_ db: AppDatabase?) {
        guard let db else { return }
        if let path = launchArgumentValue("-ExportTo") {
            do {
                try AiJsonExporter().export(from: db.dbQueue)
                    .write(to: URL(fileURLWithPath: path))
            } catch {
                E2EDebug.log("device-move hook: export FAILED \(error)")
            }
        }
        if let path = launchArgumentValue("-ImportFrom") {
            do {
                let data = try Data(contentsOf: URL(fileURLWithPath: path))
                let result = try AiJsonImporter().importData(data, into: db.dbQueue)
                ImportSummary.persist(ImportSummary(
                    fileCounts: AiJsonImporter.declaredSummary(from: data),
                    imported: result.imported,
                    skippedExisting: result.skippedExisting))
            } catch {
                E2EDebug.log("device-move hook: import FAILED \(error)")
            }
        }
    }

    /// The argument value following `flag` in the launch arguments (test hooks).
    static func launchArgumentValue(_ flag: String) -> String? {
        let args = CommandLine.arguments
        guard let index = args.firstIndex(of: flag), index + 1 < args.count else { return nil }
        return args[index + 1]
    }
}

/// Root of the view tree: error screen on boot failure, otherwise the tank list.
struct RootView: View {
    @Environment(AppEnvironment.self) private var env

    var body: some View {
        Group {
            if let db = env.db {
                NavigationStack {
                    TankListView()
                }
            } else {
                BootErrorView(error: env.bootError ?? .unknown("Unknown error"))
            }
        }
        // Aquamarin design: the app-wide tint (prominent buttons, toggles,
        // selections, links) — deep aquamarine, white text 5.5:1 (WCAG AA).
        .tint(Theme.primary)
    }
}

/// Clear, actionable error screen for a failed boot (AS7 / FR-008).
struct BootErrorView: View {
    let error: LocalStoreError

    var body: some View {
        ContentUnavailableView {
            Label(String(localized: "boot.error.title"), systemImage: "exclamationmark.triangle")
        } description: {
            Text(error.message)
        }
    }
}
