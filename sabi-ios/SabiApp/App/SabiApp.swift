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

    /// Token lifecycle (FR-047) — also gates background-sync scheduling.
    private let tokenManager: TokenManager

    init() {
        #if DEBUG
        Self.resetLocalStoreIfRequested()
        #endif
        do {
            let database = try AppDatabase()
            // Best-effort: seeding must not block a read-only boot (AS7).
            try? ReferenceSeeder.seed(database)
            db = database
            E2EDebug.log("boot: db opened")
        } catch {
            bootError = LocalStoreErrorMapper.map(error)
            E2EDebug.log("boot FAILED: \(error)")
        }
        tokenManager = TokenManager(store: CredentialStore())
        account = AccountViewModel(
            tokenManager: tokenManager,
            authClient: AuthClient(baseURL: AppConfig.backendBaseURL, transport: URLSessionTransport()),
            google: UnconfiguredGoogleIdTokenProvider())

        // Sync engine (FR-016): the token provider captures the TokenManager
        // VALUE (Sendable) — it resolves/renews the Bearer token per cycle;
        // nil = stay local-only, local data untouched (FR-014/FR-047).
        if let db, let deviceId = try? DeviceIdentity.deviceId(in: db) {
            // Capture the TokenManager VALUE (Sendable) — it resolves/renews
            // the Bearer token per cycle; nil = stay local-only (FR-014/FR-047).
            let tokenManager = self.tokenManager
            let client = SyncClient(
                baseURL: AppConfig.backendBaseURL,
                transport: URLSessionTransport(),
                tokenProvider: { await tokenManager.ensureToken(online: true) })
            let sessionCache = SyncSessionCache()
            let prober = TCPBackendProber.forBackend()
            syncEngine = SyncEngine(
                db: db,
                pushEngine: PushEngine(db: db, pusher: ClientPusher(client: client, sessionCache: sessionCache)),
                pullEngine: InitialSyncEngine(
                    puller: ClientPuller(client: client, sessionCache: sessionCache, deviceId: deviceId),
                    db: db),
                tokenProvider: { await tokenManager.ensureToken(online: true) },
                networkChanges: NWPathMonitorSource(),
                isBackendReachable: { await prober.probe() },
                categories: SyncCategories.all)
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
}

/// Root of the view tree: error screen on boot failure, otherwise the tank list.
struct RootView: View {
    @Environment(AppEnvironment.self) private var env

    var body: some View {
        if let db = env.db {
            NavigationStack {
                TankListView()
            }
        } else {
            BootErrorView(error: env.bootError ?? .unknown("Unknown error"))
        }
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
