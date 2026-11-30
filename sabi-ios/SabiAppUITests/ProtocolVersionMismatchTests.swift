import XCTest
import Foundation

/// T089 (FR-032, spec edge case): protocol version mismatch — old client vs.
/// new server AND vice versa → HTTP 426, a graceful "update required" message
/// in the app, and NO data corruption.
///
/// Mechanism: `SyncSessionCache` advertises the versions from
/// `AppConfig.syncProtocolVersions`, which DEBUG builds override via the
/// `-sabi.syncProtocolVersions` launch argument. The live server implements
/// exactly 1.0 (sync-protocol.md §2), so:
///   Phase 1 — baseline: default set ["1.0"], tank + fish synced clean.
///   Phase 2 — OLD client vs. NEW server: advertise ["0.9"] (a version the
///            current server no longer supports) → `POST /session` answers 426
///            `SYNC_VERSION_MISMATCH` → the app stops syncing and shows the
///            localized "app update required" message; local + server data
///            stay intact.
///   Phase 3 — NEW client vs. OLD server: advertise ["2.0"] (a version only a
///            future server would implement) → the same 426 path, same message.
///   Phase 4 — recovery: default set again → sync succeeds, the failure
///            reason is cleared, data intact. The degradation is graceful and
///            reversible — nothing was corrupted in between.
///
/// Each phase additionally probes the server directly with the EXACT version
/// set the app advertised, pinning the HTTP-level contract (426 + code).
///
/// Opt-in class: skips cleanly when the local Docker stack is not reachable.
final class ProtocolVersionMismatchTests: XCTestCase {

    var app: XCUIApplication!
    private let backend = "http://localhost:8080/sabi"
    /// `Authorization` header value as issued by the login endpoint.
    private var token = ""
    /// Unique suffix so parallel/repeated runs never collide.
    private let suffix = UUID().uuidString.prefix(6).uppercased()
    private var tankName = ""

    /// The en text of `syncStatus.updateRequired` (the app runs with
    /// `-AppleLocale en_US`). This is the FR-032 "update required" message.
    private let updateRequiredText =
        "App update required – the server no longer supports this sync protocol version."

    // MARK: - Setup / Teardown

    override func setUpWithError() throws {
        continueAfterFailure = false
        do {
            token = try login()
        } catch {
            throw XCTSkip("live backend not reachable at \(backend) — the T089 E2E is opt-in")
        }
        app = XCUIApplication()
        // Fresh local store + explicit backend URL (DEBUG override, AppConfig).
        app.launchArguments = [
            "-AppleLocale", "en_US", "-AppleLanguages", "(en)",
            "-ResetLocalStore", "-sabi.backendBaseURL", backend,
        ]
        app.terminate()
        app.launch()
        // Drop `-ResetLocalStore` so in-test relaunches still see the
        // persisted store + Keychain session.
        app.launchArguments = [
            "-AppleLocale", "en_US", "-AppleLanguages", "(en)",
            "-sabi.backendBaseURL", backend,
        ]
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 15), "app did not launch")
    }

    override func tearDownWithError() throws {
        cleanupOwnTanks()   // best-effort: leave the test account as found
        app?.terminate()
    }

    /// Deletes only the tanks this run created (name contains the suffix).
    /// Fish must go first: the schema has FK fish.aquarium_id → aquarium.id, and
    /// a failed tank delete makes EclipseLink dump the whole entity (incl. user
    /// email + password hash) into the server log — a PII leak (FR-051).
    private func cleanupOwnTanks() {
        guard !token.isEmpty else { return }
        let tanks = (try? tankList()) ?? []
        for tank in tanks where (tank["description"] as? String)?.contains(suffix) == true {
            guard let id = tank["id"] as? Int else { continue }
            if let (code, data) = try? api("GET", "/api/fish/\(id)/list"), code == 202,
               let fish = (try? JSONSerialization.jsonObject(with: data!)) as? [[String: Any]] {
                for f in fish {
                    guard let fishId = f["id"] as? Int else { continue }
                    _ = try? api("DELETE", "/api/fish/\(fishId)")
                }
            }
            _ = try? api("DELETE", "/api/tank/\(id)")
        }
    }

    // MARK: - The story (FR-032)

    func testVersionMismatchIsGracefulAndCorruptsNothing() throws {
        signInViaUI()

        // ── Phase 1 — baseline: compatible version, everything synced ───────
        tankName = "VM \(suffix)"
        createTankInApp(name: tankName, volume: "100")
        waitOutboxDrained()
        let tankId = try tankId(named: tankName)
        XCTAssertGreaterThan(tankId, 0, "the baseline tank must exist on the server")
        _ = try createFish(tankId: tankId, role: "vm \(suffix)")
        relaunchSync()   // the app pulls the server-created fish
        waitOutboxDrained()
        let baseline = try fishInTank(tankId)
        XCTAssertEqual(baseline.count, 1, "baseline: exactly one fish on the server")
        print("T089: Phase 1 — baseline synced clean (tank \(tankId), 1 fish)")

        // ── Phase 2 — OLD client vs. NEW server (advertise only 0.9) ────────
        relaunchWithVersions("0.9")
        try assertServerRejects(versions: ["0.9"])
        waitSyncStatusShows(updateRequiredText)
        try assertNoDataCorruption(tankId: tankId, expectedFish: 1)
        print("T089: Phase 2 — old client (0.9) vs. new server: 426 + update-required, no corruption")

        // ── Phase 3 — NEW client vs. OLD server (advertise only 2.0) ────────
        relaunchWithVersions("2.0")
        try assertServerRejects(versions: ["2.0"])
        waitSyncStatusShows(updateRequiredText)
        try assertNoDataCorruption(tankId: tankId, expectedFish: 1)
        print("T089: Phase 3 — new client (2.0) vs. old server: 426 + update-required, no corruption")

        // ── Phase 4 — recovery: the default set syncs again ─────────────────
        relaunchWithVersions(nil)
        waitOutboxDrained()
        try assertNoDataCorruption(tankId: tankId, expectedFish: 1)
        waitSyncStatusShowsNoFailure()
        print("T089: Phase 4 — recovery: default versions sync again, failure cleared, data intact")
    }

    // MARK: - Phase assertions

    /// The HTTP-level contract: the server answers 426 `SYNC_VERSION_MISMATCH`
    /// for exactly the version set the app advertised. Uses a throwaway device
    /// id — the 426 path never upserts a device link (negotiation precedes it).
    private func assertServerRejects(versions: [String]) throws {
        let deviceId = "t089-probe-\(UUID().uuidString.prefix(8))"
        let (code, data) = try api("POST", "/api/v1/sync/session", body: [
            "deviceId": deviceId,
            "supportedProtocolVersions": versions,
        ])
        XCTAssertEqual(code, 426, "no common protocol version must yield HTTP 426")
        let body = (try? JSONSerialization.jsonObject(with: data ?? Data())) as? [String: Any]
        XCTAssertEqual(body?["code"] as? String, "SYNC_VERSION_MISMATCH")
    }

    /// Local + server data must be byte-identical to the baseline: the
    /// mismatched session neither deleted nor modified anything.
    private func assertNoDataCorruption(tankId: Int, expectedFish: Int) throws {
        let tanks = try tankList()
        XCTAssertTrue(tanks.contains { ($0["id"] as? Int) == tankId },
                      "the baseline tank must still exist on the server")
        let fish = try fishInTank(tankId)
        XCTAssertEqual(fish.count, expectedFish, "fish count must be unchanged")
        XCTAssertTrue(fish.contains { ($0["commonName"] as? String) == "vm \(suffix)" },
                      "the baseline fish must be unchanged")
        // And the app's local view agrees (no divergent local state).
        // waitSyncStatusShows (Phases 2/3) leaves us on the sync status screen —
        // pop back to the tank list first. Phase 4 arrives already on the list,
        // so pop only when the status screen is actually open.
        if app.staticTexts["Backend reachability"].waitForExistence(timeout: 1) {
            goBack()
        }
        openTank(tankName)
        waitUI(present: ["vm \(suffix)"], absent: [])
        XCTAssertFalse(conflictBadgeVisible(), "a version mismatch must never create conflicts")
    }

    /// Opens the sync status screen and waits until `text` is visible. The
    /// screen refreshes on open (`.task`), so if the first pass misses it
    /// (cycle still running) we pop and re-open until the deadline.
    private func waitSyncStatusShows(_ text: String, timeout: TimeInterval = 90) {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            openSyncStatus()
            if app.staticTexts[text].waitForExistence(timeout: 15) { return }
            guard Date() < deadline else {
                XCTFail("sync status never showed: \(text)")
                return
            }
            goBack()   // pop → re-open
        }
    }

    /// After recovery the "Failed operations" row must read "None".
    private func waitSyncStatusShowsNoFailure(timeout: TimeInterval = 60) {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            openSyncStatus()
            if app.staticTexts["None"].waitForExistence(timeout: 15) { return }
            guard Date() < deadline else {
                XCTFail("sync status still reports a failure after recovery")
                return
            }
            goBack()   // pop → re-open
        }
    }

    private func openSyncStatus() {
        if !app.buttons["tankList.syncStatus"].waitForExistence(timeout: 10) {
            // We are on a pushed screen (e.g. the tank detail from
            // assertNoDataCorruption) — pop back to the list first.
            goBack()
            app.buttons["tankList.syncStatus"].waitForExistence(timeout: 10)
        }
        app.buttons["tankList.syncStatus"].tap()
    }

    /// Pops the navigation stack via the system back button. The button has
    /// no stable "Back" identifier in this locale — it is the first button of
    /// the navigation bar (same pattern as SyncStatusTests.goBack).
    private func goBack() {
        app.navigationBars.firstMatch.buttons.firstMatch.tap()
    }

    // MARK: - Relaunch with a version override

    /// Relaunches the app (Keychain session + store survive) advertising
    /// `versions` instead of the default set; `nil` = default set.
    private func relaunchWithVersions(_ versions: String?) {
        var args = [
            "-AppleLocale", "en_US", "-AppleLanguages", "(en)",
            "-sabi.backendBaseURL", backend,
        ]
        if let versions { args += ["-sabi.syncProtocolVersions", versions] }
        app.launchArguments = args
        app.terminate()
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 15), "app did not relaunch")
    }

    /// Relaunch = deterministic root state AND a `.startup` sync trigger.
    private func relaunchSync() {
        app.terminate()
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 15), "app did not relaunch")
    }

    // MARK: - Sign-in (US2 UI)

    private func signInViaUI() {
        app.buttons["tankList.account"].tap()
        // Three possible start states (Keychain session survives -ResetLocalStore):
        //  (a) signed out            → sign-in form (Email field)
        //  (b) signed in, active link or no link row → account form ("Signed in as")
        //  (c) signed in, pending_merge link left by an interrupted previous run
        //      → merge review (auto-completes on a fresh store).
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
            completeMergeReview()
            app.buttons["tankList.account"].tap()
        }
        if app.staticTexts["Signed in as"].waitForExistence(timeout: 5) {
            // (b/c): sign out so the UI flow is exercised deterministically.
            app.buttons["account.signOut"].tap()
            _ = waitGone(app.staticTexts["Signed in as"], timeout: 5)
            app.buttons["tankList.account"].tap()
        }
        typeInto(app.textFields["Email"], "sabi@bluewhale.de")
        typeInto(app.secureTextFields["Password"], "clibanarius")
        app.buttons["signIn.submit"].tap()
        // Success closes the sheet (dismiss); a failure keeps it open.
        XCTAssertTrue(waitGone(app.textFields["Email"], timeout: 15),
                      "sign-in must succeed and close the sheet")
        XCTAssertFalse(app.staticTexts["signIn.error"].exists, "no sign-in error expected")
        completeMergeReview()
        // The account sheet must be fully closed before tank-list interaction.
        closeAccountSheetIfNeeded()
        XCTAssertFalse(accountSheetIsOpen(), "account sheet must be closed after sign-in")
        XCTAssertTrue(app.buttons["tankList.add"].waitForExistence(timeout: 15),
                      "tank list must be ready after sign-in")
    }

    /// US4 (AS6): sign-in leaves the account link in `pending_merge` and
    /// DISMISSES the sheet — the merge review only runs while the account
    /// sheet is open. With a fresh local store there are no candidates → the
    /// review auto-activates the link and shows `merge.continue`. Without this,
    /// every sync cycle is blocked (no token → local-only).
    private func completeMergeReview() {
        let deadline = Date().addingTimeInterval(45)
        var lastTapAttempt = Date.distantPast
        while true {
            // The iOS system password-save sheet appears non-deterministically
            // after a successful sign-in and blocks every tap behind it. Its
            // labels follow the DEVICE locale (not the app's -AppleLocale).
            if dismissPasswordSheetIfNeeded() { lastTapAttempt = .distantPast }

            // A tap right after sign-in can be lost in the dismiss animation.
            if !accountSheetIsOpen(), Date().timeIntervalSince(lastTapAttempt) >= 2 {
                app.buttons["tankList.account"].tap()
                lastTapAttempt = Date()
            }

            if app.buttons["merge.continue"].exists {
                app.buttons["merge.continue"].tap()
                return
            }
            if app.staticTexts["Signed in as"].exists { return }
            if app.buttons["merge.retry"].waitForExistence(timeout: 3) {
                XCTFail("merge review failed after sign-in — link stuck in pending_merge")
                return
            }
            if app.buttons["merge.apply"].waitForExistence(timeout: 1) {
                XCTFail("merge review found candidates on a fresh local store")
                return
            }
            if Date() > deadline {
                XCTFail("merge review did not complete within 45s")
                return
            }
            usleep(250_000)
        }
    }

    private func accountSheetIsOpen() -> Bool {
        app.buttons["merge.continue"].exists
            || app.buttons["merge.retry"].exists
            || app.buttons["merge.apply"].exists
            || app.buttons["account.signOut"].exists
            || app.staticTexts["Signed in as"].exists
            || app.textFields["Email"].exists
    }

    /// Observed app behavior (US4 AS6): with no merge candidates the review
    /// auto-activates the link DURING the sign-in sheet's dismiss animation,
    /// so reopening the sheet shows the signed-in form — close it via its
    /// explicit `account.close` button (swipe-down as fallback). No-op when
    /// already closed.
    private func closeAccountSheetIfNeeded() {
        let deadline = Date().addingTimeInterval(20)
        while accountSheetIsOpen(), Date() < deadline {
            // The system password-save sheet can appear late and swallow the
            // gesture — decline it before every attempt.
            _ = dismissPasswordSheetIfNeeded()
            if app.buttons["account.close"].waitForExistence(timeout: 1) {
                app.buttons["account.close"].tap()
            } else {
                app.swipeDown()   // fallback: interactive sheet dismissal
            }
            usleep(500_000)
        }
    }

    /// The iOS system password-save sheet (autofill, "Passwort sichern?") can
    /// appear after a successful sign-in and block the UI. Decline it — tests
    /// must not store credentials in the simulator's autofill.
    @discardableResult
    private func dismissPasswordSheetIfNeeded() -> Bool {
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

    // MARK: - App UI actions

    private func createTankInApp(name: String, volume: String) {
        app.buttons["tankList.add"].tap()
        typeInto(app.textFields["tankForm.name"], name)
        typeInto(app.textFields["tankForm.volume"], volume)
        app.buttons["Saltwater"].tap()
        app.buttons["Reef"].tap()
        app.buttons["tankForm.save"].tap()
        let appeared = app.staticTexts[name].waitForExistence(timeout: 10)
        XCTAssertTrue(appeared, "created tank must appear in the list")
    }

    /// Opens a tank from the list (assumes the app is on the tank list).
    /// The row can re-render between the existence check and the tap (a sync
    /// cycle refreshes the list), so the tap is retried until the detail
    /// screen is actually shown.
    private func openTank(_ name: String) {
        let deadline = Date().addingTimeInterval(30)
        while true {
            guard app.staticTexts[name].waitForExistence(timeout: 5) else {
                XCTFail("tank \(name) must be visible in the list")
                return
            }
            app.staticTexts[name].firstMatch.tap()
            if app.buttons["tankDetail.editTank"].waitForExistence(timeout: 5) { return }
            guard Date() < deadline else {
                XCTFail("could not open tank \(name) — the tap keeps losing the race")
                return
            }
        }
    }

    // MARK: - Waits + badges

    /// Waits until the pending-change badge is gone (outbox drained). The
    /// badge renders only for count > 0, so absence means "synced".
    private func waitOutboxDrained(timeout: TimeInterval = 30) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline, pendingBadgeVisible {
            usleep(500_000)
        }
        XCTAssertFalse(pendingBadgeVisible, "outbox must be drained after sync")
    }

    /// Polls until all `present` labels exist and all `absent` are gone.
    private func waitUI(present: [String], absent: [String], timeout: TimeInterval = 25) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if present.allSatisfy({ app.staticTexts[$0].exists })
                && absent.allSatisfy({ !app.staticTexts[$0].exists }) {
                return
            }
            usleep(500_000)
        }
        XCTAssertTrue(present.allSatisfy({ app.staticTexts[$0].exists }),
                      "expected visible labels: \(present)")
        XCTAssertTrue(absent.allSatisfy({ !app.staticTexts[$0].exists }),
                      "expected gone labels: \(absent)")
    }

    private var pendingBadgeVisible: Bool {
        app.staticTexts["sync.pendingBadge"].exists || app.buttons["sync.pendingBadge"].exists
    }

    private func conflictBadgeVisible() -> Bool {
        app.staticTexts["conflicts.badge"].exists || app.buttons["conflicts.badge"].exists
    }

    /// Taps `field` and types `text`, replacing any existing content. The
    /// double tap rescues a first tap that landed on an in-flight view update.
    private func typeInto(_ field: XCUIElement, _ text: String) {
        field.tap()
        usleep(300_000)
        field.tap()
        field.typeKey("a", modifierFlags: .command)   // select all — fails loudly if no focus
        field.typeKey(.delete, modifierFlags: [])     // delete selection
        field.typeText(text)
    }

    /// Polls until `element` no longer exists.
    @discardableResult
    private func waitGone(_ element: XCUIElement, timeout: TimeInterval = 10) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while element.exists, Date() < deadline {
            usleep(250_000)
        }
        return !element.exists
    }

    // MARK: - Webclient REST API (server-side verification)

    /// Synchronous HTTP bridged with a semaphore (Swift 6 synchronous tests).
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
            throw E2EError.loginFailed("request timed out")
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
            throw E2EError.loginFailed(String(data: data ?? Data(), encoding: .utf8) ?? "status \(code)")
        }
        guard let auth = headers["Authorization"] as? String else {
            throw E2EError.loginFailed("no Authorization header")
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
        // A long run outlives the dev JWT TTL (~600 s): on 401 re-login once.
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

    private func fishInTank(_ tankId: Int) throws -> [[String: Any]] {
        let (code, data) = try api("GET", "/api/fish/\(tankId)/list")
        XCTAssertEqual(code, 202, "fish list must succeed")
        return (try? JSONSerialization.jsonObject(with: data!)) as? [[String: Any]] ?? []
    }

    private func createFish(tankId: Int, role: String) throws -> Int {
        // Bean validation on the server (FishStockEntryTo): commonName is
        // @NotBlank AND addedOn is @NotNull — omitting it yields a 400.
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        let (code, data) = try api("POST", "/api/fish/", body: [
            "aquariumId": tankId, "commonName": role,
            "addedOn": formatter.string(from: Date()),
        ])
        XCTAssertEqual(code, 201, "fish create must succeed")
        let result = (try? JSONSerialization.jsonObject(with: data!)) as? [String: Any]
        return (result?["value"] as? [String: Any])?["id"] as? Int ?? 0
    }

    private enum E2EError: Error, CustomStringConvertible {
        case loginFailed(String)
        var description: String {
            if case .loginFailed(let detail) = self { return "login failed: \(detail)" }
            return ""
        }
    }
}
