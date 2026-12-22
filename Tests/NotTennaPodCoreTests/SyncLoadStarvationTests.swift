import AVFoundation
import Foundation
import Testing
@testable import NotTennaPodCore

/// Sync never starves audio (PROTOCOL §6.8; scenario 29 PROTOCOL §16). A long MP3 plays at 1.75× through the production
/// processed-PCM path and Apple's renderer, on a server library's own player, while the exchange does its heaviest work
/// against the pinned server, the app in the background (listening with the screen locked). Another phone made the worst
/// commits of PROTOCOL §6.8 meanwhile: a large podcast's catalog and its removal, listening and a history clear over thousands
/// of episodes, a 1,000-item queue rewritten by a sorted add. While they arrive and are published, the library is attached a
/// second time beside it, the queue is edited, and the player's saves and the durable minute's export are pushed. It fails
/// only on what a person would notice: any moment the renderer runs dry, heard speed off by more than 3 %, and any
/// synchronization transaction that held the live write lock too long. Quiet machine only, as `PCMRealTimeStarvationTests`.
@Suite(.serialized)
@MainActor struct SyncLoadStarvationTests {
    typealias Agreement = ServerExchangeAgreementTests

    @MainActor final class Driver: AudioSessionActivationDriver {
        func setActive(_ active: Bool) async throws -> Bool { true }
    }

    static let size = 5_000, history = 1_200

    /// The episodes of A's own podcast: the one it plays and the queue it edits while playing.
    static let otherEpisodes = 25

    /// The longest a synchronization transaction may hold the live write lock while playing. The heaviest, the catalog's one
    /// whole publication, grows with its size: 770 ms at 20,000 episodes, where 1.6 s would be noticed (a save or a screen's write waiting).
    static let noticeableLock = 400.0

    private static func seconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }

    @Test func playingThroughTheHeaviestSyncNeverStarves() async throws {
        let world = try await ExchangeWorld.start(feeds: ["/large.xml": ("Large", "large", Self.size), "/hist.xml": ("History", "hist", Self.history),
                                            "/queue.xml": ("Queue", "queue", 1_000), "/other.xml": ("Other", "other", Self.otherEpisodes)])
        do { try await run(world, speed: 1.75) } catch { await world.stop(); throw error }
        await world.stop()
    }

    /// The commits another phone makes while A is away.
    private func worstCommits(_ c: ExchangePhone, _ world: ExchangeWorld) async throws {
        func subscribe(_ path: String, _ title: String, _ count: Int) async throws -> LibraryFeed {
            let feed = try await c.store.insert(Agreement.fetched(world.url("\(path).xml"), title: title, prefix: path, count: count))
            try await Agreement.waitForCatalog(c, feedID: feed.id)
            return feed
        }
        let large = try await subscribe("large", "Large", Self.size)
        let listened = try await subscribe("hist", "History", Self.history)
        for id in listened.episodes.map(\.id) {
            var session = RemoteSession(store: c.store, episode: id)
            try await session.start(at: 0)
            try await session.end(position: 1_000, contribution: 1_000, completed: false)
        }
        await c.exchange()
        _ = try await c.store.clearPlaybackHistory()
        let queued = try await subscribe("queue", "Queue", 1_000).episodes.map(\.id)
        _ = try await c.store.enqueue(Array(queued.dropLast()))
        await c.exchange()
        c.store.setQueueInsertionSettings(.init(keepSortedOrder: .episodeTitleZA))
        try await c.store.setServerAccountPolicy(.sorting(keepSorted: true, order: .episodeTitleZA))
        _ = try await c.store.enqueue([queued.last!])
        await c.exchange()
        _ = try await c.store.requestFeedDeletion(feedID: large.id)
        await c.exchange()
    }

    private func run(_ world: ExchangeWorld, speed: Float) async throws {
        let begun = ContinuousClock.now
        func log(_ line: String) { print("SYNC LOAD [+\(Int(Self.seconds(begun.duration(to: .now)))) s] \(line)") }
        let a = try await world.attach("A")
        let other = try await a.store.insert(Agreement.fetched(world.url("other.xml"), title: "Other", prefix: "other", count: Self.otherEpisodes))
        try await Agreement.waitForCatalog(a, feedID: other.id)
        try await worstCommits(try await world.attach("C"), world)
        log("the other phone's commits are made")
        // A's player: the production PCM path on the server library's store, playing a half-hour MP3.
        let fixture = try #require(Bundle.module.url(forResource: "half-hour.mp3", withExtension: nil, subdirectory: "Fixtures/LongMP3"))
        let cache = world.root.appendingPathComponent("pcm-cache")
        let factories = PCMPlaybackFactory(cacheDirectory: cache, minimumQueuedSeconds: PCMRecoveryFactory.productionQueuedSeconds,
                                           makeTransport: { NativeSampleBufferTransport(muted: true) })
        let engine = PCMPlaybackEngine(driver: Driver(), resolveFactory: { _, url in
            try #require(try await factories.processedIfSupported(url: url, proxy: PodcastProxy(), credentials: nil, userAgent: "t"))
        }, source: { _ in fixture })
        let player = PlaybackCoordinator(store: a.store, engine: engine, preferences: { _ in
            var preferences = PlaybackPreferences(); preferences.speed = speed; return preferences
        }, clock: { Date() })
        let episode = try #require(other.episodes.first?.id)
        try await player.select(episodeID: episode)
        let ready = ContinuousClock.now + .seconds(10)
        while player.phase != .playing, ContinuousClock.now < ready { try await Task.sleep(for: .milliseconds(10)) }
        try #require(player.phase == .playing)
        a.playing.value = true
        a.foreground.value = false
        defer { engine.unload() }
        try await Task.sleep(for: .milliseconds(500))
        PCMStarvationDiagnostics.reset()
        let startMedia = Double(engine.reading?.sample.positionMilliseconds ?? 0) / 1_000
        let started = ContinuousClock.now
        var units: [(label: String, unit: ServerUnitTiming)] = []
        // Every synchronization transaction that held the live write lock while playing, the longest of each kind per
        // step (PROTOCOL §6.8): logged against its kind's budget, failing only over a second.
        var transactions: [(label: String, kind: String, time: LibraryTransactionTime)] = []
        func describe(_ times: [String: LibraryTransactionTime]) -> String {
            times.sorted { $0.key < $1.key }.map { "\($0.key) \(String(format: "%.1f", $0.value.milliseconds)) ms (commit \(String(format: "%.1f", $0.value.commitMilliseconds))) ×\($0.value.count)" }
                .joined(separator: ", ")
        }
        func exchange(_ label: String) async {
            let report = await a.engine.exchange()
            units += report.units.map { (label, $0) }
            transactions += report.transactionTimes.map { (label, $0.key, $0.value) }
            log("\(label): \(report.appliedUnits) units (\(report.units.filter(\.background).count) whole in the background, the longest "
                  + "\(String(format: "%.1f", report.units.filter(\.background).map(\.lockMilliseconds).max() ?? 0)) ms), \(report.shownAhead) rows shown ahead, "
                  + "longest lock \(String(format: "%.1f", report.longestLockMilliseconds)) ms, "
                  + "waiting for a pause \(report.waitingForPause), for the background \(report.waitingForBackground); "
                  + "transactions: \(describe(report.transactionTimes))")
        }

        // The queue is edited while the commits arrive, and the library attached once more beside it.
        let ids = Array(other.episodes.map(\.id).sorted().prefix(20))
        let store = a.store
        async let attached = world.attach("D")
        async let edits: Void = {
            try await Task.sleep(for: .seconds(1))
            _ = try await store.enqueue(ids)
            _ = try await store.performQueueMove(.item(ids[3], finalIndex: 0), expected: try await store.queue().map(QueueEpisodeIdentity.init))
        }()
        await exchange("the other phone's commits")
        try await edits
        await exchange("queue edits and playback exports")
        _ = try await attached
        #expect(units.contains { $0.unit.background }, "whole publications ran in the background while playing")
        // Play on past a minute's export, then push it.
        while started.duration(to: .now) < .seconds(65) { try await Task.sleep(for: .milliseconds(250)) }
        await exchange("the durable minute's export")

        let elapsed = Self.seconds(started.duration(to: .now))
        let advanced = Double(engine.reading?.sample.positionMilliseconds ?? 0) / 1_000 - startMedia
        let starvation = PCMStarvationDiagnostics.current
        let exported = try a.rows("SELECT CAST(record AS TEXT) FROM ntp_sessions").compactMap { $0[0] }
            .map { (try? ContractJSON.decode(Data($0.utf8)))?["ordinal"]?.integerValue ?? 0 }
        try await player.pause()
        a.playing.value = false
        let paused = await a.engine.exchange()
        // A unit here is a commit that arrived after the last exchange while playing (its pull came before the server
        // committed what that exchange's last push sent), not one that waited: its waiting flags were false.
        log("after the pause: \(paused.appliedUnits) units (retiring \(paused.units.map(\.retired)) of this phone's facts), \(paused.publishedUnits) published, longest lock "
              + "\(String(format: "%.1f", paused.longestLockMilliseconds)) ms, waiting \(paused.waitingForPause) \(paused.waitingForBackground)")
        log("\(speed)×: \(String(format: "%.1f", elapsed)) s, heard \(String(format: "%.3f", advanced / elapsed))×, "
              + "starvation \(starvation.events)× for \(starvation.overrunSeconds) s; units \(units.count) (\(units.filter(\.unit.background).count) whole in the background), longest "
              + "\(String(format: "%.1f", units.map(\.unit.lockMilliseconds).max() ?? 0)) ms; checkpoints exported while playing \(exported)")
        #expect(starvation.events == 0, "the renderer ran dry \(starvation.events)× for \(starvation.overrunSeconds) s at \(speed)×")
        #expect(abs(advanced / elapsed - Double(speed)) / Double(speed) < 0.03, "heard \(advanced / elapsed)× at \(speed)×")
        #expect(exported.contains { $0 >= 1 }, "the minute's export was made while playing")
        for (label, unit) in units {
            let kind = unit.background ? "whole publication in the background" : unit.published ? "publication" : "direct unit"
            #expect(unit.lockMilliseconds <= Self.noticeableLock, "\(label): a \(kind) held the lock \(unit.lockMilliseconds) ms")
        }
        var longest: [String: LibraryTransactionTime] = [:]
        for (label, kind, time) in transactions {
            longest[kind, default: LibraryTransactionTime()].merge(time)
            #expect(time.milliseconds <= Self.noticeableLock, "\(label): a \(kind) transaction held the lock \(time.milliseconds) ms (its commit \(time.commitMilliseconds) ms)")
        }
        // Information only: each kind's longest against its PROTOCOL §6.8 budget.
        let againstBudgets = longest.sorted { $0.key < $1.key }.map { kind, time in
            let budget = ServerTransactionKind.budgets[kind].map { String(format: "%.0f", $0) } ?? "?"
            return "\(kind) \(String(format: "%.1f", time.milliseconds)) of \(budget) ms\(time.milliseconds > (ServerTransactionKind.budgets[kind] ?? .infinity) ? " (over)" : "")"
        }.joined(separator: ", ")
        log("\(speed)× longest transactions while playing: \(describe(longest))")
        log("\(speed)× against the budgets (not asserted): \(againstBudgets)")
    }
}
