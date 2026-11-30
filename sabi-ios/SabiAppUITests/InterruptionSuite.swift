import XCTest
import Foundation

/// Standardized interruption suite (SC-004, quickstart Scenario 4).
///
/// 100 randomized runs. Each run:
///   1. **Offline**: create a tank + fish in the app (outbox fills, nothing on
///      the server yet).
///   2. **Online**: connectivity restored → sync starts (FR-016 trigger).
///   3. **Random interruption** at a random point inside the sync window:
///      - app termination (user force-quit),
///      - simulated low-battery shutdown (sudden process death, no graceful
///        cleanup — same code path as termination),
///      - network loss (backend unreachable while the app is alive).
///   4. **Recovery**: relaunch online (startup trigger FR-016; for the
///      network-loss case this also restores connectivity) → the sync resumes
///      from the last acknowledged point (durable outbox, cursors advance only
///      on ack — data-model.md §1.4, protocol §6).
///   5. **Assert**: every locally created record exists on the server exactly
///      once with intact field values — zero loss, zero corruption, no
///      duplicates from re-sent batches (FR-019 idempotency).
///
/// Run 1 starts with `-ResetLocalStore`, so it is a genuine *initial* sync;
/// runs 2…N are *incremental* syncs on the persisted store (quickstart:
/// "initial or incremental sync").
///
/// **Opt-in class** (same pattern as US3CheckpointE2ETests): skips cleanly
/// when the local Docker stack is not reachable. To execute:
///
///   1. `cd devops/sabi_docker_sdk && docker compose up -d sabi-backend`
///   2. `xcodebuild test -project SabiApp.xcodeproj -scheme SabiApp \
///        -destination 'platform=iOS Simulator,name=iPhone 17' \
///        -only-testing:SabiAppUITests/InterruptionSuite`
///
/// Tunables (Xcode scheme → "Environment Variables", or constants below):
///   - `SABI_INTERRUPT_RUNS`  — run count (default 100, the SC-004 mandate)
///   - `SABI_INTERRUPT_SEED`  — RNG seed (default fixed → reproducible runs)
///
/// **Offline mechanism (Xcode 27)**: the Device Hub has no airplane mode and
/// no CLI network switch (AGENTS.md "Apple Simmulator" — CLI only, no UI
/// automation). Instead the offline phase relaunches the app with the DEBUG
/// launch argument `-sabi.backendBaseURL` pointed at a closed loopback port:
/// every connection is refused instantly, which is the strongest deterministic
/// "network loss" the app can face. setUp verifies the port is closed, so a
/// broken offline phase fails loudly instead of silently degrading to an
/// all-online run (the failure mode the old airplane-mode no-op had).
/// Deterministic mid-sync drops are covered by the unit tests (T050–T052).
final class InterruptionSuite: XCTestCase {

    // MARK: - Configuration

    /// SC-004 mandate: 100 randomized runs.
    private static let defaultRuns = 100
    /// Fixed default seed → the same interruption sequence on every run, so a
    /// failure is reproducible. Override with SABI_INTERRUPT_SEED to explore
    /// other sequences.
    private static let defaultSeed: UInt64 = 0x5AB1_2026

    /// xcodebuild does NOT propagate shell environment variables to the UI test
    /// runner (verified: `ProcessInfo.environment["SABI_INTERRUPT_RUNS"]` is nil
    /// even when set on the xcodebuild command line), and `NSHomeDirectory()` is
    /// a per-launch simulator app container. So the tunables come from an
    /// optional host file `<hostHome>/sabi_interrupt_config` with `key=value`
    /// lines (`runs=`, `seed=`); the host writes it before a smoke run and
    /// deletes it for the full SC-004 mandate (100 runs, fixed seed).
    private var config: (runs: Int, seed: UInt64, source: String) {
        var runs = Self.defaultRuns
        var seed = Self.defaultSeed
        var source = "defaults"
        if let envRuns = ProcessInfo.processInfo.environment["SABI_INTERRUPT_RUNS"],
           let parsed = Int(envRuns) {
            runs = parsed
            source = "environment"
        }
        if let hostHome = Self.hostHome,
           let text = try? String(contentsOfFile: hostHome + "/sabi_interrupt_config", encoding: .utf8) {
            for line in text.split(separator: "\n") {
                let parts = line.split(separator: "=", maxSplits: 1).map(String.init)
                guard parts.count == 2 else { continue }
                let key = parts[0].trimmingCharacters(in: .whitespaces)
                let value = parts[1].trimmingCharacters(in: .whitespaces)
                switch key {
                case "runs": runs = Int(value) ?? runs
                case "seed": seed = UInt64(value) ?? seed
                default: break
                }
            }
            source = "file"
        }
        return (runs, seed, source)
    }

    private var runs: Int { config.runs }

    private var seed: UInt64 { config.seed }

    /// The host home directory the runner can read directly (verified: the
    /// simulator's test process sees the host APFS). `NSHomeDirectory()` points
    /// into `…/Library/Developer/CoreSimulator/Devices/<UDID>/data/Containers/
    /// Data/Application/<guid>` — everything before the CoreSimulator component
    /// is the host home. Outside a simulator (unit-test context) home is fine.
    private static var hostHome: String? {
        let home = NSHomeDirectory()
        if let idx = home.range(of: "/Library/Developer/CoreSimulator") {
            return String(home[..<idx.lowerBound])
        }
        return home
    }

    /// The interruption applied in a run. `batteryShutdown` is modeled as a
    /// sudden process death (no graceful cleanup) — indistinguishable from a
    /// force-quit at the persistence layer, which is exactly what SC-004
    /// requires to be safe against.
    private enum Interruption: CaseIterable {
        case appTermination
        case batteryShutdown
        case networkLoss

        var label: String {
            switch self {
            case .appTermination: return "app-termination"
            case .batteryShutdown: return "battery-shutdown"
            case .networkLoss: return "network-loss"
            }
        }
    }

    /// Deterministic RNG (SplitMix64) — small, seedable, no platform deps.
    private struct SplitMix64: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    // MARK: - Fixtures / state

    var app: XCUIApplication!
    private let backend = "http://localhost:8080/sabi"
    /// Dead backend for the offline phase (see header note): a closed loopback
    /// port refuses every connection instantly. Port 9 (discard) is never
    /// bound on the host — setUp verifies this before the first run.
    private let offlineBackend = "http://127.0.0.1:9/sabi"
    private var token = ""
    /// Shared suffix so cleanup can find this suite's records.
    private let runSeed = UUID().uuidString.prefix(4).uppercased()

    // MARK: - Setup / Teardown

    override func setUpWithError() throws {
        continueAfterFailure = false
        do {
            token = try login()
        } catch {
            throw XCTSkip("live backend not reachable at \(backend) — the interruption suite is opt-in")
        }
        verifyOfflinePortClosed()
        app = XCUIApplication()
        // Run 1 must be a genuine initial sync → fresh local store. The
        // Keychain session survives the reset, so sign-in is a one-time step.
        app.launchArguments = [
            "-AppleLocale", "en_US", "-AppleLanguages", "(en)",
            "-ResetLocalStore", "-sabi.backendBaseURL", backend,
        ]
        app.terminate()
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 15), "app did not launch")
        app.launchArguments = [
            "-AppleLocale", "en_US", "-AppleLanguages", "(en)",
            "-sabi.backendBaseURL", backend,
        ]
        signInViaUI()
    }

    override func tearDownWithError() throws {
        cleanupOwnTanks()   // best-effort: leave the test account as found
        app?.terminate()
    }

    // MARK: - The suite (SC-004)

    func testInterruptionSuiteZeroLossZeroCorruption() throws {
        let cfg = config
        print("InterruptionSuite: config runs=\(cfg.runs) seed=0x\(String(cfg.seed, radix: 16)) source=\(cfg.source)")
        var rng = SplitMix64(state: cfg.seed)
        var applied: [Interruption: Int] = [:]

        for run in 1...runs {
            let suffix = "INT\(runSeed)-\(run)"
            // 1–3 fish per run — randomized payload size.
            let fishCount = Int.random(in: 1...3, using: &rng)
            let roles = (1...fishCount).map { "int\($0) \(suffix)" }

            // ── 1. Offline: outbox fills, nothing on the server yet ─────────
            setOffline(true)
            createTankInApp(name: suffix, volume: "100")
            for role in roles { addFishInApp(to: suffix, role: role) }
            // Offline mechanism check: the outbox must be pending AND the
            // server must not have the tank yet — otherwise this run silently
            // degraded to an all-online sync (the airplane-mode no-op mode).
            let badgeShown = app.staticTexts["sync.pendingBadge"].waitForExistence(timeout: 5)
                || app.buttons["sync.pendingBadge"].waitForExistence(timeout: 5)
            XCTAssertTrue(badgeShown, "run \(run): outbox must be pending while offline")
            XCTAssertEqual(try tankId(named: suffix), 0,
                           "run \(run): offline-created tank must NOT be on the server yet")

            // ── 2. Online: connectivity restoration triggers the sync ───────
            setOffline(false)

            // ── 3. Random interruption inside the sync window ───────────────
            let interruption = Interruption.allCases.randomElement(using: &rng)!
            applied[interruption, default: 0] += 1
            // Random offset inside the sync window (localhost round-trip is
            // fast — a late offset may land after completion; that still
            // validates the happy path, an early one hits in-flight).
            let windowMs = Int.random(in: 0...1500, using: &rng)
            usleep(usec(windowMs))

            var processDied = false
            switch interruption {
            case .appTermination, .batteryShutdown:
                // Sudden death — no graceful cleanup, whatever the in-flight
                // state is. The outbox must survive (US1 durability).
                app.terminate()
                processDied = true
            case .networkLoss:
                // Backend goes dark while the app is alive (relaunch with the
                // dead URL — Xcode 27 has no in-place network switch). The
                // in-flight cycle dies with the process; the outbox must
                // survive the offline window and drain after recovery.
                setOffline(true)
                let lossMs = Int.random(in: 1000...3000, using: &rng)
                usleep(usec(lossMs))    // let the in-flight round trip die
            }

            // ── 4. Recovery: resume from the last acknowledged point ────────
            // One path covers all cases: relaunch online. For a dead process
            // this is the .startup trigger (FR-016); for the offline window it
            // restores connectivity. The outbox resumes from the last ack.
            setOffline(false)
            var drained = pollOutboxDrained(timeout: 60)
            if !drained {
                // A heavily loaded simulator can stretch a single run beyond
                // the dev JWT TTL (600 s). An expired session stays local-only
                // by design (FR-047: no silent renewal for email/password) —
                // the app prompts re-sign-in on reconnect; do what a user
                // would, then drain.
                if appLogSaysNoToken() {
                    print("InterruptionSuite: run \(run): session expired mid-run — re-signing in (FR-047)")
                    captureUI("run\(run)_sessionExpired")
                    signInViaUI()
                    setOffline(false)   // relaunch → .startup trigger with the fresh token
                    drained = pollOutboxDrained(timeout: 120)
                } else {
                    captureUI("run\(run)_outboxNotDrained")
                }
            }
            XCTAssertTrue(drained, "run \(run): outbox must be drained after the recovery sync (\(interruption.label))")

            // ── 5. Zero loss, zero corruption, no duplicates ────────────────
            let tankId = try tankId(named: suffix)
            XCTAssertGreaterThan(tankId, 0, "run \(run): offline-created tank must reach the server (\(interruption.label))")
            let tank = try tank(named: suffix)
            XCTAssertEqual(tank?["size"] as? Int, 100,
                           "run \(run): tank volume must be intact (corruption check)")
            let fish = try fishInTank(tankId)
            for role in roles {
                let matches = fish.filter { ($0["commonName"] as? String) == role }
                XCTAssertEqual(matches.count, 1,
                               "run \(run): fish '\(role)' must exist exactly once (\(interruption.label))")
            }
            let duplicates = Dictionary(
                grouping: fish.filter { ($0["commonName"] as? String)?.hasPrefix("int") == true },
                by: { $0["commonName"] as? String ?? "" })
            for (role, group) in duplicates where group.count > 1 {
                XCTFail("run \(run): duplicate fish '\(role)' after re-sent batch (idempotency, FR-019)")
            }
            print("InterruptionSuite: run \(run)/\(runs) OK — \(interruption.label), \(fishCount) fish, tank id \(tankId)")

            // Keep the account clean between runs (fish first, then tank).
            cleanupTank(tankId: tankId, fish: fish)
        }

        print("InterruptionSuite: \(runs) runs complete — distribution: "
            + Interruption.allCases.map { "\($0.label)=\(applied[$0, default: 0])" }.joined(separator: ", "))
    }

    // MARK: - Sign-in (US2 UI)

    private func signInViaUI() {
        app.buttons["tankList.account"].tap()
        // Three possible start states (Keychain session survives -ResetLocalStore):
        //  (a) signed out            → sign-in form (Email field)
        //  (b) signed in, active link → account form ("Signed in as")
        //  (c) signed in, pending_merge link left by an interrupted previous run
        //      → merge review (auto-completes on a fresh store) — no sign-out
        //      button exists there, so the review must finish first.
        var reviewVisible = false
        let sheetDeadline = Date().addingTimeInterval(15)
        while Date() < sheetDeadline {
            if app.textFields["Email"].exists { break }                    // (a)
            if app.staticTexts["Signed in as"].exists { break }            // (b)
            if app.buttons["merge.continue"].exists
                || app.buttons["merge.retry"].exists
                || app.buttons["merge.apply"].exists { reviewVisible = true; break }   // (c)
            usleep(250_000)
        }
        if reviewVisible {
            completeMergeReview()   // taps merge.continue → sheet closes, link active
            app.buttons["tankList.account"].tap()
        }
        if app.staticTexts["Signed in as"].waitForExistence(timeout: 5) {
            // (b/c): sign out so the UI flow is exercised deterministically.
            app.buttons["account.signOut"].tap()
            _ = waitGone(app.staticTexts["Signed in as"], timeout: 5)
            app.buttons["tankList.account"].tap()
        }
        typeInto(app.textFields["Email"], "sabi@bluewhale.de")
        // Secure fields expose no readable value → skip the landing check.
        typeInto(app.secureTextFields["Password"], "clibanarius", verify: false)
        app.buttons["signIn.submit"].tap()
        XCTAssertTrue(waitGone(app.textFields["Email"], timeout: 15),
                      "sign-in must succeed and close the sheet")
        completeMergeReview()
    }

    /// US4 (AS6): sign-in leaves the account link in `pending_merge` and
    /// DISMISSES the sheet (SignInView) — the merge review only runs while the
    /// account sheet is open, so the sync gate stays closed until we reopen it
    /// and let the review finish. With a fresh local store there are no
    /// candidates → the review auto-activates the link (AS1/AS2) and shows the
    /// done summary (`merge.continue`). Without this, every later sync cycle
    /// is blocked (no token → local-only) — the suite would lose all data.
    private func completeMergeReview() {
        let deadline = Date().addingTimeInterval(45)
        var lastTapAttempt = Date.distantPast
        while true {
            // The iOS system password-save sheet appears non-deterministically
            // after a successful sign-in and blocks every tap behind it. Its
            // labels follow the DEVICE locale (not the app's -AppleLocale).
            if dismissPasswordSheetIfNeeded() { lastTapAttempt = .distantPast }

            // A tap right after sign-in can be lost in the sign-in sheet's
            // dismiss animation (its backdrop still swallows touches) — keep
            // tapping until the account sheet is actually open.
            if !accountSheetIsOpen(), Date().timeIntervalSince(lastTapAttempt) >= 2 {
                print("InterruptionSuite: tapping tankList.account (sheet not open yet)")
                app.buttons["tankList.account"].tap()
                lastTapAttempt = Date()
            }

            if app.buttons["merge.continue"].exists {
                // .done: the link is active. Tap → first sync cycle + sheet closes.
                app.buttons["merge.continue"].tap()
                return
            }
            // The account form replaced the review (same end state: link active).
            if app.staticTexts["Signed in as"].exists { return }
            if app.buttons["merge.retry"].waitForExistence(timeout: 3) {
                captureUI("mergeReviewFailed")
                XCTFail("merge review failed after sign-in — link stuck in pending_merge, sync would stay gated")
                return
            }
            if app.buttons["merge.apply"].waitForExistence(timeout: 1) {
                captureUI("mergeReviewCandidates")
                XCTFail("merge review found candidates on a fresh local store — expected auto-activation (AS1/AS2)")
                return
            }
            if Date() > deadline {
                captureUI("mergeReviewTimeout")
                XCTFail("merge review did not complete within 45s — link stuck in pending_merge, sync would stay gated")
                return
            }
            usleep(250_000)
        }
    }

    /// The account sheet is open when any of its known content is visible:
    /// the merge-review phases, the signed-in form, or the sign-in form.
    private func accountSheetIsOpen() -> Bool {
        app.buttons["merge.continue"].exists
            || app.buttons["merge.retry"].exists
            || app.buttons["merge.apply"].exists
            || app.buttons["account.signOut"].exists
            || app.staticTexts["Signed in as"].exists
            || app.textFields["Email"].exists
    }

    /// The iOS system password-save sheet (autofill, "Passwort sichern?") can
    /// appear after a successful sign-in and block the UI. Decline it — tests
    /// must not store credentials in the simulator's autofill. Returns `true`
    /// when a sheet was dismissed, so the caller can re-issue a tap that may
    /// have landed on the sheet's backdrop.
    @discardableResult
    private func dismissPasswordSheetIfNeeded() -> Bool {
        // The sheet's labels follow the DEVICE locale, not -AppleLocale.
        for label in ["Später", "Later"] {
            let button = app.buttons[label]
            if button.waitForExistence(timeout: 0.5) {
                button.tap()
                _ = waitGone(button, timeout: 3)
                return true
            }
        }
        return false
    }

    // MARK: - App UI actions (conventions from US3CheckpointE2ETests)

    /// The previous run ends on the tank detail (addFishInApp navigates in);
    /// walk back to the list before creating the next run's tank.
    private func ensureOnTankList() {
        if app.buttons["tankList.add"].waitForExistence(timeout: 2) { return }
        // The back button has no stable "Back" identifier in this locale — it
        // is the first button of the navigation bar (SyncStatusTests pattern).
        for _ in 0..<3 {
            let back = app.navigationBars.firstMatch.buttons.firstMatch
            guard back.waitForExistence(timeout: 2) else { break }
            back.tap()
            usleep(500_000)
        }
        XCTAssertTrue(app.buttons["tankList.add"].waitForExistence(timeout: 5),
                      "must be back on the tank list")
    }

    private func createTankInApp(name: String, volume: String) {
        ensureOnTankList()
        app.buttons["tankList.add"].tap()
        // The sheet slides up for ~0.5 s; a tap during the animation is lost
        // (observed: first field empty, second fine). Wait + settle.
        XCTAssertTrue(app.textFields["tankForm.name"].waitForExistence(timeout: 5),
                      "the tank form must open")
        usleep(600_000)
        typeInto(app.textFields["tankForm.name"], name)
        typeInto(app.textFields["tankForm.volume"], volume)
        app.buttons["Saltwater"].tap()
        app.buttons["Reef"].tap()
        app.buttons["tankForm.save"].tap()
        let appeared = app.staticTexts[name].waitForExistence(timeout: 30)
        if !appeared { captureUI("tankCreateFailed") }
        XCTAssertTrue(appeared, "created tank must appear in the list")
    }

    /// Opens a tank from the list. The row can re-render between the existence
    /// check and the tap (a sync cycle refreshes the list), so the tap is
    /// retried until the detail screen is actually shown.
    private func openTank(_ name: String) {
        let deadline = Date().addingTimeInterval(30)
        while true {
            guard app.staticTexts[name].waitForExistence(timeout: 5) else {
                XCTFail("tank \(name) must be visible in the list")
                return
            }
            app.staticTexts[name].firstMatch.tap()
            if app.buttons["tankDetail.addFish"].waitForExistence(timeout: 5) { return }
            guard Date() < deadline else {
                XCTFail("could not open tank \(name) — the tap keeps losing the race")
                return
            }
        }
    }

    private func addFishInApp(to tankName: String, role: String) {
        openTank(tankName)
        app.buttons["tankDetail.addFish"].tap()
        // Same sheet-animation race as createTankInApp: wait + settle.
        XCTAssertTrue(app.textFields["fishForm.role"].waitForExistence(timeout: 5),
                      "the fish form must open")
        usleep(600_000)
        selectOption(from: "fishForm.catalogue", option: "Clownfish")
        typeInto(app.textFields["fishForm.role"], role)
        app.buttons["fishForm.save"].tap()
        XCTAssertTrue(app.staticTexts[role].waitForExistence(timeout: 10),
                      "fish with role \(role) must appear in the tank detail")
    }

    /// Polls until the pending-change badge is gone (outbox drained). The
    /// badge renders only for count > 0, so absence means "synced". Returns
    /// `false` if the badge is still visible after `timeout` — the caller
    /// decides the recovery path (e.g. FR-047 re-sign-in).
    private func pollOutboxDrained(timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline, pendingBadgeVisible {
            usleep(500_000)
        }
        return !pendingBadgeVisible
    }

    /// Whether the app's own debug log shows the most recent sync cycle
    /// skipping for a missing token (`no token → local-only skip`) — the
    /// engine's ground truth for "the session expired mid-run", which no UI
    /// surface reports. The test runner sees the host APFS, so the app
    /// container is read directly (most recently modified log wins).
    private func appLogSaysNoToken() -> Bool {
        let home = NSHomeDirectory()
        guard let csIdx = home.range(of: "/Library/Developer/CoreSimulator") else { return false }
        let hostHome = String(home[..<csIdx.lowerBound])
        guard let devIdx = home.range(of: "/Devices/"),
              let slash = home[devIdx.upperBound...].range(of: "/") else { return false }
        let udid = String(home[devIdx.upperBound..<slash.lowerBound])
        let base = hostHome + "/Library/Developer/CoreSimulator/Devices/" + udid
            + "/data/Containers/Data/Application"
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: base) else { return false }
        var best: (line: String, mtime: Date)? = nil
        for entry in entries {
            let url = URL(fileURLWithPath: base)
                .appendingPathComponent(entry)
                .appendingPathComponent("Library")
                .appendingPathComponent("Application Support")
                .appendingPathComponent("Sabi")
                .appendingPathComponent("e2e-debug.log")
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let mtime = attrs[.modificationDate] as? Date,
                  let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
            guard let last = text.split(separator: "\n").last(where: { $0.contains("runCycle") }) else { continue }
            if best == nil || mtime > best!.mtime { best = (String(last), mtime) }
        }
        return best?.line.contains("no token") ?? false
    }

    private var pendingBadgeVisible: Bool {
        app.staticTexts["sync.pendingBadge"].exists || app.buttons["sync.pendingBadge"].exists
    }

    // MARK: - Webclient REST API (server-side verification)

    /// Synchronous HTTP (test host → localhost), bridged with a semaphore
    /// (the async URLSession API is not usable from these synchronous test
    /// methods under Swift 6).
    private func perform(_ request: URLRequest) throws -> (Int, Data?, [AnyHashable: Any]) {
        let semaphore = DispatchSemaphore(value: 0)
        var statusCode = 0
        var responseData: Data?
        var headers: [AnyHashable: Any] = [:]
        var failure: Error?
        let task = URLSession.shared.dataTask(with: request) { data, response, error in
            if let error { failure = error }
            if let http = response as? HTTPURLResponse {
                statusCode = http.statusCode
                responseData = data
                headers = http.allHeaderFields
            }
            semaphore.signal()
        }
        task.resume()
        if semaphore.wait(timeout: .now() + 30) == .timedOut {
            throw InterruptionError.requestFailed("request timed out")
        }
        if let failure { throw failure }
        return (statusCode, responseData, headers)
    }

    private func login() throws -> String {
        var request = URLRequest(url: URL(string: backend + "/api/auth/login")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = #"{"username":"sabi@bluewhale.de","password":"clibanarius"}"#
            .data(using: .utf8)
        let (code, data, headers) = try perform(request)
        guard code == 202 else {
            throw InterruptionError.requestFailed(
                "login failed: \(String(data: data ?? Data(), encoding: .utf8) ?? "status \(code)")")
        }
        guard let auth = headers["Authorization"] as? String else {
            throw InterruptionError.requestFailed("no Authorization header")
        }
        return auth
    }

    private func api(_ method: String, _ path: String,
                     body: [String: Any]? = nil) throws -> (Int, Data?) {
        var request = URLRequest(url: URL(string: backend + path)!)
        request.httpMethod = method
        request.setValue(token, forHTTPHeaderField: "Authorization")
        if let body {
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        var (code, data, _) = try perform(request)
        // A long run outlives the dev JWT TTL (~600 s): on 401 re-login once and
        // retry — the app itself keeps its token fresh via the Authorization
        // header re-issued on every authenticated 2xx response.
        if code == 401 {
            token = try login()
            request.setValue(token, forHTTPHeaderField: "Authorization")
            (code, data, _) = try perform(request)
        }
        return (code, data)
    }

    private func tankList() throws -> [[String: Any]] {
        let (code, data) = try api("GET", "/api/tank/list")
        XCTAssertEqual(code, 202, "tank list must succeed")
        return (try? JSONSerialization.jsonObject(with: data!)) as? [[String: Any]] ?? []
    }

    private func tankId(named name: String) throws -> Int {
        for tank in try tankList() where tank["description"] as? String == name {
            return tank["id"] as? Int ?? 0
        }
        return 0
    }

    private func tank(named name: String) throws -> [String: Any]? {
        for tank in try tankList() where tank["description"] as? String == name {
            return tank
        }
        return nil
    }

    private func fishInTank(_ tankId: Int) throws -> [[String: Any]] {
        guard tankId > 0 else { return [] }
        let (code, data) = try api("GET", "/api/fish/\(tankId)/list")
        XCTAssertEqual(code, 202, "fish list must succeed")
        return (try? JSONSerialization.jsonObject(with: data!)) as? [[String: Any]] ?? []
    }

    /// Deletes only the records this run created (fish first, then tank).
    private func cleanupTank(tankId: Int, fish: [[String: Any]]) {
        guard tankId > 0 else { return }
        for f in fish where (f["commonName"] as? String)?.hasPrefix("int") == true {
            if let id = f["id"] as? Int {
                _ = try? api("DELETE", "/api/fish/\(id)")
            }
        }
        _ = try? api("DELETE", "/api/tank/\(tankId)")
    }

    /// Deletes every tank whose name carries this suite's shared suffix.
    private func cleanupOwnTanks() {
        guard !token.isEmpty else { return }
        let tanks = (try? tankList()) ?? []
        for tank in tanks where (tank["description"] as? String)?.contains(runSeed) == true {
            if let id = tank["id"] as? Int {
                _ = try? api("DELETE", "/api/tank/\(id)")
            }
        }
    }

    // MARK: - UI helpers (shared conventions, see US3CheckpointE2ETests)

    /// Diagnostic aid: dumps the accessibility tree + a screenshot to
    /// `~/.tmp_e2e/` so the host can inspect the UI state after a failure.
    private func captureUI(_ label: String) {
        let dir = NSHomeDirectory() + "/.tmp_e2e"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let tree = "=== \(label) @ \(Date()) ===\n" + app.debugDescription
        try? tree.write(toFile: dir + "/ui_\(label).txt", atomically: true, encoding: .utf8)
        try? app.screenshot().pngRepresentation.write(
            to: URL(fileURLWithPath: dir + "/shot_\(label).png"))
        print("InterruptionSuite: UI state captured → \(dir)/ui_\(label).txt")
    }

    /// Deterministic connectivity control (Xcode 27 has no airplane mode —
    /// AGENTS.md "Apple Simmulator": CLI only, no UI automation). The offline
    /// phase relaunches the app with `-sabi.backendBaseURL` pointed at a dead
    /// loopback port (AppConfig re-reads the launch argument on every start),
    /// so every request is refused instantly. The Keychain session survives
    /// the relaunch, so the app boots signed-in to the tank list in either
    /// state — only the backend reachability changes.
    private func setOffline(_ offline: Bool) {
        app.launchArguments = [
            "-AppleLocale", "en_US", "-AppleLanguages", "(en)",
            "-sabi.backendBaseURL", offline ? offlineBackend : backend,
        ]
        app.terminate()
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 15), "app did not relaunch")
    }

    /// The offline URL must refuse connections — verified once in setUp so a
    /// broken offline phase fails loudly instead of silently degrading to an
    /// all-online run (the failure mode the old airplane-mode no-op had).
    private func verifyOfflinePortClosed() {
        let request = URLRequest(url: URL(string: offlineBackend)!, timeoutInterval: 3)
        let semaphore = DispatchSemaphore(value: 0)
        var connected = false
        let task = URLSession.shared.dataTask(with: request) { _, _, error in
            connected = (error == nil)
            semaphore.signal()
        }
        task.resume()
        _ = semaphore.wait(timeout: .now() + 5)
        XCTAssertFalse(connected, "offline port must be closed — the offline phase would silently run online")
    }

    /// Taps a menu-style picker, then selects the option with `label`.
    private func selectOption(from pickerId: String, option: String) {
        let picker = app.pickers[pickerId].firstMatch
        if picker.waitForExistence(timeout: 5) {
            picker.tap()
        } else {
            app.buttons[pickerId].firstMatch.tap()
        }
        let optionElement = app.buttons[option].firstMatch
        XCTAssertTrue(optionElement.waitForExistence(timeout: 5),
                      "picker option \"\(option)\" must be available")
        optionElement.tap()
    }

    /// Polls until `element` no longer exists — XCUIElement has no
    /// `waitToDisappear`, so absence is polled like presence.
    @discardableResult
    private func waitGone(_ element: XCUIElement, timeout: TimeInterval = 10) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while element.exists, Date() < deadline {
            usleep(250_000)
        }
        return !element.exists
    }

    /// Taps `field` and types `text`, replacing any existing content.
    ///
    /// Robust variant of the US3 helper for high-run-count suites. A tap
    /// during sheet/keyboard animation can land off-target, leaving the field
    /// without keyboard focus — key events then fail ("Failed to synthesize
    /// event") or are silently dropped. The keyboard's appearance is the focus
    /// signal this toolchain offers (no `hasKeyboardFocus`), so each attempt
    /// re-taps until the keyboard shows up. The resulting field value is
    /// verified to catch the rarer case of a tap that silently kept focus on
    /// a different element. Secure fields (no readable value) skip the check.
    private func typeInto(_ field: XCUIElement, _ text: String, verify: Bool = true) {
        let attempts = 5
        for attempt in 1...attempts {
            field.tap()
            // Key events fail hard ("Failed to synthesize event") when no field
            // has keyboard focus, so the keyboard must be up BEFORE typing.
            guard keyboardVisible(timeout: 3) else { continue }
            usleep(150_000)   // let the keyboard animation settle
            field.typeKey("a", modifierFlags: .command)   // select all (no-op if empty)
            field.typeKey(.delete, modifierFlags: [])     // delete selection
            field.typeText(text)
            if !verify { return }
            if (field.value as? String) == text { return }
            usleep(200_000)   // give the value a moment to update
        }
        XCTFail("field \(String(describing: field.identifier)) does not contain '\(text)' after \(attempts) attempts (value: \(String(describing: field.value)))")
    }

    /// The simulator keyboard is exposed as its own accessibility element
    /// (`app.keyboards`); its presence is the focus signal this toolchain
    /// offers (no `hasKeyboardFocus`). Verified empirically: the focused field
    /// is marked "Keyboard Focused" in the a11y tree while the keyboard is up.
    private func keyboardVisible(timeout: TimeInterval) -> Bool {
        app.keyboards.firstMatch.waitForExistence(timeout: timeout)
    }

    private func usec(_ ms: Int) -> useconds_t { useconds_t(ms) * 1_000 }

    private enum InterruptionError: Error, CustomStringConvertible {
        case requestFailed(String)
        var description: String {
            if case .requestFailed(let detail) = self { return detail }
            return ""
        }
    }
}
