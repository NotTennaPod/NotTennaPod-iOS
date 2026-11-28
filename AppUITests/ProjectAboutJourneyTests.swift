import XCTest

/// Journey: a one-time statement on the first launch says NotTennaPod is not AntennaPod, and stays away after a
/// relaunch. About itself (the statement, version, Licenses and Back from them) and the Settings root's composition
/// are checked by SettingsRootViewTests.
@MainActor final class ProjectAboutJourneyTests: XCTestCase {
    private let library = UUID().uuidString
    private var app = XCUIApplication()
    override func setUpWithError() throws {
        continueAfterFailure = false
        app.launchArguments = ["-test-library-id", library, "-test-muted-playback"]
    }

    /// The first launch shows the statement once: it is gone after OK and on the next launch.
    func test04FirstLaunchStatementShowsOnce() {
        app.launchArguments += ["-test-first-launch-notice"]
        app.launch()
        let heading = app.staticTexts["sourceMessageTitle"]
        XCTAssertTrue(heading.waitUntilExists(timeout: 30), app.debugDescription)
        XCTAssertEqual(heading.label, "NotTennaPod is not AntennaPod")
        XCTAssertTrue(app.staticTexts["sourceMessage"].label.contains("Please don't report NotTennaPod problems to the AntennaPod team"))
        app.buttons["sourceMessageOK"].tapWhenSettled()
        XCTAssertTrue(app.buttons["navigationMore"].waitForExistence(timeout: 5))
        XCTAssertFalse(heading.exists)
        app.terminate()
        app.launch()
        XCTAssertTrue(app.buttons["navigationMore"].waitUntilExists(timeout: 30), app.debugDescription)
        XCTAssertFalse(app.staticTexts["sourceMessageTitle"].waitUntilExists(timeout: 3), "shown only once")
        XCTAssertEqual(app.alerts.count, 0, "no rating or other prompt on launch")
    }
}
