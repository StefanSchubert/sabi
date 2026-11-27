import XCTest
import Foundation

/// UI test for US6 (T075): the device move — export on A → import on B →
/// per-category counts match; edit + re-export round-trips (SC-007).
///
/// One simulator plays both devices: XCUI cannot move files between app
/// instances, so the export file is transferred through an absolute path in
/// the simulator's shared filesystem via test-only launch arguments
/// (`-ExportTo`, `-ImportFrom` — `AppEnvironment.runDeviceMoveHooks`,
/// DEBUG-only, same precedent as `-ResetLocalStore`). Everything else is the
/// real user flow: data created through the UI on A, the import outcome
/// displayed in the Export & Import sheet for verification (US6 AS2), the
/// edit through the UI on B, and the re-export.
///
/// The app is forced to `en_US` for stable label assertions.
final class DeviceMoveTest: XCTestCase {

    var app: XCUIApplication!
    private let suffix = UUID().uuidString.prefix(6).uppercased()
    private let localeArgs = ["-AppleLocale", "en_US", "-AppleLanguages", "(en)"]

    /// Shared transfer directory (test runner + simulator are both local
    /// processes on the macOS host, so absolute paths are visible to both).
    private var transferDir: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("sabi-device-move-\(suffix)")
    }

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication()
        try FileManager.default.createDirectory(at: transferDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        app?.terminate()
        try? FileManager.default.removeItem(at: transferDir)
        try super.tearDownWithError()
    }

    // MARK: - The story flow

    func testDeviceMoveExportImportAndRoundTrip() throws {
        let tankName = "Move Tank \(suffix)"
        let renamed = "Moved \(suffix)"

        // ── Device A: create data through the UI ────────────────────────────
        try launch(localeArgs + ["-ResetLocalStore"])

        app.buttons["tankList.add"].tap()
        typeInto(app.textFields["tankForm.name"], tankName)
        typeInto(app.textFields["tankForm.volume"], "250")
        app.buttons["Saltwater"].tap()      // segmented water type
        app.buttons["Reef"].tap()           // segmented ecosystem
        app.buttons["tankForm.save"].tap()
        XCTAssertTrue(app.staticTexts[tankName].waitForExistence(timeout: 10),
                      "created tank must appear in the list")

        app.staticTexts[tankName].tap()
        app.buttons["tankDetail.addFish"].tap()
        selectOption(from: "fishForm.catalogue", option: "Clownfish")
        typeInto(app.textFields["fishForm.size"], "80")
        app.buttons["fishForm.save"].tap()
        XCTAssertTrue(app.staticTexts["Clownfish"].waitForExistence(timeout: 10),
                      "fish must be saved locally on A")

        app.buttons["tankDetail.addMeasurement"].tap()
        selectOption(from: "measurementForm.parameter", option: "pH")
        typeInto(app.textFields["measurementForm.value"], "8.2")
        app.buttons["measurementForm.save"].tap()

        // ── Export on A (test hook: current store → file) ───────────────────
        let exportA = transferDir.appendingPathComponent("device-a.json")
        try relaunch(localeArgs + ["-ExportTo", exportA.path])
        wait(forFile: exportA)
        let summaryA = try readSummary(exportA)
        XCTAssertEqual(summaryA["tank"], 1, "export must contain the one tank")
        XCTAssertEqual(summaryA["fish_stock"], 1, "export must contain the fish")
        XCTAssertEqual(summaryA["measurement"], 1, "export must contain the measurement")

        // ── Device B: fresh store, import the file (boot hook) ──────────────
        try relaunch(localeArgs + ["-ResetLocalStore", "-ImportFrom", exportA.path])
        XCTAssertTrue(app.staticTexts[tankName].waitForExistence(timeout: 10),
                      "the imported tank must appear on the fresh device")

        // Contract §4.5: importing never enqueues outbox records — no pending
        // badge on the fresh device.
        XCTAssertFalse(pendingBadgeExists(),
                       "import must not create pending sync changes")

        // ── US6 AS2: per-category counts shown for verification ─────────────
        // LabeledContent exposes one AX label per row: "<category>, <local> / <in file>".
        app.buttons["tankList.export"].tap()
        XCTAssertTrue(app.staticTexts["import.status.all"].waitForExistence(timeout: 10),
                      "a fresh import must report all data restored (verdict row)")
        XCTAssertEqual(countLabel("tank"), "Tanks, 1 / 1")
        XCTAssertEqual(countLabel("fish_stock"), "Fish, 1 / 1")
        XCTAssertEqual(countLabel("measurement"), "Measurements, 1 / 1")
        XCTAssertEqual(countLabel("coral_stock"), "Coral, 0 / 0")
        app.buttons["Cancel"].firstMatch.tap()

        // ── Edit on B + re-export: the change round-trips (SC-007) ──────────
        app.staticTexts[tankName].tap()
        app.buttons["tankDetail.editTank"].tap()
        typeInto(app.textFields["tankForm.name"], renamed)
        app.buttons["tankForm.save"].tap()
        XCTAssertTrue(app.staticTexts[renamed].waitForExistence(timeout: 10),
                      "the edited tank name must persist on B")

        let exportB = transferDir.appendingPathComponent("device-b.json")
        try relaunch(localeArgs + ["-ExportTo", exportB.path])
        wait(forFile: exportB)
        let documentB = try String(contentsOf: exportB, encoding: .utf8)
        XCTAssertTrue(documentB.contains(renamed),
                      "the edit on B must round-trip through the re-export")
        let summaryB = try readSummary(exportB)
        XCTAssertEqual(summaryB["tank"], 1, "the edit must not duplicate the tank")
        XCTAssertEqual(summaryB["fish_stock"], 1)
    }

    // MARK: - Helpers

    /// Launches with the given arguments (always setting the full list first,
    /// so `-ResetLocalStore` / hooks apply exactly to this launch).
    private func launch(_ args: [String]) throws {
        app.launchArguments = args
        app.terminate()
        app.launch()
        try XCTAssertTrue(app.wait(for: .runningForeground, timeout: 15), "app did not launch")
    }

    private func relaunch(_ args: [String]) throws {
        app.terminate()
        try launch(args)
    }

    /// Polls until the hook wrote the file (the hook is synchronous at boot,
    /// so this returns right after launch).
    private func wait(forFile url: URL, timeout: TimeInterval = 20) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if FileManager.default.fileExists(atPath: url.path) { return }
            usleep(200_000)   // 0.2 s
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path),
                      "the export file must be written to \(url.path)")
    }

    /// The `_summary` counts declared in an export document (contract §2).
    private func readSummary(_ url: URL) throws -> [String: Int] {
        let data = try Data(contentsOf: url)
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        return object?["_summary"] as? [String: Int] ?? [:]
    }

    /// Reads the AX label of a verification row, scrolling into view if the
    /// Form has not rendered it yet (Lists render visible cells only).
    private func countLabel(_ table: String) -> String {
        let element = app.staticTexts["import.count.\(table)"]
        if !element.waitForExistence(timeout: 3) {
            app.swipeUp()   // scroll the Form; the cell renders on approach
            _ = element.waitForExistence(timeout: 3)
        }
        return element.label
    }

    /// The pending-change badge (hidden at 0).
    private func pendingBadgeExists() -> Bool {
        app.staticTexts["sync.pendingBadge"].waitForExistence(timeout: 2)
            || app.buttons["sync.pendingBadge"].waitForExistence(timeout: 1)
    }

    /// Taps a menu-style picker, then selects the option with `label`.
    private func selectOption(from pickerId: String, option: String) {
        let picker = app.pickers[pickerId].firstMatch
        if picker.waitForExistence(timeout: 5) {
            picker.tap()
        } else {
            // Menu-style pickers may be exposed as buttons.
            app.buttons[pickerId].firstMatch.tap()
        }
        let optionElement = app.buttons[option].firstMatch
        XCTAssertTrue(optionElement.waitForExistence(timeout: 5),
                      "picker option \"\(option)\" must be available (offline reference data)")
        optionElement.tap()
    }

    /// Taps `field` and types `text`, replacing any existing content.
    private func typeInto(_ field: XCUIElement, _ text: String) {
        field.tap()
        clearField(field)
        field.typeText(text)
    }

    /// Clears the field deterministically. The select-all shortcut can arrive
    /// before first-responder status is established (right after a sheet
    /// transition) — then the new text would be appended instead of replacing.
    /// Verify the field is actually empty before typing; fall back to delete
    /// key presses if the shortcut path did not work (this toolchain exposes
    /// no `clearText()` on XCUIElement — see OfflineCrudTests).
    private func clearField(_ field: XCUIElement) {
        for _ in 0..<3 {
            field.typeKey("a", modifierFlags: .command)   // select all
            field.typeKey(.delete, modifierFlags: [])     // delete selection
            if (field.value as? String ?? "").isEmpty { return }
            Thread.sleep(forTimeInterval: 0.5)
        }
        // Last resort: delete key presses remove any leftover characters one by one.
        for _ in 0..<16 { field.typeKey(.delete, modifierFlags: []) }
    }
}
