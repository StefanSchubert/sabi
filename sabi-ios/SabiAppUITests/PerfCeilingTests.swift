import Foundation
import XCTest

/// T090 / Scenario 13 — performance at the design ceiling (50,000 measurements).
///
/// Preconditions (opt-in, like the other live-backend suites):
/// - the Docker backend is reachable at `http://localhost:8080/sabi`
/// - the account's "Perf Ceiling" tank holds 50,000 measurements — created by
///   `SabiAppTests/Fixtures/seed_50k_measurements.py` (server persists via JPA)
///
/// Measured budgets (quickstart Scenario 13, R11):
/// - initial sync of the ceiling dataset: SC-003 scaled — 10,000 in < 10 min
///   ⇒ 50,000 in < 50 min (localhost is faster than mobile broadband)
/// - incremental sync of a typical change volume: < 30 s
/// - local operation latency at the ceiling: covered by the unit suite
///   (`PerfCeilingLocalLatencyTests`, < 100 ms) — no simulator interaction
///
/// Cycle times are read from the app's own `e2e-debug.log`
/// (`runCycle start … → runCycle SUCCEEDED`) — the engine's truth, free of
/// UI-wait slack. Wall-clock times are printed alongside for reference.
final class PerfCeilingTests: XCTestCase {

    var app: XCUIApplication!
    private let backend = "http://localhost:8080/sabi"
    private var token = ""

    /// SC-003 scaled to the 5× ceiling (10,000 / 10 min → 50,000 / 50 min).
    private let initialSyncBudget: TimeInterval = 50 * 60
    /// Typical change volume per sync — the quickstart budget.
    private let incrementalSyncBudget: TimeInterval = 30
    /// The typical change volume pushed for the incremental phase.
    private let incrementalVolume = 100

    // MARK: - Setup / Teardown

    override func setUpWithError() throws {
        continueAfterFailure = false
        do {
            token = try login()
        } catch {
            throw XCTSkip("live backend not reachable at \(backend) — the perf suite is opt-in")
        }
        guard let tankId = try? perfTankId(), try measurementCount(tankId: tankId) >= 50_000 else {
            throw XCTSkip("the 'Perf Ceiling' tank does not hold 50,000 measurements yet — "
                          + "run SabiAppTests/Fixtures/seed_50k_measurements.py first")
        }
        app = XCUIApplication()
        // Fresh local store → the sign-in's first sync is a genuine initial sync.
        app.launchArguments = [
            "-AppleLocale", "en_US", "-AppleLanguages", "(en)",
            "-ResetLocalStore", "-sabi.backendBaseURL", backend,
        ]
        app.terminate()
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 15), "app did not launch")
        // Keep the Keychain session for in-test relaunches (no reset).
        app.launchArguments = [
            "-AppleLocale", "en_US", "-AppleLanguages", "(en)",
            "-sabi.backendBaseURL", backend,
        ]
        signInViaUI()
    }

    override func tearDownWithError() throws {
        // Deliberately NO cleanup: the perf tank + 50k measurements are a
        // persistent fixture (deleting them through the API would take longer
        // than the test itself). The incremental phase's ~100 measurements
        // accumulate across runs — harmless for the budgets.
        app?.terminate()
    }

    // MARK: - The suite (Scenario 13)

    func testInitialSyncAtCeiling() throws {
        // The initial sync cycle was triggered automatically by the sign-in —
        // the merge review's onLinkActivated hook calls requestSync(.userRequest)
        // the moment the link becomes active (or the startup trigger restores a
        // Keychain session); it may already be running. Wait for the status
        // surface to report a clean state, then read the cycle's own timestamps
        // from the app log.
        let wallStart = Date()
        try waitForCleanSyncStatus(timeout: initialSyncBudget)
        let wallClock = Date().timeIntervalSince(wallStart)

        guard let cycle = try latestSucceededCycle() else {
            XCTFail("no succeeded sync cycle in the app log — the initial sync did not complete")
            return
        }
        print("PerfCeiling: initial sync — cycle \(String(format: "%.1f", cycle.duration)) s "
              + "(wall clock since sign-in \(String(format: "%.1f", wallClock)) s)")
        XCTAssertLessThan(cycle.duration, initialSyncBudget,
                          "initial sync of the 50k ceiling must stay under \(Int(initialSyncBudget)) s (SC-003 scaled)")
    }

    func testIncrementalSyncStaysUnderBudget() throws {
        let tankId = try perfTankId()

        // setUp's sign-in triggered the initial sync (50k rows) — either via the
        // merge review's onLinkActivated hook (fresh sign-in) or the startup
        // trigger (Keychain restore). Wait for it to finish so the cycle
        // measured below is a TRUE incremental — otherwise this test would time
        // a resumed initial sync.
        try waitForCleanSyncStatus(timeout: initialSyncBudget)
        // The boundary for "the new cycle" is the Phase-A cycle's own END, read
        // from the app log — same clock domain as the new cycle's timestamps,
        // immune to host/simulator skew (a host Date() would not be).
        let phaseAEnd = try XCTUnwrap(try latestSucceededCycle()).end

        // A typical change volume lands on the SERVER side (the app will pull
        // it — no local outbox involvement, a pure pull cycle).
        let before = try measurementCount(tankId: tankId)
        for i in 0..<incrementalVolume {
            let (code, _) = try api("POST", "/api/measurement", body: [
                "measuredOn": String(format: "2026-11-28T%02d:%02d:00", i / 60, i % 60),
                "measuredValue": 12.5,
                "unitId": 1,
                "aquariumId": tankId,
            ])
            XCTAssertTrue(code == 201 || code == 202, "server-side measurement insert failed: \(code)")
        }
        XCTAssertEqual(try measurementCount(tankId: tankId), before + incrementalVolume,
                       "the change volume must be on the server before the pull")

        // Relaunch → the startup trigger runs a sync cycle (established
        // pattern from MultiClientConcurrencyTests). The measured cycle must
        // be the post-restart one, so the wait requires a succeeded cycle
        // that started after this instant.
        let wallStart = Date()
        relaunchSync()
        try waitForCleanSyncStatus(timeout: incrementalSyncBudget + 60,   // slack for the relaunch
                                  newCycleAfter: phaseAEnd)
        let wallClock = Date().timeIntervalSince(wallStart)

        guard let cycle = try latestSucceededCycle() else {
            XCTFail("no succeeded sync cycle in the app log — the incremental sync did not complete")
            return
        }
        print("PerfCeiling: incremental sync of \(incrementalVolume) — cycle "
              + "\(String(format: "%.1f", cycle.duration)) s (wall clock incl. relaunch \(String(format: "%.1f", wallClock)) s)")
        XCTAssertLessThan(cycle.duration, incrementalSyncBudget,
                          "incremental sync of a typical volume must stay under \(Int(incrementalSyncBudget)) s")

        // End-to-end proof: the pulled rows are actually in the local store.
        let local = try localMeasurementCount()
        XCTAssertGreaterThanOrEqual(local ?? 0, before + incrementalVolume,
                                    "the pulled measurements must be in the local store")
        print("PerfCeiling: local store now holds \(local ?? -1) measurements")
    }

    // MARK: - Sync status waiting

    /// Waits until the sync is genuinely settled: the status surface reports
    /// "Sync in progress: No" AND "Pending changes: 0", AND the app log shows
    /// a succeeded cycle (optionally one that started after `newCycleAfter`).
    ///
    /// The surface alone is NOT sufficient: while the engine sits in its retry
    /// backoff (R12) it is idle too — "in progress: No" + pending 0 can be true
    /// although no cycle has ever completed (observed during the T090 ceiling
    /// run: the surface reported clean 1 s after a failed cycle, before the
    /// next backoff retry). The succeeded-cycle check closes that blind spot.
    ///
    /// The surface refreshes only on appearance (`.task`), so every poll
    /// re-opens it — back to the list, then in.
    private func waitForCleanSyncStatus(timeout: TimeInterval,
                                        newCycleAfter: Date? = nil) throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            openSyncStatus()
            // "No" is the in-progress row's value; "0" the pending count —
            // both unique on this surface (en locale pinned in launch args).
            let surfaceClean = app.staticTexts["No"].exists && app.staticTexts["0"].exists
            goBack()
            if surfaceClean, let cycle = try? latestSucceededCycle(),
               newCycleAfter.map({ cycle.start > $0 }) ?? true {
                return
            }
            usleep(1_000_000)
        }
        captureUI("perfSyncNotClean")
        XCTFail("sync did not reach a clean state within \(Int(timeout)) s")
    }

    private func openSyncStatus() {
        if !app.buttons["tankList.syncStatus"].waitForExistence(timeout: 10) {
            captureUI("perfNoTankList")
            XCTFail("the tank list did not appear after sign-in")
        }
        app.buttons["tankList.syncStatus"].tap()
        XCTAssertTrue(app.staticTexts["Local persistence"].waitForExistence(timeout: 10),
                      "the sync status surface must open")
    }

    /// The back button has no stable identifier in this locale — it is the
    /// first button of the navigation bar (established pattern).
    private func goBack() {
        app.navigationBars.firstMatch.buttons.firstMatch.tap()
        usleep(500_000)
    }

    private func relaunchSync() {
        app.terminate()
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 15), "app did not relaunch")
    }

    // MARK: - The app's own cycle timestamps (e2e-debug.log)

    struct Cycle {
        let duration: TimeInterval
        /// Wall-clock start of the cycle (from the `runCycle start` log line).
        let start: Date
        /// Wall-clock end of the cycle (from the `runCycle SUCCEEDED` line).
        let end: Date
    }

    /// The most recent `runCycle start … → runCycle SUCCEEDED` pair in the
    /// app's debug log (the engine's ground truth for cycle duration).
    private func latestSucceededCycle() throws -> Cycle? {
        guard let logURL = appSupportFile(named: "e2e-debug.log"),
              let text = try? String(contentsOf: logURL, encoding: .utf8) else {
            return nil
        }
        let lines = text.split(separator: "\n").map(String.init)
        var pendingStart: Date? = nil
        var last: (start: Date, end: Date)? = nil
        let parser = logDateParser()
        for line in lines {
            guard let date = parseLogDate(line, parser: parser) else { continue }
            if line.contains("runCycle start") {
                pendingStart = date
            } else if line.contains("runCycle SUCCEEDED"), let start = pendingStart {
                last = (start: start, end: date)
                pendingStart = nil
            }
        }
        guard let pair = last else { return nil }
        return Cycle(duration: max(0, pair.end.timeIntervalSince(pair.start)),
                     start: pair.start, end: pair.end)
    }

    private func logDateParser() -> DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        // E2EDebug.log writes `"\(Date()) [thread] message"` — the date
        // description carries its own UTC offset (e.g. "+0000"). Parsing the
        // offset from the string keeps cycle timestamps correct even when the
        // simulator's and the host's time zones differ.
        f.dateFormat = "yyyy-MM-dd HH:mm:ss zzzz"
        return f
    }

    /// Log lines look like `2026-11-29 17:44:30 +0000 [main] runCycle start …`.
    private func parseLogDate(_ line: String, parser: DateFormatter) -> Date? {
        let prefix = line.prefix(25)   // "yyyy-MM-dd HH:mm:ss +0000"
        return parser.date(from: String(prefix))
    }

    // MARK: - App container access (host APFS is visible to the test runner)

    /// `<…>/Containers/Data/Application/<guid>/Library/Application Support/Sabi/<name>`
    /// of the most recently modified app container.
    private func appSupportFile(named name: String) -> URL? {
        let home = NSHomeDirectory()
        guard let csIdx = home.range(of: "/Library/Developer/CoreSimulator") else { return nil }
        let hostHome = String(home[..<csIdx.lowerBound])
        guard let devIdx = home.range(of: "/Devices/") else { return nil }
        let afterDevices = String(home[devIdx.upperBound...])
        guard let slash = afterDevices.range(of: "/") else { return nil }
        let udid = String(afterDevices[..<slash.lowerBound])
        let base = hostHome + "/Library/Developer/CoreSimulator/Devices/\(udid)"
            + "/data/Containers/Data/Application"
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: base) else { return nil }
        var best: (URL, Date)? = nil
        for entry in entries {
            let url = URL(fileURLWithPath: base).appendingPathComponent(entry)
                .appending(path: "Library/Application Support/Sabi/\(name)")
            if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
               let mtime = attrs[.modificationDate] as? Date {
                if best == nil || mtime > best!.1 { best = (url, mtime) }
            }
        }
        return best?.0
    }

    /// The local store's measurement count as reported by the app itself —
    /// the engine logs it on every successful cycle (`runCycle SUCCEEDED …
    /// localMeasurements=N`). `Process`/sqlite3 CLI are unavailable in the
    /// simulator test target, so the app's own log is the source of truth.
    private func localMeasurementCount() throws -> Int? {
        guard let logURL = appSupportFile(named: "e2e-debug.log"),
              let text = try? String(contentsOf: logURL, encoding: .utf8) else {
            return nil
        }
        for line in text.split(separator: "\n").reversed() {
            if let count = localMeasurementCount(in: String(line)) { return count }
        }
        return nil
    }

    private func localMeasurementCount(in line: String) -> Int? {
        guard line.contains("runCycle SUCCEEDED"),
              let range = line.range(of: "localMeasurements=") else { return nil }
        return Int(line[range.upperBound...].prefix(while: { $0.isNumber }))
    }

    // MARK: - Server API (test host → localhost, conventions from InterruptionSuite)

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
        if semaphore.wait(timeout: .now() + 60) == .timedOut {
            throw PerfError.requestFailed("request timed out")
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
            throw PerfError.requestFailed(
                "login failed: \(String(data: data ?? Data(), encoding: .utf8) ?? "status \(code)")")
        }
        guard let auth = headers["Authorization"] as? String else {
            throw PerfError.requestFailed("no Authorization header")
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
        if code == 401 {   // long test outlives the dev JWT TTL — re-login once
            token = try login()
            request.setValue(token, forHTTPHeaderField: "Authorization")
            (code, data, _) = try perform(request)
        }
        return (code, data)
    }

    private func perfTankId() throws -> Int {
        let (code, data) = try api("GET", "/api/tank/list")
        guard code == 202, let tanks = (try? JSONSerialization.jsonObject(with: data!)) as? [[String: Any]] else {
            throw PerfError.requestFailed("tank list failed")
        }
        for tank in tanks where (tank["description"] as? String) == "Perf Ceiling" {
            return tank["id"] as! Int
        }
        throw PerfError.requestFailed("no 'Perf Ceiling' tank")
    }

    private func measurementCount(tankId: Int) throws -> Int {
        let (code, data) = try api("GET", "/api/measurement/tank/\(tankId)")
        guard code == 202, let list = (try? JSONSerialization.jsonObject(with: data!)) as? [[String: Any]] else {
            throw PerfError.requestFailed("measurement list failed")
        }
        return list.count
    }

    // MARK: - Sign-in (conventions from InterruptionSuite)

    private func signInViaUI() {
        app.buttons["tankList.account"].tap()
        let sheetDeadline = Date().addingTimeInterval(15)
        while Date() < sheetDeadline {
            if app.textFields["Email"].exists { break }
            if app.staticTexts["Signed in as"].exists { break }
            usleep(250_000)
        }
        if app.textFields["Email"].waitForExistence(timeout: 5) {
            // The Keychain session survives -ResetLocalStore, but a truly
            // fresh simulator still needs the one-time sign-in.
            app.textFields["Email"].tap()
            app.textFields["Email"].typeText("sabi@bluewhale.de")
            app.secureTextFields["Password"].tap()
            app.secureTextFields["Password"].typeText("clibanarius")
            app.buttons["signIn.submit"].tap()
            // US4/AS6: a successful sign-in DISMISSES the sheet (SignInView) —
            // the link lands in pending_merge; completeMergeReview reopens the
            // sheet and finishes the review (InterruptionSuite convention).
            XCTAssertTrue(waitGone(app.textFields["Email"], timeout: 20),
                          "sign-in must succeed and close the sheet")
        }
        completeMergeReview()
        // After merge.continue the sheet is dismissed — give the close
        // animation a moment before deciding the sheet state. If it is STILL
        // open, we are in state (b) (valid Keychain token at launch): the
        // account form is on screen and must be closed so the test body can
        // reach the tank list.
        usleep(1_500_000)
        if accountSheetIsOpen() {
            app.buttons["account.close"].tap()
            _ = waitGone(app.staticTexts["Signed in as"], timeout: 5)
        }
    }

    private func completeMergeReview() {
        let deadline = Date().addingTimeInterval(45)
        var lastTapAttempt = Date.distantPast
        while true {
            if dismissPasswordSheetIfNeeded() { lastTapAttempt = .distantPast }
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
                captureUI("perfMergeReviewFailed")
                XCTFail("merge review failed after sign-in — link stuck in pending_merge")
                return
            }
            if Date() > deadline {
                captureUI("perfMergeReviewTimeout")
                XCTFail("merge review did not complete within 45 s")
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

    private func waitGone(_ element: XCUIElement, timeout: TimeInterval = 10) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while element.exists, Date() < deadline {
            usleep(250_000)
        }
        return !element.exists
    }

    private func captureUI(_ label: String) {
        let dir = NSHomeDirectory() + "/.tmp_e2e"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let tree = "=== \(label) @ \(Date()) ===\n" + app.debugDescription
        try? tree.write(toFile: dir + "/ui_\(label).txt", atomically: true, encoding: .utf8)
        print("PerfCeilingTests: UI state captured → \(dir)/ui_\(label).txt")
    }

    private enum PerfError: Error, CustomStringConvertible {
        case requestFailed(String)
        var description: String {
            if case .requestFailed(let detail) = self { return detail }
            return ""
        }
    }
}
