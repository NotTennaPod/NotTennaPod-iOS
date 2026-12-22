import Foundation
import Testing
@testable import NotTennaPodCore

/// Scheduling against the real server (PROTOCOL §6.4): the change-hint stream with a device token, the
/// scheduler bringing another phone's change by a hint and, without hints, by polling, a local action pushed after
/// the debounce, pushes continuing while a publication waits for a pause, and the store's wake hints.
@Suite(.serialized) struct ServerSyncSchedulingServerTests {
    typealias Agreement = ServerExchangeAgreementTests
    typealias Concurrency = ServerExchangeConcurrencyTests
    typealias Shadow = ServerExchangeShadowTests

    struct Permitted: ServerSyncNetworkGate {
        func permitted() async -> Bool { true }
        func changes() -> AsyncStream<Void> { AsyncStream { _ in } }
    }

    /// Waits for a condition, re-checked every 50 ms, for at most `seconds`.
    @MainActor static func waitFor(_ seconds: Double = 30, _ condition: @MainActor () async throws -> Bool) async throws -> Bool {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now < deadline {
            if try await condition() { return true }
            try await Task.sleep(for: .milliseconds(10))
        }
        return try await condition()
    }

    @Test func theEventStreamNamesTheHeadAtOnceAndAfterEveryCommit() async throws {
        try await ExchangeWorld.run { world in
            let (a, c, _, ids, _) = try await Concurrency.twoPhones(world)
            await a.exchange()
            let box = a.tokenBox
            var events = ServerEventStream(base: world.server.base, protocolVersion: { 2 }, token: { box.value }).hints().makeAsyncIterator()
            let first = try await events.next()
            let live = await a.engine.liveHead()
            #expect(first != nil && first == live, "the current head at once: \(String(describing: first))")
            try await c.store.setFavorite(episodeID: try await Concurrency.same(ids[0], from: a, on: c), favorite: true)
            await c.exchange()
            let next = try await events.next()
            #expect((next?.seq ?? 0) > (first?.seq ?? .max), "C's commit is named")
            // A refused token: the stream says so.
            var refused = ServerEventStream(base: world.server.base, protocolVersion: { 2 }, token: { "not-a-token" }).hints().makeAsyncIterator()
            await #expect(throws: ServerChangeHintError.rejected) { _ = try await refused.next() }
        }
    }

    @Test func namedHeartbeatsKeepTheStreamAliveWithoutYieldingHeads() async throws {
        // Scale the server's 25 s heartbeat and the phone's 75 s idle limit together.
        let heartbeat = "event: heartbeat\ndata: {}\n\n"
        let logID = "00000000-0000-4000-8000-000000000001"
        func event(_ name: String, sequence: Int) -> String {
            let head = #"{"log_id":"\#(logID)","epoch":1,"seq":\#(sequence)}"#
            return "event: \(name)\ndata: \(head)\n\n"
        }
        // Even a heartbeat carrying a head is not a change hint.
        let body = String(repeating: heartbeat, count: 5) + event("heartbeat", sequence: 6) + event("changed", sequence: 7)
        let server = try await LoopbackHTTPServer.start { _ in
            .init(headers: ["Content-Type": "text/event-stream"], body: Data(body.utf8),
                  pace: heartbeat.utf8.count, paceIntervalMilliseconds: 250)
        }
        defer { server.stop() }
        let stream = ServerEventStream(base: server.url.deletingLastPathComponent(), idleTimeout: 0.75,
                                       protocolVersion: { 2 }, token: { "token" })
        var heads: [ServerHead] = []
        for try await hint in stream.hints() { heads.append(hint) }
        #expect(heads == [ServerHead(logID: logID, epoch: 1, seq: 7)])
        #expect(server.requests.count == 1)
    }

    @Test func aServerWithoutEventsIsTold() async throws {
        let older = try await LoopbackHTTPServer.start { _ in .init(status: 404, body: Data("{\"error\":\"not_found\",\"message\":\"\"}".utf8)) }
        defer { older.stop() }
        var events = ServerEventStream(base: URL(string: "http://127.0.0.1:\(older.url.port!)")!, protocolVersion: { 1 }, token: { "token" }).hints().makeAsyncIterator()
        await #expect(throws: ServerChangeHintError.unsupported) { _ = try await events.next() }
    }

    /// `ExchangeWorld.run` for a main-actor test body.
    @MainActor static func inWorld(_ body: @MainActor (ExchangeWorld) async throws -> Void) async throws {
        let world = try await ExchangeWorld.start()
        do { try await body(world) } catch { await world.stop(); throw error }
        await world.stop()
    }

    /// A large repair staged in front publishes when the app leaves. If the process ends inside the switch,
    /// nothing is applied; after the relaunch a refresh only pushes and pulls, the next visit stages the download
    /// on disk again and leaving publishes it. Later changes then come through.
    @MainActor @Test(arguments: [false, true])
    func leavingPublishesTheDownloadedRepair(interrupted: Bool) async throws {
        try await Self.inWorld { world in
            let (a, b, one, two) = try await ServerExchangeFullSyncTests.world(world)
            try await ServerExchangeFullSyncTests.corrupt(a, one: one, two: two)
            let wrong = try await a.view()
            await a.engine.setBudgets(publish: 2)
            a.foreground.value = true
            let scheduler = ServerSyncScheduler(engine: a.engine, hints: nil, outbox: nil, network: Permitted(), snapshotsNeedForeground: true)
            scheduler.start()
            scheduler.setForeground(true)
            try #require(try await Self.waitFor { scheduler.history.contains { $0.contains(.launch) } && !scheduler.hasPendingWork })
            try #require(await scheduler.forceFullSynchronization()?.waitingForBackground == true)
            #expect(try await a.view() == wrong)
            let log = ServerFullSyncResumeTests.SnapshotLog()
            a.transport.handler = log.handler()
            try await b.store.setFavorite(episodeID: try await Concurrency.same(one[0], from: a, on: b), favorite: true)
            await b.exchange()
            if interrupted {
                await a.engine.setCrashPoint { if $0 == "full.written" { throw CancellationError() } }
            }
            a.foreground.value = false
            scheduler.setForeground(false)
            try #require(try await Self.waitFor { !scheduler.hasPendingWork })
            await scheduler.stop()
            if interrupted {
                try #require(scheduler.lastReport?.cancelled == true)
                try await a.relaunch()
                #expect(try await a.view() == wrong)
                #expect(await a.engine.fullSynchronizationRequested())
                await a.engine.setBudgets(publish: 2)
                // Give the refresh the first chance after relaunch: it has nothing staged, so it doesn't stage.
                let network = ServerSyncSchedulerTests.Network()
                network.setWithoutPathChange(false)
                let next = ServerSyncScheduler(engine: a.engine, hints: nil, outbox: nil, network: network, snapshotsNeedForeground: true)
                next.start()
                try #require(try await Self.waitFor { next.networkWait == .offline && next.needsProcessingTime && !next.hasPendingWork })
                network.setWithoutPathChange(true)
                _ = await next.runInBackground(.refresh)
                #expect(next.lastReport?.reprojected != true)
                #expect(await a.engine.fullSynchronizationRequested())
                // The next visit stages the download on disk and keeps it; leaving publishes it.
                a.foreground.value = true
                next.setForeground(true)
                try #require(try await Self.waitFor { next.lastReport?.waitingForBackground == true && !next.hasPendingWork })
                a.foreground.value = false
                next.setForeground(false)
                try #require(try await Self.waitFor { next.lastReport?.reprojected == true && !next.hasPendingWork })
                await next.stop()
            }
            #expect(log.requests.isEmpty)
            #expect(!(await a.engine.fullSynchronizationRequested()))
            #expect(try await a.store.episode(id: one[0])?.userState.isFavorite == true)
            try await ServerExchangeFullSyncTests.expectRepaired(world, a, "on leaving")
        }
    }

    /// A pull cut off after spooling leaves the phone behind the repair snapshot. After playback pauses,
    /// the repair has to retry on its own before the phone can show releases beyond that snapshot.
    @MainActor @Test func anInterruptedPullAndAPauseDoNotStrandARepair() async throws {
        try await Self.inWorld { world in
            let (a, b, _, ids, podcast) = try await Concurrency.twoPhones(world)
            await a.engine.setCrashPoint(ServerExchangePushPullTests.crashOnce(at: "pull.spooled"))
            try #require(await a.engine.exchange().error == "InjectedCrash()")
            try await a.relaunch()
            await a.engine.setSnapshotTesting(stagingWhilePlaying: 0)
            a.playing.value = true
            // Launch offline so the launch exchange cannot finish the pull before the request.
            let network = ServerSyncSchedulerTests.Network()
            network.setWithoutPathChange(false)
            var timing = ServerSyncScheduler.Timing()
            timing.polling = .milliseconds(150)
            let scheduler = ServerSyncScheduler(engine: a.engine, hints: nil, outbox: nil, network: network, timing: timing)
            scheduler.start()
            scheduler.setForeground(true)
            scheduler.playbackChanged(playing: true)
            #expect(try await Self.waitFor { scheduler.networkWait == .offline && !scheduler.hasPendingWork })
            network.setWithoutPathChange(true)
            #expect(await scheduler.forceFullSynchronization()?.waitingForPause == true)
            try await a.store.setFavorite(episodeID: ids[0], favorite: true)
            a.playing.value = false
            scheduler.playbackChanged(playing: false)
            #expect(try await Self.waitFor { scheduler.lastReport?.retryAfter != nil })
            #expect(await a.engine.fullSynchronizationRequested())

            // Ordinary polls compete with the retry. Nobody requests another sync.
            network.permittedNow = true
            world.setFeed("/one.xml", ("One", "one", 6))
            _ = try await b.transport.server.send("POST", "v1/refresh", body: ["podcast_id": .string(podcast)])
            try await Concurrency.waitForInbox(b, count: 1)
            let recovered = try await Self.waitFor {
                let titles = try await a.store.feeds().flatMap(\.episodes).map(\.details.title)
                return titles.contains("One 6")
            }
            await scheduler.stop()
            #expect(recovered)
            #expect(!(await a.engine.fullSynchronizationRequested()))
            #expect(try await a.store.episode(id: ids[0])?.userState.isFavorite == true)
        }
    }

    @MainActor @Test func anotherPhonesChangeArrivesByAChangeHintAndALocalActionIsPushed() async throws {
        try await Self.inWorld { world in
            let (a, c, _, ids, _) = try await Concurrency.twoPhones(world)
            var timing = ServerSyncScheduler.Timing()
            timing.polling = .seconds(3_600)
            timing.debounce = .milliseconds(200)
            let box = a.tokenBox
            let scheduler = ServerSyncScheduler(engine: a.engine, hints: ServerEventStream(base: world.server.base, protocolVersion: { 2 }, token: { box.value }),
                                                outbox: { [store = a.store] in await store.serverOutboxChanges() }, network: Permitted(), timing: timing)
            scheduler.start()
            scheduler.setForeground(true)
            #expect(try await Self.waitFor { scheduler.hintsConnected })
            let onC = try await Concurrency.same(ids[1], from: a, on: c)
            try await c.store.setFavorite(episodeID: onC, favorite: true)
            await c.exchange()
            #expect(try await Self.waitFor { try await a.store.episode(id: ids[1])?.userState.isFavorite == true }, "C's change arrived")
            #expect(scheduler.history.contains { $0.contains(.hint) }, "by a hint: \(scheduler.history)")
            // Once that exchange has settled, A's own action is pushed after the debounce by the store's wake hint (no
            // exchange is running to take it along), and reaches C by C's next pull.
            #expect(try await Self.waitFor { !scheduler.hasPendingWork })
            let before = scheduler.exchangesRun
            try await a.store.markEpisodePlayed(episodeID: ids[2], played: true)
            #expect(try await Self.waitFor { try await a.store.serverUnsentChanges() == 0 })
            // The wake hint's debounced exchange runs (a hint for A's own commit may follow it).
            #expect(try await Self.waitFor { scheduler.history.suffix(scheduler.exchangesRun - before).contains { $0.contains(.localChange) } },
                    "\(scheduler.history)")
            await c.exchange()
            #expect(try await c.store.episode(id: try await Concurrency.same(ids[2], from: a, on: c))?.userState.playState == .played)
            await scheduler.stop()
        }
    }

    @MainActor @Test func withoutHintsAnotherPhonesChangeArrivesByPolling() async throws {
        try await Self.inWorld { world in
            let (a, c, _, ids, _) = try await Concurrency.twoPhones(world)
            var timing = ServerSyncScheduler.Timing()
            timing.polling = .milliseconds(300)
            // The server's event stream is gone (an older server): the proxy answers it with 404.
            let older = try await LoopbackHTTPServer.start { _ in .init(status: 404, body: Data()) }
            defer { older.stop() }
            let scheduler = ServerSyncScheduler(engine: a.engine, hints: ServerEventStream(base: URL(string: "http://127.0.0.1:\(older.url.port!)")!, protocolVersion: { 1 }, token: { "t" }),
                                                outbox: nil, network: Permitted(), timing: timing)
            scheduler.start()
            scheduler.setForeground(true)
            // The launch and activation exchanges settle first: the change made after them can only arrive by polling.
            #expect(try await Self.waitFor { scheduler.history.contains { $0.contains(.launch) } && scheduler.history.contains { $0.contains(.activation) }
                && !scheduler.hasPendingWork })
            let settled = scheduler.exchangesRun
            try await c.store.setFavorite(episodeID: try await Concurrency.same(ids[0], from: a, on: c), favorite: true)
            await c.exchange()
            #expect(try await Self.waitFor { try await a.store.episode(id: ids[0])?.userState.isFavorite == true })
            #expect(scheduler.history.suffix(scheduler.exchangesRun - settled).contains { $0.contains(.poll) } && !scheduler.hintsConnected,
                    "\(scheduler.history) \(scheduler.hintsConnected)")
            await scheduler.stop()
        }
    }

    ///: checkpoints and actions reach the server while a large publication waits for a pause (later commits wait,
    /// this library's facts do not).
    @Test func aPublicationWaitingForAPauseStillPushesThisLibrarysFacts() async throws {
        try await ExchangeWorld.run { world in
            let (a, c, _, ids, _) = try await Concurrency.twoPhones(world)
            let onC = try await ids.asyncMap { try await Concurrency.same($0, from: a, on: c) }
            try await Shadow.oneLargeCommit(c, onC)
            await a.engine.setBudgets(direct: 1, publish: 2, background: 2)
            a.playing.value = true
            let cursor = try a.rows("SELECT seq FROM ntp_library")
            #expect(await a.engine.exchange().waitingForPause, "C's large commit waits in the archive")
            // While it waits, A's own action and the exchanges after it.
            try await a.store.setFavorite(episodeID: ids[4], favorite: true)
            let report = await a.engine.exchange()
            #expect(report.waitingForPause && report.acknowledged == 1, "waiting, and A's favorite was acknowledged")
            #expect(try a.rows("SELECT seq FROM ntp_library") == cursor, "nothing applied while playing")
            await c.exchange()
            #expect(try await c.store.episode(id: onC[4])?.userState.isFavorite == true, "A's favorite reached another phone")
            a.playing.value = false
            try await Concurrency.converge(world, [a, c], "waiting")
        }
    }

    /// Whether `stream` yields within `limit` after `action`.
    static func woke(within limit: Duration, _ stream: AsyncStream<Void>, after action: () async throws -> Void) async throws -> Bool {
        let listener = Task { () -> Bool in
            var iterator = stream.makeAsyncIterator()
            return await iterator.next() != nil
        }
        try await action()
        return await withTaskGroup(of: Bool.self) { group in
            group.addTask { await listener.value }
            group.addTask { try? await Task.sleep(for: limit); return false }
            let first = await group.next() ?? false
            // The group ends only when both children have: the listener stops waiting now.
            listener.cancel()
            group.cancelAll()
            return first
        }
    }

    @Test func aLocalActionThatRecordsFactsWakesTheScheduler() async throws {
        let fixture = try await ServerLibraryFixture()
        let (feed, _, _) = try await fixture.subscribeRegistered()
        let ids = feed.episodes.map(\.id).sorted()
        let session = try await fixture.store.beginPlayback(episodeID: ids[0])
        // A playback save records no fact in this stage: no wake.
        let saveWoke = try await Self.woke(within: .milliseconds(300), await fixture.store.serverOutboxChanges()) {
            _ = try await fixture.store.recordPlayback(sessionID: session.id, sample: PlaybackSample(positionMilliseconds: 5_000,
                durationMilliseconds: 600_000, status: .playing))
        }
        #expect(!saveWoke, "a save that records nothing wakes nothing")
        let favorite = try await Self.woke(within: .seconds(5), await fixture.store.serverOutboxChanges()) {
            try await fixture.store.setFavorite(episodeID: ids[1], favorite: true)
        }
        #expect(favorite, "a favorite wakes the scheduler")
        await fixture.close()
    }
}
