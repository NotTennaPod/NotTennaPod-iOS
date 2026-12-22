import CryptoKit
import XCTest

/// Work that goes on when the person leaves the app: a download that finishes with the app closed, and a change that
/// reaches the synchronization account.
@MainActor final class BackgroundWorkJourneyTests: XCTestCase {
    private let app = XCUIApplication()
    private let library = UUID().uuidString

    override func setUp() { continueAfterFailure = false }

    /// Android: the download is a WorkManager job that keeps running after the app is left or its process ends, and
    /// resumes with Range after a stop. iOS: the background download session.
    func testADownloadFinishesWithTheAppClosed() async throws {
        let episodes = try await EpisodeServer.start()
        defer { episodes.stop() }
        app.launch(library: library)
        app.subscribe(to: episodes.feed)
        let action = app.action("Background episode")
        XCTAssertEqual(action.label, "Download"); action.tapWhenSettled()
        // The transfer is running: the server has sent part of the file and holds the rest.
        XCTAssertTrue(Settling.poll(timeout: 120) { episodes.count("/episode.mp3") > 0 })
        action.expect(label: "Cancel download")
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 10) || app.state == .runningBackgroundSuspended)
        app.terminate()
        // The transfer goes on without the app: its connection is still open, and the server finishes the file on it.
        try await episodes.server.appendResponseBody(EpisodeServer.media.suffix(from: EpisodeServer.sent), toLatestRequestFor: "/episode.mp3", isFinal: true)
        // The system then launches the app in the background to hand the file over. That launch has no test
        // arguments, so it opens another library: end it before opening the app as the person does.
        _ = app.wait(for: .runningBackground, timeout: 10)
        app.terminate()
        app.launch(library: library)
        app.open("Subscriptions")
        app.buttons.matching(NSPredicate(format: "label == %@", "Background podcast")).firstMatch.tapWhenSettled(timeout: 10)
        // The system schedules the hand-over; a busy Simulator can delay it.
        app.action("Background episode").expect(label: "Play", timeout: 180)
        XCTAssertEqual(episodes.count("/episode.mp3"), 1, "it finished without the app, not again after it opened")
        let folder = try XCTUnwrap(SavedLibrary.file(library)).deletingLastPathComponent().appendingPathComponent("media")
        let file = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .first { $0.pathExtension == "media" }, "saved episode file")
        XCTAssertEqual(SHA256.hash(data: try Data(contentsOf: file)), SHA256.hash(data: EpisodeServer.media), "the exact file")
    }

    /// Android: a queued change is sent about 20 s later by WorkManager even if the app was left. iOS: leaving the app
    /// starts the pending pass at once within the granted background time.
    func testAChangeReachesTheSynchronizationAccountAfterLeavingTheApp() async throws {
        let account = "background_" + library.lowercased()
        app.launch(library: library)
        app.openSettings("prefScreenSynchronization", "preference_synchronization_description", "syncProvider-gpodder")
        app.fill("gpodderHost", fixtureURL("synchronization")); app.tap("gpodderProceed")
        app.fill("gpodderUsername", account); app.fill("gpodderPassword", "fixture-password", secure: true)
        app.tap("gpodderLogin"); app.tap("gpodderDevice-fixture-device"); app.tap("gpodderSyncNow")
        XCTAssertTrue(app.staticTexts["synchronizationStatus"].waitUntil("label BEGINSWITH %@", "Successful (", timeout: 40))
        app.tap("toolbarBack"); app.tap("toolbarBack")
        app.open("Subscriptions")
        app.buttons.matching(NSPredicate(format: "label == %@", "Synced fixture podcast")).firstMatch.tapWhenSettled(timeout: 20)
        let episode = app.episode("Synced fixture episode")
        XCTAssertTrue(episode.waitUntilExists(timeout: 10))
        episode.press(forDuration: 0.7)
        // Sent because the app is left, not by the 20 s delay that runs from the change.
        let deadline = Date().addingTimeInterval(18)
        app.tap("markPlayed")
        episode.expect(value: "Played")
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 10) || app.state == .runningBackgroundSuspended)
        var sent = false
        while !sent, Date() < deadline {
            let (data, _) = try await URLSession.shared.data(from: URL(string: fixtureURL("synchronization") + "/inspect/" + account)!)
            let report = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            sent = (report["episode_uploads"] as? [[String: Any]] ?? []).flatMap { $0["actions"] as? [[String: Any]] ?? [] }
                .contains { $0["action"] as? String == "play" && $0["guid"] as? String == "sync-episode" }
            if !sent { try await Task.sleep(for: .milliseconds(250)) }
        }
        XCTAssertTrue(sent, "the change reached the account while the app was in the background")
    }

    private let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")

    private func notification(_ text: String) -> XCUIElement {
        springboard.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@ AND identifier == %@", text, "NotificationShortLookView")).firstMatch
    }

    /// Opens the app's notification that reads `text` from Notification Center.
    private func openFromNotificationCenter(_ text: String) {
        springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.005))
            .press(forDuration: 0.1, thenDragTo: springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.7)))
        let wanted = notification(text), pile = notification("Grouped")
        // iOS collapses an app's notifications into a pile; a tap opens it, once Notification Center is still.
        _ = Settling.poll(timeout: 30) { wanted.exists || pile.exists }
        for _ in 0..<3 where !wanted.exists && pile.exists {
            _ = Settling.wait(timeout: 5, stable: 1) { pile.exists ? pile.frame : .zero }
            pile.tap(); _ = wanted.waitUntilExists(timeout: 3)
        }
        XCTAssertTrue(wanted.waitUntilExists(timeout: 10), "\(text)\n\(springboard.debugDescription)")
        // Swiped to the right, one opens; XCTest's tap on it does nothing there (iOS 27.1).
        XCTAssertTrue(Settling.wait(timeout: 5, stable: 1) { wanted.exists ? wanted.frame : .zero }.settled)
        wanted.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.5))
            .press(forDuration: 0.05, thenDragTo: wanted.coordinate(withNormalizedOffset: CGVector(dx: 1.2, dy: 0.5)))
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10), springboard.debugDescription)
    }

    /// Turning on a podcast's notifications asks iOS for the permission. A new episode's notification then opens the
    /// podcast, and the notification of a download that failed while the app was away opens the Download log.
    func testNotificationsOpenThePodcastAndTheDownloadLog() async throws {
        let episodes = try await EpisodeServer.start()
        defer { episodes.stop() }
        app.launch(library: library)
        app.subscribe(to: episodes.feed)
        app.tap("feedSettings"); app.tap("feedNotification")
        // Asked once per installation: an earlier run on this Simulator may have allowed it.
        let allow = springboard.alerts.buttons["Allow"]
        if allow.waitUntilExists(timeout: 5) { allow.tapWhenSettled() }
        // The switch is kept; and a refresh right after subscribing would only ask to wait.
        app.terminate(); app.launch(library: library)
        app.open("Subscriptions")
        app.buttons.matching(NSPredicate(format: "label == %@", "Background podcast")).firstMatch.tapWhenSettled()
        episodes.publish()
        app.tap("feedListMore"); app.tap("refreshFeed")
        XCTAssertTrue(app.episode("New episode").waitUntilExists(timeout: 30))
        app.open("Queue")
        XCUIDevice.shared.press(.home)
        openFromNotificationCenter("Background podcast has a new episode")
        XCTAssertTrue(app.buttons["feedInformation"].waitUntilExists(timeout: 10), app.debugDescription)
        XCTAssertEqual(app.descendants(matching: .any)["feedTitle"].label, "Background podcast")

        app.action("Failing episode").tapWhenSettled()
        XCTAssertTrue(Settling.poll(timeout: 60) { episodes.count("/failing.mp3") > 0 })
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 10) || app.state == .runningBackgroundSuspended)
        try episodes.server.respond(toPath: "/failing.mp3", with: .init(status: 404, headers: ["Content-Type": "text/plain"], body: Data("gone".utf8)))
        let banner = notification("Episode download failed")
        XCTAssertTrue(banner.waitUntilExists(timeout: 30), springboard.debugDescription)
        banner.tap()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10), springboard.debugDescription)
        XCTAssertTrue(app.otherElements["downloadLogSheet"].waitUntilExists(timeout: 10), app.debugDescription)
        XCTAssertTrue(app.otherElements["downloadLogSheet"].descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "Failing episode")).firstMatch.waitUntilExists(timeout: 10))
    }
}
