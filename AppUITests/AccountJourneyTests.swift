import XCTest

/// Logins that must outlive the app: a podcast's, the proxy's, and an account granted in the browser. Every server is a
/// local fixture that counts what it was asked.
@MainActor final class AccountJourneyTests: XCTestCase {
    private let app = XCUIApplication()
    private let library = UUID().uuidString

    override func setUp() { continueAfterFailure = false }

    private func answer(_ address: String) async throws -> [String: Any] {
        let (data, _) = try await URLSession.shared.data(from: XCTUnwrap(URL(string: address)))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    /// A private podcast asks for its login; it is refreshed and an episode never fetched before streams with the saved
    /// login after a relaunch, asking nothing.
    func testAPrivatePodcastsLoginIsUsedAfterARelaunch() async throws {
        let path = "/private.xml?run=\(library)"
        func authorized(_ path: String, atLeast count: Int) async throws {
            let deadline = Date().addingTimeInterval(20)
            var seen = -1
            while seen < count, Date() < deadline {
                let entry = try await answer(fixtureURL("authenticated") + "/counts")[path] as? [String: Int]
                seen = entry?["authorized"] ?? 0
                if seen < count { try await Task.sleep(for: .milliseconds(200)) }
            }
            XCTAssertGreaterThanOrEqual(seen, count, path)
        }
        app.launch(library: library)
        for control in ["navigationMore", "Add podcast", "addRSS"] { app.tap(control) }
        app.fill("rssAddress", fixtureURL("authenticated") + path)
        app.tap("Confirm")
        app.fill("feedUsername", "listener"); app.fill("feedPassword", "podcast", secure: true)
        app.tap("feedAuthenticationConfirm"); app.dismissSavePasswordPrompt()
        app.tap("subscribeFeed")
        if !app.buttons["subscribeFeed"].waitUntilGone(timeout: 3) { app.tap("subscribeFeed") } // the closing password sheet can take a tap
        XCTAssertTrue(app.buttons["feedInformation"].waitUntilExists(timeout: 15), app.debugDescription)
        try await authorized(path, atLeast: 2)

        app.terminate(); app.launch(library: library)
        app.open("Subscriptions"); app.tap("subscriptionFeed-1")
        app.tap("feedListMore"); app.tap("refreshFeed")
        try await authorized(path, atLeast: 3)
        app.episode("Private episode 12").tapWhenSettled()
        app.tap("episodePrimaryAction")
        app.buttons["episodePrimaryAction"].expect(label: "Pause")
        try await authorized("/30sec.mp3?episode=12", atLeast: 1)
        XCTAssertFalse(app.textFields["feedUsername"].exists)
    }

    /// The proxy is tested before it is saved; after a relaunch the feed and the download (hosts that resolve nowhere else)
    /// go through it with its login.
    func testTheSavedProxyCarriesFeedsAndDownloadsAfterARelaunch() {
        app.launch(library: library)
        app.openSettings("prefScreenDownloads", "prefProxy", "proxyType", "proxyType-HTTP")
        app.fill("proxyHost", "localhost"); app.fill("proxyPort", String(fixturePort("proxy")))
        app.fill("proxyUsername", "fixture-user"); app.fill("proxyPassword", "fixture-secret\n", secure: true)
        app.tap("proxyConfirm")
        app.buttons["proxyConfirm"].expect(label: "OK", timeout: 40)
        XCTAssertEqual(app.staticTexts["proxyStatus"].label, "Test successful")
        app.tap("proxyConfirm")

        app.terminate(); app.launch(library: library)
        app.subscribe(to: "http://proxy-feed.invalid/feed.xml?session=\(library)")
        let action = app.action("Proxy downloaded episode")
        if !action.isHittable { app.scrollViews["libraryContent"].swipeUp() }
        action.tapWhenSettled()
        action.expect(label: "Play", timeout: 60)
    }

    /// Nextcloud: access is granted in Safari, the first synchronization brings the podcast and its position, and after a
    /// relaunch the saved account sends a played mark. Logout forgets it.
    func testANextcloudAccountGrantedInTheBrowserSynchronizesAfterARelaunch() async throws {
        let account = library.lowercased(), status = app.staticTexts["synchronizationStatus"]
        func inspect() async throws -> [String: Any] { try await answer(fixtureURL("nextcloud") + "/inspect/" + account) }
        func expectSuccess() { XCTAssertTrue(status.waitUntil("label BEGINSWITH %@", "Successful (", timeout: 60), status.label) }
        app.launch(library: library)
        app.openSettings("prefScreenSynchronization", "preference_synchronization_description", "syncProvider-nextcloud")
        app.fill("nextcloudHost", fixtureURL("nextcloud") + "/cloud/" + account)
        app.tap("nextcloudProceed")
        let safari = XCUIApplication(bundleIdentifier: "com.apple.mobilesafari")
        XCTAssertTrue(safari.wait(for: .runningForeground, timeout: 20))
        let grant = safari.buttons["Grant access"]
        XCTAssertTrue(grant.waitUntil("hittable == true", timeout: 20), safari.debugDescription); grant.tapWhenSettled()
        XCTAssertTrue(safari.staticTexts["Access granted"].waitUntilExists(timeout: 10))
        app.activate()
        expectSuccess()
        app.tap("toolbarBack"); app.tap("toolbarBack")
        app.open("Subscriptions")
        let feed = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'subscriptionFeed-' AND label CONTAINS %@", "Nextcloud sync fixture")).firstMatch
        XCTAssertTrue(feed.waitUntilExists(timeout: 30)); feed.tapWhenSettled()
        let episode = app.episode("Synced fixture episode")
        episode.expect(value: "00:00:12")
        episode.press(forDuration: 0.7); app.tap("markPlayed")
        episode.expect(value: "Played")

        app.terminate(); app.launch(library: library)
        app.openSettings("prefScreenSynchronization")
        app.buttons["pref_synchronization_logout"].expect(value: account)
        app.tap("pref_synchronization_sync")
        let deadline = Date().addingTimeInterval(60)
        var sent = false
        while !sent, Date() < deadline {
            let uploads = try await inspect()["episode_uploads"] as? [[String: Any]] ?? []
            sent = uploads.flatMap { $0["actions"] as? [[String: Any]] ?? [] }
                .contains { $0["action"] as? String == "play" && $0["position"] as? Int == 60 && $0["guid"] as? String == "sync-episode" }
            if !sent { try await Task.sleep(for: .milliseconds(200)) }
        }
        XCTAssertTrue(sent, "the played mark reached the account")
        expectSuccess()
        app.tap("pref_synchronization_logout")
        XCTAssertTrue(app.buttons["pref_synchronization_sync"].waitUntil("enabled == false", timeout: 10))
    }

    /// A gpodder.net account's password: with a wrong one a synchronization fails and says so, with the right one it works
    /// again. Logging out ends the account, also after a relaunch.
    func testAGpodderAccountsPasswordIsChangedAndItLogsOut() {
        let account = "password_" + library.lowercased()
        app.launch(library: library)
        app.openSettings("prefScreenSynchronization", "preference_synchronization_description", "syncProvider-gpodder")
        app.fill("gpodderHost", fixtureURL("synchronization")); app.tap("gpodderProceed")
        app.fill("gpodderUsername", account); app.fill("gpodderPassword", "fixture-password", secure: true)
        app.tap("gpodderLogin"); app.tap("gpodderDevice-fixture-device"); app.tap("gpodderSyncNow")
        let status = app.staticTexts["synchronizationStatus"], sync = app.buttons["pref_synchronization_sync"]
        XCTAssertTrue(status.waitUntil("label BEGINSWITH %@", "Successful (", timeout: 40))
        for (password, outcome) in [("wrong", "Failed ("), ("fixture-password", "Successful (")] {
            app.tap("pref_gpodnet_setlogin_information")
            app.fill("feedPassword", password, secure: true); app.tap("syncPasswordConfirm")
            app.dismissSavePasswordPrompt(timeout: 2)
            app.tap("pref_synchronization_sync")
            XCTAssertTrue(status.waitUntil("label BEGINSWITH %@", outcome, timeout: 40), "\(password): \(status.label)")
        }
        app.tap("pref_synchronization_logout")
        XCTAssertTrue(app.buttons["pref_gpodnet_setlogin_information"].waitUntilGone(timeout: 10))
        app.terminate(); app.launch(library: library); app.openSettings("prefScreenSynchronization")
        XCTAssertTrue(sync.waitUntilExists(timeout: 10)); XCTAssertFalse(sync.isEnabled)
    }
}
