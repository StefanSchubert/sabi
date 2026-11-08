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
        XCTAssertTrue(app.isRunning)
    }
}
