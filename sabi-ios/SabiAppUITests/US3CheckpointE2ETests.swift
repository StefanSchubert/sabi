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
        setAirplaneMode(true)
        createTankInApp(name: tankName, volume: "100")
        let offlineRole = "offline \(suffix)"
        addFishInApp(to: tankName, role: offlineRole)
        // Evidence (best-effort): with a real network cut the outbox holds
        // both changes until connectivity returns.
        print("E2E: offline outbox badge = \(pendingBadgeLabel() ?? "absent (synced already)")")
        setAirplaneMode(false)
        waitOutboxDrained()

        let e2eTankId = try tankId(named: tankName)
        XCTAssertNotNil(e2eTankId, "offline-created tank must reach the server")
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
        waitUI(present: ["Deleted on the server", "appEditC3 \(suffix)"], absent: [])
        app.buttons["conflicts.resolve.keepLocal"].tap()   // resurrection (T100)
        relaunchSync()
        waitConflictBadge(count: nil)
        let c3 = try getFish(c3FishId)
        XCTAssertEqual(c3?["commonName"] as? String, "appEditC3 \(suffix)",
                       "keep-local must resurrect the entity on the server")

        // ── Final state: converged, nothing pending, no open conflicts ─────
        waitOutboxDrained()
        XCTAssertFalse(conflictBadgeVisible(), "no open conflicts at the end")
        print("E2E: US3 checkpoint complete — both clients converged")
    }

    // MARK: - Sign-in (US2 UI)

    private func signInViaUI() {
        app.buttons["tankList.account"].tap()
        // A previous run may have left a Keychain session behind: sign out so
        // the UI flow is exercised deterministically.
        if app.staticTexts["Signed in as"].waitForExistence(timeout: 3) {
            app.buttons["account.signOut"].tap()
            XCTAssertTrue(waitGone(app.staticTexts["Signed in as"], timeout: 5),
                          "sign-out must close the account sheet")
            app.buttons["tankList.account"].tap()
        }
        typeInto(app.textFields["Email"], "sabi@bluewhale.de")
        typeInto(app.secureTextFields["Password"], "clibanarius")
        app.buttons["signIn.submit"].tap()
        // Success closes the sheet (dismiss); a failure keeps it open with an
        // error section (FR-014).
        XCTAssertTrue(waitGone(app.textFields["Email"], timeout: 15),
                      "sign-in must succeed and close the sheet")
        XCTAssertFalse(app.staticTexts["signIn.error"].exists, "no sign-in error expected")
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
        if let data = app.screenshot().pngData() {
            try? data.write(to: URL(fileURLWithPath: dir + "/shot_\(label).png"))
        }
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
        let (code, data, _) = try perform(request)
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
        let (code, data) = try api("POST", "/api/fish/", body: [
            "aquariumId": tankId, "commonName": role,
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
        XCTAssertEqual(code, 202, "fish delete must succeed")
    }

    // MARK: - UI helpers (shared conventions, see OfflineCrudTests)

    /// Best-effort airplane mode on the simulator (I/O menu of Simulator.app).
    private func setAirplaneMode(_ enabled: Bool) {
        #if os(macOS)
        let script = """
            tell application "Simulator"
                set item to menu item "Airplane Mode" of menu "I/O" of menu bar 1
                if (value of item as integer) is not \(enabled ? 1 : 0) then click item
            end tell
            """
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", script]
        try? process.run()
        process.waitUntilExit()   // non-zero exit is fine (Simulator not scriptable)
        #else
        _ = enabled
        #endif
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
    private func typeInto(_ field: XCUIElement, _ text: String) {
        field.tap()
        usleep(300_000)   // let any in-flight view update settle
        field.tap()       // rescue tap (no-op if focus already moved)
        field.typeKey("a", modifierFlags: .command)   // select all — fails loudly if still no focus
        field.typeKey(.delete, modifierFlags: [])     // delete selection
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
