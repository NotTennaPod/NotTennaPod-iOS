import Foundation
import Testing
@testable import NotTennaPodCore

/// A refresh of a podcast while a sync unit stages new episodes into it (PROTOCOL §6.8, §9), against the pinned server.
/// Another device's commit adds a catalog of 300 episodes to a podcast this phone shows: its unit stages them as hidden
/// rows in bounded transactions, and this phone refreshes the podcast, whose feed carries every staged episode, between two
/// of those transactions, while the unit is kept for the pause, or after a staging was abandoned. Whatever the
/// interleaving, a person never sees two rows of one episode, and once the unit is published each episode has exactly one
/// row, with its server identity and mapping, the refresh's own observation kept, and the Inbox and counters as they are
/// when the refresh runs after the unit.
@Suite(.serialized) struct ServerStagedRefreshTests {
    typealias Discovery = ServerDiscoveryScenarioTests
    typealias Concurrency = ServerExchangeConcurrencyTests

    static let path = "/staged.xml"
    static let shown = 5, total = 305
    /// The episode the publisher renames before this phone's refresh (a later staging batch than the first).
    static let renamed = 150

    enum Variant: String, CaseIterable, CustomTestStringConvertible {
        /// The shadow is built, nothing staged yet: every episode of the refresh is staged later.
        case beforeFirstBatch
        /// The first 100 episodes are staged (hidden, not mapped yet), the other 200 later.
        case afterFirstEpisodes
        /// Every episode and its mapping is staged, the records not yet.
        case afterMappings
        /// Everything is staged and the unit is kept for the pause (a podcast setting changed just before its switch);
        /// the person refreshes while it waits, in the foreground.
        case kept
        /// The refresh runs during staging, the app ends at the next step of the unit (a crash: its staging or its
        /// publication), and after the relaunch the staging is taken out and the same commit applied again.
        case crash
        /// The exchange stops after the episodes and their mappings are staged, the app is relaunched, and the person
        /// refreshes before the next exchange takes the abandoned staging out.
        case relaunch

        var testDescription: String { rawValue }
    }

    /// A shows the podcast with its first five episodes; the publisher adds 300; C refreshes and pushes them: the server's
    /// commit of C's discoveries waits for A.
    static func world(_ world: ExchangeWorld) async throws -> (a: ExchangePhone, c: ExchangePhone, feed: Int64, podcast: String) {
        Discovery.serve(world, path, "Staged", Discovery.items("st", 1...shown))
        let a = try await world.attach("A")
        let feed = try await Discovery.subscribe(a, world.url("staged.xml"))
        let podcast = try #require(try await a.store.podcastOfFeedForTesting(feed.id))
        let c = try await world.attach("C")
        let cFeed = try await Concurrency.feed(of: podcast, on: c)
        await a.exchange()
        Discovery.serve(world, path, "Staged", Discovery.items("st", 1...total))
        try await Discovery.refresh(c, cFeed)
        await c.exchange()
        // Then the publisher renames one of them: only A's refresh observes it.
        var items = Discovery.items("st", 1...total)
        items[renamed - 1].title = "st \(renamed) renamed"
        Discovery.serve(world, path, "Staged", items)
        return (a, c, feed.id, podcast)
    }

    /// What a person sees of the podcast on a phone: each episode's rows (by GUID), and the Inbox.
    struct Shown: Equatable, Sendable, CustomStringConvertible {
        struct Episode: Equatable, Sendable {
            var rows: Int
            var title: String?
            var playState: EpisodePlayState
        }
        var episodes: [String: Episode] = [:]
        var inbox = 0
        var newCount = 0

        var duplicates: [String] { episodes.filter { $0.value.rows != 1 }.keys.sorted() }
        var description: String {
            "\(episodes.count) episodes, duplicates \(duplicates), inbox \(inbox), new \(newCount), "
                + "new: \(episodes.filter { $0.value.playState == .new }.count), unplayed: \(episodes.filter { $0.value.playState == .unplayed }.count)"
        }
    }

    static func shown(_ store: FeedLibraryStore, _ feed: Int64) async throws -> Shown {
        var result = Shown()
        let feeds = try await store.feeds()
        for episode in feeds.first(where: { $0.id == feed })?.episodes ?? [] {
            let guid = episode.details.identifier ?? "?"
            var entry = result.episodes[guid] ?? .init(rows: 0, title: episode.details.title, playState: episode.userState.playState)
            entry.rows += 1
            result.episodes[guid] = entry
        }
        result.inbox = FullReloadReference.inboxCount(feeds)
        result.newCount = try await store.newEpisodeCounts()[feed] ?? 0
        return result
    }

    /// A person never sees two rows of one episode, and the counters agree with the rows they count.
    static func expectShownOnce(_ store: FeedLibraryStore, _ feed: Int64, _ label: String, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let now = try await shown(store, feed)
        #expect(now.duplicates.isEmpty, "\(label): an episode shown twice: \(now)", sourceLocation: sourceLocation)
        #expect(now.newCount == now.episodes.values.filter { $0.playState == .new }.count, "\(label): the new counter: \(now)", sourceLocation: sourceLocation)
    }

    /// The library's rows of the podcast once everything is published: exactly one per episode, each mapped to its server
    /// identity (C's), nothing hidden or staged left.
    static func expectOneMappedRowPerEpisode(_ a: ExchangePhone, _ c: ExchangePhone, feed: Int64, podcast: String,
                                             sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let rows = try a.rows("SELECT CAST(json_extract(CAST(e.record AS TEXT), '$.details.identifier') AS TEXT), e.id, n.episode_id FROM episodes e LEFT JOIN ntp_episodes n ON n.local_id = e.id WHERE e.feed_id = \(feed)")
        let byGUID = Dictionary(grouping: rows, by: { $0[0] ?? "?" })
        #expect(byGUID.count == total && rows.count == total, "one row per episode: \(rows.count) rows of \(byGUID.count) episodes; repeated \(byGUID.filter { $0.value.count > 1 }.keys.sorted())",
                sourceLocation: sourceLocation)
        let cFeed = try await Concurrency.feed(of: podcast, on: c)
        let cRows = try c.rows("SELECT CAST(json_extract(CAST(e.record AS TEXT), '$.details.identifier') AS TEXT), n.episode_id FROM episodes e JOIN ntp_episodes n ON n.local_id = e.id WHERE e.feed_id = \(cFeed)")
        let identity = Dictionary(cRows.map { ($0[0] ?? "?", $0[1]) }, uniquingKeysWith: { first, _ in first })
        let wrong = byGUID.filter { guid, rows in rows.count != 1 || rows[0][2] == nil || rows[0][2] != identity[guid] ?? nil }.keys.sorted()
        #expect(wrong.isEmpty, "each row mapped to its episode's server identity: \(wrong.count) not: \(wrong.prefix(5))", sourceLocation: sourceLocation)
        #expect(try a.rows("SELECT (SELECT count(*) FROM ntp_hidden_episodes) + (SELECT count(*) FROM ntp_staging) + (SELECT count(*) FROM ntp_episodes WHERE local_id IS NOT NULL AND local_id NOT IN (SELECT id FROM episodes))") == [["0"]],
                "nothing staged, hidden or mapped to a missing row is left", sourceLocation: sourceLocation)
    }

    /// The same world, the refresh after the unit: what a person sees then (one world for every variant).
    static let reference = Task { try await referenceWorld() }

    static func referenceWorld() async throws -> Shown {
        var reference = Shown()
        try await ExchangeWorld.run { world in
            let (a, c, feed, podcast) = try await Self.world(world)
            await a.exchange()
            try await Discovery.refresh(a, feed)
            try await Self.expectShownOnce(a.store, feed, "reference")
            try await Concurrency.converge(world, [a, c], "reference")
            try await Self.expectOneMappedRowPerEpisode(a, c, feed: feed, podcast: podcast)
            reference = try await Self.shown(a.store, feed)
        }
        return reference
    }

    /// A step of the staging for a variant's refresh: before the first transaction, after the first episodes, or after
    /// the mappings.
    static func reached(_ variant: Variant, call: Int, store: FeedLibraryStore) async throws -> Bool {
        let (hidden, mappings) = try await store.withDatabaseForTesting { database in
            (try database.scalar("SELECT count(*) FROM ntp_hidden_episodes"), try database.scalar("SELECT count(*) FROM ntp_staging WHERE kind = 'episodes'"))
        }
        switch variant {
        case .beforeFirstBatch: return call == 1 && hidden == 0
        case .afterFirstEpisodes, .crash: return hidden > 0 && mappings == 0
        case .afterMappings, .relaunch: return mappings > 0
        case .kept: return false
        }
    }

    @Test(arguments: Variant.allCases) func aRefreshDuringStagingShowsEachEpisodeOnce(_ variant: Variant) async throws {
        let expected = try await Self.reference.value
        try await ExchangeWorld.run { world in
            let (a, c, feed, podcast) = try await Self.world(world)
            let store = a.store
            let calls = ServerLargeUnitTests.Calls(), refreshed = PlayingFlag(), stopped = PlayingFlag()
            let seen = Box()
            await a.engine.setBeforeStagingBatch {
                let call = calls.next()
                if refreshed.value, variant == .crash || variant == .relaunch, !stopped.value {
                    stopped.value = true
                    throw ServerExchangePushPullTests.InjectedCrash()
                }
                guard !refreshed.value, try await Self.reached(variant, call: call, store: store) else { return }
                refreshed.value = true
                seen.stagedBefore = Int(try await store.withDatabaseForTesting { try $0.scalar("SELECT count(*) FROM ntp_hidden_episodes") })
                if variant == .relaunch { return }
                try await Discovery.refresh(a, feed)
                try await Self.expectShownOnce(store, feed, "\(variant) right after the refresh")
                seen.afterRefresh = try await Self.shown(store, feed)
            }
            await a.engine.setBeforePublish {
                if refreshed.value, variant == .crash, !stopped.value {
                    stopped.value = true
                    throw ServerExchangePushPullTests.InjectedCrash()
                }
                try await Self.expectShownOnce(store, feed, "\(variant) before the publication")
            }
            switch variant {
            case .beforeFirstBatch, .afterFirstEpisodes, .afterMappings:
                let report = await a.engine.exchange()
                seen.note(report)
            case .kept:
                // In the foreground: a podcast setting changed once everything is staged keeps the unit for the pause.
                a.foreground.value = true
                await a.engine.setBeforeStagingBatch(nil)
                let changed = PlayingFlag()
                await a.engine.setBeforePublish {
                    guard !changed.value else { return try await Self.expectShownOnce(store, feed, "kept, before the publication") }
                    changed.value = true
                    try await store.updatePreferences(feedID: feed) { $0.keepUpdated = false }
                }
                let waiting = await a.engine.exchange()
                #expect(waiting.error == nil && waiting.appliedUnits == 0, "kept for the pause: \(waiting)")
                seen.stagedBefore = Int(try await store.withDatabaseForTesting { try $0.scalar("SELECT count(*) FROM ntp_hidden_episodes") })
                try await Discovery.refresh(a, feed)
                try await Self.expectShownOnce(store, feed, "kept, right after the refresh")
                seen.afterRefresh = try await Self.shown(store, feed)
                seen.note(await a.engine.exchange())
                try await Self.expectShownOnce(store, feed, "kept, an exchange later in the foreground")
                a.foreground.value = false
                seen.note(await a.engine.exchange())
            case .crash:
                let crashed = await a.engine.exchange()
                #expect(crashed.error == "InjectedCrash()", "\(crashed)")
                try await a.relaunch()
                #expect(try a.rows("SELECT count(*) > 0 FROM ntp_hidden_episodes") == [["1"]], "the abandoned staging is still there")
                try await Self.expectShownOnce(a.store, feed, "after the crash")
                seen.note(await a.engine.exchange())
            case .relaunch:
                let crashed = await a.engine.exchange()
                #expect(crashed.error == "InjectedCrash()", "\(crashed)")
                try await a.relaunch()
                #expect(try a.rows("SELECT count(*) > 0 FROM ntp_hidden_episodes") == [["1"]], "the abandoned staging is still there")
                try await Discovery.refresh(a, feed)
                try await Self.expectShownOnce(a.store, feed, "relaunch, right after the refresh")
                seen.afterRefresh = try await Self.shown(a.store, feed)
                seen.note(await a.engine.exchange())
            }
            print("STAGED-REFRESH \(variant): staged before the refresh \(seen.stagedBefore), after the refresh \(seen.afterRefresh.map(\.description) ?? "-"); report \(seen.report)")
            print("STAGED-REFRESH \(variant) log: \(try await a.engine.logEntries().filter { $0.kind == "apply" || $0.kind == "error" }.map(\.detail))")
            #expect(refreshed.value || variant == .kept, "the refresh ran during the staging")
            #expect(seen.errors.isEmpty, "\(variant): every exchange after the refresh completes: \(seen.errors)")
            // Published: every commit applied, each episode one row with its identity.
            let published = try await a.store.serverExchangeState().cursor?.seq ?? 0, commit = try await c.store.serverExchangeState().cursor?.seq ?? .max
            #expect(published >= commit, "\(variant): the unit is published (\(published), C's commit \(commit))")
            try await Self.expectShownOnce(a.store, feed, "\(variant) once published")
            try await Self.expectOneMappedRowPerEpisode(a, c, feed: feed, podcast: podcast)
            print("STAGED-REFRESH \(variant) published: \(try await Self.shown(a.store, feed))")
            try await Concurrency.converge(world, [a, c], "\(variant)")
            try await Self.expectOneMappedRowPerEpisode(a, c, feed: feed, podcast: podcast)
            let after = try await Self.shown(a.store, feed)
            print("STAGED-REFRESH \(variant) converged: \(after)")
            let differing = after.episodes.filter { expected.episodes[$0.key] != $0.value }.prefix(5).map { "\($0.key): \($0.value) vs \(String(describing: expected.episodes[$0.key]))" }
            #expect(after == expected, "\(variant): what a person sees differs from the refresh after the unit: \(after) vs \(expected); \(differing)")
            #expect(after.episodes["st-\(Self.renamed)"]?.title == "st \(Self.renamed) renamed", "the refresh's observation is kept")
        }
    }

    final class Box: @unchecked Sendable {
        var stagedBefore = 0
        var afterRefresh: Shown?
        var report = ""
        var errors: [String] = []
        func note(_ report: ServerExchangeReport) {
            self.report += "\(report) / "
            if let error = report.error { errors.append(error) }
        }
    }
}
