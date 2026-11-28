import Foundation
import Testing
@testable import NotTennaPodCore

/// The routine key readers' work while the background fill has reached no episode (a library upgraded from schema 20):
/// proportional to the library plus each reader's input, never their product. Measured in VM steps of the store's
/// connection at 300 and 3,000 unfilled episodes, each at a small and a large input: the input adds the same work at
/// both library sizes, and the library's own work grows linearly. gpodder actions matched by GUID and by media URL, with
/// unmatched history; automatic download's releases and queue; a file's owners; the bulk clears; the release
/// notification count of a server library.
@Suite(.serialized) struct DerivedFillWorkTests {
    /// A reader's VM steps at its small and its large input.
    struct Measure { var small: Int64; var large: Int64 }

    static let sizes = [300, 3_000]
    static let now = Date(timeIntervalSince1970: 1_760_000_000)

    @Test func everyReaderIsProportionalToTheLibraryPlusItsInput() async throws {
        var actions: [Int: Measure] = [:], releases: [Int: Measure] = [:], queue: [Int: Measure] = [:], files: [Int: Measure] = [:]
        var clears: [Int: Measure] = [:]
        for size in Self.sizes {
            let directory = try EpisodeListKeysTests.directory(); defer { try? FileManager.default.removeItem(at: directory) }
            let url = try await EpisodeListKeysTests.restoredLibrary(in: directory, episodes: size, feeds: size >= 3_000 ? 40 : 12)
            try DerivedDataOracle.downgradeTo20(url)
            let store = try FeedLibraryStore(url: url)
            #expect(!store.derivedReady)
            #expect(try RawLibrary.rows(url, "SELECT count(*) FROM episode_list_keys") == [["0"]], "no episode keyed yet")
            try await store.selectSynchronizationAccount(UUID())
            let epoch = try await store.synchronizationState().epoch
            let episodes = try await store.snapshot().feeds.flatMap(\.episodes).filter { $0.details.media?.url != nil }.sorted { $0.id < $1.id }
            let ids = try RawLibrary.rows(url, "SELECT id FROM episodes ORDER BY id").compactMap { $0[0].flatMap { Int64($0) } }

            // Automatic download: 20 or 2,000 releases, the same 20 of this library's episodes and then IDs it does not have
            // (pending releases of episodes gone since), so the larger set adds no result.
            func releaseSet(_ count: Int) -> Set<Int64> { Set(ids.prefix(20)).union((0..<max(0, count - 20)).map { 5_000_000 + Int64($0) }) }
            releases[size] = Measure(small: try await Self.steps(store) { _ = try await store.automaticDownloadLibrary(releases: releaseSet(20)) },
                                     large: try await Self.steps(store) { _ = try await store.automaticDownloadLibrary(releases: releaseSet(2_000)) })
            // Its queue: 5 or 100 episodes.
            func queued(_ count: Int) throws {
                try RawLibrary.execute(url, "DELETE FROM queue; INSERT INTO queue(position, episode_id) SELECT id, id FROM (SELECT id FROM episodes ORDER BY id LIMIT \(count))")
            }
            try queued(5)
            let fewQueued = try await Self.steps(store) { _ = try await store.automaticDownloadLibrary(releases: nil) }
            try queued(100)
            queue[size] = Measure(small: fewQueued, large: try await Self.steps(store) { _ = try await store.automaticDownloadLibrary(releases: nil) })
            // A file's owners: 5 or 200 files, most owned by nobody.
            func paths(_ count: Int) -> [URL] { (0..<count).map { URL(fileURLWithPath: "/ntp-work/media/\($0).mp3") } }
            files[size] = Measure(small: try await Self.steps(store) { _ = try await store.fileOwnersForTesting(files: paths(5)) },
                                  large: try await Self.steps(store) { _ = try await store.fileOwnersForTesting(files: paths(200)) })
            // gpodder: five matched by GUID and five by media URL (without a valid GUID), then unmatched history.
            func actionList(_ count: Int, position: Int32) -> [SynchronizationEpisodeAction] {
                let date = Self.now.addingTimeInterval(86_400 * 400)
                var list: [SynchronizationEpisodeAction] = []
                for episode in episodes.prefix(5) {
                    list.append(.init(podcast: "https://example.test/feed", episode: episode.details.media!.url!, guid: episode.details.identifier,
                                      action: .play, timestamp: date, started: 0, position: position, total: 3_600))
                }
                for episode in episodes.dropFirst(5).prefix(5) {
                    list.append(.init(podcast: "https://example.test/feed", episode: episode.details.media!.url!, guid: nil,
                                      action: .play, timestamp: date, started: 0, position: position, total: 3_600))
                }
                for number in 0..<max(0, count - 10) {
                    list.append(.init(podcast: "https://example.test/gone", episode: "https://media.example.test/gone-\(number).mp3",
                                      guid: number.isMultiple(of: 2) ? "gone-\(number)" : nil, action: .play, timestamp: date, started: 0, position: position, total: 3_600))
                }
                return list
            }
            var matched: (small: Int, large: Int) = (0, 0)
            let fewActions = try await Self.steps(store) { matched.small = try await store.applySynchronizationEpisodes(actionList(20, position: 40), epoch: epoch).count }
            let manyActions = try await Self.steps(store) { matched.large = try await store.applySynchronizationEpisodes(actionList(400, position: 50), epoch: epoch).count }
            #expect(matched == (10, 10), "five by GUID and five by media URL each time: \(matched)")
            actions[size] = Measure(small: fewActions, large: manyActions)
            // The bulk clears: no input but the library.
            clears[size] = Measure(small: try await Self.steps(store) { _ = try await store.removeAllFromInbox() },
                                   large: try await Self.steps(store) { _ = try await store.clearPlaybackHistory() })
            #expect(!store.derivedReady)
            try EpisodeListKeysTests.expectExact(url, "\(size) episodes")
            try await store.close()
        }
        Self.expectProportional("gpodder actions 20/400", actions)
        Self.expectProportional("automatic download releases 20/2,000", releases)
        Self.expectProportional("automatic download queue 5/100", queue)
        Self.expectProportional("file owners 5/200", files)
        for (label, pick) in [("remove all from Inbox", \Measure.small), ("clear history", \Measure.large)] {
            Self.expectLinear(label, clears.mapValues { $0[keyPath: pick] })
        }
    }

    /// The release notification count in a server library upgraded from schema 20 with no episode keyed yet: 24 podcasts
    /// with two NEW episodes and one unnotified release each, padded to 300 or 3,000 unfilled episodes with played ones
    /// (no NEW, no release), read with 4 and then 24 podcasts notifying. The notifying podcasts add the same work at both
    /// sizes, and the counts are the same at both sizes.
    @Test func theReleaseCountIsProportionalToTheLibraryPlusItsNotifyingPodcasts() async throws {
        var work: [Int: Measure] = [:], counts: [Int: [[Int]]] = [:]
        for size in Self.sizes {
            let fixture = try await ServerLibraryFixture()
            var feeds: [LibraryFeed] = []
            for index in 0..<24 {
                feeds.append(try await fixture.subscribeRegistered(ServerLibraryFixture.fetched("https://example.test/work-\(index).xml", title: "Work \(index)",
                                                                                                   count: 4, guidPrefix: "work-\(index)-")).feed)
            }
            let store = fixture.store
            for (index, feed) in feeds.enumerated() {
                let episodes = feed.episodes.map(\.id).sorted()
                // Raw edits (a server library records no direct play-state write; the triggers keep the keys).
                for (id, state) in episodes.enumerated().map({ ($0.element, $0.offset < 2 ? -1 : 1) }) {
                    try DerivedDataOracle.write(fixture.url, "UPDATE episodes SET record = CAST(json_set(CAST(record AS TEXT), '$.userState.playState', ?) AS BLOB) WHERE id = ?",
                                                [.integer(Int64(state)), .integer(id)])
                }
                try await store.updatePreferences(feedID: feed.id) { $0.keepUpdated = true; $0.showEpisodeNotification = index < 4 }
                try DerivedDataOracle.write(fixture.url, "INSERT INTO ntp_ledger(generation_id, occurrence, entry_id, state, notified, record) VALUES ('g-work', ?, NULL, 'done', 0, X'7B7D')",
                                            [.text("local-episode:\(episodes[0])")])
            }
            // Padding: played episodes of the first podcast, copies of its played one.
            let template = try #require(feeds[0].episodes.map(\.id).sorted().last)
            let padding = size - 24 * 4
            try DerivedDataOracle.write(fixture.url, "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < \(padding)) INSERT INTO episodes(id, feed_id, pubdate, record) SELECT 1000000 + i, feed_id, pubdate, CAST(json_set(CAST(record AS TEXT), '$.id', 1000000 + i, '$.details.identifier', 'pad-' || i) AS BLOB) FROM episodes, n WHERE episodes.id = ?",
                                        [.integer(template)])
            try await store.close()
            try DerivedDataOracle.downgradeTo20(fixture.url, server: true)
            let reopened = try FeedLibraryStore(url: fixture.url)
            #expect(!reopened.derivedReady)
            #expect(try RawLibrary.rows(fixture.url, "SELECT count(*) FROM episode_list_keys") == [["0"]], "no episode keyed yet")
            #expect(try RawLibrary.rows(fixture.url, "SELECT count(*) FROM episodes") == [["\(size)"]])
            var few: [ServerReleaseNotification] = [], many: [ServerReleaseNotification] = []
            let fewSteps = try await Self.steps(reopened) { few = try await reopened.serverReleaseNotifications() }
            for feed in feeds.dropFirst(4) { try await reopened.updatePreferences(feedID: feed.id) { $0.showEpisodeNotification = true } }
            let manySteps = try await Self.steps(reopened) { many = try await reopened.serverReleaseNotifications() }
            #expect(few.count == 24 && few.filter { $0.count > 0 }.map(\.count) == Array(repeating: 2, count: 4), "\(few.map(\.count))")
            #expect(many.map(\.count) == Array(repeating: 2, count: 24), "\(many.map(\.count))")
            #expect(!reopened.derivedReady)
            work[size] = Measure(small: fewSteps, large: manySteps)
            counts[size] = [few.map(\.count), many.map(\.count)]
            try await reopened.close()
            await fixture.close()
        }
        #expect(counts[Self.sizes[0]] == counts[Self.sizes[1]], "the same counts at both sizes")
        Self.expectProportional("release count 4/24 notifying podcasts", work)
    }

    static func steps(_ store: FeedLibraryStore, _ body: () async throws -> Void) async throws -> Int64 {
        let before = await store.withDatabaseForTesting { $0.statementSteps }
        try await body()
        return await store.withDatabaseForTesting { $0.statementSteps } - before
    }

    /// The input adds the same work at 300 and at 3,000 unfilled episodes (within 3× and a constant), and the library's
    /// own work at the small input grows linearly (within 15× for 10× the episodes, and a constant).
    static func expectProportional(_ label: String, _ work: [Int: Measure], sourceLocation: SourceLocation = #_sourceLocation) {
        guard let small = work[sizes[0]], let large = work[sizes[1]] else { Issue.record("\(label): not measured", sourceLocation: sourceLocation); return }
        let added = (small: small.large - small.small, large: large.large - large.small)
        print("WORK \(label): \(sizes[0]) episodes \(small.small)/\(small.large), \(sizes[1]) episodes \(large.small)/\(large.large) VM steps")
        #expect(added.large <= 3 * max(added.small, 0) + 5_000, "\(label): the input's work grows with the library: \(added)", sourceLocation: sourceLocation)
        expectLinear(label, [sizes[0]: small.small, sizes[1]: large.small], sourceLocation: sourceLocation)
    }

    static func expectLinear(_ label: String, _ work: [Int: Int64], sourceLocation: SourceLocation = #_sourceLocation) {
        guard let small = work[sizes[0]], let large = work[sizes[1]] else { Issue.record("\(label): not measured", sourceLocation: sourceLocation); return }
        print("WORK \(label): \(small) VM steps at \(sizes[0]) episodes, \(large) at \(sizes[1])")
        #expect(large <= 15 * small + 5_000, "\(label): the library's work is not linear: \(small) → \(large)", sourceLocation: sourceLocation)
    }
}

extension FeedLibraryStore {
    func fileOwnersForTesting(files: [URL]) throws -> [Int64] { try database.transaction(write: false) { try fileOwners(of: files).map(\.id) } }
}
