import XCTest

/// UI test for US1 (T036, SC-002): fresh install → first recorded measurement
/// in under 5 minutes without an account.
///
/// The timer starts when the test begins (i.e. before app launch) and stops
/// when the first measurement is saved locally. No sign-in, no network.
final class FirstRunTests: XCTestCase {

    var app: XCUIApplication!
    private let suffix = UUID().uuidString.prefix(6).uppercased()

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication()
        // Fresh state: SC-002 is a first-run scenario and the assertions must
        // not be satisfied by leftover data from other test classes.
        // `-ResetLocalStore` wipes the store before the first launch
        // (AppEnvironment); it is removed right after that launch.
        app.launchArguments = ["-AppleLocale", "en_US", "-AppleLanguages", "(en)", "-ResetLocalStore"]
        app.terminate()
    }

    override func tearDownWithError() throws {
        app?.terminate()
        try super.tearDownWithError()
    }

    func testFirstMeasurementInUnderFiveMinutesWithoutAccount() throws {
        let start = Date()

        app.launch()
        app.launchArguments = ["-AppleLocale", "en_US", "-AppleLanguages", "(en)"]
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 15), "app did not launch")

        // Create a tank (required parent of a measurement).
        app.buttons["tankList.add"].tap()
        typeInto(app.textFields["tankForm.name"], "First Run \(suffix)")
        app.buttons["tankForm.save"].tap()
        XCTAssertTrue(app.staticTexts["First Run \(suffix)"].waitForExistence(timeout: 10))

        // Record the first measurement.
        app.staticTexts["First Run \(suffix)"].tap()
        app.buttons["tankDetail.addMeasurement"].tap()
        selectParameter("pH")
        typeInto(app.textFields["measurementForm.value"], "8.1")
        app.buttons["measurementForm.save"].tap()

        XCTAssertTrue(app.staticTexts["8.1"].waitForExistence(timeout: 10),
                      "the first measurement must be saved locally")

        let elapsed = Date().timeIntervalSince(start)
        XCTAssertLessThan(elapsed, 300,
                          "SC-002: first measurement must be recordable in under 5 minutes (took \(Int(elapsed)) s)")
    }

    /// Taps the parameter picker and selects `option` (English label, locale forced).
    private func selectParameter(_ option: String) {
        let picker = app.pickers["measurementForm.parameter"].firstMatch
        if picker.waitForExistence(timeout: 5) {
            picker.tap()
        } else {
            app.buttons["measurementForm.parameter"].firstMatch.tap()
        }
        let optionElement = app.buttons[option].firstMatch
        XCTAssertTrue(optionElement.waitForExistence(timeout: 5), "parameter option must be available offline")
        optionElement.tap()
    }

    /// Taps `field` and types `text`, replacing any existing content.
    /// This Xcode toolchain exposes only `typeText` on XCUIElement (no
    /// `enterText`/`inputText`), so we select all + delete first.
    private func typeInto(_ field: XCUIElement, _ text: String) {
        field.tap()
        field.typeKey("a", modifierFlags: .command)   // select all
        field.typeKey(.delete, modifierFlags: [])  // delete selection
        field.typeText(text)
    }

}
