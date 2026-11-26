import XCTest
import Foundation

/// US5 sync status E2E (spec 008-native-ios-client, T062) against the LIVE backend.
///
/// Opt-in class: skips cleanly when the local Docker stack is not reachable,
/// so it never breaks a regular suite run. To execute it:
///
///   1. `cd devops/sabi_docker_sdk && docker compose up -d sabi-backend`
///   2. `xcodebuild test -project SabiApp.xcodeproj -scheme SabiApp \
///        -destination 'platform=iOS Simulator,name=iPhone 18 Pro' \
///        -only-testing:SabiAppUITests/SyncStatusTests`
///
/// **US5 acceptance scenarios covered here:**
///   - AS1: all seven FR-038 facts are visible as separate, labelled rows.
///   - AS2 (FR-039): reachability and pending changes are separate dimensions —
///     offline the pending count is still reported; online a reachable backend
///     with 0 pending shows both facts without conflating them.
///   - AS3: a failed sync shows a human-readable reason and the failed changes
///     stay pending; after recovery they sync out and the failure clears.
///   - AS4: an unresolved conflict is listed on the status surface and tapping
///     it opens the resolution view (T058 ConflictListView).
///   - AS5 (FR-040 dual-stack): covered by `StatusSeparationTests` +
///     `ConnectivityMonitorTests` (unit level, deterministic loopback sockets).
///
/// The app is forced to `en_US` for stable label assertions.
final class SyncStatusTests: XCTestCase {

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
            throw XCTSkip("live backend not reachable at \(backend) — the US5 E2E is opt-in")
        }
        app = XCUIApplication()
        // Fresh local store + explicit backend URL (DEBUG override, AppConfig).
        app.launchArguments = [
            "-AppleLocale", "en_US", "-AppleLanguages", "(en)",
            "-ResetLocalStore", "-sabi.backendBaseURL", backend,
        ]
        app.terminate()
        app.launch()
        // Drop `-ResetLocalStore` so in-test relaunches still see the persisted
        // store + Keychain session.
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

    // MARK: - AS1: all facts as separate, labelled rows

    func testStatusSurfaceShowsAllFactsAsSeparateRows() throws {
        signInViaUI()
        waitOutboxDrained()

        openStatusSurface()

        // FR-038: every fact is a separate, clearly labelled row.
        let labels = [
            "Local persistence",
            "Backend reachability",
            "Last successful sync",
            "Pending changes",
            "Sync in progress",
            "Failed operations",
            "Unresolved conflicts",
        ]
        waitUI(present: labels, absent: [])

        // The converged state of a fresh sign-in against the live backend.
        waitUI(present: ["Available", "Reachable", "0"], absent: [])
        captureUI("statusAllFacts")

        goBack()
    }

    // MARK: - AS2 / FR-039: reachability and pending are separate dimensions

    func testReachableAndPendingAreSeparateFacts() throws {
        signInViaUI()
        waitOutboxDrained()

        // Offline: a local change goes into the outbox. The backend is
        // unreachable — and the pending count must STILL be reported (FR-039).
        setAirplaneMode(true)
        createTankInApp(name: "Offline \(suffix)", volume: "100")

        openStatusSurface()
        waitUI(present: ["Unreachable", "1"], absent: [])
        captureUI("statusOfflinePending")

        // Online again: the change syncs out; both facts update independently.
        setAirplaneMode(false)
        waitOutboxDrained()

        goBack()
        openStatusSurface()
        waitUI(present: ["Reachable", "0"], absent: [])
        captureUI("statusOnlineDrained")

        goBack()
    }

    // MARK: - AS3: failed sync shows a reason, changes stay pending

    func testFailedSyncShowsReasonAndChangesStayPending() throws {
        signInViaUI()
        waitOutboxDrained()

        // Offline local change → the sync attempt fails (transport). The status
        // surface must show a human-readable reason, and the change stays
        // pending — not lost (FR-029/US5 AS3).
        setAirplaneMode(true)
        createTankInApp(name: "FailedSync \(suffix)", volume: "100")

        openStatusSurface()
        // The failure row stops showing "None" once the failed attempt lands.
        waitFailedOpsVisible(timeout: 30)
        XCTAssertTrue(app.staticTexts["1"].exists, "the failed change must stay pending")
        captureUI("statusFailedSync")

        // Recovery: online again → the change syncs out, the failure clears.
        setAirplaneMode(false)
        waitOutboxDrained()

        goBack()
        openStatusSurface()
        waitUI(present: ["Reachable", "0"], absent: [])
        // Give the view a moment to re-read the cleared failure state.
        usleep(1_000_000)
        XCTAssertTrue(app.staticTexts["None"].exists, "the failure must clear after recovery")
        captureUI("statusRecovered")

        goBack()
    }

    // MARK: - AS4: conflict row opens the resolution view

    func testConflictRowOpensResolutionView() throws {
        signInViaUI()
        waitOutboxDrained()

        // Deterministic C2 conflict (same recipe as US3): a server-side edit
        // AFTER the last sync, then a local edit based on the stale revision.
        let tankName = "Conflict \(suffix)"
        createTankInApp(name: tankName, volume: "100")
        let role = "clown \(suffix)"
        addFishInApp(to: tankName, role: role)
        waitOutboxDrained()

        let e2eTankId = try tankId(named: tankName)
        let fishId = try fishInTank(e2eTankId).first { ($0["commonName"] as? String) == role }?["id"] as? Int ?? 0
        try updateFishRole(fishId, role: "serverEdit \(suffix)")

        openTank(tankName)
        editFishRole("serverEdit \(suffix)", to: "appEdit \(suffix)")   // outbox trigger syncs
        relaunchSync()
        waitConflictBadge(count: "1")

        // The status surface lists the open conflict (count "1").
        openStatusSurface()
        waitUI(present: ["Unresolved conflicts", "1"], absent: [])
        captureUI("statusWithConflict")

        // Tapping the conflict row opens the resolution view (T058).
        app.buttons["syncStatus.conflictsRow"].tap()
        let row = app.buttons.matching(
            NSPredicate(format: "identifier BEGINSWITH 'conflicts.row.'")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10), "the resolution view must list the conflict")
        captureUI("resolutionViewFromStatus")

        // Converge: keep the server version, leave the account as found.
        app.buttons["conflicts.resolve.keepRemote"].tap()
        relaunchSync()
        waitConflictBadge(count: nil)
    }

    // MARK: - Status surface navigation

    private func openStatusSurface() {
        app.buttons["tankList.syncStatus"].tap()
        XCTAssertTrue(
            app.staticTexts["Local persistence"].waitForExistence(timeout: 10),
            "the sync status surface must open")
    }

    /// Waits until the "Failed operations" row shows a reason (anything but
    /// "None"). XCUI has no per-row value query, so the absence of the "None"
    /// marker next to the label is polled.
    private func waitFailedOpsVisible(timeout: TimeInterval = 30) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            // The reason line is the localized transport-failure text; its
            // presence means the row left the "None" state.
            if app.staticTexts["syncStatus.failedOps.reason"].waitForExistence(timeout: 1) {
                return
            }
            usleep(500_000)
        }
        XCTAssertTrue(app.staticTexts["syncStatus.failedOps.reason"].exists,
                      "the failed sync must show a human-readable reason")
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

    // MARK: - App UI actions (shared conventions, see US3CheckpointE2ETests)

    private func createTankInApp(name: String, volume: String) {
        app.buttons["tankList.add"].tap()
        typeInto(app.textFields["tankForm.name"], name)
        typeInto(app.textFields["tankForm.volume"], volume)
        app.buttons["Saltwater"].tap()
        app.buttons["Reef"].tap()
        app.buttons["tankForm.save"].tap()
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

    private func openTank(_ name: String) {
        app.staticTexts[name].waitForExistence(timeout: 10)
        app.staticTexts[name].tap()
    }

    private func editFishRole(_ currentRole: String, to newRole: String) {
        app.staticTexts[currentRole].waitForExistence(timeout: 10)
        app.staticTexts[currentRole].tap()   // opens the edit sheet
        typeInto(app.textFields["fishForm.role"], newRole)
        app.buttons["fishForm.save"].tap()
    }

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

    // MARK: - Sync triggers + waiting (FR-016)

    private func relaunchSync() {
        app.terminate()
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 15), "app did not relaunch")
    }

    private var pendingBadgeVisible: Bool {
        app.staticTexts["sync.pendingBadge"].exists || app.buttons["sync.pendingBadge"].exists
    }

    private func waitOutboxDrained(timeout: TimeInterval = 30) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline, pendingBadgeVisible {
            usleep(500_000)
        }
        XCTAssertFalse(pendingBadgeVisible, "outbox must be drained after sync")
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

    @discardableResult
    private func waitGone(_ element: XCUIElement, timeout: TimeInterval = 10) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while element.exists, Date() < deadline {
            usleep(250_000)
        }
        return !element.exists
    }

    private func typeInto(_ field: XCUIElement, _ text: String) {
        field.tap()
        usleep(300_000)   // let any in-flight view update settle
        field.tap()       // rescue tap (no-op if focus already moved)
        field.typeKey("a", modifierFlags: .command)   // select all
        field.typeKey(.delete, modifierFlags: [])     // delete selection
        field.typeText(text)
    }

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

    /// Pops the navigation stack via the system back button. XCUIApplication
    /// has no dedicated `navigationBackButton` API in this Xcode — the back
    /// button is the first button of the navigation bar.
    private func goBack() {
        app.navigationBars.firstMatch.buttons.firstMatch.tap()
    }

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

    private func fishInTank(_ tankId: Int) throws -> [[String: Any]] {
        let (code, data) = try api("GET", "/api/fish/\(tankId)/list")
        XCTAssertEqual(code, 202, "fish list must succeed")
        return (try? JSONSerialization.jsonObject(with: data!)) as? [[String: Any]] ?? []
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

    private enum E2EError: Error, CustomStringConvertible {
        case loginFailed(String)
        var description: String {
            if case .loginFailed(let detail) = self { return "login failed: \(detail)" }
            return ""
        }
    }
}
