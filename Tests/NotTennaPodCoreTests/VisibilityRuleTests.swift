import Foundation
import Testing
@testable import NotTennaPodCore

/// Which podcasts and episodes a library's reads show: never a podcast pinned for removal (kept at logout in
/// `pinned_feed_removals`, or the server's `ntp_podcasts.pinned_removal`) or hidden while its rows change in bounded
/// transactions (`ntp_hidden_feeds`, staging or removing), never an episode staged for a unit (`ntp_hidden_episodes`).
/// Each state's expected podcasts and episodes are fixed by how it was made; the store's reads (lists, a podcast, the
/// visible queue, a queue add, search, the NEW counts, an export's contents) and the screens' reader must all show
/// exactly them, in a server library, a library Keep converted from one, read-only stores of both, and a standalone
/// schema-20 library read read-only.
@Suite(.serialized) struct VisibilityRuleTests {
    /// The podcasts of a library made for these tests, by role.
    struct Podcasts {
        var shown: Int64 = 0            // nothing hidden
        var staging: Int64 = 0          // ntp_hidden_feeds 'staging'
        var removing: Int64 = 0         // ntp_hidden_feeds 'removing'
        var serverPinned: Int64 = 0     // ntp_podcasts.pinned_removal
        var withStaged: Int64 = 0       // shown, two of its four episodes staged
        var keptPinned: Int64 = 0       // pinned_feed_removals (a removal kept at logout)
        var pinnedAndHidden: Int64 = 0  // both the server's pinned removal and removing
        var episodes: [Int64: [Int64]] = [:]
        var staged: Set<Int64> = []
        /// Queued before anything was hidden: the first episode of every podcast, and one staged and one shown episode of
        /// `withStaged`.
        var queued: [Int64] = []
        var visibleFeeds: [Int64] { [shown, withStaged] }
        var visibleEpisodes: Set<Int64> { Set((episodes[shown] ?? []) + (episodes[withStaged] ?? [])).subtracting(staged) }
    }

    static func scalar(_ url: URL, _ sql: String) throws -> Int64 { Int64(try RawLibrary.rows(url, sql).first?.first.flatMap { $0 } ?? "") ?? -1 }

    static let titles = ["A shown", "B staging", "C removing", "D server pinned", "E with staged", "F kept pinned", "G pinned and hidden"]

    /// A server library with one podcast in each role (`Podcasts`), the queue filled first.
    static func serverLibrary() async throws -> (ServerLibraryFixture, Podcasts) {
        let fixture = try await ServerLibraryFixture()
        var podcasts = Podcasts()
        var ids: [Int64] = []
        for (index, title) in titles.enumerated() {
            let fetched = ServerLibraryFixture.fetched("https://example.test/\(index).xml", title: title, count: index == 4 ? 4 : 3, guidPrefix: "p\(index)-")
            let feed = try await fixture.subscribeRegistered(fetched).feed
            ids.append(feed.id)
            podcasts.episodes[feed.id] = feed.episodes.map(\.id).sorted()
        }
        (podcasts.shown, podcasts.staging, podcasts.removing, podcasts.serverPinned, podcasts.withStaged, podcasts.keptPinned, podcasts.pinnedAndHidden)
            = (ids[0], ids[1], ids[2], ids[3], ids[4], ids[5], ids[6])
        let withStaged = podcasts.episodes[podcasts.withStaged] ?? []
        podcasts.staged = [withStaged[0], withStaged[1]]
        podcasts.queued = ids.filter { $0 != podcasts.withStaged }.compactMap { podcasts.episodes[$0]?.first } + [withStaged[0], withStaged[2]]
        _ = try await fixture.store.enqueue(podcasts.queued)
        var statements: [(String, [LibrarySQLValue])] = [
            ("INSERT INTO ntp_hidden_feeds(feed_id, podcast_id, state) VALUES (?, NULL, 'staging')", [.integer(podcasts.staging)]),
            ("INSERT INTO ntp_hidden_feeds(feed_id, podcast_id, state) VALUES (?, NULL, 'removing')", [.integer(podcasts.removing)]),
            ("INSERT INTO ntp_hidden_feeds(feed_id, podcast_id, state) VALUES (?, NULL, 'removing')", [.integer(podcasts.pinnedAndHidden)]),
            ("UPDATE ntp_podcasts SET pinned_removal = 1 WHERE feed_id IN (?, ?)", [.integer(podcasts.serverPinned), .integer(podcasts.pinnedAndHidden)]),
            ("INSERT INTO pinned_feed_removals(feed_id) VALUES (?)", [.integer(podcasts.keptPinned)]),
        ]
        for episode in podcasts.staged.sorted() {
            statements.append(("INSERT INTO ntp_hidden_episodes(episode_id, feed_id) VALUES (?, ?)", [.integer(episode), .integer(podcasts.withStaged)]))
        }
        try DerivedDataOracle.write(fixture.url, statements)
        return (fixture, podcasts)
    }

    /// What every read of `store` shows, against `podcasts`' expected podcasts and episodes: the findings.
    static func findings(_ store: FeedLibraryStore, url: URL, _ podcasts: Podcasts, writable: Bool) async throws -> [String] {
        var found: [String] = []
        let all = podcasts.episodes.keys.sorted()
        func expect(_ label: String, _ have: [Int64], _ want: [Int64]) { if have != want { found.append("\(label): \(have), expected \(want)") } }
        expect("feeds()", try await store.feeds().map(\.id), podcasts.visibleFeeds)
        expect("snapshot()", try await store.snapshot().feeds.map(\.id), podcasts.visibleFeeds)
        for feed in all {
            let shown = podcasts.visibleFeeds.contains(feed)
            let read = try await store.feed(id: feed)
            if (read != nil) != shown { found.append("feed(id: \(feed)): \(read == nil ? "nil" : "shown")") }
            if let read { expect("feed(id: \(feed)) episodes", read.episodes.map(\.id).sorted(), (podcasts.episodes[feed] ?? []).filter { !podcasts.staged.contains($0) }) }
            if (try await store.listedFeedHeader(id: feed) != nil) != shown { found.append("listedFeedHeader(id: \(feed))") }
        }
        let contents = try await store.exportContents()
        expect("export feeds", contents.feeds.map(\.id), podcasts.visibleFeeds)
        expect("export episodes", contents.feeds.flatMap(\.episodes).map(\.id).sorted(), podcasts.visibleEpisodes.sorted())
        expect("visible queue", contents.queue.map(\.episodeID), podcasts.queued.filter(podcasts.visibleEpisodes.contains))
        let matches = try await store.search(query: "Episode").episodes.map(\.episode.id).sorted()
        expect("search", matches, podcasts.visibleEpisodes.sorted())
        if writable {
            // The NEW counts of the podcasts shown, counting only their shown episodes (states read from the file).
            let raw = try CanonicalPreservationTests.Snapshot.take(url)
            var expected: [Int64: Int] = [:]
            for feed in podcasts.visibleFeeds {
                let count = try (podcasts.episodes[feed] ?? []).filter { try podcasts.visibleEpisodes.contains($0) && raw.episode($0)?.userState.playState == .new }.count
                if count > 0 { expected[feed] = count }
            }
            let counts = try await store.newEpisodeCounts()
            if counts != expected { found.append("new counts: \(counts), expected \(expected)") }
            // A queue add naming hidden and staged episodes adds only the shown one, at the end of the whole queue.
            let hidden = podcasts.episodes.filter { !podcasts.visibleFeeds.contains($0.key) }.sorted { $0.key < $1.key }.compactMap { $0.value.last }
            let shownEpisode = try #require(podcasts.episodes[podcasts.shown]?.last)
            let queueLength = Int(try Self.scalar(url, "SELECT count(*) FROM queue"))
            let change = try await store.enqueue(hidden + podcasts.staged.sorted() + [shownEpisode])
            if change.events != [.added(episodeID: shownEpisode, index: queueLength)] { found.append("queue add: \(change.events)") }
        }
        // The screens' reader (schema 21 and later) lists the same podcasts.
        if try Self.scalar(url, "PRAGMA user_version") >= 21 {
            let reader = try LibraryReader(url: url, role: .quick)
            expect("screens' list", try await reader.listFeedHeaders().map(\.id), podcasts.visibleFeeds)
            await reader.close()
        }
        return found
    }

    @Test func aServerLibraryShowsNoHiddenPinnedOrStagedRow() async throws {
        let (fixture, podcasts) = try await Self.serverLibrary()
        let found = try await Self.findings(fixture.store, url: fixture.url, podcasts, writable: true)
        #expect(found.isEmpty, "\(found)")
        await fixture.close()
    }

    @Test func aReadOnlyStoreOfAServerLibraryShowsTheSame() async throws {
        let (fixture, podcasts) = try await Self.serverLibrary()
        try await fixture.store.close()
        let reader = try FeedLibraryStore(readingOnly: fixture.url)
        #expect(await reader.isServerLibrary)
        let found = try await Self.findings(reader, url: fixture.url, podcasts, writable: false)
        #expect(found.isEmpty, "\(found)")
        try await reader.close()
        try? FileManager.default.removeItem(at: fixture.directory)
    }

    /// Keep at logout converts the library: the staging podcast and the staged episodes go, the removing and pinned ones
    /// become pinned removals of the standalone library, and every server table is emptied. It shows what it showed.
    @Test func aLibraryKeepConvertedShowsWhatItShowedWritableAndReadOnly() async throws {
        let (fixture, before) = try await Self.serverLibrary()
        try await fixture.store.close()
        let database = try LibrarySQLite(url: fixture.url)
        try database.transaction { try LibraryKeep.convert(database, operation: "visibility") }
        try database.close()
        var podcasts = before
        podcasts.episodes[podcasts.staging] = nil
        podcasts.episodes[podcasts.withStaged] = (podcasts.episodes[podcasts.withStaged] ?? []).filter { !podcasts.staged.contains($0) }
        podcasts.queued = podcasts.queued.filter { !podcasts.staged.contains($0) && !(before.episodes[before.staging] ?? []).contains($0) }
        podcasts.staged = []
        let store = try FeedLibraryStore(url: fixture.url)
        #expect(await store.isServerLibrary == false)
        let server = try Self.scalar(fixture.url, "SELECT (SELECT count(*) FROM ntp_hidden_feeds) + (SELECT count(*) FROM ntp_hidden_episodes) + (SELECT count(*) FROM ntp_podcasts)")
        #expect(server == 0, "the server tables are empty")
        let found = try await Self.findings(store, url: fixture.url, podcasts, writable: true)
        #expect(found.isEmpty, "converted: \(found)")
        try await store.close()
        let reader = try FeedLibraryStore(readingOnly: fixture.url)
        var readOnly = podcasts
        readOnly.queued.append(try #require(podcasts.episodes[podcasts.shown]?.last))  // the writable pass's queue add
        let readFound = try await Self.findings(reader, url: fixture.url, readOnly, writable: false)
        #expect(readFound.isEmpty, "converted, read-only: \(readFound)")
        try await reader.close()
        try? FileManager.default.removeItem(at: fixture.directory)
    }

    /// A standalone library: nothing hidden shows everything; a pinned removal is left out, also read-only at schema 20,
    /// where the hidden-row tables do not exist yet.
    @Test func aStandaloneLibraryShowsAllButItsPinnedRemovalAlsoAtSchema20() async throws {
        let directory = try EpisodeListKeysTests.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("library.sqlite")
        let store = try FeedLibraryStore(url: url)
        var podcasts = Podcasts()
        var ids: [Int64] = []
        for index in 0..<3 {
            let feed = try await store.insert(ServerLibraryFixture.fetched("https://example.test/s\(index).xml", title: Self.titles[index], count: 2,
                                                                          guidPrefix: "s\(index)-"), options: .init(now: EpisodeListKeysTests.now))
            ids.append(feed.id)
            podcasts.episodes[feed.id] = feed.episodes.map(\.id).sorted()
        }
        // Nothing hidden: every podcast shows.
        let titles = try await store.feeds().map(\.id)
        #expect(titles == ids)
        #expect(try await store.search(query: "Episode").episodes.count == 6)
        // A pinned removal (kept at logout) is left out: roles mapped so `visibleFeeds` is the other two.
        try DerivedDataOracle.write(url, "INSERT INTO pinned_feed_removals(feed_id) VALUES (?)", [.integer(ids[1])])
        podcasts.shown = ids[0]; podcasts.withStaged = ids[2]; podcasts.keptPinned = ids[1]
        let found = try await Self.findings(store, url: url, podcasts, writable: true)
        #expect(found.isEmpty, "standalone: \(found)")
        try await store.close()
        podcasts.queued = [try #require(podcasts.episodes[ids[0]]?.last)]
        try DerivedDataOracle.downgradeTo20(url)
        #expect(try Self.scalar(url, "SELECT count(*) FROM sqlite_master WHERE name IN ('ntp_hidden_feeds', 'ntp_hidden_episodes')") == 0)
        let reader = try FeedLibraryStore(readingOnly: url)
        let readFound = try await Self.findings(reader, url: url, podcasts, writable: false)
        #expect(readFound.isEmpty, "standalone at schema 20, read-only: \(readFound)")
        try await reader.close()
    }
}
