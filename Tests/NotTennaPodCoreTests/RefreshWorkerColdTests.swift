import Foundation
import Synchronization
import Testing
@testable import NotTennaPodCore

/// The unchanged-refresh memo on an hourly refresh of many podcasts, in the same open and through the refresh worker on
/// a library opened afresh (a relaunch or a background launch): choosing the feeds a refresh covers reads their headers
/// only, so an unchanged refresh decodes no stored episode, for all feeds and for one selected podcast, and a changed feed
/// decodes only its own episodes. The selection and its order are those of the whole-library read it replaces.
@Suite(.serialized)
struct RefreshWorkerColdTests {
    typealias Item = RefreshSharedReadsDifferentialTests.Item

    private struct NoEffects: FeedRefreshEffects {
        func handle(_ event: FeedRefreshWorker.Event, request: FeedRefreshRequest) async throws {}
    }

    private static func network() -> DownloadNetworkMonitor {
        let monitor = DownloadNetworkMonitor(startMonitoring: false)
        monitor.update(.init(connected: true, metered: false, cellular: false))
        return monitor
    }

    /// One worker run of `request` over prepared parses (no network): each refresh's `itemsUnchanged`, by feed.
    private static func run(_ request: FeedRefreshRequest, store: FeedLibraryStore, parses: [Int64: FetchedFeed],
                            options: FeedRefreshOptions) async throws -> [Int64: Bool] {
        let results = Mutex<[Int64: Bool]>([:])
        try await store.enqueueManualRefresh(request)
        let worker = FeedRefreshWorker(store: store, network: network(), effects: NoEffects(), shuffle: { $0 }) { feed, _ in
            guard let fetched = parses[feed.id] else { Issue.record("no parse for \(feed.id)"); return .failed }
            let result = try await store.applyRefresh(fetched, feedID: feed.id, options: options)
            results.withLock { $0[feed.id] = result.itemsUnchanged }
            return .updated(result.feed)
        }
        try await worker.run(request)
        return results.withLock { $0 }
    }

    /// One library of 100 podcasts refreshed hourly: on a library opened afresh, an unchanged refresh of every podcast
    /// decodes no stored episode and three changed podcasts decode only their own episodes in the same open (the store's
    /// own unchanged-refresh count: 100, then 97 more); then, through the refresh worker on libraries opened afresh, the
    /// feeds chosen from headers decode nothing for all podcasts and for one selected podcast, and one changed podcast
    /// decodes only its own episodes. The counters are exact at any size: 45–65 episodes a podcast here (5,496), the
    /// 450–650 (54,888) of a large library under `NTP_SCALE=1` (FULL), a changed experiment of the same counters.
    @Test func aRefreshDecodesOnlyTheChangedFeedsSameOpenAndCold() async throws {
        let scale = ProcessInfo.processInfo.environment["NTP_SCALE"] == "1"
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("RefreshWorkerCold-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("library.sqlite")
        let sizes = (0..<100).map { scale ? 450 + ($0 * 37) % 201 : 45 + ($0 * 37) % 21 }
        if scale { #expect(sizes.reduce(0, +) >= 50_000) }
        func feed(_ index: Int, extras: Int = 0) -> FetchedFeed {
            var items = RefreshMemoTests.items(sizes[index], prefix: "f\(index)-", host: "media\(index).example.test")
            for extra in 0..<extras {
                items.append(Item(guid: "f\(index)-new\(extra)", title: "New \(extra)", description: "New", day: 9_999 + Double(extra),
                                  url: "https://media\(index).example.test/new\(extra).mp3"))
            }
            var fetched = RefreshMemoTests.feed(items, source: "https://example.test/\(index).xml", title: "Show \(index)")
            // Made outside the store, as the refresh service makes it.
            fetched.parseDigest = FeedLibraryStore.refreshParseDigest(fetched)
            return fetched
        }
        // Each podcast's memo proven by an unchanged refresh.
        var store = try FeedLibraryStore(url: url)
        var feedIDs: [Int64] = []
        for index in sizes.indices { feedIDs.append(try await store.insert(feed(index), options: RefreshMemoTests.options(0)).id) }
        for index in sizes.indices { _ = try await store.applyRefresh(feed(index), feedID: feedIDs[index], options: RefreshMemoTests.options(1)) }
        try await store.close()

        // Opened afresh, the same open: every podcast unchanged, then three changed.
        store = try FeedLibraryStore(url: url)
        var decoded = await store.episodeRecordsDecoded
        for index in sizes.indices { _ = try await store.applyRefresh(feed(index), feedID: feedIDs[index], options: RefreshMemoTests.options(2)) }
        #expect(await store.episodeRecordsDecoded - decoded == 0)
        #expect(await store.unchangedRefreshes == 100)
        let changed: Set<Int> = [7, 42, 93]
        decoded = await store.episodeRecordsDecoded
        for index in sizes.indices {
            _ = try await store.applyRefresh(feed(index, extras: changed.contains(index) ? 1 : 0), feedID: feedIDs[index], options: RefreshMemoTests.options(3))
        }
        #expect(await store.episodeRecordsDecoded - decoded == changed.map { sizes[$0] }.reduce(0, +))
        #expect(await store.unchangedRefreshes == 197, "97 more in the same open")
        try await store.close()
        // What the podcasts are now, each memo proven again (the three changed ones merge once more and change nothing).
        var parses: [Int64: FetchedFeed] = [:]
        for index in sizes.indices { parses[feedIDs[index]] = feed(index, extras: changed.contains(index) ? 1 : 0) }
        store = try FeedLibraryStore(url: url)
        for index in sizes.indices { _ = try await store.applyRefresh(parses[feedIDs[index]]!, feedID: feedIDs[index], options: RefreshMemoTests.options(4)) }
        try await store.close()

        // Through the worker, opened afresh each time: all podcasts, one selected, one changed.
        store = try FeedLibraryStore(url: url)
        decoded = await store.episodeRecordsDecoded
        var started = ContinuousClock.now
        let all = try await Self.run(FeedRefreshRequest(feedID: nil, enqueuedAt: .distantPast), store: store, parses: parses,
                                     options: RefreshMemoTests.options(5))
        let allTime = started.duration(to: .now)
        let allDecoded = await store.episodeRecordsDecoded - decoded
        #expect(all.count == 100 && all.values.allSatisfy { $0 })
        #expect(allDecoded == 0)
        try await store.close()

        store = try FeedLibraryStore(url: url)
        decoded = await store.episodeRecordsDecoded
        started = ContinuousClock.now
        let one = try await Self.run(FeedRefreshRequest(feedID: feedIDs[17], enqueuedAt: .distantPast), store: store, parses: parses,
                                     options: RefreshMemoTests.options(6))
        let oneTime = started.duration(to: .now)
        let oneDecoded = await store.episodeRecordsDecoded - decoded
        #expect(one == [feedIDs[17]: true])
        #expect(oneDecoded == 0)
        try await store.close()

        // One podcast changed: it decodes its own episodes, once; the other 99 apply their memos.
        parses[feedIDs[64]] = feed(64, extras: 1)
        store = try FeedLibraryStore(url: url)
        decoded = await store.episodeRecordsDecoded
        started = ContinuousClock.now
        let changedOne = try await Self.run(FeedRefreshRequest(feedID: nil, enqueuedAt: .distantPast), store: store, parses: parses,
                                            options: RefreshMemoTests.options(7))
        let changedTime = started.duration(to: .now)
        let changedDecoded = await store.episodeRecordsDecoded - decoded
        #expect(changedOne.count == 100 && changedOne.filter { !$0.value }.map(\.key) == [feedIDs[64]])
        #expect(changedDecoded == sizes[64])
        #expect(await store.unchangedRefreshes == 99)
        try await store.close()
        print("Unchanged refresh worker budget, library opened afresh, 100 feeds, \(sizes.reduce(0, +)) episodes: all \(allTime), \(allDecoded) decoded; "
              + "one selected \(oneTime), \(oneDecoded) decoded; one changed \(changedTime), \(changedDecoded) decoded (its \(sizes[64]))")
    }

    /// The feeds a request covers, and their order, from headers equal those from whole feeds: subscribed, archived,
    /// previews, keep-updated off, a local folder, a pinned removal, a hidden (staged) podcast, titles in mixed case;
    /// all feeds, a selected podcast (also one no list shows), and periodic refreshes due and not due.
    @Test(arguments: [false, true])
    func headerSelectionEqualsWholeFeedSelection(server: Bool) async throws {
        let fixture = try await ServerLibraryFixture(server: server)
        defer { Task { await fixture.close() } }
        let store = fixture.store
        let now = ServerLibraryFixture.now
        func add(_ title: String, _ index: Int, local: Bool = false, attempt: TimeInterval = 0) async throws -> Int64 {
            var options = FeedRefreshOptions(now: now.addingTimeInterval(attempt), timeZone: .gmt)
            options.isLocalFeed = local
            var fetched = RefreshMemoTests.feed(RefreshMemoTests.items(3, prefix: "s\(index)-"), source: "https://example.test/select-\(index).xml", title: title)
            if local { fetched.source = LibraryFeed.localSourcePrefix + "folder-\(index)"; fetched.catalog = nil }
            return try await store.insert(fetched, options: options).id
        }
        var ids: [Int64] = []
        for (index, title) in ["beta", "Alpha", "gamma", "alpha", "Delta", "epsilon", "Zeta", "eta", "theta"].enumerated() {
            ids.append(try await add(title, index, local: index == 7, attempt: Double(index) * -3_600))
        }
        // Set in the stored headers directly (a server library takes these only from its sync).
        for (id, path, value) in [(ids[2], "$.keepUpdatedValue", "json('false')"), (ids[3], "$.subscriptionState", "2"), (ids[4], "$.subscriptionState", "1")] {
            try await store.executeForTesting("UPDATE feeds SET record = CAST(json_set(CAST(record AS TEXT), '\(path)', \(value)) AS BLOB) WHERE id = ?", [.integer(id)])
        }
        let kept = try await store.feedHeader(id: ids[2]), archived = try await store.feedHeader(id: ids[3]), preview = try await store.feedHeader(id: ids[4])
        #expect(kept?.keepUpdated == false && archived?.subscriptionState == .archived && preview?.subscriptionState == .notSubscribed)
        try await store.executeForTesting("INSERT INTO pinned_feed_removals(feed_id) VALUES (?)", [.integer(ids[5])])
        if server {
            try await store.executeForTesting("INSERT INTO ntp_hidden_feeds(feed_id, state) VALUES (?, 'staging')", [.integer(ids[6])])
        }
        let wholeFeeds = try await store.feeds(), headers = try await store.feedHeaders()
        #expect(headers.map(\.id) == wholeFeeds.map(\.id))
        #expect(headers == wholeFeeds.map { var header = $0; header.episodes = []; return header })
        #expect(headers.allSatisfy(\.episodes.isEmpty) && wholeFeeds.contains { !$0.episodes.isEmpty })
        var requests = [FeedRefreshRequest(feedID: nil, enqueuedAt: now)]
        requests += [ids[0], ids[2], ids[3], ids[5], ids[6], ids[7], 999].map { FeedRefreshRequest(feedID: $0, enqueuedAt: now) }
        for interval in [60, 240, 1_440] {
            requests.append(FeedRefreshRequest(periodic: PeriodicFeedRefreshSchedule(intervalMinutes: interval, allowMobile: true, now: now), enqueuedAt: now))
        }
        for request in requests {
            for at in [now, now.addingTimeInterval(4 * 3_600)] {
                let expected = request.eligibleFeeds(from: wholeFeeds, now: at).map(\.id)
                #expect(request.eligibleFeeds(from: headers, now: at).map(\.id) == expected, "\(request.feedID.map(String.init) ?? "all") \(request.periodic?.intervalMinutes ?? 0)")
            }
        }
    }
}
