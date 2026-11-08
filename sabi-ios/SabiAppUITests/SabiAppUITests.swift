import XCTest

/// Placeholder UI suite — replaced by the per-story UI test tasks (T021, T036 ff.).
final class SabiAppUITests: XCTestCase {
    var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launch()
    }

    func testAppLaunches() throws {
        // XCUIApplication exposes `state` (not `isRunning`): wait for the app
        // to reach running-foreground after launch.
        let reachedRunning = app.wait(for: .runningForeground, timeout: 10)
        XCTAssertTrue(reachedRunning, "app did not reach running state after launch")
    }
}
