import Foundation
import Testing
@testable import NotTennaPodCore

/// A realistically large library (500 podcasts, 50,000 episodes) restored from
/// an Android 3.12.1 backup through the real restore stays correct and usable: the lists a person opens,
/// search, a refresh merge and the OPML, HTML and database exports.
///
/// The library is generated deterministically in Android's own schema (`LargeAndroidLibrary`); expected
/// orders and counts come from the generated rows. Budgets are human-scale for this debug host build;
/// the mounted lists' budgets on the Simulator are in `LargeLibraryViewTests`.
struct LargeLibraryScaleTests {
    private func temp() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("GapRobustScale-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }
    /// The processor time `body` takes: what it would keep a person waiting, however busy the Mac is with other tests.
    private func timed<T>(_ body: () async throws -> T) async rethrows -> (T, Duration) {
        let start = clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)
        let value = try await body()
        return (value, .nanoseconds(Int64(clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID) - start)))
    }
    /// One library, as large as a heavy listener's: restored as the Database import does (a validated private copy, then
    /// one install), opened, searched, exported and imported again, changed and refreshed.
    @Test func aLargeLibraryStaysCompleteAndQuick() async throws {
        let directory = try temp(); defer { try? FileManager.default.removeItem(at: directory) }
        let original = directory.appendingPathComponent("Antennapod.db")
        var shape = LargeAndroidLibrary.Shape()
        shape.queue = 30 // What a patch reads of the queue follows its length, which is not the library's size.
        let summary = try LargeAndroidLibrary.write(to: original, shape: shape)
        let store = try FeedLibraryStore(url: directory.appendingPathComponent("library.sqlite"))
        let (_, restore) = try await timed {
            let library = try AndroidDatabaseRestore.read(original, staging: directory.appendingPathComponent("staging"))
            try await store.installRestoredLibrary(library, carrying: try await store.restoreCarryOver())
        }
        #expect(restore < .seconds(20), "restore took \(restore)")
        let (snapshot, load) = try await timed { try await store.snapshot() }
        #expect(load < .seconds(3), "library load took \(load)")
        #expect(snapshot.feeds.count == 500 && snapshot.feeds.reduce(0) { $0 + $1.episodes.count } == 50_000)
        #expect(snapshot.queue.map(\.id) == summary.queue, "queue order kept")

        // The screens open as the app opens them: the screens' library read once, then each list's index over it. Each
        // list's complete content in Android's order, each well under a second of work.
        let (mirror, openTime) = try await timed { LibraryScreenMirror(try await store.screenSnapshot()) }
        #expect(openTime < .seconds(3), "the screens' library took \(openTime)")
        // Each list's time includes its candidates, built anew for every open as `openIndexedList` builds them.
        func open(_ spec: EpisodeListSpec) async -> (EpisodeListIndex, Duration) {
            await timed {
                let candidates = mirror.feeds.flatMap { feed in feed.episodes.map { (feed: feed, episode: $0) } }
                return EpisodeListIndex(spec: spec, candidates: candidates, queued: mirror.queuedIDs)
            }
        }
        let (inbox, inboxTime) = await open(.inbox(.dateNewest))
        #expect(inbox.allIDs == summary.inboxOrder && inbox.count > 900)
        let (history, historyTime) = await open(.history)
        #expect(history.allIDs == summary.historyOrder && history.count > 4_000)
        let (favorites, favoritesTime) = await open(.favorites(.dateNewest))
        #expect(Set(favorites.allIDs) == summary.favorites)
        // Episodes over every podcast, whatever its subscription state.
        let (all, allTime) = await open(.episodes(AllEpisodesFilter(FeedEpisodeFilter(values: ["include_subscribed", "include_archived", "include_not_subscribed"])), .dateNewest))
        #expect(all.count == 50_000 && all.allIDs.first == summary.episodes.max { ($0.pubDate, -$0.id) < ($1.pubDate, -$1.id) }?.id)
        let preferences = SubscriptionDisplayPreferences()
        let (subscriptions, subscriptionsTime) = await timed {
            mirror.subscriptionList(preferences: preferences, state: .subscribed, globalAutoDownload: false,
                                    latest: preferences.order == .mostRecentEpisode ? FeedLatestDates(mirror) : FeedLatestDates())
        }
        #expect(Set(subscriptions.feeds.map(\.id)) == summary.subscribedFeedIDs)
        for (name, time) in [("Inbox", inboxTime), ("History", historyTime), ("Favorites", favoritesTime),
                             ("Episodes", allTime), ("Subscriptions", subscriptionsTime)] {
            #expect(time < .seconds(1), "\(name) took \(time)")
        }
        print("GAP-ROBUST timing: restore \(restore), load \(load), screens' library \(openTime), inbox \(inboxTime), history \(historyTime), favorites \(favoritesTime), episodes \(allTime), subscriptions \(subscriptionsTime)")

        // Search: a rare word finds exactly its episodes, newest first; a common word stays capped and quick.
        let (rare, rareTime) = try await timed { try await store.search(query: summary.searchWord) }
        let expected = summary.episodes.filter { summary.searchHits.contains($0.id) }
            .sorted { $0.pubDate == $1.pubDate ? $0.id < $1.id : $0.pubDate > $1.pubDate }.map(\.id)
        #expect(rare.episodes.map(\.episode.id) == expected && !expected.isEmpty)
        let (common, commonTime) = try await timed { try await store.search(query: "history music") }
        #expect(common.episodes.count == 300, "source cap")
        #expect(rareTime < .seconds(1) && commonTime < .seconds(2), "search took \(rareTime), \(commonTime)")
        print("GAP-ROBUST timing: search rare \(rareTime), common \(commonTime)")

        // A search superseded while it scans every episode's text stops at once, and the next one is answered.
        let bulk = try await store.readers().bulk, token = LibraryReader.Token(), scanning = "e_ a_ o_ i_ n_"
        let (_, scanTime) = try await timed {
            try await LibrarySearchMatches.scan(query: scanning, reader: bulk, mirror: mirror, feedID: nil, archived: false)
        }
        let superseded = Task {
            try await LibrarySearchMatches.scan(query: scanning, reader: bulk, mirror: mirror, feedID: nil, archived: false, token: token)
        }
        let deadline = ContinuousClock.now + .seconds(30)
        while !bulk.isRunning(token), ContinuousClock.now < deadline { await Task.yield() }
        try #require(bulk.isRunning(token), "the scan is running")
        let (_, stopTime) = await timed {
            superseded.cancel()
            await #expect(throws: CancellationError.self) { _ = try await superseded.value }
        }
        #expect(stopTime * 4 < scanTime, "the superseded search took \(stopTime) to stop; a whole one takes \(scanTime)")
        #expect(try await LibrarySearchMatches.scan(query: "episode", reader: bulk, mirror: mirror, feedID: nil, archived: false) != nil)

        let (opml, opmlTime) = try await timed { try OPMLExportWriter.data(for: try await store.feeds(), createdAt: Date(), timeZone: .current) }
        #expect(String(decoding: opml, as: UTF8.self).components(separatedBy: "<outline ").count - 1 == summary.subscribedFeedIDs.count)
        let (html, htmlTime) = try await timed { HTMLExportWriter.subscriptions(try await store.feeds()) }
        #expect(String(decoding: html, as: UTF8.self).components(separatedBy: "<li>").count - 1 == summary.subscribedFeedIDs.count)
        // Collected under the library gate and encoded, as the app's export does: the whole payload is timed.
        let (backup, backupTime) = try await timed { try await DatabaseExportPayload.data(store, root: directory) }
        for (name, time) in [("OPML", opmlTime), ("HTML", htmlTime), ("database", backupTime)] {
            #expect(time < .seconds(10), "\(name) export took \(time)")
        }
        // The exported database is a complete Android backup: it restores to the same library.
        let exported = directory.appendingPathComponent("exported.db")
        try backup.write(to: exported)
        let again = try AndroidDatabaseRestore.read(exported, staging: directory.appendingPathComponent("again"))
        #expect(again.feeds.count == 500 && again.feeds.reduce(0) { $0 + $1.episodes.count } == 50_000 && again.queue == summary.queue)

        // Refresh merge: the longest-running show gains ten episodes.
        let largest = try #require(try await store.feed(id: summary.largestFeedID))
        func fetched(_ feed: LibraryFeed, adding: Int) -> FetchedFeed {
            var parsed = ParsedFeed(format: .rss, title: feed.metadata.title)
            parsed.episodes = feed.episodes.map(\.details) + (0..<adding).map {
                ParsedEpisode(identifier: "new-\(feed.id)-\($0)", title: "New \($0)", publicationDate: Date(timeIntervalSince1970: 1_790_100_000 + Double($0)))
            }
            return FetchedFeed(feed: parsed, source: feed.source, responseURL: URL(string: feed.source)!, validator: nil, permanentRedirectURL: nil)
        }
        let (merged, mergeTime) = try await timed { try await store.applyRefresh(fetched(largest, adding: 10), feedID: largest.id) }
        #expect(merged.feed.episodes.count == largest.episodes.count + 10)
        #expect(mergeTime < .seconds(2), "merge took \(mergeTime)")
        print("GAP-ROBUST timing: OPML \(opmlTime), HTML \(htmlTime), database \(backupTime), merge largest \(mergeTime)")

        // A routine change (a position save, a mark, the queue, a download, a refreshed podcast) does the same few reads as
        // in a small library.
        let world = try await LibraryScreenWorld.World(directory: directory, store: store, server: false, seed: 0xB0D6E7)
        world.capacity = 256
        try await world.subscribe(number: 900, count: 60)
        try await world.open()
        let work = try await LibraryScreenBudgetTests.measure(world)
        LibraryScreenBudgetTests.expectAbsolute(work, episodes: 50_000)
        LibraryScreenOtherScreensTests.expectWithinBudget(try await LibraryScreenOtherScreensTests.measure(world))
        let smallWorld = try await LibraryScreenBudgetTests.world(episodes: 2_000, feeds: 40)
        for (name, small) in try await LibraryScreenBudgetTests.measure(smallWorld) {
            let large = try #require(work[name])
            #expect(large.pages <= small.pages * 11 / 10 + 16, "\(name): pages read (\(large) vs \(small))")
        }
        await smallWorld.close()
        try await store.close()
    }
}
