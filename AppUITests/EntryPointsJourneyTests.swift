import XCTest

/// The ways into the app that belong to the system: Safari, the Share Extension, the Shortcuts app, the Home Screen icon's
/// quick actions and podcast links. What each route then opens is `EntryPointsViewTests`'.
@MainActor final class EntryPointsJourneyTests: XCTestCase {
    private var app = XCUIApplication()
    private let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
    private let run = UUID().uuidString

    override func setUp() { continueAfterFailure = false }

    private func launch() { app.launch(library: UUID().uuidString) }

    private func path(_ tag: String) -> String { "/preview.xml?run=\(run)-\(tag)" }

    /// Opens a link as another app would: through the system, which may first ask "Open in “NotTennaPod”?".
    private func openFromSystem(_ link: String) {
        XCUIDevice.shared.system.open(URL(string: link)!)
        let open = springboard.buttons["Open"]
        if open.waitForExistence(timeout: 5) { open.tap() }
    }

    private func waitForPreview(file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(app.buttons["subscribeFeed"].waitForExistence(timeout: 20), app.debugDescription, file: file, line: line)
        XCTAssertTrue(app.otherElements["feedPreviewCard"].exists, file: file, line: line)
        XCTAssertTrue(app.staticTexts["Preview Navigation Lab"].exists
                      || app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Preview Navigation Lab")).count > 0,
                      app.debugDescription, file: file, line: line)
    }

    private func closePreview() {
        app.otherElements["feedPreviewCard"].buttons["toolbarBack"].firstMatch.tapWhenSettled()
        XCTAssertTrue(app.otherElements["feedPreviewCard"].waitForNonExistence(timeout: 5))
    }

    private func screenTitle(_ expected: String, file: StaticString = #filePath, line: UInt = #line) {
        app.staticTexts["screenTitle"].expect(label: expected, timeout: 15, file: file, line: line)
    }

    private func openInSafari(_ link: String) -> XCUIApplication {
        XCUIDevice.shared.system.open(URL(string: link)!)
        let safari = XCUIApplication(bundleIdentifier: "com.apple.mobilesafari")
        XCTAssertTrue(safari.wait(for: .runningForeground, timeout: 15))
        return safari
    }

    /// Safari hands an RSS response to the app that opens feed: links (the counterpart of
    /// Android's http + RSS MIME filter), and Safari's Share → AntennaPod hands the page's address to the
    /// app: a website with one feed link opens that feed's preview.
    func testSafariFeedLinkAndShareExtensionOpenThePreview() {
        launch()
        let safari = openInSafari(fixtureURL("preview") + path("safari"))
        let open = safari.buttons["Open"]
        // Safari loads the link (slowly on a fresh Simulator) and may then ask before handing it over: wait for the
        // question or the app's preview, whichever comes (the app's state can still read foreground under Safari).
        let preview = app.buttons["subscribeFeed"]
        let handed = NSPredicate { _, _ in MainActor.assumeIsolated { open.exists || preview.exists } }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: handed, object: nil)], timeout: 40), .completed,
                       safari.debugDescription)
        if open.exists {
            XCTAssertTrue(safari.textViews["Open this page in “NotTennaPod”?"].exists, safari.debugDescription)
            open.tap()
        }
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 15))
        waitForPreview()
        closePreview()

        _ = openInSafari(fixtureURL("discovery") + "/pages/website-one-link.html?run=" + run)
        let menu = safari.buttons["MoreMenuButton"]
        XCTAssertTrue(menu.waitUntilExists(timeout: 15), safari.debugDescription); menu.tapWhenSettled()
        let share = safari.buttons["ShareButton"]
        XCTAssertTrue(share.waitUntilExists(timeout: 5), safari.debugDescription); share.tapWhenSettled()
        let target = safari.cells.matching(identifier: "shareCell").matching(NSPredicate(format: "label == %@", "NotTennaPod")).firstMatch
        XCTAssertTrue(target.waitUntilExists(timeout: 10), safari.debugDescription); target.tapWhenSettled()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 15))
        XCTAssertTrue(app.buttons["subscribeFeed"].waitForExistence(timeout: 20), app.debugDescription)
        let onlyFeed = NSPredicate(format: "label CONTAINS %@", "Only Feed")
        XCTAssertTrue(app.buttons.matching(onlyFeed).count > 0 || app.staticTexts.matching(onlyFeed).count > 0, app.debugDescription)
        closePreview()
    }

    /// Opens the Shortcuts app on AntennaPod's App Shortcuts (Library → Apps → AntennaPod).
    private func appShortcuts() -> XCUIApplication {
        let shortcuts = XCUIApplication(bundleIdentifier: "com.apple.shortcuts")
        shortcuts.activate()
        // A fresh device first shows "What's New in Shortcuts" and the All Shortcuts list.
        let proceed = shortcuts.buttons["Continue"]
        if proceed.waitForExistence(timeout: 10) { proceed.tap() }
        let entry = shortcuts.buttons["NotTennaPod"]
        if !entry.waitUntilExists(timeout: 5) {
            let library = shortcuts.buttons["BackButton"]
            if library.waitForExistence(timeout: 5) { library.tap() }
        }
        XCTAssertTrue(entry.waitForExistence(timeout: 10), shortcuts.debugDescription); entry.tap()
        return shortcuts
    }

    /// Android's App Actions as App Shortcuts: the five pages of the entity set, in its order and with
    /// its labels, and Search; running "Playback history" from the Shortcuts app opens that page.
    func testAppShortcutsRunFromTheShortcutsApp() {
        launch()
        app.buttons["navigationMore"].tapWhenSettled()
        let settings = app.otherElements["morePopup"].buttons["Settings"]
        XCTAssertTrue(settings.waitUntilExists(timeout: 5)); settings.tapWhenSettled()
        screenTitle("Settings")
        let shortcuts = appShortcuts()
        let pages = ["Queue", "Episodes", "Downloads", "Subscriptions", "Playback history"]
        let tiles = pages.map { shortcuts.staticTexts[$0] }
        XCTAssertTrue(tiles[0].waitForExistence(timeout: 10), shortcuts.debugDescription)
        XCTAssertTrue(shortcuts.staticTexts["Search"].exists, shortcuts.debugDescription)
        for (earlier, later) in zip(tiles, tiles.dropFirst()) {
            XCTAssertTrue(later.exists, shortcuts.debugDescription)
            // Reading order: left to right, then the next row.
            XCTAssertTrue(earlier.frame.minY < later.frame.minY - 20 || (abs(earlier.frame.minY - later.frame.minY) < 20 && earlier.frame.minX < later.frame.minX))
        }
        // The tile is the icon button above its label.
        let tile = shortcuts.buttons.matching(identifier: "list.bullet").element(boundBy: 4)
        XCTAssertTrue(tile.exists && abs(tile.frame.midX - tiles[4].frame.midX) < 20, shortcuts.debugDescription)
        tile.tap()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 15), shortcuts.debugDescription)
        screenTitle("Playback history") // Settings closed; the page replaced it
        XCTAssertFalse(app.buttons["toolbarBack"].exists)
    }

    /// A quick action on the Home Screen icon starts the closed app on its page, and a podcast link opens the preview over
    /// the page that is open. (The icon is held with the app closed: held while it runs, XCTest waits 60 s for
    /// Springboard.)
    func testAQuickActionAndAPodcastLinkOpenTheApp() {
        launch()
        app.terminate()
        XCUIDevice.shared.press(.home)
        let icon = springboard.icons["NotTennaPod"]
        XCTAssertTrue(icon.waitForExistence(timeout: 10), springboard.debugDescription)
        for _ in 0..<6 where !icon.isHittable { springboard.swipeLeft() }
        icon.press(forDuration: 1.5)
        for item in ["Queue", "Subscriptions", "Refresh"] {
            XCTAssertTrue(springboard.buttons[item].waitUntilExists(timeout: 5), springboard.debugDescription)
        }
        springboard.buttons["Episodes"].tapWhenSettled()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 20))
        screenTitle("Episodes")
        XCUIDevice.shared.press(.home)
        openFromSystem("antennapod-subscribe://127.0.0.1:\(fixturePort("preview"))" + path("link"))
        waitForPreview()
        closePreview()
        screenTitle("Episodes")
    }

    /// A website's address instead of a podcast's: with several podcasts it asks which one, and with none it says so and
    /// the address can be corrected.
    func testAWebsitesAddressFindsItsPodcasts() {
        app.launch(library: UUID().uuidString)
        let pages = fixtureURL("discovery") + "/pages/"
        func add(_ address: String) {
            app.open("Add podcast"); app.tap("addRSS"); app.fill("rssAddress", address); app.tap("Confirm")
        }
        add(pages + "website-many-links.html")
        XCTAssertTrue(app.otherElements["feedChooser"].waitUntilExists(timeout: 15), app.debugDescription)
        app.tap("feedChooserRow-2")
        XCTAssertTrue(app.buttons["subscribeFeed"].waitUntilExists(timeout: 15), app.debugDescription)
        app.otherElements["feedPreviewCard"].buttons["toolbarBack"].firstMatch.tapWhenSettled()
        XCTAssertTrue(app.otherElements["feedPreviewCard"].waitUntilGone(timeout: 5))

        add(pages + "website-no-links.html")
        app.tap("feedErrorEditURL")
        // The caret is after the address; a tap would move it.
        let edit = app.textFields["editFeedURLField"], wrong = "no-links.html"
        XCTAssertTrue(edit.waitUntilExists(timeout: 5))
        edit.typeTextSettled(String(repeating: XCUIKeyboardKey.delete.rawValue, count: wrong.count) + "one-link.html")
        app.tap("feedErrorEditConfirm")
        XCTAssertTrue(app.buttons["subscribeFeed"].waitUntilExists(timeout: 15), app.debugDescription)
    }
}
