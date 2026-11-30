import XCTest
import Foundation

/// US3 checkpoint E2E (quickstart Scenario 3 + 5) against the LIVE backend.
///
/// Opt-in class: skips cleanly when the local Docker stack is not reachable,
/// so it never breaks a regular suite run. To execute it:
///
///   1. `cd devops/sabi_docker_sdk && docker compose up -d sabi-backend`
///   2. `xcodebuild test -project SabiApp.xcodeproj -scheme SabiApp \
///        -destination 'platform=iOS Simulator,name=iPhone 18 Pro' \
///        -only-testing:SabiAppUITests/US3CheckpointE2ETests`
///
/// **Scenario 3 — bidirectional round-trip (SC-005):**
///   1. Offline local changes → online → sync (connectivity restoration).
///   2. Webclient change → app sync → the change appears locally.
///   3. Tank deletion in the webclient → sync → local tombstone (FR-018).
///   4. Mid-sync network drop — covered by the unit tests (T050–T052);
///      interrupting a localhost sync deterministically is not scriptable.
///
/// **Scenario 5 — conflicts (protocol §4):**
///   - C2 concurrent modification: both versions presented, resolved with
///     keep-local → the server ends up with the app's value.
///   - C3 delete vs. edit: tombstone presented, resolved with keep-local →
///     the entity is resurrected on the server (T100).
///   - C1 additive: two new entities sync without any conflict.
///
/// Server-side verification goes through the same webclient REST API a browser
/// would use (URLSession from the test host), mirroring the curl-based US2
/// live-pull E2E. The app is forced to `en_US` for stable label assertions.
final class US3CheckpointE2ETests: XCTestCase {

    var app: XCUIApplication!
    private let backend = "http://localhost:8080/sabi"
    /// Dead backend for the offline phase (see `setOffline`): a closed loopback
    /// port refuses every connection instantly. Port 9 (discard) is never
    /// bound on the host — setUp verifies this before the first test.
    private let offlineBackend = "http://127.0.0.1:9/sabi"
    /// `Authorization` header value as issued by the login endpoint
    /// (already `Bearer `-prefixed — the legacy API accepts it as-is).
    private var token = ""
    /// Unique suffix so parallel/repeated runs never collide.
    private let suffix = UUID().uuidString.prefix(6).uppercased()

    // MARK: - Setup / Teardown

    override func setUpWithError() throws {
        continueAfterFailure = false
        do {
            token = try login()
        } catch {
            throw XCTSkip("live backend not reachable at \(backend) — the US3 E2E is opt-in")
        }
        verifyOfflinePortClosed()
        app = XCUIApplication()
        // Fresh local store + explicit backend URL (DEBUG override, AppConfig).
        app.launchArguments = [
            "-AppleLocale", "en_US", "-AppleLanguages", "(en)",
            "-ResetLocalStore", "-sabi.backendBaseURL", backend,
        ]
        app.terminate()
        app.launch()
        // Drop `-ResetLocalStore` so in-test relaunches (sync triggers, known
        // navigation state) still see the persisted store + Keychain session.
        app.launchArguments = [
            "-AppleLocale", "en_US", "-AppleLanguages", "(en)",
            "-sabi.backendBaseURL", backend,
        ]
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 15), "app did not launch")
        captureUI("afterLaunch")
    }

    override func tearDownWithError() throws {
        cleanupOwnTanks()   // best-effort: leave the test account as found
        app?.terminate()
    }

    /// Deletes only the tanks this run created (name contains the suffix).
    private func cleanupOwnTanks() {
        guard !token.isEmpty else { return }
        let tanks = (try? tankList()) ?? []
        for tank in tanks where (tank["description"] as? String)?.contains(suffix) == true {
            if let id = tank["id"] as? Int {
                // The legacy removeTank soft-deletes its fish, but the RESTRICT FK on
                // fish.aquarium_id still blocks the physical aquarium delete (1451) —
                // delete the fish first, same order as SyncDomainApplier.deleteTankCascade.
                for fish in (try? fishInTank(id)) ?? [] {
                    if let fishId = fish["id"] as? Int {
                        _ = try? api("DELETE", "/api/fish/\(fishId)")
                    }
                }
                _ = try? api("DELETE", "/api/tank/\(id)")
            }
        }
    }

    // MARK: - The story (Scenario 3 + 5)

    func testUS3RoundTripAndConflicts() throws {
        // ── Sign in (US2, FR-010) ───────────────────────────────────────────
        signInViaUI()
        captureUI("afterSignIn")

        // ── Scenario 3, step 1: offline create → online → sync ─────────────
        let tankName = "E2E \(suffix)"
        setOffline(true)
        createTankInApp(name: tankName, volume: "100")
        let offlineRole = "offline \(suffix)"
        addFishInApp(to: tankName, role: offlineRole)
        // Evidence: the dead backend refuses every connection, so the outbox
        // must hold both changes until connectivity returns.
        print("E2E: offline outbox badge = \(pendingBadgeLabel() ?? "absent (synced already)")")
        setOffline(false)
        waitOutboxDrained()

        let e2eTankId = try tankId(named: tankName)
        // `tankId(named:)` returns 0 (non-optional Int) when the tank is missing,
        // so assert the VALUE — XCTAssertNotNil would always pass.
        XCTAssertGreaterThan(e2eTankId, 0, "offline-created tank must reach the server")
        let e2eFish = try fishInTank(e2eTankId)
        XCTAssertTrue(
            e2eFish.contains { ($0["commonName"] as? String) == offlineRole },
            "offline-created fish must reach the server")

        // ── Scenario 3, step 2: webclient change → app sync ────────────────
        let webRole = "web \(suffix)"
        let webFishId = try createFish(tankId: e2eTankId, role: webRole)
        relaunchSync()   // .startup trigger (FR-016) + deterministic root state
        openTank(tankName)
        waitUI(present: [webRole], absent: [])
        print("E2E: webclient-created fish visible in the app")

        // ── Scenario 3, step 3: delete propagation (FR-018) ────────────────
        let victimName = "Victim \(suffix)"
        _ = try createTank(name: victimName)
        relaunchSync()
        waitUI(present: [victimName], absent: [])   // the app pulled the tank
        try deleteTank(try tankId(named: victimName))
        relaunchSync()
        waitUI(present: [], absent: [victimName])   // tombstone applied locally
        print("E2E: webclient tank deletion propagated locally (FR-018)")

        // ── Scenario 5, C1: additive — never a conflict (FR-034) ───────────
        // (Spec: two devices; single-device approximation — both creates are
        // independent UUIDs pushed in one batch, the conflict-relevant part.)
        openTank(tankName)
        addFishInApp(to: tankName, role: "clownA \(suffix)")
        addFishInApp(to: tankName, role: "clownB \(suffix)")
        waitOutboxDrained()
        let c1Fish = try fishInTank(e2eTankId)
        XCTAssertTrue(
            c1Fish.contains { ($0["commonName"] as? String) == "clownA \(suffix)" }
                && c1Fish.contains { ($0["commonName"] as? String) == "clownB \(suffix)" },
            "both additive fish must exist on the server")
        XCTAssertFalse(conflictBadgeVisible(), "C1 must not create a conflict")

        // ── Scenario 5, C2: concurrent modification (FR-035) ───────────────
        // Server-side edit AFTER the last sync, then a local edit based on
        // the stale revision → push conflict C2 with the server document.
        try updateFishRole(webFishId, role: "serverEdit \(suffix)")
        openTank(tankName)
        editFishRole(webRole, to: "appEdit \(suffix)")   // outbox trigger syncs
        relaunchSync()
        waitConflictBadge(count: "1")
        openFirstConflict()
        // BOTH versions are presented (no last-write-wins, FR-035/FR-036).
        waitUI(present: ["You: appEdit \(suffix)", "Server: serverEdit \(suffix)"], absent: [])
        app.buttons["conflicts.resolve.keepLocal"].tap()
        relaunchSync()   // resolution re-pushes (new idempotency key, rebased)
        waitConflictBadge(count: nil)   // gone
        let c2 = try getFish(webFishId)
        XCTAssertEqual(c2?["commonName"] as? String, "appEdit \(suffix)",
                       "keep-local must win on the server")

        // ── Scenario 5, C3: delete vs. edit (FR-036) ───────────────────────
        let c3Role = "c3 \(suffix)"
        let c3FishId = try createFish(tankId: e2eTankId, role: c3Role)
        relaunchSync()   // the app pulls the new fish
        openTank(tankName)
        waitUI(present: [c3Role], absent: [])
        try deleteFish(c3FishId)   // server tombstone — BEFORE the local edit
        editFishRole(c3Role, to: "appEditC3 \(suffix)")   // outbox trigger syncs
        relaunchSync()
        waitConflictBadge(count: "1")
        openFirstConflict()
        // Local version + the server-side deletion are both presented.
        // NOTE: DocumentFieldsView renders each field as a LabeledContent, and
        // its accessibility label is the COMBINED "key, value" string (verified
        // via AX dump, run 4: label 'role, appEditC3 …') — the value alone is
        // not a separate static text.
        waitUI(present: ["Deleted on the server", "role, appEditC3 \(suffix)"], absent: [])
        app.buttons["conflicts.resolve.keepLocal"].tap()   // resurrection (T100)
        relaunchSync()
        waitConflictBadge(count: nil)
        // NOTE: resurrection re-materializes the domain row under a NEW legacy numeric id —
        // the physical delete consumed the old one, and sync identity is the UUID. The legacy
        // REST has no uuid lookup, so verify through the tank's fish list (the same data
        // source the webclient reads).
        let c3List = try fishInTank(e2eTankId)
        XCTAssertTrue(
            c3List.contains { ($0["commonName"] as? String) == "appEditC3 \(suffix)" },
            "keep-local must resurrect the entity on the server")

        // ── Final state: converged, nothing pending, no open conflicts ─────
        waitOutboxDrained()
        XCTAssertFalse(conflictBadgeVisible(), "no open conflicts at the end")
        print("E2E: US3 checkpoint complete — both clients converged")
    }

    // MARK: - Sign-in (US2 UI)

    private func signInViaUI() {
        app.buttons["tankList.account"].tap()
        // Three possible start states (Keychain session survives -ResetLocalStore):
        //  (a) signed out            → sign-in form (Email field)
        //  (b) signed in, active link or no link row → account form ("Signed in as")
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
        typeInto(app.secureTextFields["Password"], "clibanarius")
        app.buttons["signIn.submit"].tap()
        // Success closes the sheet (dismiss); a failure keeps it open with an
        // error section (FR-014).
        XCTAssertTrue(waitGone(app.textFields["Email"], timeout: 15),
                      "sign-in must succeed and close the sheet")
        XCTAssertFalse(app.staticTexts["signIn.error"].exists, "no sign-in error expected")
        completeMergeReview()
    }

    /// US4 (AS6): sign-in leaves the account link in `pending_merge` and
    /// DISMISSES the sheet (SignInView) — the merge review only runs while the
    /// account sheet is open, so the sync gate stays closed until we reopen it
    /// and let the review finish. With a fresh local store there are no
    /// candidates → the review auto-activates the link (AS1/AS2) and shows the
    /// done summary (`merge.continue`). Without this, every sync cycle is
    /// blocked (no token → local-only) and the outbox never drains.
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
                print("US3: tapping tankList.account (sheet not open yet)")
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

    // MARK: - App UI actions

    private func createTankInApp(name: String, volume: String) {
        app.buttons["tankList.add"].tap()
        typeInto(app.textFields["tankForm.name"], name)
        typeInto(app.textFields["tankForm.volume"], volume)
        app.buttons["Saltwater"].tap()
        app.buttons["Reef"].tap()
        app.buttons["tankForm.save"].tap()
        captureUI("afterSave")
        let appeared = app.staticTexts[name].waitForExistence(timeout: 10)
        if !appeared { captureUI("createFailed") }
        XCTAssertTrue(appeared, "created tank must appear in the list")
    }

    private func addFishInApp(to tankName: String, role: String) {
        openTank(tankName)
        app.buttons["tankDetail.addFish"].tap()
        selectOption(from: "fishForm.catalogue", option: "Clownfish")
        typeInto(app.textFields["fishForm.role"], role)
        app.buttons["fishForm.save"].tap()
        XCTAssertTrue(app.staticTexts[role].waitForExistence(timeout: 10),
                      "fish with role \(role) must appear in the tank detail")
    }

    /// Opens a tank from the list (assumes the app is on the tank list).
    private func openTank(_ name: String) {
        app.staticTexts[name].waitForExistence(timeout: 10)
        app.staticTexts[name].tap()
    }

    /// Taps a fish row (identified by its role subtitle) and changes its role.
    private func editFishRole(_ currentRole: String, to newRole: String) {
        app.staticTexts[currentRole].waitForExistence(timeout: 10)
        app.staticTexts[currentRole].tap()   // opens the edit sheet
        typeInto(app.textFields["fishForm.role"], newRole)
        app.buttons["fishForm.save"].tap()
    }

    private func openFirstConflict() {
        app.buttons["tankList.conflicts"].tap()
        let row = app.buttons.matching(
            NSPredicate(format: "identifier BEGINSWITH 'conflicts.row.'")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10), "a conflict row must exist")
        row.tap()
    }

    // MARK: - Sync triggers + waiting (FR-016)

    /// Relaunch = deterministic root state AND a `.startup` sync trigger.
    private func relaunchSync() {
        app.terminate()
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 15), "app did not relaunch")
    }

    /// Waits until the pending-change badge is gone (outbox drained). The
    /// badge renders only for count > 0, so absence means "synced".
    private func waitOutboxDrained(timeout: TimeInterval = 30) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline, pendingBadgeVisible {
            usleep(500_000)
        }
        XCTAssertFalse(pendingBadgeVisible, "outbox must be drained after sync")
    }

    private func waitConflictBadge(count: String?, timeout: TimeInterval = 30) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let count {
                if conflictBadgeLabel() == count { return }
            } else if !conflictBadgeVisible() {
                return
            }
            usleep(500_000)
        }
        if let count {
            XCTAssertEqual(conflictBadgeLabel(), count, "expected exactly one open conflict")
        } else {
            XCTAssertFalse(conflictBadgeVisible(), "no open conflicts expected")
        }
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

    // MARK: - Badge readers

    private var pendingBadgeVisible: Bool {
        app.staticTexts["sync.pendingBadge"].exists || app.buttons["sync.pendingBadge"].exists
    }

    private func pendingBadgeLabel() -> String? {
        let asText = app.staticTexts["sync.pendingBadge"]
        if asText.waitForExistence(timeout: 2) { return asText.label }
        let asButton = app.buttons["sync.pendingBadge"]
        if asButton.waitForExistence(timeout: 2) { return asButton.label }
        return nil
    }

    private func conflictBadgeVisible() -> Bool {
        app.staticTexts["conflicts.badge"].exists || app.buttons["conflicts.badge"].exists
    }

    private func conflictBadgeLabel() -> String? {
        let asText = app.staticTexts["conflicts.badge"]
        if asText.waitForExistence(timeout: 2) { return asText.label }
        let asButton = app.buttons["conflicts.badge"]
        if asButton.waitForExistence(timeout: 2) { return asButton.label }
        return nil
    }

    /// TEMPORARY diagnostic aid (run 4 investigation): dumps the accessibility
    /// tree + a screenshot to `~/.tmp_e2e/` so the host can inspect the UI
    /// state after a run. Remove once the US3 E2E is green.
    private func captureUI(_ label: String) {
        let dir = NSHomeDirectory() + "/.tmp_e2e"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let tree = "=== \(label) @ \(Date()) ===\n" + app.debugDescription
        try? tree.write(toFile: dir + "/ui_\(label).txt", atomically: true, encoding: .utf8)
        try? app.screenshot().pngRepresentation.write(
            to: URL(fileURLWithPath: dir + "/shot_\(label).png"))
        print("E2E: UI state captured → \(dir)/ui_\(label).txt")
    }

    // MARK: - Webclient REST API (server-side verification)

    /// Synchronous HTTP (test host → localhost). The async `URLSession.data(for:)`
    /// is not usable from these synchronous test methods under Swift 6, so the
    /// completion-handler API is bridged with a semaphore.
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

    private func createTank(name: String, volume: Int = 100) throws -> Int {
        let (code, data) = try api("POST", "/api/tank/create", body: [
            "size": volume, "sizeUnit": "l", "waterType": "seawater",
            "description": name, "active": true,
        ])
        XCTAssertEqual(code, 201, "tank create must succeed")
        let object = (try? JSONSerialization.jsonObject(with: data!)) as? [String: Any]
        return object?["id"] as? Int ?? 0
    }

    private func deleteTank(_ id: Int) throws {
        let (code, _) = try api("DELETE", "/api/tank/\(id)")
        XCTAssertEqual(code, 200, "tank delete must succeed")
    }

    private func fishInTank(_ tankId: Int) throws -> [[String: Any]] {
        let (code, data) = try api("GET", "/api/fish/\(tankId)/list")
        XCTAssertEqual(code, 202, "fish list must succeed")
        return (try? JSONSerialization.jsonObject(with: data!)) as? [[String: Any]] ?? []
    }

    private func createFish(tankId: Int, role: String) throws -> Int {
        // The legacy API requires `addedOn` (@NotNull, ISO-8601 yyyy-MM-dd) —
        // the webclient always sends it; omitting it yields a 400 validation error.
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        let (code, data) = try api("POST", "/api/fish/", body: [
            "aquariumId": tankId, "commonName": role,
            "addedOn": formatter.string(from: Date()),
        ])
        XCTAssertEqual(code, 201, "fish create must succeed")
        let result = (try? JSONSerialization.jsonObject(with: data!)) as? [String: Any]
        return (result?["value"] as? [String: Any])?["id"] as? Int ?? 0
    }

    private func getFish(_ fishId: Int) throws -> [String: Any]? {
        let (code, data) = try api("GET", "/api/fish/\(fishId)")
        XCTAssertEqual(code, 202, "fish must exist on the server")
        return (try? JSONSerialization.jsonObject(with: data!)) as? [String: Any]
    }

    private func updateFishRole(_ fishId: Int, role: String) throws {
        // Full round-trip like the webclient: GET the entry, change one field, PUT it back.
        let (code, data) = try api("GET", "/api/fish/\(fishId)")
        XCTAssertEqual(code, 202)
        var fish = (try? JSONSerialization.jsonObject(with: data!)) as? [String: Any] ?? [:]
        fish["commonName"] = role
        let (putCode, _) = try api("PUT", "/api/fish/\(fishId)", body: fish)
        XCTAssertEqual(putCode, 202, "fish update must succeed")
    }

    private func deleteFish(_ fishId: Int) throws {
        let (code, _) = try api("DELETE", "/api/fish/\(fishId)")
        // DELETE endpoints answer 204 (Sabi REST convention: reads/updates 202,
        // deletes 204 — FishRESTController @ApiResponse "204").
        XCTAssertEqual(code, 204, "fish delete must succeed")
    }

    // MARK: - UI helpers (shared conventions, see OfflineCrudTests)

    /// Deterministic connectivity control (Xcode 27 has no airplane mode —
    /// AGENTS.md "Apple Simmulator": CLI only, no UI automation). The offline
    /// phase relaunches the app with `-sabi.backendBaseURL` pointed at a dead
    /// loopback port (AppConfig re-reads the launch argument on every start),
    /// so every request is refused instantly. The Keychain session survives
    /// the relaunch, so the app boots signed-in in either state — only the
    /// backend reachability changes.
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
    /// The tap is issued twice with a short settle in between: a transient
    /// view update (e.g. the tank list refreshing behind the sheet) can
    /// invalidate XCUI's hit test ("Computed hit point {-1, -1}"), leaving
    /// the first tap a no-op with focus on the previous field. Re-tapping
    /// after the view settles lands reliably; tapping an already-focused
    /// field is harmless (the ⌘a + delete below clears any word selection
    /// a double-tap creates).
    ///
    /// The clear itself is a value-driven loop: a single ⌘a + delete can
    /// still silently no-op if focus has not fully arrived (observed C3,
    /// run 2026-11-30 — the role ended up as a concatenation of old and
    /// new text). We re-issue ⌘a + delete until the field's value is
    /// actually empty, so `typeText` never appends to stale content.
    private func typeInto(_ field: XCUIElement, _ text: String) {
        field.tap()
        usleep(300_000)   // let any in-flight view update settle
        field.tap()       // rescue tap (no-op if focus already moved)
        for _ in 0..<5 {
            guard let current = field.value as? String, !current.isEmpty else { break }
            field.typeKey("a", modifierFlags: .command)   // select all — fails loudly if still no focus
            field.typeKey(.delete, modifierFlags: [])     // delete selection
            usleep(150_000)                               // let the deletion land before re-reading
        }
        field.typeText(text)
    }

    private enum E2EError: Error, CustomStringConvertible {
        case loginFailed(String)
        var description: String {
            if case .loginFailed(let detail) = self { return "login failed: \(detail)" }
            return ""
        }
    }
}
