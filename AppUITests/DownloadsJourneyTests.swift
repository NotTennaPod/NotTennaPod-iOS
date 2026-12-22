import XCTest

/// Which episodes are downloaded and which are gone, from a podcast's settings to the Downloads page and a relaunch.
@MainActor final class DownloadsJourneyTests: XCTestCase {
    private let app = XCUIApplication()
    private let library = UUID().uuidString

    override func setUp() { continueAfterFailure = false }

    private func savedMedia() -> Int {
        guard let folder = SavedLibrary.file(library)?.deletingLastPathComponent().appendingPathComponent("media") else { return 0 }
        return ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).count { $0.hasSuffix(".media") }
    }

    /// Automatic download, set for one podcast with an episode filter and kept over a relaunch, downloads and queues what a
    /// refresh brings except the filtered episode. Several downloads are selected and deleted at once, one by its button;
    /// their files go, and a relaunch shows only what was kept.
    func testAPodcastsSettingsDecideWhatIsDownloadedAndDeletionsStay() async throws {
        let feed = fixtureURL("playback-end")
        app.launch(library: library)
        app.subscribe(to: feed + "/feed.xml?run=\(library)")
        app.tap("feedSettings")
        app.tap("feedSettingsAutoDownload"); app.tap("feedAutoDownload-2")
        app.tap("feedSettingsDownloadFilter")
        let term = app.textFields["downloadFilterTerm"]
        XCTAssertTrue(term.waitUntilExists(timeout: 10))
        term.tapWhenSettled(); term.typeTextSettled("Episode B")
        app.tap("downloadFilterAdd"); app.tap("downloadFilterExclude"); app.tap("downloadFilterConfirm")

        app.terminate(); app.launch(library: library)
        app.open("Subscriptions")
        app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Episode End Lab")).firstMatch.tapWhenSettled()
        _ = try await URLSession.shared.data(from: XCTUnwrap(URL(string: feed + "/advance?run=\(library)&stage=1")))
        app.tap("feedListMore"); app.tap("refreshFeed")
        for title in ["Episode A", "Episode C"] { app.action(title).expect(label: "Play", timeout: 60) }
        XCTAssertEqual(app.action("Episode B").label, "Download", "the filter leaves it out")
        app.open("Queue")
        XCTAssertTrue(app.episode("Episode A").waitUntilExists(timeout: 10) && app.episode("Episode C").exists)
        XCTAssertFalse(app.episode("Episode B").exists)

        app.open("Subscriptions")
        app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Episode End Lab")).firstMatch.tapWhenSettled()
        for title in ["Episode B", "Earlier episode"] {
            app.action(title).tapWhenSettled(); app.action(title).expect(label: "Play", timeout: 60)
        }
        app.open("Downloads")
        XCTAssertEqual(savedMedia(), 4)
        XCTAssertTrue(app.episode("Episode A").waitUntilExists(timeout: 10))
        app.episode("Episode A").press(forDuration: 0.7); app.tap("multiSelect")
        app.episode("Episode B").tapWhenSettled()
        app.staticTexts["episodeSelectionCount"].expect(label: "2/4 selected")
        app.tap("episodeBulk-delete")
        XCTAssertTrue(app.episode("Episode A").waitUntilGone(timeout: 10) && app.episode("Episode B").waitUntilGone(timeout: 10))
        XCTAssertEqual(app.action("Earlier episode").label, "Delete")
        app.action("Earlier episode").tapWhenSettled()
        XCTAssertTrue(app.episode("Earlier episode").waitUntilGone(timeout: 10))
        XCTAssertTrue(Settling.poll(timeout: 10) { savedMedia() == 1 }, "the deleted files are gone: \(savedMedia()) left")

        app.terminate(); app.launch(library: library)
        app.open("Downloads")
        XCTAssertTrue(app.episode("Episode C").waitUntilExists(timeout: 10))
        for title in ["Episode A", "Episode B", "Earlier episode"] { XCTAssertFalse(app.episode(title).exists, title) }
    }

    /// A running download is cancelled from its row and stays cancelled after a relaunch. It is no failure: the Download log stays empty.
    func testACancelledDownloadStaysCancelled() async throws {
        let episodes = try await EpisodeServer.start()
        defer { episodes.stop() }
        app.launch(library: library)
        app.subscribe(to: episodes.feed)
        let action = app.action("Background episode")
        action.tapWhenSettled()
        XCTAssertTrue(Settling.poll(timeout: 60) { episodes.count("/episode.mp3") > 0 })
        action.expect(label: "Cancel download"); action.tapWhenSettled()
        action.expect(label: "Download")
        app.terminate(); app.launch(library: library)
        app.open("Subscriptions")
        app.buttons.matching(NSPredicate(format: "label == %@", "Background podcast")).firstMatch.tapWhenSettled()
        action.expect(label: "Download")
        XCTAssertEqual(episodes.count("/episode.mp3"), 1, "not started again")
        XCTAssertEqual(savedMedia(), 0)
        app.open("Downloads"); app.tap("openDownloadLog")
        XCTAssertTrue(app.otherElements["downloadLogEmpty"].waitUntilExists(timeout: 10), app.debugDescription)
    }
}
