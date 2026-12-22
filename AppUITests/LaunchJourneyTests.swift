import XCTest

/// Starting the app: the first launch, the drawer's own gestures, and coming back after iOS ended the app.
@MainActor final class LaunchJourneyTests: XCTestCase {
    private let app = XCUIApplication()
    private let library = UUID().uuidString

    override func setUp() { continueAfterFailure = false }

    /// The first launch says once that NotTennaPod is not AntennaPod, over the empty Home with Android's navigation.
    func testFirstLaunchShowsTheStatementOnceAndTheNavigation() {
        app.launch(library: library, ["-test-first-launch-notice"])
        let heading = app.staticTexts["sourceMessageTitle"]
        XCTAssertTrue(heading.waitUntilExists(timeout: 10), app.debugDescription)
        XCTAssertEqual(heading.label, "NotTennaPod is not AntennaPod")
        app.tap("sourceMessageOK")
        XCTAssertTrue(app.staticTexts["welcomeTitle"].waitUntilExists(timeout: 10))
        for label in ["Home", "Queue", "Inbox", "Subscriptions", "More"] { XCTAssertTrue(app.buttons[label].exists, label) }
        app.terminate()
        app.launch(library: library, ["-test-first-launch-notice"])
        XCTAssertFalse(heading.waitUntilExists(timeout: 2), "shown only once")
        XCTAssertEqual(app.alerts.count, 0, "no rating or other prompt on launch")
    }

    /// Without the bottom bar the drawer opens from its button and from the screen's edge, closes beside it, and the
    /// choice outlives a relaunch.
    func testTheDrawerOpensFromItsButtonAndTheEdgeAndIsKept() {
        app.launch(library: library)
        app.openSettings("prefScreenInterface", "prefBottomNavigation", "sourceMessageOK")
        app.tap("toolbarBack"); app.tap("toolbarBack")
        app.tap("openDrawer")
        let queue = app.buttons["drawer-QueueFragment"], scrim = app.otherElements["drawerScrim"]
        XCTAssertTrue(queue.waitUntilExists(timeout: 5))
        scrim.coordinate(withNormalizedOffset: CGVector(dx: 0.97, dy: 0.5)).tap()
        XCTAssertTrue(scrim.waitUntilGone(timeout: 5), "a tap beside the drawer closes it")

        app.terminate()
        app.launchArguments = ["-test-library-id", library, "-test-muted-playback"]; app.launch()
        XCTAssertTrue(app.buttons["openDrawer"].waitUntilExists(timeout: 20))
        XCTAssertFalse(app.buttons["navigationMore"].exists)
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.01, dy: 0.5))
            .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.5)))
        XCTAssertTrue(queue.waitUntilExists(timeout: 5), "a swipe from the edge opens it")
        app.tap("drawer-QueueFragment")
        XCTAssertTrue(app.staticTexts["No queued episodes"].waitUntilExists(timeout: 5))
        app.tap("openDrawer"); app.tap("drawerSettings")
        XCTAssertTrue(app.buttons["prefScreenInterface"].waitUntilExists(timeout: 5))
    }

    /// iOS ends the app in the background (as when it reclaims memory): opening it again shows the player expanded and
    /// paused over the episode the person was on, over its podcast.
    func testReopensWhereItWasAfterIOSEndsTheApp() throws {
        app.launch(library: library)
        app.subscribe(to: fixtureURL("listening") + "/episode-header.xml")
        app.tap("episode-1")
        let primary = app.buttons["episodePrimaryAction"]
        app.tap("episodePrimaryAction"); primary.expect(label: "Pause")
        app.tap("episodePrimaryAction"); primary.expect(label: "Stream")
        app.tap("miniPlayerOpen")
        let collapse = app.buttons["playerCollapse"]
        XCTAssertTrue(collapse.waitUntil("hittable == true", timeout: 5))

        // iOS saves the window's place soon after the app is left, in a folder for each window; ended before that, it has none.
        let windows = try XCTUnwrap(SavedLibrary.file(library)).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Saved Application State/org.nottennapod.app.savedState")
        let left = Date()
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(Settling.poll(timeout: 60) {
            ((try? FileManager.default.subpathsOfDirectory(atPath: windows.path)) ?? []).contains { path in
                let saved = try? FileManager.default.attributesOfItem(atPath: windows.appendingPathComponent(path).path)[.modificationDate] as? Date
                return path.hasSuffix("/data.data") && (saved ?? .distantPast) >= left
            }
        }, "iOS saved the window's place")
        app.terminate(); app.launch()

        XCTAssertTrue(collapse.waitUntil("hittable == true", timeout: 20), app.debugDescription)
        XCTAssertEqual(app.buttons["playerPlay"].label, "Play")
        app.tap("playerCollapse")
        primary.expect(label: "Stream")
        app.tap("toolbarBack")
        XCTAssertTrue(app.buttons["episode-1"].waitUntilExists(timeout: 10), app.debugDescription)
        XCTAssertTrue(app.buttons["feedInformation"].exists, "the podcast's page")
    }

    /// A Home section is hidden, the page chosen in Settings opens first, and an unsubscribed podcast is gone, also after a
    /// relaunch.
    func testHomeTheDefaultPageAndAnUnsubscribedPodcastAreKept() {
        app.launch(library: library)
        app.subscribe(to: fixtureURL("listening") + "/feed.xml")
        app.open("Home")
        app.tap("homeMore"); app.tap("homeConfigure")
        let inbox = app.otherElements["homeConfigure-InboxSection"], hidden = app.staticTexts["homeConfigureHidden"]
        XCTAssertTrue(inbox.waitUntilExists(timeout: 10), app.debugDescription)
        inbox.coordinate(withNormalizedOffset: CGVector(dx: 0.08, dy: 0.5)).press(forDuration: 0.3,
            thenDragTo: hidden.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 1.6)))
        XCTAssertEqual(inbox.value as? String, "Hidden", app.debugDescription)
        app.tap("homeConfigureOK")
        XCTAssertTrue(app.staticTexts["homeSectionTitle-InboxSection"].waitUntilGone(timeout: 5))
        app.openSettings("prefScreenInterface", "prefDefaultPage", "defaultPage-SubscriptionFragment")
        app.terminate(); app.launch(library: library)
        let podcast = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'subscriptionFeed-' AND label CONTAINS %@", "Parity Listening Lab")).firstMatch
        XCTAssertTrue(podcast.waitUntilExists(timeout: 20), "the app opens on Subscriptions\n" + app.debugDescription)
        podcast.tapWhenSettled()
        app.tap("feedListMore"); app.tap("removeArchiveFeed"); app.tap("removeFeedNext"); app.tap("removeFeedCancel")
        XCTAssertTrue(app.buttons["feedInformation"].waitUntilExists(timeout: 5), "Cancel keeps it")
        app.tap("feedListMore"); app.tap("removeArchiveFeed"); app.tap("removeFeedNext"); app.tap("removeFeedConfirm")
        XCTAssertTrue(app.buttons["feedInformation"].waitUntilGone(timeout: 10))
        app.terminate(); app.launch(library: library)
        app.open("Subscriptions")
        XCTAssertTrue(app.buttons["subscriptionsAdd"].waitUntilExists(timeout: 10))
        XCTAssertFalse(podcast.exists)
        app.open("Home")
        app.subscribe(to: fixtureURL("listening") + "/feed.xml")
        app.open("Home")
        XCTAssertTrue(app.staticTexts["homeSectionTitle-SubscriptionsSection"].waitUntilExists(timeout: 10), app.debugDescription)
        XCTAssertFalse(app.staticTexts["homeSectionTitle-InboxSection"].exists, "hidden before")
    }
}
