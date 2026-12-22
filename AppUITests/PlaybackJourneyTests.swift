import XCTest

/// Listening from the subscription to the relaunch, on real media: seeking and speed, the end of an episode, the app
/// ending while it plays, and video.
@MainActor final class PlaybackJourneyTests: XCTestCase {
    private let app = XCUIApplication()
    private let library = UUID().uuidString

    override func setUp() { continueAfterFailure = false }

    /// Subscribe, download (which queues), play, seek and change the speed; a relaunch keeps the podcast, the queue, the
    /// download, the position and the speed, and playback goes on from there.
    func testADownloadedEpisodeKeepsItsQueuePlacePositionAndSpeed() {
        app.launch(library: library)
        app.subscribe(to: fixtureURL("app-playback") + "/feed.xml?mode=download&run=\(library)")
        let action = app.action("download episode")
        XCTAssertEqual(action.label, "Download"); action.tapWhenSettled()
        action.expect(label: "Play", timeout: 60); action.tapWhenSettled()
        app.buttons["miniPlayerPlay"].expect(label: "Pause")
        app.tap("miniPlayerOpen")
        let play = app.buttons["playerPlay"], seek = app.descendants(matching: .any)["playerSeek"]
        app.tap("playerPlay"); play.expect(label: "Play")
        app.tap("playerSpeed"); app.tap("speedSkipSilence"); app.tap("speedPreset-2")
        app.staticTexts["playerSpeedValue"].expect(label: "1.50")
        seek.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        app.waitPlayerPosition("the paused seek") { $0 == 900 }
        app.tap("playerPlay")
        // Only the advancing clock shows where the audio really resumed.
        app.waitPlayerPosition("plays on from the seek") { $0 > 900 && $0 < 915 }
        app.tap("playerPlay"); play.expect(label: "Play")
        let saved = app.playerSeconds

        app.terminate(); app.launch(library: library)
        app.open("Queue")
        app.action("download episode").expect(label: "Play")
        app.tap("miniPlayerOpen")
        XCTAssertTrue(play.waitUntilExists(timeout: 10))
        XCTAssertEqual(app.playerSeconds, saved)
        XCTAssertEqual(app.staticTexts["playerSpeedValue"].label, "1.50")
        app.tap("playerPlay")
        app.waitPlayerPosition("plays on after the relaunch") { $0 > saved && $0 < saved + 15 }
        // The player follows a finger down and back up.
        let window = app.windows.firstMatch
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4)).press(forDuration: 0,
            thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.85)), withVelocity: .fast, thenHoldForDuration: 0)
        XCTAssertTrue(app.buttons["miniPlayerPlay"].waitUntil("hittable == true", timeout: 5), "a drag down collapses the player")
        app.buttons["miniPlayerOpen"].swipeUp()
        XCTAssertTrue(app.buttons["playerCollapse"].waitUntil("hittable == true", timeout: 5), "a swipe up opens it")
    }

    /// Pull to refresh brings new episodes to the Inbox. One plays to its natural end: it is played, leaves the queue and
    /// the next one plays. The app ends while that plays (as when it is swiped away): it is still selected, paused, at
    /// most one five-second save behind what was heard.
    func testAnEpisodesEndPlaysTheNextAndEndingTheAppKeepsThePosition() throws {
        app.launch(library: library)
        app.subscribe(to: fixtureURL("playback-end") + "/feed.xml?run=\(library)")
        XCTAssertTrue(app.episode("Earlier episode").waitUntilExists(timeout: 20))
        _ = try Data(contentsOf: XCTUnwrap(URL(string: fixtureURL("playback-end") + "/advance?run=\(library)&stage=1")))
        app.open("Inbox")
        XCTAssertTrue(app.staticTexts["inboxEmptyTitle"].waitUntilExists(timeout: 10))
        let list = app.scrollViews["libraryContent"]
        list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2))
            .press(forDuration: 0.05, thenDragTo: list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.95)))
        for title in ["Episode A", "Episode B"] {
            let action = app.action(title)
            XCTAssertEqual(action.label, "Download"); action.tapWhenSettled()
            XCTAssertTrue(app.episode(title).waitUntilGone(timeout: 20), "queued by its download, \(title) leaves the Inbox")
        }
        app.navigation("Inbox").expect(value: "1 new notification")
        app.open("Queue")
        app.action("Episode B").expect(label: "Play", timeout: 60)
        app.action("Episode A").expect(label: "Play", timeout: 60)
        app.action("Episode A").tapWhenSettled()
        let mini = app.buttons["miniPlayerOpen"]
        mini.expect(label: "Episode A. Episode End Lab")
        mini.expect(label: "Episode B. Episode End Lab", timeout: 60)
        XCTAssertTrue(app.episode("Episode A").waitUntilGone(timeout: 10), "finished, it leaves the queue")
        app.tap("miniPlayerOpen")
        app.waitPlayerPosition("past the first save") { $0 >= 8 }
        let heard = app.playerSeconds
        app.terminate()

        app.launch(library: library)
        mini.expect(label: "Episode B. Episode End Lab")
        app.buttons["miniPlayerPlay"].expect(label: "Play")
        app.open("Playback history")
        app.episode("Episode A").expect(value: "Played")
        app.tap("miniPlayerOpen")
        XCTAssertTrue(app.staticTexts["playerPosition"].waitUntilExists(timeout: 5))
        XCTAssertTrue((heard - 6...heard + 2).contains(app.playerSeconds), "heard \(heard) s, restored \(app.playerSeconds) s")
    }

    /// A video plays in its own screen, seeks, turns with the phone, goes on as audio only and is resumed after a
    /// relaunch. The controls stay up (`-test-keep-video-controls`), so a tap never races their hiding.
    func testAVideoSeeksRotatesGoesAudioOnlyAndResumes() {
        app.launch(library: library, ["-test-keep-video-controls"])
        addTeardownBlock { @MainActor in XCUIDevice.shared.orientation = .portrait }
        app.subscribe(to: fixtureURL("playback-video") + "/feed.xml?run=" + library)
        app.tap("episode-1"); app.tap("episodePrimaryAction")
        let video = app.otherElements["videoPlayer"], play = app.buttons["videoPlay"], position = app.staticTexts["videoPosition"]
        XCTAssertTrue(video.waitUntilExists(timeout: 20), app.debugDescription)
        func showControls() {
            if !play.waitUntil("hittable == true", timeout: 1) { video.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7)).tap() }
            XCTAssertTrue(play.waitUntil("hittable == true", timeout: 5), "a tap shows the controls")
        }
        showControls()
        XCTAssertTrue(position.waitUntil("label != %@", "00:00:00", timeout: 20), "the video plays")
        play.tap(); play.expect(label: "Play")
        app.descendants(matching: .any)["videoSeek"].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        position.expect(label: "00:00:48")
        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertTrue(Settling.poll(timeout: 10) { app.frame.width > app.frame.height }, "the video turns with the phone")
        showControls()
        XCTAssertTrue(app.buttons["videoMore"].isHittable && app.buttons["videoBack"].isHittable)
        position.expect(label: "00:00:48")
        XCUIDevice.shared.orientation = .portrait
        XCTAssertTrue(Settling.poll(timeout: 10) { app.frame.width < app.frame.height })
        showControls()
        play.tap(); play.expect(label: "Pause")
        XCTAssertTrue(position.waitUntil("label BEGINSWITH %@ AND label > %@", "00:00:", "00:00:48", timeout: 20), "plays on from the seek")
        play.tap(); play.expect(label: "Play")
        app.tap("videoMore"); app.tap("videoMenu-audioOnly")
        XCTAssertTrue(video.waitUntilGone(timeout: 5))
        app.buttons["miniPlayerPlay"].expect(label: "Play")

        app.terminate(); app.launch(library: library, ["-test-keep-video-controls"])
        app.tap("miniPlayerOpen")
        XCTAssertTrue(video.waitUntilExists(timeout: 20))
        showControls()
        XCTAssertTrue(position.waitUntil("label >= %@ AND label <= %@", "00:00:47", "00:00:59", timeout: 10), position.label)
    }

    /// The player's own buttons: rewind and fast-forward jump by the seconds chosen in Settings, and Skip plays the next
    /// episode. With "Keep skipped episodes" off the skipped one leaves the queue. A relaunch keeps all of it.
    func testThePlayersButtonsFollowTheirSettings() {
        app.launch(library: library)
        app.subscribe(to: fixtureURL("listening") + "/feed.xml")
        for title in ["First episode", "Second episode"] {
            app.action(title).tapWhenSettled(); app.action(title).expect(label: "Play", timeout: 60)
        }
        app.openSettings("prefScreenPlayback")
        let forward = "prefPlaybackFastForwardDeltaLauncher", rewind = "prefPlaybackRewindDeltaLauncher"
        app.tap(forward); app.tap(forward + "-5"); app.tap(rewind); app.tap(rewind + "-15")
        app.tap("prefSmartMarkAsPlayedSecs"); app.tap("prefSmartMarkAsPlayedSecs-0")
        app.tap("prefSkipKeepsEpisode"); app.buttons["prefSkipKeepsEpisode"].expect(value: "Off")
        app.open("Queue")
        app.action("First episode").tapWhenSettled()
        app.buttons["miniPlayerPlay"].expect(label: "Pause"); app.tap("miniPlayerPlay")
        app.tap("miniPlayerOpen")
        app.descendants(matching: .any)["playerSeek"].coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0.5)).tap()
        app.waitPlayerPosition("a seek") { (18...24).contains($0) }
        let start = app.playerSeconds
        XCTAssertEqual(app.staticTexts["playerRewindValue"].label, "15"); XCTAssertEqual(app.staticTexts["playerForwardValue"].label, "5")
        app.tap("playerRewind"); app.waitPlayerPosition("rewound") { $0 == start - 15 }
        app.tap("playerForward"); app.waitPlayerPosition("forwarded") { $0 == start - 10 }
        app.tap("playerSkip")
        let mini = app.buttons["miniPlayerOpen"]
        app.tap("playerCollapse")
        XCTAssertTrue(mini.waitUntil("label BEGINSWITH %@", "Second episode", timeout: 10), "\(mini.label)")
        XCTAssertTrue(app.episode("First episode").waitUntilGone(timeout: 10), "the skipped episode leaves the queue")

        app.terminate(); app.launch(library: library)
        app.open("Queue")
        XCTAssertTrue(app.episode("Second episode").waitUntilExists(timeout: 10))
        XCTAssertFalse(app.episode("First episode").exists)
        XCTAssertTrue(mini.label.hasPrefix("Second episode"), mini.label)
        app.tap("miniPlayerOpen")
        XCTAssertEqual(app.staticTexts["playerRewindValue"].label, "15"); XCTAssertEqual(app.staticTexts["playerForwardValue"].label, "5")
    }

    /// From the player's menu: a passage of the transcript is played, comments ask before leaving the app, and the podcast
    /// opens. The sleep timer is set and switched off.
    func testThePlayersMenuAndSleepTimer() {
        app.launch(library: library)
        app.subscribe(to: fixtureURL("listening") + "/transcript-feed.xml")
        let action = app.action("Transcript episode")
        action.tapWhenSettled(); action.expect(label: "Play", timeout: 60); action.tapWhenSettled()
        app.buttons["miniPlayerPlay"].expect(label: "Pause"); app.tap("miniPlayerPlay")
        app.tap("miniPlayerOpen")
        app.tap("playerMore"); app.tap("playerOverflow-transcript")
        app.tap("transcriptSegment-2"); app.tap("transcriptClose")
        app.waitPlayerPosition("the passage's time") { $0 >= 10 && $0 < 20 }
        app.tap("playerMore"); app.tap("playerOverflow-comments"); app.tap("playerCommentsCancel")
        app.tap("playerPlay"); app.buttons["playerPlay"].expect(label: "Pause")
        app.tap("playerSleepTimer"); app.tap("sleepTimerSet")
        XCTAssertTrue(app.staticTexts["sleepTimerRemaining"].waitUntilExists(timeout: 5), app.debugDescription)
        app.tap("sleepTimerDisable")
        XCTAssertTrue(app.buttons["sleepTimerSet"].waitUntilExists(timeout: 5))
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3)).tap()
        XCTAssertTrue(app.buttons["sleepTimerSet"].waitUntilGone(timeout: 5))
        app.tap("playerMore"); app.tap("playerOverflow-openPodcast")
        XCTAssertTrue(app.buttons["miniPlayerOpen"].waitUntil("hittable == true", timeout: 5) && app.buttons["feedInformation"].exists)
    }
}
