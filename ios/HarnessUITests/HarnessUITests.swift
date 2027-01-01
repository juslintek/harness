import XCTest

final class HarnessUITests: XCTestCase {
    @MainActor
    func testAppLaunches() throws {
        let app = XCUIApplication()
        app.launchEnvironment["HARNESS_RESET_STATE"] = "1"
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 5.0))
        let connect = app.buttons["Connect"].firstMatch
        XCTAssertTrue(connect.waitForExistence(timeout: 5))
        connect.tap()
        app.buttons["Open Connect & Pair"].firstMatch.tap()
        XCTAssertTrue(app.textFields["pair.origin"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["pair.scanQR"].exists)
    }
}
