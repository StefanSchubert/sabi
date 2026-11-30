import XCTest
import Foundation

/// T088 (SC-005): concurrency + multi-client round-trip — the app and the
/// webclient (REST, same account) modify the SAME entities in true parallel:
/// during an offline window both sides change state without seeing each other.
///
/// SC-005: "100 % of concurrent-modification conflicts are either resolved
/// automatically per the defined rules (C1) or explicitly resolved by the user
/// (C2/C3); zero silent overwrites."
///
/// Phases:
///   A — C1 true-parallel additive: while the app is offline, BOTH clients
///       create independent entities → auto-merge, no conflict, both survive.
///   B — C2 concurrent modification: app edits a fish offline while the
///       webclient edits the same fish → conflict surfaced, BOTH versions
///       presented, user resolves with keep-server → server version wins on
///       both sides (US3 covered keep-local; this covers the other direction).
///   C — C3 delete vs. edit: app edits a fish offline while the webclient
///       deletes it → conflict surfaced, user accepts the deletion → the
///       entity is gone on both sides (no silent resurrection).
///   D — Convergence: the app's local entity set is IDENTICAL to the server's
///       (same entities, same values), nothing pending, no open conflicts.
///
/// True parallelism: the offline window (dead loopback backend — Xcode 27 has
/// no airplane mode, see AGENTS.md "Apple Simmulator") is the concurrency
/// mechanism: both clients modify the same entity while each is blind to the
/// other's state. (US3 approximates this sequentially; here both modifications
/// happen inside ONE offline window.)
///
/// Opt-in class: skips cleanly when the local Docker stack is not reachable.
final class MultiClientConcurrencyTests: XCTestCase {

    var app: XCUIApplication!
    private let backend = "http://localhost:8080/sabi"
    /// Dead backend for the offline phase (see `setOffline`): a closed loopback
    /// port refuses every connection instantly. Port 9 (discard) is never bound
    /// on the host — setUp verifies this before the first test.
    private let offlineBackend = "http://127.0.0.1:9/sabi"
    /// `Authorization` header value as issued by the login endpoint
    /// (already `Bearer `-prefixed — the legacy API accepts it as-is).
    private var token = ""
    /// Unique suffix so parallel/repeated runs never collide.
    private let suffix = UUID().uuidString.prefix(6).uppercased()
    /// Tank this run creates — the convergence scope (Phase D).
    private var tankName = ""

    // MARK: - Setup / Teardown

    override func setUpWithError() throws {
        continueAfterFailure = false
        do {
            token = try login()
        } catch {
            throw XCTSkip("live backend not reachable at \(backend) — the T088 E2E is opt-in")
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

    // MARK: - The story (SC-005)

    func testMultiClientConcurrencyZeroSilentOverwrites() throws {
        // ── Sign in (US2, FR-010) ───────────────────────────────────────────
        signInViaUI()

        // Shared entity base: one tank both clients will work on.
        tankName = "MC \(suffix)"
        createTankInApp(name: tankName, volume: "100")
        waitOutboxDrained()
        let tankId = try tankId(named: tankName)
        XCTAssertGreaterThan(tankId, 0, "the shared tank must exist on the server")

        // ── Phase A: C1 true-parallel additive (FR-034) ─────────────────────
        // Offline window: BOTH clients create independent entities while each
        // is blind to the other. Additive changes never conflict (C1) — both
        // must survive, nothing may be silently dropped.
        setOffline(true)
        _ = try createFish(tankId: tankId, role: "webA \(suffix)")      // webclient (server)
        addFishInApp(to: tankName, role: "appA \(suffix)")              // app (outbox)
        setOffline(false)   // startup sync: push appA + pull webA
        waitOutboxDrained()
        let c1Fish = try fishInTank(tankId)
        XCTAssertTrue(c1Fish.contains { ($0["commonName"] as? String) == "webA \(suffix)" },
                      "C1: webclient-created fish must survive the merge")
        XCTAssertTrue(c1Fish.contains { ($0["commonName"] as? String) == "appA \(suffix)" },
                      "C1: app-created fish must survive the merge")
        XCTAssertFalse(conflictBadgeVisible(),
                       "C1 additive changes must never surface a conflict (zero silent overwrites)")
        print("T088: Phase A — C1 auto-merge OK (both parallel creates survived)")

        // ── Phase B: C2 concurrent modification → keepRemote (FR-035) ───────
        // Offline window: app edits "appA" offline while the webclient edits
        // the SAME fish on the server. Both versions must be presented (no
        // last-write-wins, FR-035/FR-036); the user resolves explicitly.
        setOffline(true)   // relaunch → tank list
        let appAId = try fishId(tankId: tankId, named: "appA \(suffix)")
        try updateFishRole(appAId, role: "serverEdit \(suffix)")        // webclient (server)
        openTank(tankName)   // the offline relaunch landed on the tank list
        editFishRole("appA \(suffix)", to: "appEdit \(suffix)")         // app (outbox)
        setOffline(false)   // startup sync → push collides with server revision
        waitConflictBadge(count: "1")   // surfaced — NOT silently overwritten
        openFirstConflict()
        // BOTH versions are presented (no last-write-wins, FR-035/FR-036).
        waitUI(present: ["You: appEdit \(suffix)", "Server: serverEdit \(suffix)"], absent: [])
        app.buttons["conflicts.resolve.keepRemote"].tap()   // user picks the server side
        relaunchSync()
        waitConflictBadge(count: nil)
        let b = try getFish(appAId)
        XCTAssertEqual(b?["commonName"] as? String, "serverEdit \(suffix)",
                       "keepRemote: the server version must win on the server")
        openTank(tankName)
        waitUI(present: ["serverEdit \(suffix)"], absent: ["appA \(suffix)", "appEdit \(suffix)"])
        print("T088: Phase B — C2 concurrent modification resolved with keepRemote (server version wins on both sides)")

        // ── Phase C: C3 delete vs. edit → acceptDeletion (FR-036) ───────────
        // Offline window: app edits "c3" offline while the webclient DELETES
        // it. The user must be offered an explicit choice; accepting the
        // deletion must remove the entity on both sides (no silent
        // resurrection, no silent overwrite).
        _ = try createFish(tankId: tankId, role: "c3 \(suffix)")
        relaunchSync()   // the app pulls the new fish
        openTank(tankName)
        waitUI(present: ["c3 \(suffix)"], absent: [])
        let c3Id = try fishId(tankId: tankId, named: "c3 \(suffix)")
        setOffline(true)   // relaunch → tank list
        try deleteFish(c3Id)                                             // webclient (server)
        openTank(tankName)   // the offline relaunch landed on the tank list
        editFishRole("c3 \(suffix)", to: "appEditC3 \(suffix)")         // app (outbox)
        setOffline(false)   // startup sync → push collides with server tombstone
        waitConflictBadge(count: "1")   // surfaced — NOT silently overwritten
        openFirstConflict()
        // LabeledContent rows expose their accessibility label as "key, value"
        // (measured via XCUI dump, 2026-11-28) — assert on the combined label.
        waitUI(present: ["Deleted on the server", "role, appEditC3 \(suffix)"], absent: [])
        app.buttons["conflicts.resolve.acceptDeletion"].tap()   // user accepts the deletion
        relaunchSync()
        waitConflictBadge(count: nil)
        let c3Fish = try fishInTank(tankId)
        XCTAssertFalse(c3Fish.contains { ($0["commonName"] as? String) == "appEditC3 \(suffix)" },
                       "acceptDeletion: the entity must stay deleted on the server")
        openTank(tankName)
        waitUI(present: [], absent: ["c3 \(suffix)", "appEditC3 \(suffix)"])
        print("T088: Phase C — C3 delete-vs-edit resolved with acceptDeletion (entity gone on both sides)")

        // ── Phase D: convergence to an identical entity set (SC-005) ────────
        // After every resolution the app's local entity set must be IDENTICAL
        // to the server's: same entities, same field values.
        waitOutboxDrained()
        XCTAssertFalse(conflictBadgeVisible(), "no open conflicts at the end")
        let expected = Set(["webA \(suffix)", "serverEdit \(suffix)"])
        let serverSet = Set(try fishInTank(tankId).compactMap { $0["commonName"] as? String })
        XCTAssertEqual(serverSet, expected, "server entity set must match the resolved outcome")
        openTank(tankName)
        waitUI(present: ["webA \(suffix)", "serverEdit \(suffix)"],
               absent: ["appA \(suffix)", "appEdit \(suffix)", "c3 \(suffix)", "appEditC3 \(suffix)"])
        print("T088: Phase D — converged: app entity set == server entity set, zero silent overwrites")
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
        // The account sheet must be fully closed (and the first sync cycle let
        // the tank list settle) before any tank-list interaction — tapping
        // during the dismiss/sync re-render can land on a stale tree.
        closeAccountSheetIfNeeded()
        XCTAssertFalse(accountSheetIsOpen(), "account sheet must be closed after sign-in")
        XCTAssertTrue(app.buttons["tankList.add"].waitForExistence(timeout: 15),
                      "tank list must be ready after sign-in")
    }

    /// Observed app behavior (US4 AS6): with no merge candidates the review
    /// auto-activates the link DURING the sign-in sheet's dismiss animation
    /// (~200 ms, verified in the app DB: link active 160 ms after creation).
    /// Reopening the sheet then shows the signed-in form — close it via its
    /// explicit `account.close` button (swipe-down as fallback). No-op when
    /// the sheet is already closed (merge.continue was tapped).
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
                print("T088: tapping tankList.account (sheet not open yet)")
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
                XCTFail("merge review failed after sign-in — link stuck in pending_merge, sync would stay gated")
                return
            }
            if app.buttons["merge.apply"].waitForExistence(timeout: 1) {
                XCTFail("merge review found candidates on a fresh local store — expected auto-activation (AS1/AS2)")
                return
            }
            if Date() > deadline {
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
        let appeared = app.staticTexts[name].waitForExistence(timeout: 10)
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

    // MARK: - Offline mechanism (Xcode 27: no airplane mode — AGENTS.md)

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
    /// field is harmless.
    /// Taps `field` and types `text`, replacing any existing content.
    ///
    /// MEASURED (FieldClearProbeTests + T088 run13 instrumentation, 2026-11-28):
    /// in this simulator/toolchain `typeKey(.delete)` is a NO-OP as a backspace,
    /// and every key event CANCELS an active selection — so clearing is `Cmd+A`
    /// followed IMMEDIATELY by `typeText` (typing replaces the selection; no key
    /// event may come in between). The result is then VERIFIED against `text`:
    /// a concurrent sync cycle (offline retry backoff runs on the main thread)
    /// can drop the select-all keystroke (T088 run13: "appA …" + "appEdit …"
    /// concatenated), in which case the whole sequence is retried. Secure fields
    /// read back as bullets — a same-length bullet string counts as verified.
    private func typeInto(_ field: XCUIElement, _ text: String) {
        for attempt in 1...5 {
            field.tap()
            usleep(300_000)   // let any in-flight view update settle
            field.tap()       // rescue tap (no-op if focus already moved)
            clearField(field)
            field.typeText(text)
            usleep(500_000)   // settle — XCUI value reads lag behind the last keystroke
            let actual = field.value as? String ?? ""
            if actual == text || actual == String(repeating: "•", count: text.count) {
                return   // verified — the field holds exactly `text`
            }
            print("T088DBG typeInto retry \(attempt): field=[\(actual)] expected=[\(text)]")
        }
    }

    /// Clears the field before typing. Edit sheets pre-fill their fields, and the
    /// pre-fill can land after the sheet's first tap.
    ///
    /// MEASURED (FieldClearProbeTests, 2026-11-28): in this simulator/toolchain
    /// `typeKey(.delete)` is a NO-OP as a backspace, but every key event CANCELS
    /// an active selection. The winning pattern is therefore `Cmd+A` (select all)
    /// followed IMMEDIATELY by `typeText` — typing replaces the selection, and no
    /// key event may come between select-all and typing. That was the T088 "appA
    /// … + appEdit …" concatenation: Cmd+A selected the pre-fill, then the no-op
    /// backspace keys cancelled the selection and typeText appended.
    private func clearField(_ field: XCUIElement) {
        // Wait for a pre-filled value to land (≤ 2 s); the select-all below
        // replaces whatever is there, and an empty field needs no clearing.
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline, (field.value as? String ?? "").isEmpty {
            usleep(100_000)
        }
        field.typeKey("a", modifierFlags: .command)   // select all — typeText replaces it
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

    private func fishInTank(_ tankId: Int) throws -> [[String: Any]] {
        let (code, data) = try api("GET", "/api/fish/\(tankId)/list")
        XCTAssertEqual(code, 202, "fish list must succeed")
        return (try? JSONSerialization.jsonObject(with: data!)) as? [[String: Any]] ?? []
    }

    private func fishId(tankId: Int, named role: String) throws -> Int {
        for fish in try fishInTank(tankId) where fish["commonName"] as? String == role {
            return fish["id"] as? Int ?? 0
        }
        XCTFail("fish \(role) must exist in tank \(tankId)")
        return 0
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
        // Legacy contract: DELETE /api/fish/{id} answers 204 No Content on success
        // (FishStockController.deleteFish), not the 202 used by the other routes.
        let (code, _) = try api("DELETE", "/api/fish/\(fishId)")
        XCTAssertEqual(code, 204, "fish delete must succeed")
    }

    private enum E2EError: Error, CustomStringConvertible {
        case loginFailed(String)
        var description: String {
            if case .loginFailed(let detail) = self { return "login failed: \(detail)" }
            return ""
        }
    }
}
