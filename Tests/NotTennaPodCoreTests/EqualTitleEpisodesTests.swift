import Foundation
import Testing
@testable import NotTennaPodCore

/// Two GUID-less episodes with equal titles and different enclosures are two episodes. Android's refresh matches an
/// incoming GUID-less item to the first stored item with its title (the identity lookup, or the guess's title branch)
/// and moves the incoming enclosure onto it, so a genuinely new episode takes over an old one's row: its download, its
/// played state and its position then belong to the other audio, and one episode never appears. That is a data-loss
/// bug, not behaviour to copy: a GUID-less item and an episode whose enclosure URLs are both present and differ are
/// never matched by title-derived evidence. The URL-only lookup still applies.
@Suite @MainActor
struct EqualTitleEpisodesTests {
    /// 2023-11-14 19:26:40 UTC: row 1's publication; the new episode follows an hour later, the same day in UTC.
    private let published = Date(timeIntervalSince1970: 1_699_990_000)
    private let now = Date(timeIntervalSince1970: 1_700_000_000)
    private let source = "https://example.test/feed"

    private struct Item {
        var title: String
        var url: String
        var hoursAfter: Double = 0
    }

    private func fetched(_ items: [Item]) -> FetchedFeed {
        .init(feed: .init(format: .rss, title: "Equal titles", episodes: items.map {
            .init(identifier: nil, title: $0.title, publicationDate: published.addingTimeInterval($0.hoursAfter * 3_600),
                  media: .init(url: $0.url, size: 3, mimeType: "audio/mpeg", durationMilliseconds: 30_000))
        }), source: source, responseURL: URL(string: source)!, validator: nil, permanentRedirectURL: nil)
    }

    private func options() -> FeedRefreshOptions { FeedRefreshOptions(now: now, timeZone: .gmt) }

    /// A library at a temporary root: the body gets the store and the root; the store is closed after.
    private func library(_ body: @MainActor (URL) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("EqualTitles-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try await body(root)
    }

    private func open(_ root: URL) throws -> FeedLibraryStore {
        try FeedLibraryStore(url: root.appendingPathComponent("library.sqlite"))
    }

    /// Row 1: "I " with enclosure /a, downloaded (its file holds `bytes`), played, at a position.
    private func storeRowOne(_ store: FeedLibraryStore, root: URL, bytes: Data) async throws -> (feed: LibraryFeed, file: URL) {
        let feed = try await store.insert(fetched([Item(title: "I ", url: "https://example.test/a")]), options: options())
        let row = try #require(feed.episodes.first)
        let queued = try #require(try await store.requestDownload(episodeID: row.id, directory: root, enqueue: false, now: now))
        let active = try #require(try await store.beginDownloadAttempt(id: queued.id, now: now))
        try bytes.write(to: active.destination)
        #expect(try await store.attachDownloadFile(id: active.id, attempt: active.attempts))
        #expect(try await store.completeDownload(id: active.id, attempt: active.attempts, now: now))
        try await store.updateEpisode(id: row.id, scope: .userState) {
            $0.userState.playState = .played
            $0.userState.positionMilliseconds = 12_345
        }
        return (feed, active.destination)
    }

    /// Row 1 kept /a, its file and bytes, its played state and position; /c is its own row, new.
    private func expectBothEpisodes(_ feed: LibraryFeed, rowOne: Int64, file: URL, bytes: Data,
                                    sourceLocation: SourceLocation = #_sourceLocation) throws {
        let one = try #require(feed.episodes.first { $0.id == rowOne }, sourceLocation: sourceLocation)
        #expect(one.details.media?.url == "https://example.test/a", sourceLocation: sourceLocation)
        #expect(one.userState.localFileURL == file.path, sourceLocation: sourceLocation)
        #expect(one.userState.isDownloaded, sourceLocation: sourceLocation)
        #expect(FileManager.default.contents(atPath: file.path) == bytes, sourceLocation: sourceLocation)
        #expect(one.userState.playState == .played, sourceLocation: sourceLocation)
        #expect(one.userState.positionMilliseconds == 12_345, sourceLocation: sourceLocation)
        let others = feed.episodes.filter { $0.details.media?.url == "https://example.test/c" }
        #expect(others.count == 1, sourceLocation: sourceLocation)
        if let new = others.first {
            #expect(new.id != rowOne, sourceLocation: sourceLocation)
            #expect(new.details.title == "I ", sourceLocation: sourceLocation)
            #expect(new.userState.playState == .new, sourceLocation: sourceLocation)  // subscribed, inbox: Android's rule
            #expect(new.userState.localFileURL == nil && new.userState.positionMilliseconds == 0, sourceLocation: sourceLocation)
        }
    }

    /// A later, genuinely new GUID-less "I " with enclosure /c (the same day, 30 s, audio/mpeg), with row 1's item still
    /// in the feed and with it gone: two refreshes and a restart.
    @Test(arguments: [true, false])
    func aNewEpisodeWithTheSameTitleIsItsOwnRow(rowOneStillListed: Bool) async throws {
        try await library { root in
            let bytes = Data("row one's audio".utf8)
            var store = try open(root)
            let (feed, file) = try await storeRowOne(store, root: root, bytes: bytes)
            let rowOne = feed.episodes[0].id
            var items = [Item(title: "I ", url: "https://example.test/c", hoursAfter: 1)]
            if rowOneStillListed { items.append(Item(title: "I ", url: "https://example.test/a")) }
            for _ in 0..<2 {
                let result = try await store.applyRefresh(fetched(items), feedID: feed.id, options: options())
                #expect(result.duplicates.isEmpty)
                #expect(result.removedEpisodes.isEmpty)
            }
            try expectBothEpisodes(try #require(try await store.feed(id: feed.id)), rowOne: rowOne, file: file, bytes: bytes)
            try await store.close()
            store = try open(root)
            let reopened = try #require(try await store.feed(id: feed.id))
            #expect(reopened.episodes.count == 2)
            try expectBothEpisodes(reopened, rowOne: rowOne, file: file, bytes: bytes)
            try await store.close()
        }
    }

    /// Two incoming items with the same title and different enclosures, both new: both are kept, through a second
    /// refresh and a restart.
    @Test func twoIncomingItemsWithTheSameTitleAreBothKept() async throws {
        try await library { root in
            var store = try open(root)
            let feed = try await store.insert(fetched([Item(title: "Earlier", url: "https://example.test/x")]), options: options())
            let pair = [Item(title: "I ", url: "https://example.test/c", hoursAfter: 1),
                        Item(title: "I ", url: "https://example.test/d", hoursAfter: 1)]
            for _ in 0..<2 {
                let result = try await store.applyRefresh(fetched(pair), feedID: feed.id, options: options())
                #expect(result.duplicates.isEmpty)
            }
            try await store.close()
            store = try open(root)
            let reopened = try #require(try await store.feed(id: feed.id))
            #expect(Set(reopened.episodes.compactMap(\.details.media?.url))
                    == ["https://example.test/x", "https://example.test/c", "https://example.test/d"])
            #expect(reopened.episodes.filter { $0.details.title == "I " }.allSatisfy { $0.userState.playState == .new })
            try await store.close()
        }
    }

    /// What the rule leaves to Android's matching: the same enclosure, or one side without one, still matches by title;
    /// the URL-only lookup still matches a renamed item.
    @Test func titleMatchesWithoutConflictingEnclosuresAreUnchanged() {
        func episode(_ title: String, _ url: String?) -> ParsedEpisode {
            ParsedEpisode(identifier: nil, title: title, publicationDate: published,
                          media: url.map { ParsedMedia(url: $0, size: 3, mimeType: "audio/mpeg", durationMilliseconds: 30_000) })
        }
        let stored = RefreshEpisode(LibraryEpisode(id: 1, details: episode("I ", "https://example.test/a")))
        let pool = EpisodeDuplicatePool([stored], timeZone: .gmt)
        #expect(pool.findByID(episode("I ", "https://example.test/a")) === stored)
        #expect(pool.findByID(episode("I ", nil)) === stored)
        #expect(pool.guess(episode("Renamed", "https://example.test/a")) === stored)
        #expect(pool.findByID(episode("I ", "https://example.test/c")) == nil)
        #expect(pool.guess(episode("I ", "https://example.test/c")) == nil)
        let textOnly = RefreshEpisode(LibraryEpisode(id: 2, details: episode("T", nil)))
        let textPool = EpisodeDuplicatePool([textOnly], timeZone: .gmt)
        #expect(textPool.findByID(episode("T", "https://example.test/new")) === textOnly)
        // A GUID still identifies, whatever the enclosures.
        var guided = episode("I ", "https://example.test/c")
        guided.identifier = "g"
        let keyed = RefreshEpisode(LibraryEpisode(id: 3, details: { var e = episode("Other", "https://example.test/a"); e.identifier = "g"; return e }()))
        #expect(EpisodeDuplicatePool([keyed], timeZone: .gmt).findByID(guided) === keyed)
    }
}
