import Foundation
import Testing
@testable import NotTennaPodCore

/// Work the server refuses as too large (PROTOCOL §6.13) against the pinned server: what is kept stays this device's
/// through a relaunch and a real Force full synchronization, and what a removal ends is never sent.
@Suite(.serialized) struct ServerRefusedWorkExchangeTests {
    typealias Agreement = ServerExchangeAgreementTests
    typealias Concurrency = ServerExchangeConcurrencyTests
    typealias Scenario = ServerPlaybackScenarioTests
    typealias Refused = ServerOwedReplayRefusedExchangeTests

    enum Kind: String, CaseIterable, CustomStringConvertible, Sendable {
        case session, transition, queueAddition
        var description: String { rawValue }
    }

    // MARK: - Kept work through a relaunch and a Force full synchronization

    /// Refused, then "Keep only on this device", then a relaunch and a real Force full synchronization: the work is not
    /// listed and never sent, its effect here stays (the listening's history, the queue membership out of the Inbox), a
    /// fresh attachment does not have it, and a later history clear covers kept listening.
    @Test(arguments: Kind.allCases) func keptWorkOfEachKeepableKindLastsThroughARelaunchAndAForceFull(kind: Kind) async throws {
        try await ExchangeWorld.run(feeds: ["/one.xml": ("One", "one", 3)]) { w in
            w.setResponse("/one.xml", .init(headers: ["Content-Type": "application/rss+xml"], body: Data(Refused.document().utf8)))
            let a = try await w.attach("A")
            let feed = try await a.store.insert(Refused.fetched(w.url("one.xml")))
            try await Agreement.waitForCatalog(a, feedID: feed.id)
            let large = try #require(feed.episodes.first { $0.details.identifier == "one-3" }).id
            let small = try #require(feed.episodes.first { $0.details.identifier == "one-1" }).id
            let wire = try #require(try await a.store.wireEpisodeForTesting(large))
            // Queued while every fact fits, so a play load adds nothing (only the queue-add kind adds by playing).
            if kind != .queueAddition { _ = try await a.store.enqueue([large, small]) }
            await a.store.setServerFactBoundForTesting(Refused.smallBound)
            let player = StorePlayer(a.store, realTime: ())
            let types: Set<String>
            switch kind {
            case .session:
                try await player.load(large); try await player.play(); try await player.listen(10); try await player.pause()
                types = RefusedWork.listening
            case .transition:
                try await player.load(large); try await player.load(small)
                types = ["episode.leave"]
            case .queueAddition:
                _ = try await a.store.beginPlayback(episodeID: large)
                try await a.store.replayOwedFacts()
                types = ["queue.add"]
            }
            #expect(try await a.store.refusedWorkViewsForTesting().count == 1)
            try await a.store.keepRefusedWorkForTesting(at: 0)
            #expect(try await a.store.refusedWorkViewsForTesting().isEmpty)
            let history = try await a.store.episode(id: large)?.userState.lastPlayedHistoryMilliseconds
            try await a.relaunch()
            await a.exchange()
            await a.engine.requestFullSynchronization()
            _ = await a.engine.forceFullSynchronization()
            await a.exchange()
            #expect(try await a.store.refusedWorkViewsForTesting().isEmpty, "not listed")
            let sent = try a.rows("SELECT CAST(fact AS TEXT) FROM ntp_outbox").compactMap { try $0[0].map { try ContractJSON.decode($0) } }
            #expect(!sent.contains { types.contains($0["type"]?.stringValue ?? "") && "\($0)".contains(wire) }, "never sent")
            switch kind {
            case .session, .transition:
                let now = try await a.store.episode(id: large)?.userState.lastPlayedHistoryMilliseconds
                #expect(history != nil && now == history, "its history stays this device's")
                _ = try await a.store.clearPlaybackHistory()
                #expect(try await a.store.pendingListeningForTesting(large).history == nil, "a later clear covers it")
            case .queueAddition:
                #expect(try await a.store.queue().map(\.id).contains(large), "it stays in this device's queue")
                #expect(try await a.store.episode(id: large)?.userState.playState != .new, "out of the Inbox")
                let fresh = try await w.attach("fresh")
                #expect(!(try await fresh.view().queue.contains(wire)), "the server never had it queued")
                await fresh.close()
            }
        }
    }

    // MARK: - Refused work of a held episode whose podcast another phone removes

    /// B's player holds an episode with kept listening, a refused leave and a refused queue add; A removes its podcast.
    /// Everything of the held episode goes with the removal on B: nothing is listed and nothing of it is sent, and once
    /// the player lets the episode go both phones equal a fresh attachment.
    @Test func keptListeningARefusedLeaveAndARefusedQueueAddOfAHeldEpisodeGoWithItsRemoval() async throws {
        try await ExchangeWorld.run { world in
            let (a, b, feedA, ids, _) = try await Concurrency.twoPhones(world)
            for _ in 0..<2 { await a.exchange(); await b.exchange() }
            let held = try await Concurrency.same(ids[0], from: a, on: b)
            let other = try await Concurrency.same(ids[1], from: a, on: b)
            let wire = try #require(try await b.store.wireEpisodeForTesting(held))
            _ = try await b.store.removeFromQueue([held])
            _ = try await b.store.enqueue([other])
            let player = StorePlayer(b.store, realTime: ())
            await b.store.setServerFactBoundForTesting(400)
            try await player.load(held)                         // its play load's queue add is too large...
            try await b.store.replayOwedFacts()                 // ...and refused by the replay
            try await player.load(other)                        // its leave is refused
            await b.store.setServerFactBoundForTesting(nil)
            try await player.load(held)                         // (the other episode's leave fits)
            await b.store.setServerFactBoundForTesting(400)
            try await player.play(); try await player.listen(10); try await player.pause()   // its session is refused
            let listed = try await b.store.refusedWorkViewsForTesting()
            #expect(listed.map(\.variant) == [.listening, .listening, .queueAddition], "\(listed)")
            try await b.store.keepRefusedWorkForTesting(at: 0)  // the session, the newest
            #expect(try await b.store.refusedWorkViewsForTesting().map(\.variant) == [.listening, .queueAddition])
            let mark = b.transport.requests.count
            _ = try await a.store.requestFeedDeletion(feedID: feedA.id)
            await a.exchange()
            await b.exchange()
            #expect(try await b.store.refusedWorkViewsForTesting().isEmpty, "everything of the held episode goes with its removal")
            let pushed = Scenario.pushed(b, since: mark).compactMap { $0["fact"] }
            #expect(!pushed.contains { ["session.start", "session.checkpoint", "session.end", "session.finalize", "episode.leave", "queue.add"]
                .contains($0["type"]?.stringValue ?? "") && "\($0)".contains(wire) }, "nothing of it is sent")
            await b.store.setServerFactBoundForTesting(nil)
            player.skipKeepsEpisode = true
            _ = try await player.end(.skipped)
            await b.engine.releasePins()
            #expect(try await b.store.refusedWorkViewsForTesting().isEmpty)
            try await Concurrency.converge(world, [a, b], "held refused work")
        }
    }

    // MARK: - Refused or kept listening of a removed episode

    enum Removal: String, CaseIterable, CustomStringConvertible, Sendable {
        /// The podcast removed on this phone, or on another.
        case local, remote
        /// A refresh with "remove unlisted" whose feed no longer lists the two episodes. In a server library the server's
        /// catalog lists a podcast's episodes, so a refresh removes none (`serverMerge`): they and their work stay.
        case refresh
        var description: String { rawValue }
    }

    nonisolated static let deletions: [(kept: Bool, fits: Bool, removal: Removal)] = [false, true].flatMap { kept in
        [false, true].flatMap { fits in Removal.allCases.map { (kept, fits, $0) } }
    }

    /// A podcast whose second and third episodes have titles that make every fact naming them too large for the small bound.
    static func oversizedOne(_ url: String) -> FetchedFeed {
        let items = (1...3).map { number in
            ParsedEpisode(identifier: "one-\(number)", title: number == 1 ? "One 1" : "One \(number) " + String(repeating: "and so on ", count: 600),
                          publicationDate: Date(timeIntervalSince1970: 1_760_000_000 + Double(number) * 86_400),
                          media: ParsedMedia(url: "https://media.example/one-\(number).mp3", size: 1_000, durationMilliseconds: 0))
        }
        return FetchedFeed(feed: ParsedFeed(format: .rss, title: "One", episodes: items), source: url, responseURL: URL(string: url)!,
                           validator: nil, permanentRedirectURL: nil).cataloged
    }

    /// A session and a leave of two episodes, both refused (or kept, `kept`), and listening of another podcast's episode
    /// the recording could not record yet (`export_owed`). The bound is restored (`fits`) or not; then the podcast is
    /// removed, on this phone or another, while the player holds the other episode. Nothing of the refused or kept work
    /// is numbered or sent, in the removal's transaction or later; nothing of it is listed or holds back a history clear
    /// or statistics reset, also after a relaunch; the other episode's listening is sent. A refresh that no longer lists
    /// the two episodes leaves them: nothing of their work is numbered in its recording or later, refused work stays
    /// listed and a history clear waits for it, kept work stays this device's, and the other episode's listening is sent.
    @Test(arguments: Self.deletions) func aDeletedEpisodesRefusedOrKeptListeningIsNeverSent(kept: Bool, fits: Bool, removal: Removal) async throws {
        try await ExchangeWorld.run(feeds: ["/one.xml": ("One", "one", 3), "/two.xml": ("Two", "two", 2)]) { w in
            let a = try await w.attach("A")
            let one = try await a.store.insert(Self.oversizedOne(w.url("one.xml")))
            try await Agreement.waitForCatalog(a, feedID: one.id)
            let two = try await a.store.insert(Agreement.fetched(w.url("two.xml"), title: "Two", prefix: "two", count: 2))
            try await Agreement.waitForCatalog(a, feedID: two.id)
            let session = try #require(one.episodes.first { $0.details.identifier == "one-2" }).id
            let leave = try #require(one.episodes.first { $0.details.identifier == "one-3" }).id
            let other = try #require(two.episodes.first { $0.details.identifier == "two-1" }).id
            let wires = [try #require(try await a.store.wireEpisodeForTesting(session)), try #require(try await a.store.wireEpisodeForTesting(leave))]
            let otherWire = try #require(try await a.store.wireEpisodeForTesting(other))
            // Queued while every fact fits, so the play loads below add nothing.
            _ = try await a.store.enqueue([leave, session, other])
            await a.store.setServerFactBoundForTesting(Refused.smallBound)
            let player = StorePlayer(a.store, realTime: ())
            try await player.load(leave)
            try await player.load(session)
            try await player.play(); try await player.listen(10); try await player.pause()
            await a.store.injectRecorderFailure(after: 1)
            try await player.load(other); try await player.play(); try await player.listen(10); try await player.pause()
            await a.store.injectRecorderFailure(after: nil)
            #expect(try await a.store.serverExportOwedForTesting(), "the other episode's listening is owed")
            #expect(try await a.store.refusedWorkViewsForTesting().map(\.variant) == [.listening, .listening])
            if kept {
                try await a.store.keepRefusedWorkForTesting(at: 0)
                try await a.store.keepRefusedWorkForTesting(at: 0)
            }
            if fits { await a.store.setServerFactBoundForTesting(nil) }
            func sent() throws -> [ContractJSON] { try RefusedWork.numbered(a) }
            let listening: Set<String> = RefusedWork.listening
            func ofRemoved(_ facts: [ContractJSON]) -> [ContractJSON] {
                facts.filter { fact in listening.contains(fact["type"]?.stringValue ?? "") && wires.contains { "\(fact)".contains($0) } }
            }
            switch removal {
            case .local:
                _ = try await a.store.requestFeedDeletion(feedID: one.id)
            case .remote:
                let c = try await w.attach("C")
                let podcast = try #require(try await a.store.podcastOfFeedForTesting(one.id))
                _ = try await c.store.requestFeedDeletion(feedID: try await Concurrency.feed(of: podcast, on: c))
                await c.exchange()
                await a.exchange()
                try await a.store.setFavorite(episodeID: other, favorite: true)
                await c.close()
            case .refresh:
                var options = FeedRefreshOptions()
                options.removeUnlistedItems = true
                _ = try await a.store.applyRefresh(Agreement.fetched(w.url("one.xml"), title: "One", prefix: "one", count: 1), feedID: one.id,
                                                   options: options)
                #expect(ofRemoved(try sent()).isEmpty, "nothing of their refused or kept listening is numbered in the refresh's recording")
                try await a.store.setFavorite(episodeID: other, favorite: true)
            }
            #expect(ofRemoved(try sent()).isEmpty, "nothing of the removed episodes' refused or kept listening is numbered")
            #expect(try sent().contains { $0["type"]?.stringValue == "session.start" && "\($0)".contains(otherWire) }, "the other listening is sent")
            let store = a.store
            // What stays listed: nothing of removed episodes; after a refresh, the refused work (kept work is never listed).
            let stays: [RefusedWorkView.Variant] = removal == .refresh && !kept ? [.listening, .listening] : []
            if removal == .refresh {
                let sessionEpisode = try await store.episode(id: session), leaveEpisode = try await store.episode(id: leave)
                #expect(sessionEpisode != nil && leaveEpisode != nil, "the refresh leaves the episodes")
                #expect(try await store.refusedWorkViewsForTesting().map(\.variant) == stays, "refused work stays listed, kept work this device's")
                #expect(await RefusedWork.blocked { _ = try await store.clearPlaybackHistory() } == !kept, "a history clear waits for refused listening only")
            } else {
                #expect(try await store.refusedWorkViewsForTesting().isEmpty, "nothing of the removed episodes is listed")
                #expect(!(await RefusedWork.blocked { _ = try await store.clearPlaybackHistory() }), "a history clear goes through")
                #expect(!(await RefusedWork.blocked { try await store.resetPlayedDurationStatistics() }), "a statistics reset goes through")
            }
            try await a.relaunch()
            try await a.store.setFavorite(episodeID: other, favorite: false)
            await a.exchange()
            #expect(ofRemoved(try sent()).isEmpty, "nor after a relaunch")
            #expect(try await a.store.refusedWorkViewsForTesting().map(\.variant) == stays, "listed after a relaunch as before it")
        }
    }
}
