import Foundation
import Testing
@testable import NotTennaPodCore

/// What Needs attention shows of one piece of work the server refuses as too large (PROTOCOL §6.13), whatever stores it:
/// its variant (the words a person reads), its title, and whether "Keep only on this device" is offered.
struct RefusedWorkView: Equatable, CustomStringConvertible {
    enum Variant: String, Equatable { case listening, queueAddition, podcastChange }
    var variant: Variant
    var title: String?
    var keepable: Bool

    init(_ variant: Variant, _ title: String?) {
        self.variant = variant; self.title = title
        keepable = variant != .podcastChange
    }

    var description: String { "\(variant.rawValue)(\(title.map { String($0.prefix(24)) } ?? "nil"))" }
}

extension FeedLibraryStore {
    /// Needs attention's refused work, newest first, beside the model's items that Keep and Dismiss take.
    func refusedWorkForTesting() throws -> [(view: RefusedWorkView, item: ServerAttentionItem)] {
        var result: [(view: RefusedWorkView, item: ServerAttentionItem)] = []
        for item in try serverAttentionItems() {
            guard case .refusedWork(let work, let title) = item.kind else { continue }
            let variant: RefusedWorkView.Variant = switch work {
            case .listening: .listening
            case .queueAddition: .queueAddition
            case .podcastChange: .podcastChange
            }
            var view = RefusedWorkView(variant, title)
            view.keepable = work.keepable
            result.append((view, item))
        }
        return result
    }

    func refusedWorkViewsForTesting() throws -> [RefusedWorkView] { try refusedWorkForTesting().map(\.view) }

    /// "Keep only on this device" on the listed refused item at `index`.
    func keepRefusedWorkForTesting(at index: Int = 0) throws {
        try keepRefusedWork(refusedWorkForTesting()[index].item)
    }

    /// "Dismiss" asked for the listed refused item at `index`.
    func dismissRefusedWorkForTesting(at index: Int = 0) throws {
        try dismissServerAttention(refusedWorkForTesting()[index].item)
    }

    /// "Try again" on the store, as Synchronize now runs it: every refusal is tried once more. Returns whether there was any.
    @discardableResult
    func retryRefusedWorkForTesting() throws -> Bool { try retryRefusedWork() }
}

/// Helpers of the refused-work tests.
enum RefusedWork {
    /// As `ServerOwedReplayTests.largeTitle` and `smallBound`: a title that makes every fact naming its episode too large for
    /// the bound.
    static let largeTitle = "Episode 3 " + String(repeating: "and so on ", count: 600)
    static let bound = 3_000
    /// The playback facts (`ServerPlaybackRecorderTests.playback`).
    static let listening: Set<String> = ["session.start", "session.checkpoint", "session.end", "session.finalize", "episode.leave"]

    /// Whether `body` was refused because it would cut listening the server refused (PROTOCOL §6.13).
    static func blocked(isolation: isolated (any Actor)? = #isolation, _ body: () async throws -> Void) async -> Bool {
        do { try await body(); return false }
        catch ServerRecordingError.cutBlockedByRefusedListening { return true }
        catch { Issue.record("unexpected: \(error)"); return false }
    }

    /// The facts of `types` naming the wire episode `wire`.
    static func facts(_ fixture: ServerLibraryFixture, _ types: Set<String>, naming wire: String) throws -> [ServerLibraryFixture.Fact] {
        try fixture.outbox().filter { types.contains($0.type) && $0.episodeIDs.contains(wire) }
    }

    /// The wire ID the account gives the local episode (its podcast and GUID), whether or not a fact named it yet.
    static func wire(_ fixture: ServerLibraryFixture, _ store: FeedLibraryStore, _ episode: Int64) async throws -> String {
        let guid = try #require(try await store.episode(id: episode)?.details.identifier)
        let podcast = try #require(try fixture.rows("SELECT p.podcast_id FROM episodes e JOIN ntp_podcasts p ON p.feed_id = e.feed_id WHERE e.id = \(episode)").first?.first ?? nil)
        return try fixture.expectedEpisodeID(podcast: podcast, guid: guid)
    }

    /// Every fact `phone` numbered, once each: those it pushed (once applied they leave the outbox) and those still queued.
    static func numbered(_ phone: ExchangePhone) throws -> [ContractJSON] {
        let pushed = phone.transport.requests.filter { $0.path == "v1/push" }.flatMap { $0.body?["operations"]?.arrayValue ?? [] }.compactMap { $0["fact"] }
        let queued = try phone.rows("SELECT CAST(fact AS TEXT) FROM ntp_outbox").compactMap { try $0[0].map { try ContractJSON.decode($0) } }
        var seen = Set<String>()
        return (pushed + queued).filter { seen.insert($0["op_id"]?.stringValue ?? "").inserted }
    }

    /// The facts of `author` in author order.
    static func chain(_ fixture: ServerLibraryFixture, author: String) throws -> [ServerLibraryFixture.Fact] {
        try fixture.outbox().filter { $0.json["author_id"]?.stringValue == author }
            .sorted { ($0.json["author_seq"]?.integerValue ?? 0) < ($1.json["author_seq"]?.integerValue ?? 0) }
    }

    /// Whether the facts' author positions follow one another without a gap.
    static func contiguous(_ facts: [ServerLibraryFixture.Fact]) -> Bool {
        let seqs = facts.compactMap { $0.json["author_seq"]?.integerValue }
        return zip(seqs, seqs.dropFirst()).allSatisfy { $1 == $0 + 1 }
    }

    /// A registered podcast whose third episode has a title that makes every fact naming it too large for `bound`.
    static func oversizedPodcast(_ fixture: ServerLibraryFixture) async throws -> (feed: LibraryFeed, small: [Int64], large: Int64) {
        var fetched = ServerLibraryFixture.fetched(count: 3)
        fetched.feed.episodes[2].title = largeTitle
        fetched.recatalog()
        let feed = try await fixture.subscribeRegistered(fetched).feed
        let large = try #require(feed.episodes.first { $0.details.identifier == "guid-3" }).id
        return (feed, feed.episodes.map(\.id).filter { $0 != large }.sorted(), large)
    }

    /// A play load's queue add of the large episode, refused by the replay and listed.
    static func refusedQueueAdd() async throws -> (fixture: ServerLibraryFixture, small: [Int64], large: Int64) {
        let fixture = try await ServerLibraryFixture()
        let (_, small, large) = try await oversizedPodcast(fixture)
        let store = fixture.store
        await store.setServerFactBoundForTesting(bound)
        _ = await store.takeServerDiagnostics()
        try await ServerOwedReplayTests.setCursor(store)
        _ = try await store.beginPlayback(episodeID: large)
        try await store.replayOwedFacts()
        return (fixture, small, large)
    }

    /// A podcast added while its registration is pending, the large episode a favorite (a draft). With `session`, the
    /// first small episode is also played then, so its facts are drafts on the registration's author after the favorite.
    /// The bound falls and the registration resolves: the favorite is refused and what follows it on the chain waits.
    static func refusedDraftChain(_ fixture: ServerLibraryFixture, session: Bool) async throws
        -> (feed: LibraryFeed, registration: String, author: String, small: [Int64], large: Int64, player: StorePlayer) {
        let store = fixture.store
        var fetched = ServerLibraryFixture.fetched(count: 3)
        fetched.feed.episodes[2].title = largeTitle
        fetched.recatalog()
        let feed = try await store.insert(fetched)
        let large = try #require(feed.episodes.first { $0.details.identifier == "guid-3" }).id
        let small = feed.episodes.map(\.id).filter { $0 != large }.sorted()
        let registration = try fixture.registrationOp(feedID: feed.id)
        let author = try #require(try fixture.rows("SELECT author_id FROM ntp_registrations WHERE op_id = '\(registration)'").first?.first ?? nil)
        try await store.setFavorite(episodeID: large, favorite: true)
        let player = StorePlayer(store)
        if session { try await player.load(small[0]); try await player.play(); try await player.listen(10); try await player.pause() }
        await store.setServerFactBoundForTesting(bound)
        let ids = try fixture.created(registration)
        try await store.resolveRegistration(opID: registration, .init(podcastID: ids.podcast, generationID: ids.generation, mode: "created", decisionID: nil))
        return (feed, registration, author, small, large, player)
    }

    /// The person removes the large episode from the queue: its `queue.remove` names the episode, so it is recorded while
    /// every fact fits (under the small bound the removal itself is refused, `factTooLarge`), then the bound falls again.
    static func removeFromQueue(_ store: FeedLibraryStore, _ episode: Int64) async throws {
        await store.setServerFactBoundForTesting(nil)
        _ = try await store.removeFromQueue([episode])
        await store.setServerFactBoundForTesting(bound)
    }

    static func drafts(_ fixture: ServerLibraryFixture, registration: String) throws -> [ServerLibraryFixture.Draft] {
        try fixture.drafts().filter { $0.registration == registration }
    }
}

/// Work the server refuses as too large (PROTOCOL §6.13), one lifecycle whatever its kind: refused work is listed and
/// tried again only when the person asks; kept work is this device's own and never sent; work whose subject goes ends
/// with it.
@MainActor @Suite(.serialized) struct ServerRefusedWorkTests {
    enum Kind: String, CaseIterable, CustomStringConvertible, Sendable {
        case session, transition, queueAddition, draft
        var description: String { rawValue }
    }

    // MARK: - A refusal of each kind survives a relaunch

    /// Refused, then the app is relaunched: the item is listed as before, nothing of it is numbered, a history clear still
    /// waits for refused listening, and a draft chain still holds back what its author records later; Try again after the
    /// relaunch sends it once it fits, and the item goes.
    @Test(arguments: Kind.allCases) func aRefusalOfEachKindSurvivesARelaunch(kind: Kind) async throws {
        switch kind {
        case .session: try await Self.aRefusedSessionSurvivesARelaunch()
        case .transition: try await Self.aRefusedLeaveSurvivesARelaunch()
        case .queueAddition: try await Self.aRefusedQueueAddSurvivesARelaunch()
        case .draft: try await Self.aRefusedDraftSurvivesARelaunch()
        }
    }

    private static func aRefusedSessionSurvivesARelaunch() async throws {
        let (fixture, small, large) = try await ServerOwedReplayTests.oversizedEpisode()
        var store = fixture.store
        do {
            var player = StorePlayer(store)
            try await player.load(large); try await player.play(); try await player.listen(65); try await player.pause()
            let wire = try #require(try fixture.wireID(large))
            let listed = try await store.refusedWorkViewsForTesting()
            #expect(listed == [RefusedWorkView(.listening, RefusedWork.largeTitle)])
            player = try await player.relaunch(fixture.url)
            store = player.store
            let reopened = store
            await reopened.setServerFactBoundForTesting(RefusedWork.bound)
            #expect(try await reopened.refusedWorkViewsForTesting() == listed, "listed after the relaunch")
            try await reopened.setFavorite(episodeID: small[0], favorite: true)
            #expect(try RefusedWork.facts(fixture, RefusedWork.listening, naming: wire).isEmpty, "nothing of it is numbered")
            #expect(await RefusedWork.blocked { _ = try await reopened.clearPlaybackHistory() }, "a history clear still waits for it")
            await reopened.setServerFactBoundForTesting(nil)
            #expect(try await reopened.retryRefusedWorkForTesting())
            let facts = try RefusedWork.facts(fixture, RefusedWork.listening, naming: wire)
            #expect(facts.first?.type == "session.start" && facts.count >= 2, "\(facts.map(\.type))")
            #expect(try await reopened.refusedWorkViewsForTesting().isEmpty)
            #expect(!(await RefusedWork.blocked { _ = try await reopened.clearPlaybackHistory() }))
            try await store.close(); await fixture.close()
        } catch { try? await store.close(); await fixture.close(); throw error }
    }

    private static func aRefusedLeaveSurvivesARelaunch() async throws {
        let (fixture, small, large) = try await ServerOwedReplayTests.oversizedEpisode()
        var store = fixture.store
        do {
            var player = StorePlayer(store)
            try await player.load(large)
            try await player.load(small[0])
            let wire = try #require(try fixture.wireID(large))
            let listed = try await store.refusedWorkViewsForTesting()
            #expect(listed == [RefusedWorkView(.listening, RefusedWork.largeTitle)])
            player = try await player.relaunch(fixture.url)
            store = player.store
            let reopened = store
            await reopened.setServerFactBoundForTesting(RefusedWork.bound)
            #expect(try await reopened.refusedWorkViewsForTesting() == listed, "listed after the relaunch")
            try await reopened.setFavorite(episodeID: small[1], favorite: true)
            #expect(try RefusedWork.facts(fixture, ["episode.leave"], naming: wire).isEmpty, "nothing of it is numbered")
            #expect(await RefusedWork.blocked { _ = try await reopened.clearPlaybackHistory() }, "a history clear still waits for it")
            await reopened.setServerFactBoundForTesting(nil)
            #expect(try await reopened.retryRefusedWorkForTesting())
            #expect(try RefusedWork.facts(fixture, ["episode.leave"], naming: wire).count == 1)
            #expect(try await reopened.refusedWorkViewsForTesting().isEmpty)
            try await store.close(); await fixture.close()
        } catch { try? await store.close(); await fixture.close(); throw error }
    }

    private static func aRefusedQueueAddSurvivesARelaunch() async throws {
        let (fixture, small, large) = try await RefusedWork.refusedQueueAdd()
        var store = fixture.store
        do {
            let wire = try #require(try fixture.wireID(large))
            let listed = try await store.refusedWorkViewsForTesting()
            #expect(listed == [RefusedWorkView(.queueAddition, RefusedWork.largeTitle)])
            try await store.close()
            store = try FeedLibraryStore(url: fixture.url)
            let reopened = store
            await reopened.setServerFactBoundForTesting(RefusedWork.bound)
            #expect(try await reopened.refusedWorkViewsForTesting() == listed, "listed after the relaunch")
            try await reopened.replayOwedFacts()
            try await reopened.setFavorite(episodeID: small[0], favorite: true)
            #expect(try RefusedWork.facts(fixture, ["queue.add"], naming: wire).isEmpty, "nothing of it is numbered")
            #expect(try await reopened.queue().map(\.id).contains(large), "it stays in this device's queue")
            await reopened.setServerFactBoundForTesting(nil)
            // Once it would fit, a replay of other owed work still leaves it to Try again.
            await reopened.injectRecorderFailure(after: 1)
            _ = try await reopened.beginPlayback(episodeID: small[1])
            await reopened.injectRecorderFailure(after: nil)
            try await reopened.replayOwedFacts()
            let otherWire = try await RefusedWork.wire(fixture, reopened, small[1])
            #expect(try RefusedWork.facts(fixture, ["queue.add"], naming: otherWire).count == 1, "the other add replays")
            #expect(try RefusedWork.facts(fixture, ["queue.add"], naming: wire).isEmpty, "a replay never sends it")
            #expect(try await reopened.refusedWorkViewsForTesting() == listed)
            #expect(try await reopened.retryRefusedWorkForTesting())
            try await reopened.replayOwedFacts()
            #expect(try RefusedWork.facts(fixture, ["queue.add"], naming: wire).count == 1)
            #expect(try await reopened.refusedWorkViewsForTesting().isEmpty)
            #expect(try fixture.rows("SELECT count(*) FROM ntp_owed") == [["0"]])
            try await store.close(); await fixture.close()
        } catch { try? await store.close(); await fixture.close(); throw error }
    }

    private static func aRefusedDraftSurvivesARelaunch() async throws {
        let fixture = try await ServerLibraryFixture()
        var store = fixture.store
        do {
            let chain = try await RefusedWork.refusedDraftChain(fixture, session: true)
            let listed = try await store.refusedWorkViewsForTesting()
            #expect(listed == [RefusedWorkView(.podcastChange, "Show")])
            let waiting = try RefusedWork.drafts(fixture, registration: chain.registration)
            #expect(waiting.first?.type == "favorite.set" && waiting.count >= 2, "\(waiting.map(\.type))")
            let numbered = try RefusedWork.chain(fixture, author: chain.author).count
            let player = try await chain.player.relaunch(fixture.url)
            store = player.store
            let reopened = store
            await reopened.setServerFactBoundForTesting(RefusedWork.bound)
            #expect(try await reopened.refusedWorkViewsForTesting() == listed, "listed after the relaunch")
            // The restored player moves on: the finalization of the session of the earlier opening is its author's next
            // fact, so it joins the chain behind the refused draft.
            _ = try await player.end(.switched)
            let after = try RefusedWork.drafts(fixture, registration: chain.registration)
            #expect(after.count == waiting.count + 1 && after.last?.type == "session.finalize", "\(after.map(\.type))")
            #expect(try RefusedWork.chain(fixture, author: chain.author).count == numbered, "nothing of the chain is numbered")
            await reopened.setServerFactBoundForTesting(nil)
            #expect(try await reopened.retryRefusedWorkForTesting())
            #expect(try RefusedWork.drafts(fixture, registration: chain.registration).isEmpty)
            let sent = try RefusedWork.chain(fixture, author: chain.author)
            let types = sent.suffix(after.count).map(\.type)
            #expect(types.first == "favorite.set" && types.last == "session.finalize" && RefusedWork.contiguous(sent), "\(types)")
            #expect(try await reopened.refusedWorkViewsForTesting().isEmpty)
            try await store.close(); await fixture.close()
        } catch { try? await store.close(); await fixture.close(); throw error }
    }

    /// A session played while its podcast's registration is pending is refused (on the registration's author), and the
    /// registration's favorite draft is refused when it resolves. Try again sends both, in author order: the chain's
    /// drafts first, then the session's facts after them, whichever kind is tried first.
    @Test func aRefusedSessionAndARefusedDraftOnOneAuthorAreSentInAuthorOrder() async throws {
        let fixture = try await ServerLibraryFixture()
        do {
            let (author, large) = try await Self.refusedSessionAndDraftOnOneAuthor(fixture)
            let store = fixture.store
            #expect(Set(try await store.refusedWorkViewsForTesting().map(\.variant)) == [.listening, .podcastChange])
            await store.setServerFactBoundForTesting(nil)
            #expect(try await store.retryRefusedWorkForTesting())
            let sent = try RefusedWork.chain(fixture, author: author)
            let types = sent.map(\.type)
            let favorite = try #require(types.firstIndex(of: "favorite.set"))
            let start = try #require(types.firstIndex(of: "session.start"))
            #expect(favorite < start && RefusedWork.contiguous(sent), "\(types)")
            #expect(sent[start].episodeIDs == [try #require(try fixture.wireID(large))])
            #expect(try await store.refusedWorkViewsForTesting().isEmpty)
            await fixture.close()
        } catch { await fixture.close(); throw error }
    }

    /// The favorite of the large episode while its podcast's registration is pending (a draft, under the normal bound);
    /// the bound falls, and the large episode is played: its session (the registration's author) is refused as it is
    /// made; the registration resolves and the favorite is refused. Returns the registration's author.
    static func refusedSessionAndDraftOnOneAuthor(_ fixture: ServerLibraryFixture) async throws -> (author: String, large: Int64) {
        let store = fixture.store
        var fetched = ServerLibraryFixture.fetched(count: 3)
        fetched.feed.episodes[2].title = RefusedWork.largeTitle
        fetched.recatalog()
        let feed = try await store.insert(fetched)
        let large = try #require(feed.episodes.first { $0.details.identifier == "guid-3" }).id
        let registration = try fixture.registrationOp(feedID: feed.id)
        let author = try #require(try fixture.rows("SELECT author_id FROM ntp_registrations WHERE op_id = '\(registration)'").first?.first ?? nil)
        try await store.setFavorite(episodeID: large, favorite: true)
        await store.setServerFactBoundForTesting(RefusedWork.bound)
        let player = StorePlayer(store)
        try await player.load(large); try await player.play(); try await player.listen(10); try await player.pause()
        let ids = try fixture.created(registration)
        try await store.resolveRegistration(opID: registration, .init(podcastID: ids.podcast, generationID: ids.generation, mode: "created", decisionID: nil))
        return (author, large)
    }

    // MARK: - What a refused draft offers

    /// A refused draft offers no Keep, and is never dismissed: both leave the item listed and its chain as it was.
    @Test func aRefusedDraftCanBeNeitherKeptNorDismissed() async throws {
        let fixture = try await ServerLibraryFixture()
        do {
            let store = fixture.store
            let chain = try await RefusedWork.refusedDraftChain(fixture, session: false)
            let listed = try await store.refusedWorkViewsForTesting()
            #expect(listed == [RefusedWorkView(.podcastChange, "Show")] && listed.first?.keepable == false)
            let drafts = try RefusedWork.drafts(fixture, registration: chain.registration).map(\.opID)
            let count = try fixture.outboxCount()
            try await store.keepRefusedWorkForTesting(at: 0)
            try await store.dismissRefusedWorkForTesting(at: 0)
            #expect(try await store.refusedWorkViewsForTesting() == listed)
            #expect(try RefusedWork.drafts(fixture, registration: chain.registration).map(\.opID) == drafts)
            #expect(try fixture.outboxCount() == count)
            await fixture.close()
        } catch { await fixture.close(); throw error }
    }

    /// A refused leave carries a history entry, not listening time: it holds back a history clear and a removal of its
    /// episode's history, never a statistics reset.
    @Test func aRefusedLeaveBlocksHistoryCutsButNotAStatisticsReset() async throws {
        let (fixture, small, large) = try await ServerOwedReplayTests.oversizedEpisode()
        do {
            let store = fixture.store
            let player = StorePlayer(store)
            try await player.load(large)
            try await player.load(small[0])
            #expect(try await store.refusedWorkViewsForTesting() == [RefusedWorkView(.listening, RefusedWork.largeTitle)])
            #expect(await RefusedWork.blocked { _ = try await store.clearPlaybackHistory() })
            #expect(await RefusedWork.blocked { _ = try await store.removeFromPlaybackHistoryWithUndo(large) })
            #expect(!(await RefusedWork.blocked { try await store.resetPlayedDurationStatistics() }), "a statistics reset goes through")
            await fixture.close()
        } catch { await fixture.close(); throw error }
    }

    // MARK: - Listening no record holds, of an episode deleted on this phone

    /// Listening of an episode the recording could not record yet (`export_owed`), its podcast then removed on this phone:
    /// the removal's own recording still sends it (the episode is named by what the removal deleted).
    @Test func ordinaryOwedListeningOfADeletedEpisodeIsStillExported() async throws {
        let fixture = try await ServerLibraryFixture()
        do {
            let store = fixture.store
            let feed = try await fixture.subscribeRegistered(ServerLibraryFixture.fetched(count: 2)).feed
            let episode = try #require(feed.episodes.first { $0.details.identifier == "guid-1" }).id
            let wire = try await RefusedWork.wire(fixture, store, episode)
            try await Self.owedListening(store, episode)
            _ = try await store.requestFeedDeletion(feedID: feed.id)
            #expect(try RefusedWork.facts(fixture, RefusedWork.listening, naming: wire).first?.type == "session.start", "sent by the removal")
            #expect(try await store.refusedWorkViewsForTesting().isEmpty)
            await fixture.close()
        } catch { await fixture.close(); throw error }
    }

    /// The same listening too large for the server, refused in the removal's own recording: its episode is gone, so nothing
    /// of it is listed or holds back a history clear.
    @Test func tooLargeOwedListeningOfADeletedEpisodeIsNotListed() async throws {
        let fixture = try await ServerLibraryFixture()
        do {
            let store = fixture.store
            let (feed, _, large) = try await RefusedWork.oversizedPodcast(fixture)
            let wire = try await RefusedWork.wire(fixture, store, large)
            try await Self.owedListening(store, large)
            await store.setServerFactBoundForTesting(RefusedWork.bound)
            _ = try await store.requestFeedDeletion(feedID: feed.id)
            #expect(try RefusedWork.facts(fixture, RefusedWork.listening, naming: wire).isEmpty, "too large: never numbered")
            // A refusal of a deleted episode's listening is never listed.
            #expect(try await store.refusedWorkViewsForTesting().isEmpty)
            #expect(!(await RefusedWork.blocked { _ = try await store.clearPlaybackHistory() }))
            await fixture.close()
        } catch { await fixture.close(); throw error }
    }

    /// The episode played, paused and left while every recording fails (a playback write still commits): its listening is
    /// owed (`export_owed`) and the player holds nothing of it.
    static func owedListening(_ store: FeedLibraryStore, _ episode: Int64) async throws {
        let player = StorePlayer(store)
        await store.injectRecorderFailure(after: 1)
        try await player.load(episode); try await player.play(); try await player.listen(20); try await player.pause()
        _ = try await player.end(.switched)
        await store.injectRecorderFailure(after: nil)
        #expect(try await store.serverExportOwedForTesting())
    }

    // MARK: - A refused queue add whose episode leaves the queue

    /// The episode of a refused queue add leaves the queue; the next ordinary write ends the refusal with it.
    @Test func aRefusedQueueAddEndsWhenItsEpisodeLeavesTheQueue() async throws {
        let (fixture, small, large) = try await RefusedWork.refusedQueueAdd()
        do {
            let store = fixture.store
            #expect(try await store.refusedWorkViewsForTesting() == [RefusedWorkView(.queueAddition, RefusedWork.largeTitle)])
            try await RefusedWork.removeFromQueue(store, large)
            try await store.setFavorite(episodeID: small[0], favorite: true)
            // A refused queue add whose episode left the queue ends with it.
            #expect(try await store.refusedWorkViewsForTesting().isEmpty)
            #expect(try fixture.rows("SELECT count(*) FROM ntp_owed") == [["0"]])
            await fixture.close()
        } catch { await fixture.close(); throw error }
    }

    /// The episode of a refused queue add leaves the queue and is played again while the bound still refuses it: its new
    /// add is the one tried, refused again and listed once, and another add owed in the same replay step is recorded.
    @Test func aReAddedEpisodesNewOwedAddIsTriedAndTheOthersAreRecorded() async throws {
        let (fixture, small, large) = try await RefusedWork.refusedQueueAdd()
        do {
            let store = fixture.store
            try await RefusedWork.removeFromQueue(store, large)
            _ = try await store.beginPlayback(episodeID: large)
            await store.injectRecorderFailure(after: 1)
            _ = try await store.beginPlayback(episodeID: small[0])
            await store.injectRecorderFailure(after: nil)
            let wire = try await RefusedWork.wire(fixture, store, small[0])
            let before = try fixture.outboxCount()
            try await store.replayOwedFacts()
            // A refused add beside a newer owed add of the same episode never stops the replay.
            let adds = try fixture.newFacts(after: before).filter { $0.type == "queue.add" }
            #expect(adds.map(\.episodeIDs) == [[wire]], "the other add of the step is recorded")
            #expect(try await store.refusedWorkViewsForTesting() == [RefusedWorkView(.queueAddition, RefusedWork.largeTitle)])
            #expect(try await store.queue().map(\.id).contains(large))
            await fixture.close()
        } catch { await fixture.close(); throw error }
    }

    // MARK: - A refused queue add and a placement of the same episode

    /// A refused queue add of episode E, then a play load under Keep sorted whose recording fails: every member, E included,
    /// is owed a placement. The replay records the new add and shows the placements: E's refusal stays listed, E stays
    /// queued and unsent, and no placement of the recorded add is left owed.
    @Test func aRefusedQueueAddOutlivesAPlacementOfTheSameEpisode() async throws {
        let (fixture, small, large) = try await RefusedWork.refusedQueueAdd()
        do {
            let store = fixture.store
            let largeWire = try #require(try fixture.wireID(large))
            await store.setServerFactBoundForTesting(nil)
            try await ServerOwedReplayTests.keepSorted(store, .episodeTitleAZ)
            await store.setServerFactBoundForTesting(RefusedWork.bound)
            await store.injectRecorderFailure(after: 1)
            _ = try await store.beginPlayback(episodeID: small[0])
            await store.injectRecorderFailure(after: nil)
            #expect(try fixture.rows("SELECT count(*) FROM ntp_owed WHERE intent = 'queue.place' AND subject = 'episode:\(large)'") == [["1"]],
                    "the refused add's episode is owed a placement too")
            let before = try fixture.outboxCount()
            try await store.replayOwedFacts()
            let adds = try fixture.newFacts(after: before).filter { $0.type == "queue.add" }
            #expect(adds.map(\.episodeIDs) == [[try #require(try fixture.wireID(small[0]))]])
            #expect(try await store.refusedWorkViewsForTesting() == [RefusedWorkView(.queueAddition, RefusedWork.largeTitle)], "still listed")
            #expect(try RefusedWork.facts(fixture, ["queue.add"], naming: largeWire).isEmpty)
            #expect(try await store.queue().map(\.id).contains(large))
            #expect(try fixture.rows("SELECT count(*) FROM ntp_owed WHERE intent = 'queue.place'") == [["0"]], "no placement is left owed")
            await fixture.close()
        } catch { await fixture.close(); throw error }
    }

    // MARK: - Keep, Try again and the episode's adoption

    /// Refused listening keeps the episode's own position intent pending, so a newer remote position waits. Try again and
    /// Keep each commit a knowledge event for the episode; once kept, the session owes the server nothing and the paused
    /// player adopts the remote position.
    @Test func keepAndTryAgainRefreshTheEpisodesAdoption() async throws {
        let (fixture, store, one, log) = try await ServerAdoptionBaselineTests.library()
        do {
            await store.setServerFactBoundForTesting(400)
            let player = StorePlayer(store)
            try await player.load(one); try await player.play(); try await player.listen(60, every: 60); try await player.pause()
            #expect(try await store.refusedWorkViewsForTesting().contains { $0.variant == .listening })
            _ = try await store.applyRecordsForTesting(ServerAdoptionBaselineTests.position(ContractIdentity.randomUUID(), 0,
                                                                                          lastPlayed: ServerAdoptionBaselineTests.now + 200_000))
            #expect(try await player.adopt() == nil, "the own listening the server has not got yet holds the position")
            log.removeAll()
            #expect(try await store.retryRefusedWorkForTesting())
            #expect(log.take().knowledge?.episodes.contains(one) == true, "Try again is a knowledge event for the episode")
            let index = try #require(try await store.refusedWorkViewsForTesting().firstIndex { $0.variant == .listening })
            try await store.keepRefusedWorkForTesting(at: index)
            #expect(log.take().knowledge?.episodes.contains(one) == true, "Keep is a knowledge event for the episode")
            #expect(try await player.adopt() == 0, "kept here, the paused player adopts the newer remote position")
            await fixture.close()
        } catch { await fixture.close(); throw error }
    }

    // MARK: - An interrupted Try again

    /// Try again fails after each of its writes in turn (on a fresh copy of the same library each time): whatever it had
    /// done is undone, so after a reopen every item is still listed, the outbox, drafts, author positions and transport
    /// slots are as before, and refused work is still owed. Then, once it fits, one Try again sends everything once, in
    /// author order.
    @Test func anInterruptedTryAgainKeepsEveryRefusal() async throws {
        let fixture = try await ServerLibraryFixture()
        do {
            let (author, _) = try await Self.refusedSessionAndDraftOnOneAuthor(fixture)
            let views = try await fixture.store.refusedWorkViewsForTesting()
            try await fixture.store.close()
            let baseline = try Self.libraryState(fixture.url)
            var failures = 0
            // One Try again is one transaction: a failure anywhere in it undoes all of it.
            for after in 1...400 {
                let copy = try Self.copy(fixture, as: "after-\(after)")
                let store = try FeedLibraryStore(url: copy)
                await store.injectRecorderFailure(after: after)
                var threw = false
                do { _ = try await store.retryRefusedWorkForTesting() } catch { threw = true }
                await store.injectRecorderFailure(after: nil)
                try await store.close()
                guard threw else { break }
                failures += 1
                let reopened = try FeedLibraryStore(url: copy)
                #expect(try Self.libraryState(copy) == baseline, "a failure after write \(after) left a change")
                #expect(try await reopened.refusedWorkViewsForTesting() == views, "after write \(after)")
                try await reopened.close()
            }
            #expect(failures >= 3, "the failures reached the materialization and the recording")
            let copy = try Self.copy(fixture, as: "fits")
            let store = try FeedLibraryStore(url: copy)
            #expect(try await store.retryRefusedWorkForTesting())
            #expect(try await store.refusedWorkViewsForTesting().isEmpty)
            try await store.close()
            let sent = try ServerLibraryFixture.rows(at: copy, "SELECT fact FROM ntp_outbox ORDER BY install_seq").compactMap { row in
                try row[0].flatMap { Data(base64Encoded: $0) }.map { try ContractJSON.decode($0) }
            }
            let chain = sent.filter { $0["author_id"]?.stringValue == author }
            let seqs = chain.compactMap { $0["author_seq"]?.integerValue }
            #expect(zip(seqs, seqs.dropFirst()).allSatisfy { $1 == $0 + 1 }, "in author order, once: \(seqs)")
            #expect(chain.map { $0["type"]?.stringValue ?? "" }.filter { $0 == "favorite.set" }.count == 1)
            let slots = try ServerLibraryFixture.rows(at: copy, "SELECT install_seq FROM ntp_outbox ORDER BY install_seq").compactMap { $0[0].flatMap { Int64($0) } }
            #expect(zip(slots, slots.dropFirst()).allSatisfy { $1 == $0 + 1 }, "transport slots without a gap")
            await fixture.close()
        } catch { await fixture.close(); throw error }
    }

    /// A refused draft whose registration cannot be resumed (resolved without a generation): Try again leaves it refused and
    /// listed, also after a reopen, and its chain is still not numbered.
    @Test func anUnresumableDraftsRefusalSurvivesTryAgain() async throws {
        let fixture = try await ServerLibraryFixture()
        var store = fixture.store
        do {
            let chain = try await RefusedWork.refusedDraftChain(fixture, session: false)
            try await store.executeForTesting("UPDATE ntp_registrations SET generation_id = NULL WHERE op_id = ?", [.text(chain.registration)])
            let listed = try await store.refusedWorkViewsForTesting()
            let drafts = try RefusedWork.drafts(fixture, registration: chain.registration).map(\.opID)
            let count = try fixture.outboxCount()
            await store.setServerFactBoundForTesting(nil)
            _ = try await store.retryRefusedWorkForTesting()
            #expect(try await store.refusedWorkViewsForTesting() == listed)
            try await store.close()
            store = try FeedLibraryStore(url: fixture.url)
            let reopened = store
            #expect(try await reopened.refusedWorkViewsForTesting() == listed, "after a reopen")
            #expect(try RefusedWork.drafts(fixture, registration: chain.registration).map(\.opID) == drafts)
            #expect(try fixture.outboxCount() == count)
            try await store.close(); await fixture.close()
        } catch { try? await store.close(); await fixture.close(); throw error }
    }

    /// The tables Try again may change, as stored: the outbox, the drafts, the author positions, the transport counter,
    /// owed work and the playback debt flag.
    static func libraryState(_ url: URL) throws -> [String: [[String?]]] {
        var state: [String: [[String?]]] = [:]
        for (name, sql) in [("outbox", "SELECT op_id, install_seq FROM ntp_outbox ORDER BY install_seq"),
                            ("drafts", "SELECT op_id, author_seq FROM ntp_drafts ORDER BY author_id, author_seq"),
                            ("authors", "SELECT author_id, next_seq, last_op_id FROM ntp_authors ORDER BY author_id"),
                            ("library", "SELECT next_install_seq, export_owed FROM ntp_library"),
                            ("owed", "SELECT intent, subject FROM ntp_owed ORDER BY intent, subject"),
                            ("nodes", "SELECT node_id, kind FROM ntp_nodes ORDER BY node_id"),
                            ("overlays", "SELECT op_id, entity, id, property FROM ntp_overlays ORDER BY op_id, entity, id, property")] {
            state[name] = try ServerLibraryFixture.rows(at: url, sql)
        }
        return state
    }

    /// A copy of the fixture's (closed) library, as another file.
    static func copy(_ fixture: ServerLibraryFixture, as name: String) throws -> URL {
        let folder = fixture.directory.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for suffix in ["", "-wal", "-shm"] {
            let source = URL(fileURLWithPath: fixture.url.path + suffix)
            guard FileManager.default.fileExists(atPath: source.path) else { continue }
            try FileManager.default.copyItem(at: source, to: folder.appendingPathComponent("library.sqlite" + suffix))
        }
        return folder.appendingPathComponent("library.sqlite")
    }
}
