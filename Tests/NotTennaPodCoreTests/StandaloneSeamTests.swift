import Foundation
import Testing
@testable import NotTennaPodCore

/// The server-sync seams on a standalone library: what library and App code call in every library, which in a
/// standalone one records nothing. The library actions behind the playback journal and the subscription credential hook
/// change exactly their intended canonical delta (compared by `CanonicalPreservationTests`' rules: fixed input dates, the
/// generated session ID constrained, `playback_session` compared decoded, everything else exact); the hooks and the
/// App-facing Needs attention entries answer their neutral value and change nothing. For every call no `ntp_*` row and no
/// Keychain item is written. A schema-23 library and one upgraded from schema 20 whose derived fill has not run.
/// The engine's own operations (its "Try again") are not called here: the engine refuses a standalone store.
@Suite(.serialized) struct StandaloneSeamTests {
    typealias Snapshot = CanonicalPreservationTests.Snapshot
    typealias Intent = CanonicalPreservationTests.Intent

    enum Start: String, CaseIterable, CustomStringConvertible, Sendable {
        case schema23, upgradedFrom20
        var description: String { rawValue }
    }

    /// The feed-credential store, counting what was written to it.
    final class CountingVault: SynchronizationCredentialStore, @unchecked Sendable {
        private let lock = NSLock()
        private var values: [UUID: String] = [:]
        func insert(_ password: String, id: UUID) throws { lock.withLock { values[id] = password } }
        func password(id: UUID) throws -> String {
            try lock.withLock { guard let value = values[id] else { throw FeedLibraryError.invalidMutation }; return value }
        }
        func remove(id: UUID) throws { _ = lock.withLock { values.removeValue(forKey: id) } }
        var count: Int { lock.withLock { values.count } }
    }

    struct Library {
        let url: URL
        let store: FeedLibraryStore
        let vault: CountingVault
        let feed: Int64
        let ids: [Int64]
        func close() async { try? await store.close(); try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    }

    static let now = Date(timeIntervalSince1970: 1_760_000_000)
    static func ms(_ date: Date) -> Int64 { Int64(date.timeIntervalSince1970 * 1_000) }

    /// A standalone library with one podcast of six episodes; `upgradedFrom20` is that library taken back to schema 20 and
    /// opened again (migrated, its derived fill not run).
    static func library(_ start: Start) async throws -> Library {
        let directory = try EpisodeListKeysTests.directory()
        let url = directory.appendingPathComponent("library.sqlite")
        var store = try FeedLibraryStore(url: url)
        let feed = try await store.insert(ServerLibraryFixture.fetched("https://example.test/standalone.xml", count: 6), options: .init(now: now))
        if start == .upgradedFrom20 {
            try await store.close()
            try DerivedDataOracle.downgradeTo20(url)
            store = try FeedLibraryStore(url: url)
            #expect(!store.derivedReady, "the upgraded library's fill has not run")
        }
        let vault = CountingVault()
        _ = FeedAuthentication(store: store, vault: vault)
        #expect(await store.isServerLibrary == false)
        return Library(url: url, store: store, vault: vault, feed: feed.id, ids: feed.episodes.map(\.id).sorted())
    }

    /// Every server table of the library is empty.
    static func serverRowsFound(_ snapshot: Snapshot) -> [String] {
        snapshot.tables.filter { $0.key.hasPrefix("ntp_") && !$0.value.isEmpty }.map { "\($0.key): \($0.value.count) rows" }.sorted()
    }

    /// The stored playback session, decoded, with its episode column.
    static func session(_ snapshot: Snapshot) throws -> (episode: Int64?, session: LibraryPlaybackSession)? {
        guard let row = snapshot.tables["playback_session"]?.values.first, let data = row[2].data else { return nil }
        return (row[1].integer, try JSONDecoder().decode(LibraryPlaybackSession.self, from: data))
    }

    /// The queue's intended rows: `episodes` at positions 0..<n (the position is the row's key).
    static func queue(_ episodes: [Int64]) -> (inout CanonicalPreservationTests.Rows, Intent.Context) throws -> Void {
        { rows, _ in
            var queue: [Int64: [Snapshot.Value]] = [:]
            for (position, episode) in episodes.enumerated() { queue[Int64(position)] = [.integer(Int64(position)), .integer(episode)] }
            rows.rows = queue
        }
    }

    /// The automatic-download request a queue change makes: `queue_work`'s one row, with a fresh token.
    static func requestsAutoDownload(_ intent: inout Intent) {
        intent.resolvers.append { before, after in
            let token = after.rows("queue_work").first(where: "kind", is: .string("autoDownload"))?["token"]
            var found: [String] = []
            if token?.stringValue.flatMap(UUID.init(uuidString:)) == nil { found.append("queue_work token \(String(describing: token))") }
            if token == before.rows("queue_work").first(where: "kind", is: .string("autoDownload"))?["token"] { found.append("queue_work token unchanged") }
            return (token.map { ["queueWorkToken": $0] } ?? [:], found)
        }
        intent.tables["queue_work"] = { rows, context in
            guard let token = context.resolved["queueWorkToken"] else { return }
            rows.upsert(where: "kind", is: .string("autoDownload"), set: "token", to: token)
        }
    }

    /// The player's selection, `episode` or none.
    static func selects(_ episode: Int64?) -> (inout CanonicalPreservationTests.Rows, Intent.Context) throws -> Void {
        { rows, _ in
            var selection: [Int64: [Snapshot.Value]] = [:]
            if let episode { selection[1] = [.integer(1), .integer(episode)] }
            rows.rows = selection
        }
    }

    // MARK: - The library actions behind the seams

    /// Load, five-second saves (one synchronized), a timeline reset, a reset position and the three ends: each changes
    /// exactly its intended delta; the session's identity is the one `beginPlayback` returned, everywhere it is used.
    @Test(arguments: Start.allCases)
    func playbackActionsChangeTheirDeltaAndRecordNothing(_ start: Start) async throws {
        let library = try await Self.library(start)
        let store = library.store, ids = library.ids, url = library.url
        var findings: [String: [String]] = [:]
        func check(_ label: String, _ intent: Intent, _ action: () async throws -> Void) async throws {
            let before = try Snapshot.take(url)
            let commits = await store.writeCommits
            try await action()
            let after = try Snapshot.take(url)
            var found = try CanonicalPreservationTests.check(before, intent, after).found + Self.serverRowsFound(after)
            if await store.writeCommits == commits { found.append("no commit") }
            if library.vault.count != 0 { found.append("\(library.vault.count) Keychain items") }
            findings[label] = found
        }
        let duration = try #require(try await store.episode(id: ids[1])?.details.media?.durationMilliseconds)

        // A load of an episode not queued: queued at the back (a NEW one becomes unplayed), selected, a paused session.
        let loaded = try #require(try await store.episode(id: ids[1]))
        var session: LibraryPlaybackSession?
        var load = Intent.editing(ids[1]) { if $0.userState.playState == .new { $0.userState.playState = .unplayed } }
        load.tables["queue"] = Self.queue([ids[1]])
        load.tables["playback_selection"] = Self.selects(ids[1])
        load.free.insert("playback_session")
        Self.requestsAutoDownload(&load)
        try await check("load", load) { session = try await store.beginPlayback(episodeID: ids[1]) }
        let begun = try #require(session)
        let stored = try #require(try Self.session(Snapshot.take(url)))
        #expect(stored.episode == ids[1] && stored.session == begun, "the stored session is the returned one: \(stored)")
        #expect(begun.episodeID == ids[1] && begun.startPositionMilliseconds == loaded.userState.positionMilliseconds
                && begun.playedDurationWhenStarted == loaded.userState.playedDurationMilliseconds
                && begun.itemPlayState == .unplayed && begun.status == .paused, "the session starts from the stored episode: \(begun)")

        // A save: position, last played and history at its time, played time from the session's start.
        let saved = Self.now.addingTimeInterval(5)
        var save = Intent.editing(ids[1]) {
            $0.userState.positionMilliseconds = 6_000
            $0.userState.lastPlayedTimeMilliseconds = Self.ms(saved)
            $0.userState.lastPlayedHistoryMilliseconds = Self.ms(saved)
            $0.userState.playedDurationMilliseconds = begun.playedDurationWhenStarted + 6_000 - Int64(begun.startPositionMilliseconds)
        }
        save.free.insert("playback_session")
        try await check("save", save) {
            let result = try await store.recordPlayback(sessionID: begun.id, sample: .init(positionMilliseconds: 6_000, durationMilliseconds: duration,
                                                                                        status: .playing), now: saved)
            #expect(result?.id == ids[1])
        }
        var playing = begun; playing.status = .playing
        #expect(try Self.session(Snapshot.take(url))?.session == playing, "the session plays under its identity")

        // A synchronized save (a pause): the same, and nothing for a synchronization account this library does not have.
        let paused = Self.now.addingTimeInterval(8)
        var pause = Intent.editing(ids[1]) {
            $0.userState.positionMilliseconds = 9_000
            $0.userState.lastPlayedTimeMilliseconds = Self.ms(paused)
            $0.userState.lastPlayedHistoryMilliseconds = Self.ms(paused)
            $0.userState.playedDurationMilliseconds = begun.playedDurationWhenStarted + 9_000 - Int64(begun.startPositionMilliseconds)
        }
        pause.free.insert("playback_session")
        try await check("synchronized save", pause) {
            _ = try await store.recordPlayback(sessionID: begun.id, sample: .init(positionMilliseconds: 9_000, durationMilliseconds: duration,
                                                                               status: .paused), now: paused, synchronize: true)
        }
        var pausedSession = begun; pausedSession.status = .paused
        #expect(try Self.session(Snapshot.take(url))?.session == pausedSession)

        // A timeline reset: the consumed period settled, the replacement rebased at 0 with the played time so far.
        let reset = Self.now.addingTimeInterval(11)
        let played = begun.playedDurationWhenStarted + 12_000 - Int64(begun.startPositionMilliseconds)
        var timeline = Intent.editing(ids[1]) {
            $0.userState.positionMilliseconds = 0
            $0.userState.lastPlayedTimeMilliseconds = Self.ms(reset)
            $0.userState.lastPlayedHistoryMilliseconds = Self.ms(reset)
            $0.userState.playedDurationMilliseconds = played
        }
        timeline.free.insert("playback_session")
        var rebased: LibraryPlaybackSession?
        try await check("timeline reset", timeline) {
            rebased = try await store.recordPlaybackTimelineReset(sessionID: begun.id, finalSample: .init(positionMilliseconds: 12_000,
                                                                  durationMilliseconds: duration, status: .playing), now: reset)?.session
        }
        let expectedRebase = LibraryPlaybackSession(id: begun.id, episodeID: ids[1], startPositionMilliseconds: 0, playedDurationWhenStarted: played,
                                                    itemPlayState: begun.itemPlayState, status: .playing)
        let storedRebase = try Self.session(Snapshot.take(url))?.session
        #expect(rebased == expectedRebase && storedRebase == expectedRebase, "\(String(describing: rebased))")

        // A switch: history at its time, the session gone, the selection and the queue kept.
        let switched = Self.now.addingTimeInterval(12)
        var switching = Intent.editing(ids[1]) { $0.userState.lastPlayedHistoryMilliseconds = Self.ms(switched) }
        switching.tables["playback_session"] = { rows, _ in rows.rows = [:] }
        try await check("end switched", switching) {
            let result = try await store.endPlayback(sessionID: begun.id, reason: .switched, now: switched)
            #expect(result?.markedPlayed == false && result?.removedFromQueue == false && result?.nextEpisodeID == nil)
        }

        // A skip (the preference keeps a skipped episode): history, the session gone, the episode stays queued; nothing follows
        // (the queue is not continued), so the selection goes.
        let second = try await store.beginPlayback(episodeID: ids[2])
        let skipped = Self.now.addingTimeInterval(20)
        var skip = Intent.editing(ids[2]) { $0.userState.lastPlayedHistoryMilliseconds = Self.ms(skipped) }
        skip.tables["playback_session"] = { rows, _ in rows.rows = [:] }
        skip.tables["playback_selection"] = Self.selects(nil)
        try await check("end skipped", skip) {
            let result = try await store.endPlayback(sessionID: second.id, reason: .skipped, now: skipped, continueQueue: false)
            #expect(result?.markedPlayed == false && result?.removedFromQueue == false)
        }

        // The natural end: played, position 0, history, out of the queue (an automatic download requested), the session and
        // the selection gone (nothing follows: the queue is not continued).
        let third = try await store.beginPlayback(episodeID: ids[3])
        _ = try await store.recordPlayback(sessionID: third.id, sample: .init(positionMilliseconds: 30_000, durationMilliseconds: duration, status: .playing),
                                           now: Self.now.addingTimeInterval(30))
        let ended = Self.now.addingTimeInterval(31)
        var end = Intent.editing(ids[3]) {
            $0.userState.playState = .played
            $0.userState.positionMilliseconds = 0
            $0.userState.lastPlayedHistoryMilliseconds = Self.ms(ended)
        }
        end.tables["playback_session"] = { rows, _ in rows.rows = [:] }
        end.tables["playback_selection"] = Self.selects(nil)
        end.tables["queue"] = Self.queue([ids[1], ids[2]])
        Self.requestsAutoDownload(&end)
        try await check("end ended", end) {
            let result = try await store.endPlayback(sessionID: third.id, reason: .ended, now: ended, continueQueue: false)
            #expect(result?.markedPlayed == true && result?.removedFromQueue == true && result?.nextEpisodeID == nil)
        }

        // Reset position: position 0 and unplayed, the episode's session and selection gone (here: none).
        try await store.updateEpisode(id: ids[4]) { $0.userState.positionMilliseconds = 77_000 }
        var resetPosition = Intent.editing(ids[4]) { $0.userState.positionMilliseconds = 0; $0.userState.playState = .unplayed }
        resetPosition.tables["episode_swipe_undo"] = { rows, _ in rows.remove(where: "episode_id", in: [.integer(ids[4])]) }
        try await check("reset position", resetPosition) { try await store.resetPlaybackPosition(episodeID: ids[4]) }

        #expect(findings.count == 8)
        for (action, found) in findings.sorted(by: { $0.key < $1.key }) { #expect(found.isEmpty, "\(start), \(action): \(found)") }
        await library.close()
    }

    /// A subscription whose URL carries a user and a password, made directly and through a preview: each step changes
    /// exactly its intended delta, and no credential row, server row or Keychain item is made (a standalone library keeps
    /// no subscription secret).
    @Test(arguments: Start.allCases)
    func subscribingWithCredentialsInTheURLKeepsNoSecret(_ start: Start) async throws {
        let library = try await Self.library(start)
        let findings = try await Self.subscriptionFindings(library)
        #expect(findings.count == 3)
        for (step, found) in findings.sorted(by: { $0.key < $1.key }) { #expect(found.isEmpty, "\(start), \(step): \(found)") }
        await library.close()
    }

    /// The comparison sees damage the insert does to what it must keep: a test-only trigger rewrites an existing episode's
    /// title as the new podcast's row is inserted, and the insert's findings name that episode's row.
    @Test func aSubscriptionThatDamagesAnExistingEpisodeIsCaught() async throws {
        let library = try await Self.library(.schema23)
        let damaged = library.ids[0]
        try DerivedDataOracle.write(library.url, "CREATE TRIGGER damage_existing_episode AFTER INSERT ON feeds BEGIN UPDATE episodes SET record = "
                                    + "CAST(json_set(CAST(record AS TEXT), '$.details.title', 'Damaged') AS BLOB) WHERE id = \(damaged); END")
        let findings = try await Self.subscriptionFindings(library)
        #expect(findings["insert"]?.contains { $0.hasPrefix("episodes row \(damaged):") } == true, "\(findings)")
        await library.close()
    }

    /// The direct subscription, the preview's creation and the preview's subscription, each compared with its intended
    /// delta. The new podcast and its episodes are built from the fetched feed and the fixed time
    /// (`DerivedSequenceTests.subscription`: subscribed, its attempt at that time, its episodes in feed order under the next
    /// IDs, dated at that time when undated); a preview is not subscribed and not kept updated, and adds no effect. The ID
    /// counters move to the last new IDs; every other row, the podcast and the six episodes already there included, stays
    /// byte-equal; effects and the synchronization outbox may only gain rows.
    static func subscriptionFindings(_ library: Library) async throws -> [String: [String]] {
        let store = library.store, url = library.url
        var findings: [String: [String]] = [:]
        func check(_ step: String, _ before: Snapshot, _ intent: Intent, _ more: [String] = []) throws {
            let after = try Snapshot.take(url)
            var found = try CanonicalPreservationTests.check(before, intent, after).found + Self.serverRowsFound(after) + more
            if !(after.tables["feed_credentials"]?.isEmpty ?? true) { found.append("credential rows") }
            if library.vault.count != 0 { found.append("\(library.vault.count) Keychain items") }
            findings[step] = found
        }

        let direct = ServerLibraryFixture.fetched("https://listener:hunter2@example.test/private.xml", title: "Private", count: 3)
        var before = try Snapshot.take(url)
        var id = before.allocated("feed") + 1
        let feed = try await store.insert(direct, options: .init(now: Self.now))
        try check("insert", before, DerivedSequenceTests.subscription(direct, feedID: id, firstEpisode: before.allocated("episode") + 1, now: Self.now),
                  feed.id == id && feed.source == direct.source ? [] : ["returned \(feed.id) \(feed.source)"])

        let fetched = ServerLibraryFixture.fetched("https://listener:hunter2@example.test/preview.xml", title: "Preview", count: 2)
        before = try Snapshot.take(url)
        id = before.allocated("feed") + 1
        let preview = try await store.preparePreview(fetched, now: Self.now)
        var creation = DerivedSequenceTests.subscription(fetched, feedID: id, firstEpisode: before.allocated("episode") + 1, now: Self.now)
        creation.feedsAdded[id]?.subscriptionState = .notSubscribed
        creation.feedsAdded[id]?.keepUpdated = false
        creation.appended = []
        try check("preview", before, creation, preview.id == id && preview.subscriptionState == .notSubscribed ? [] : ["returned \(preview.id)"])

        // Its subscription: subscribed and kept updated, nothing else of the podcast changes.
        before = try Snapshot.take(url)
        var subscribe = Intent()
        subscribe.feedEdits[preview.id] = { $0.subscriptionState = .subscribed; $0.keepUpdated = true }
        subscribe.appended = ["pending_effects", "synchronization_outbox"]
        let changed = try await store.subscribePreview(feedID: preview.id, now: Self.now)
        try check("subscribe preview", before, subscribe, changed ? [] : ["not subscribed"])
        return findings
    }

    // MARK: - The hooks and the App-facing entries

    /// What playback, the launch, a library switch and the Needs attention page call in every library: in a standalone one
    /// each answers its neutral value, commits nothing and leaves every byte of the library as it was.
    @Test(arguments: Start.allCases)
    func theHooksAndNeedsAttentionDoNothing(_ start: Start) async throws {
        let library = try await Self.library(start)
        let store = library.store, ids = library.ids, url = library.url
        let session = try await store.beginPlayback(episodeID: ids[0])
        _ = try await store.recordPlayback(sessionID: session.id, sample: .init(positionMilliseconds: 4_000, durationMilliseconds: 600_000, status: .playing),
                                           now: Self.now)
        var findings: [String: [String]] = [:]
        func unchanged(_ label: String, _ call: () async throws -> Bool) async throws {
            let before = try Snapshot.take(url)
            let commits = await store.writeCommits
            let neutral = try await call()
            let after = try Snapshot.take(url)
            var found: [String] = []
            if !neutral { found.append("not the neutral answer") }
            if after != before {
                found += Set(before.tables.keys).union(after.tables.keys).filter { before.tables[$0] != after.tables[$0] }.sorted().map { "\($0) changed" }
            }
            let committed = await store.writeCommits - commits
            if committed != 0 { found.append("\(committed) commits") }
            if library.vault.count != 0 { found.append("Keychain items") }
            findings[label] = found
        }
        for intentional in [true, false] {
            try await unchanged("play intent \(intentional)") {
                try await store.recordPlaybackIntent(sessionID: session.id, positionMilliseconds: 4_000, durationMilliseconds: 600_000, baseline: UUID(),
                                                     intentional: intentional, now: Self.now) == false
            }
        }
        for wants in [true, false] {
            try await unchanged("seek intent \(wants)") {
                try await store.recordSeekIntent(sessionID: session.id, from: 4_000, to: 90_000, wantsPlayback: wants, now: Self.now) == nil
            }
        }
        try await unchanged("owed replay") { try await store.replayOwedFacts(); return true }
        try await unchanged("detached release") { try await store.releaseDetachedEpisodes(now: Self.now) == false }
        try await unchanged("needs attention") { try await store.serverAttentionItems().isEmpty }
        try await unchanged("dismiss") {
            try await store.dismissServerAttention(.init(kind: .staleSubscription(feedURL: "https://example.test/standalone.xml", title: "Show"),
                                                         ids: ["op"], createdAt: 0))
            return true
        }
        try await unchanged("keep refused work") {
            try await store.keepRefusedWork(.init(kind: .refusedWork(.listening, title: "Episode 1"), ids: [session.id.uuidString], createdAt: 0))
            return true
        }
        #expect(findings.count == 9)
        for (call, found) in findings.sorted(by: { $0.key < $1.key }) { #expect(found.isEmpty, "\(start), \(call): \(found)") }
        #expect(Self.serverRowsFound(try Snapshot.take(url)).isEmpty)
        await library.close()
    }
}
