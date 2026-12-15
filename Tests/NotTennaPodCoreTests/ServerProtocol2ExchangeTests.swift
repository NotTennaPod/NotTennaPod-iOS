import Foundation
import Testing
@testable import NotTennaPodCore

/// Protocol 2 day to day (PROTOCOL §17.1, §17.8–§17.11, §17.20): the version both sides speak, the stamp each pull brings,
/// the seals and keys a pulled commit leaves for a later fork, the reconnection after `history_expired` (merge by itself,
/// a reconnect pull or a `state` snapshot), the snapshot's activation while audio plays, and Use the server's library,
/// against the real server, its account compacted by its own daily job on a moved clock where an absence needs it, and a
/// scripted one only where an answer depends on a compaction's timing.
@Suite(.serialized) struct ServerProtocol2ExchangeTests {
    typealias Push = ServerExchangePushPullTests
    typealias Unit = ServerSyncEngineUnitTests

    static let stamp: ContractJSON = ["account_id": "a", "log_id": "l", "head_seq": 0, "time": 1, "key_id": "k", "mac": "m"]

    static func expired(_ reason: ServerHistoryExpired.Reason, days: Int?, floorSeq: Int64 = 0) -> ServerHistoryExpired {
        ServerHistoryExpired(reason: reason, days: days, awayDays: days, unavailableDays: days.map { _ in 0 }, floorSeq: floorSeq,
                             installWatermark: 0)
    }

    // MARK: - Reconnection (PROTOCOL §17.9), scripted where only a compaction's timing could answer it

    /// A reconnect pull meets a log floor compaction raised (`410 floor` with a newer `floor_seq`): the reconnection takes
    /// the newer floor and catches up by a `state` snapshot, never pulling again from a cursor the server no longer serves.
    @Test func aNewerFloorDuringAReconnectionIsTaken() async throws {
        let fixture = try await ServerLibraryFixture()
        let transport = Unit.Transport(version: 2) { path, body in
            switch path {
            case "v1/pull":
                guard body?["reconnect"] == true else { throw ServerExchangeError.historyExpired(Self.expired(.away, days: 45)) }
                throw ServerExchangeError.historyExpired(Self.expired(.floor, days: nil, floorSeq: 10))
            default: throw ServerExchangeError.server(status: 503, code: "server_busy", retryAfter: 30)
            }
        }
        let engine = try await Unit.engine(fixture, transport)
        try await Unit.acknowledgeAll(fixture)
        _ = await engine.exchange()
        #expect(try await engine.reconnectionForTesting()?.expired.floorSeq == 10)
        #expect(transport.requests.contains("v1/snapshot"), "\(transport.requests)")
        #expect(transport.requests.filter { $0 == "v1/pull" }.count == 2, "\(transport.requests)")
        await engine.close()
        await fixture.close()
    }

    /// A reconnection's `state` snapshot passes the gate every snapshot download passes (PROTOCOL §17.9, §17.20): a background
    /// app refresh task does not start it, nor does a network a whole-library download may not use (`network`). Either way the
    /// catch-up stays owed, so the app asks for processing time to finish it, at launch too.
    @Test(arguments: [false, true]) func aReconnectionsStateSnapshotPassesTheSnapshotGate(network: Bool) async throws {
        /// A server on a network a whole-library download may not use.
        struct Metered: ServerExchangeTransport {
            let server: Unit.Transport
            func send(_ method: String, _ path: String, body: ContractJSON?) async throws -> ContractJSON { try await server.send(method, path, body: body) }
            func bulkWaitReason() async -> ServerNetworkWait? { .mobileDataOff }
            func protocolVersion() async throws -> Int { try await server.protocolVersion() }
        }
        let fixture = try await ServerLibraryFixture()
        let server = Unit.Transport(version: 2) { path, body in
            switch path {
            case "v1/pull":
                guard body?["reconnect"] == true else { throw ServerExchangeError.historyExpired(Self.expired(.away, days: 45)) }
                throw ServerExchangeError.historyExpired(Self.expired(.floor, days: nil, floorSeq: 10))
            default: throw ServerExchangeError.server(status: 503, code: "server_busy", retryAfter: 30)
            }
        }
        try await fixture.store.setCursorForTesting(try SyncCursor(logID: ContractIdentity.randomUUID(), epoch: 1, seq: 0, digest: String(repeating: "0", count: 64)))
        let engine = try ServerSyncEngine(store: fixture.store, database: fixture.url, syncDatabase: fixture.directory.appendingPathComponent("sync.sqlite"),
                                          staging: fixture.directory.appendingPathComponent("staging"),
                                          transport: network ? Metered(server: server) : server, vault: fixture.vault)
        try await Unit.acknowledgeAll(fixture)
        let report = network ? await engine.exchange() : await engine.exchange(snapshots: false)
        #expect(try await engine.reconnectionForTesting()?.expired.floorSeq == 10, "the reconnection catches up by a state snapshot")
        #expect(!server.requests.contains("v1/snapshot"), "\(server.requests)")
        #expect(report.networkNotPermitted == network && report.pullUnfinished, "\(report)")
        #expect(await engine.storedState().pullUnfinished, "told at launch too")
        await engine.close()
        await fixture.close()
    }

    /// Force full synchronization met by `history_expired` reconnects as any exchange does (its reconnect pull ends it with
    /// its line), then goes on with the repair: nothing stalls, nothing is asked.
    @Test func forceFullSynchronizationReconnectsFirst() async throws {
        let fixture = try await ServerLibraryFixture()
        let head = TokenBox("")
        let snapshots = Protocol2ClientTests.Bodies()
        let transport = Unit.Transport(version: 2) { path, body in
            switch path {
            case "v1/pull":
                guard body?["reconnect"] == true else { throw ServerExchangeError.historyExpired(Self.expired(.away, days: 45)) }
                return ["head": .string(head.value), "has_more": false, "items": [], "install_watermark": 0, "sync_stamp": Self.stamp]
            case "v1/snapshot":
                snapshots.add(body ?? [:])
                guard snapshots.all.count > 1 else { throw ServerExchangeError.historyExpired(Self.expired(.away, days: 45)) }
                throw ServerExchangeError.server(status: 503, code: "server_busy", retryAfter: 30)
            default: return ["results": []]
            }
        }
        let engine = try await Unit.engine(fixture, transport)
        head.value = try await fixture.store.serverExchangeState().cursor?.encoded ?? ""
        try await Unit.acknowledgeAll(fixture)
        _ = await engine.forceFullSynchronization()
        #expect(try await engine.reconnectionForTesting() == nil, "reconnected")
        #expect(try await engine.logEntries().contains { $0.kind == "reconnected" })
        #expect(snapshots.all.count == 2 && snapshots.all.last?["sync_stamp"] == Self.stamp, "the repair asked again, with the fresh stamp")
        await engine.close()
        await fixture.close()
    }

    /// A server updated while this engine spoke protocol 1 refuses its requests (`426`): negotiating again offers protocol 2,
    /// and the exchange goes on with it; nothing pauses, nothing says the app needs updating, and nothing is left to end later.
    @Test func aVersionRefusalEndsWhenTheServerTakesThisAppsVersion() async throws {
        final class Upgrading: ServerExchangeTransport, @unchecked Sendable {
            private let lock = NSLock()
            var offered = 1
            private var negotiated: Int?
            let head = TokenBox("")
            func protocolVersion() async throws -> Int {
                lock.withLock {
                    if negotiated == nil { negotiated = offered }
                    return negotiated!
                }
            }
            func send(_ method: String, _ path: String, body: ContractJSON?) async throws -> ContractJSON {
                if path == "v1/info" { return ["server_id": "s", "protocol": ["min": 1, "max": .integer(Int64(offered))]] }
                let refused: Bool = lock.withLock {
                    guard offered == 2, (negotiated ?? 1) < 2 else { return false }
                    negotiated = nil
                    return true
                }
                if refused { throw ServerExchangeError.server(status: 426, code: "version_unsupported", retryAfter: nil) }
                return ["head": .string(head.value), "has_more": false, "items": [], "install_watermark": 0]
            }
        }
        let fixture = try await ServerLibraryFixture()
        let transport = Upgrading()
        try await fixture.store.setCursorForTesting(try SyncCursor(logID: ContractIdentity.randomUUID(), epoch: 1, seq: 0,
                                                                   digest: String(repeating: "0", count: 64)))
        let engine = try ServerSyncEngine(store: fixture.store, database: fixture.url,
                                          syncDatabase: fixture.directory.appendingPathComponent("sync.sqlite"),
                                          staging: fixture.directory.appendingPathComponent("staging"), transport: transport, vault: fixture.vault)
        transport.head.value = try await fixture.store.serverExchangeState().cursor?.encoded ?? ""
        #expect(await engine.exchange().completed)
        transport.offered = 2
        let upgraded = await engine.exchange()
        #expect(upgraded.pause == nil && upgraded.speaksProtocol2 && upgraded.completed, "\(upgraded)")
        #expect(try await fixture.store.serverExchangeState().pause == nil)
        await engine.close()
        await fixture.close()
    }

    /// The change-hint stream (`GET /v1/events`, a sync endpoint the version gate checks) speaks the version the exchange
    /// negotiated, so a compacted account serves it.
    @Test func theChangeHintsSpeakTheNegotiatedVersion() async throws {
        let server = try await LoopbackHTTPServer.start { request in
            let version = request.headers.first { $0.key.lowercased() == "nottennapod-protocol" }?.value
            return .init(status: version == "2" ? 404 : 426, body: Data("{\"error\":\"version_unsupported\",\"message\":\"\"}".utf8))
        }
        defer { server.stop() }
        var events = ServerEventStream(base: URL(string: "http://127.0.0.1:\(server.url.port!)")!, protocolVersion: { 2 }, token: { "t" })
            .hints().makeAsyncIterator()
        await #expect(throws: ServerChangeHintError.unsupported) { _ = try await events.next() }
    }

    // MARK: - Against the server

    /// The state a phone shows, with one episode's favorite set as `other` shows it (the change only this phone made).
    static func view(_ phone: ExchangePhone, takingFavoriteOf episode: String, from other: SyncedView) async throws -> SyncedView {
        var view = try await phone.view()
        view.episodes[episode]?.favorite = other.episodes[episode]?.favorite ?? false
        return view
    }

    /// The phone's local episode of a wire episode, or of another phone's local episode.
    static func local(_ phone: ExchangePhone, wire: String) async throws -> Int64 {
        let local = try await phone.store.localEpisodeForTesting(wire: wire)
        return try #require(local)
    }

    static func local(_ phone: ExchangePhone, of other: ExchangePhone, _ id: Int64) async throws -> Int64 {
        let wire = try await other.store.wireEpisodeForTesting(id)
        return try await local(phone, wire: try #require(wire))
    }

    static func archived(_ phone: ExchangePhone, _ sql: String) throws -> [[String?]] {
        try ServerLibraryFixture.rows(at: try #require(phone.location.syncDatabase), sql)
    }

    /// A phone that pulls keeps the stamp of the head its pull reached only once the pull's commits are archived; every
    /// later request presents it.
    @Test func aStampIsStoredOnlyWithThePullThatBroughtIt() async throws {
        try await ExchangeWorld.run { world in
            let a = try await world.attach("A")
            let one = try await Push.subscribed(world, a)
            await a.exchange()
            let b = try await world.attach("B")
            try await a.store.setFavorite(episodeID: one.episodes[0].id, favorite: true)
            await a.exchange()
            // B's attachment caught up to the head by a pull, and kept that pull's stamp.
            let attached = try await b.engine.syncStampForTesting()
            #expect(attached != nil)
            await b.engine.setCrashPoint(Push.crashOnce(at: "pull.spooled"))
            let crashed = await b.engine.exchange()
            #expect(crashed.error == "InjectedCrash()")
            #expect(try await b.engine.syncStampForTesting() == attached, "the view was downloaded, nothing of it committed: no new stamp")
            await b.engine.setCrashPoint(nil)
            await b.exchange()
            let stamp = try #require(try await b.engine.syncStampForTesting())
            let cursor = try #require(try await b.store.serverExchangeState().cursor)
            #expect(stamp["head_seq"]?.integerValue == cursor.seq && stamp["log_id"]?.stringValue == cursor.logID)
            try await b.store.setFavorite(episodeID: try await Self.local(b, of: a, one.episodes[1].id), favorite: true)
            await b.exchange()
            let sent = b.transport.requests.suffix(2)
            #expect(sent.allSatisfy { $0.body?["sync_stamp"] == stamp }, "\(sent.map(\.path))")
        }
    }

    /// A protocol-2 phone keeps, for each commit it pulls, the record keys it carried and its seal (PROTOCOL §17.18), from its
    /// first protocol-2 cursor (its fork floor).
    @Test func aPulledCommitLeavesItsKeysAndSeal() async throws {
        try await ExchangeWorld.run { world in
            let a = try await world.attach("A")
            let one = try await Push.subscribed(world, a)
            await a.exchange()
            let b = try await world.attach("B")
            let first = try #require(try await b.store.serverExchangeState().cursor)
            try await a.store.setFavorite(episodeID: one.episodes[0].id, favorite: true)
            try await a.store.setFavorite(episodeID: one.episodes[1].id, favorite: true)
            await a.exchange()
            await b.exchange()
            let head = try #require(try await b.store.serverExchangeState().cursor)
            #expect(head.seq > first.seq)
            #expect(try Self.archived(b, "SELECT CAST(value AS TEXT) FROM protocol2_state WHERE key = 'fork_floor'") == [[String(first.seq)]])
            let sealed = try Self.archived(b, "SELECT seq FROM commit_seals WHERE seal IS NOT NULL ORDER BY seq").compactMap { $0[0] }
            #expect(sealed == (first.seq + 1...head.seq).map(String.init), "every pulled commit's seal: \(sealed)")
            let keyed = try Self.archived(b, "SELECT DISTINCT seq FROM ntp_commit_keys ORDER BY seq").compactMap { $0[0] }
            #expect(keyed == (first.seq + 1...head.seq).map(String.init), "every pulled commit's keys: \(keyed)")
            let favorites = try Self.archived(b, "SELECT count(*) FROM ntp_commit_keys WHERE field_group = 'favorite'")
            #expect(favorites == [["2"]])
        }
    }

    /// Against a protocol-1 server (its `GET /v1/info` says 1, so it serves protocol 1's rules): no request carries a
    /// protocol-2 member, nothing of protocol 2 is kept, the page offers no protocol-2 action, and sync works as before.
    @Test func aProtocol1ServerSeesNothingOfProtocol2() async throws {
        try await ExchangeWorld.run { world in
            let a = try await world.attach("A")
            let one = try await Push.subscribed(world, a)
            await a.exchange()
            let b = try await world.attach("B", protocol1: true)
            try await a.store.setFavorite(episodeID: one.episodes[0].id, favorite: true)
            await a.exchange()
            try await b.store.setFavorite(episodeID: try await Self.local(b, of: a, one.episodes[1].id), favorite: true)
            let report = await b.exchange()
            #expect(report.completed && !report.speaksProtocol2, "\(report)")
            await a.exchange()
            #expect(try await a.view() == b.view())
            let members = Set(b.transport.requests.compactMap { $0.body?.objectValue?.names }.joined())
            #expect(members.isDisjoint(with: ["sync_stamp", "reconnect", "since", "keys", "pruned_through"]), "\(members)")
            for table in ["protocol2_state", "commit_seals", "ntp_commit_keys"] {
                #expect(try Self.archived(b, "SELECT count(*) FROM \(table)") == [["0"]], "nothing of protocol 2 is kept: \(table)")
            }
        }
    }

    // MARK: - Absence on the server's own compaction (PROTOCOL §17.4, §17.9, §17.22 P2 and P3)

    /// B, with two changes it could not send, comes back after `days` days: the server ran all along (B was away) or was
    /// stopped for all but the first `running` of them (an outage). Its checked push is answered `history_expired`; B pushes
    /// the same changes again at once with `merge` consent through their last slot, then takes what changed by a reconnect
    /// pull from its cursor, which the quiet account's log still serves: only the commits it missed, never a snapshot. Where
    /// A and B changed the same episode, the later change wins, though B's reached the server last. The log says so in the
    /// server's terms and nothing is asked. B's next change, its clock behind the server's horizon, is answered `late` and
    /// merged by itself with its line: sync never stops.
    @Test(arguments: [(days: 31, running: 31), (days: 41, running: 3)])
    func aPhoneThatComesBackMergesByItselfAndTakesOnlyWhatChanged(days: Int, running: Int) async throws {
        try await ExchangeWorld.run { world in
            let a = try await world.attach("A")
            let one = try await Push.subscribed(world, a, count: 4)
            try await a.store.setFavorite(episodeID: one.episodes[0].id, favorite: true)
            await a.exchange()
            let b = try await world.attach("B")
            await b.exchange()
            var wires: [String] = [], onB: [Int64] = []
            for episode in one.episodes {
                let wire = try #require(try await a.store.wireEpisodeForTesting(episode.id))
                wires.append(wire)
                onB.append(try await Self.local(b, wire: wire))
            }
            let since = try #require(try await b.store.serverExchangeState().cursor)
            // Away from the server, B unfavourites episode 0 and favourites episode 1; later, A unfavourites episode 0 and
            // favourites it again. Episode 0's later change is A's.
            try await b.store.setFavorite(episodeID: onB[0], favorite: false)
            try await b.store.setFavorite(episodeID: onB[1], favorite: true)
            try await a.store.setFavorite(episodeID: one.episodes[0].id, favorite: false)
            try await a.store.setFavorite(episodeID: one.episodes[0].id, favorite: true)
            try await world.server.comeBack(afterDays: running, running: true)
            if days > running { try await world.server.comeBack(afterDays: days - running, running: false) }
            #expect(await a.exchange().error == nil)

            let asked = b.transport.requests.count
            let report = await b.exchange()
            #expect(report.error == nil && report.pause == nil && report.retryAfter == nil, "a reconnection is not a failure: \(report)")
            let sent = b.transport.requests.dropFirst(asked)
            let pushes = sent.filter { $0.path == "v1/push" }.compactMap(\.body)
            #expect(pushes.count == 2 && pushes.first?["stale"] == nil && pushes.first?["sync_stamp"] != nil, "a checked push first: \(pushes)")
            let slots = pushes.last?["operations"]?.arrayValue?.compactMap { $0["install_seq"]?.integerValue } ?? []
            #expect(slots.count == 2 && pushes.last?["stale"] == ["decision": "merge", "through_install_seq": .integer(slots.max() ?? 0)],
                    "the same changes again, merged through their last slot: \(String(describing: pushes.last?["stale"]))")
            let pulls = sent.filter { $0.path == "v1/pull" }.compactMap(\.body)
            #expect(pulls.count == 1 && pulls.first?["reconnect"] == true && pulls.first?["cursor"]?.stringValue == since.encoded,
                    "one reconnect pull from B's cursor: \(pulls)")
            #expect(!sent.contains { $0.path == "v1/snapshot" }, "the cursor is still served: no snapshot")
            let line = days > running
                ? "The server was unavailable for \(days - running) of the \(days) days since this iPhone last synchronized; its 2 changes were merged."
                : "Reconnected after \(days) days away; 2 changes made on this iPhone were merged. Where the same thing changed on both, the later change won."
            let log = try await b.engine.logEntries()
            #expect(log.contains { $0.kind == "reconnected" && $0.detail == line }, "\(log.map(\.detail))")
            #expect(try await b.engine.reconnectionForTesting() == nil, "the fresh stamp ended it")
            #expect(try await b.engine.staleConsentForTesting() == nil, "and its consent")
            #expect(try await b.engine.syncStampForTesting()?["head_seq"]?.integerValue == b.store.serverExchangeState().cursor?.seq)

            // Made now, B's change is older than the server's horizon: answered `late`, it is merged by itself.
            try await b.store.setFavorite(episodeID: onB[2], favorite: true)
            let late = await b.exchange()
            #expect(late.error == nil && late.pause == nil && late.unsentChanges == 0, "\(late)")
            #expect(try await b.engine.logEntries().contains { $0.kind == "late" && $0.detail == "1 change older than 30 days was merged." })
            await a.exchange()
            let fresh = try await world.attach("fresh")
            let view = try await fresh.view()
            #expect(view.episodes[wires[0]]?.favorite == true, "the later change, A's, wins")
            #expect(view.episodes[wires[1]]?.favorite == true && view.episodes[wires[2]]?.favorite == true, "B's changes merged")
            #expect(try await a.view() == view)
            #expect(try await b.view() == view)
        }
    }

    /// A quiet account (P3, D1): A, at the head with nothing to send, comes back 45 days later. Its checked pull is answered
    /// `history_expired`, and the reconnection is one reconnect pull bringing only the stamp and floor (bytes measured):
    /// nothing pushed, no snapshot, nothing asked, and the log's line.
    @Test func aQuietPhoneComesBackSilentlyWithOnlyItsStamp() async throws {
        try await ExchangeWorld.run { world in
            let a = try await world.attach("A")
            _ = try await Push.subscribed(world, a)
            await a.exchange()
            await a.exchange()
            let head = try #require(try await a.store.serverExchangeState().cursor)
            try await world.server.comeBack(afterDays: 45, running: true)
            let bytes = Protocol2ClientTests.Bodies()
            a.transport.handler = { method, path, body, server in
                let answer = try await server.send(method, path, body: body)
                bytes.add(.integer(Int64(try answer.canonicalData().count)))
                return answer
            }
            let asked = a.transport.requests.count
            let report = await a.exchange()
            #expect(report.completed, "\(report)")
            let sent = a.transport.requests.dropFirst(asked)
            #expect(sent.map(\.path) == ["v1/pull", "v1/pull"] && sent.first?.body?["reconnect"] == nil && sent.last?.body?["reconnect"] == true,
                    "\(sent.map(\.path))")
            let size = bytes.all.compactMap(\.integerValue).reduce(0, +)
            print("a reconnection at the head downloads \(size) bytes (uncompressed JSON)")
            #expect(size < 2_048)
            #expect(try await a.store.serverExchangeState().cursor == head)
            #expect(try await a.engine.logEntries().contains { $0.detail == "Reconnected after 45 days away; nothing was waiting to be sent." })
            #expect(try await a.engine.reconnectionForTesting() == nil)
        }
    }

    /// A reconnection whose cursor the server no longer serves (below the log floor) takes what changed by a `state` snapshot
    /// from its cursor and activates it while audio plays, within the library: a delta, when B's cursor is at or after the
    /// recovery floor (a daily backup held it), becomes one unit over the cursor; otherwise a full snapshot replaces the
    /// base. Either way the phone then shows what a phone that pulled every commit shows, its own unsent change kept on top;
    /// its evidence after the floor and stamp are a pulled phone's, its known frontier the server's; and its change is merged once its push
    /// gets through, ending the reconnection with the log's line.
    @Test(arguments: [true, false]) func aReconnectionBelowTheLogFloorCatchesUpByAStateSnapshot(delta: Bool) async throws {
        try await ExchangeWorld.run { world in
            let (a, b, one, since) = try await Self.awayBelowTheFloor(world, delta: delta, pulledAlongside: true)
            let c = try #require(world.phones.first { $0.name == "C" })
            await c.exchange()
            let wire = try #require(try await a.store.wireEpisodeForTesting(one.episodes[7].id))
            try await b.store.setFavorite(episodeID: try await Self.local(b, wire: wire), favorite: true)
            // B's change can't reach the server yet; the server serves the snapshot B asks for, as a delta from its cursor or in
            // full, and says which.
            let answers = Protocol2ClientTests.Bodies()
            b.transport.handler = { method, path, body, server in
                if path == "v1/push" { throw ServerExchangeError.server(status: 503, code: "server_busy", retryAfter: 1) }
                let answer = try await server.send(method, path, body: body)
                if path == "v1/snapshot" { answers.add(answer) }
                return answer
            }
            b.playing.value = true
            let sentBefore = b.transport.requests.count
            var report = await b.exchange()
            for _ in 0..<2 where !b.transport.requests.dropFirst(sentBefore).contains(where: { $0.path == "v1/snapshot" }) { report = await b.exchange() }
            #expect(!report.waitingForPause && report.error == nil, "nothing waits for playback: \(report)")
            let sent = b.transport.requests.dropFirst(sentBefore)
            let snapshots = sent.filter { $0.path == "v1/snapshot" }
            #expect(snapshots.first?.body?["mode"] == "state" && snapshots.first?.body?["since"]?["seq"]?.integerValue == since.seq)
            #expect(!sent.contains { $0.path == "v1/pull" && $0.body?["reconnect"] == true }, "no pull from a cursor the server no longer serves")
            #expect(answers.all.first?["delta"] == .bool(delta), "the server's answer is a \(delta ? "delta" : "full snapshot")")
            let records = answers.all.flatMap { $0["items"]?.arrayValue ?? [] }.filter { $0["record"] != nil }.count
            let all = Int(try c.rows("SELECT count(*) FROM ntp_records")[0][0] ?? "0") ?? 0
            #expect(delta ? records > 0 && records * 2 < all : records >= all, "a delta carries what changed (\(records) of \(all) records)")

            let shown = try await c.view()
            #expect(try await b.view().episodes[wire]?.favorite == true, "B's unsent change stays shown")
            #expect(try await Self.view(b, takingFavoriteOf: wire, from: shown).differences(from: shown).isEmpty)
            let floors = answers.all.flatMap { $0["items"]?.arrayValue ?? [] }.compactMap { $0["floor"]?["recovery_floor"]?.arrayValue?.last?.integerValue }
            let floor = try #require(floors.first, "the snapshot carries the recovery floor")
            let window = "SELECT op_id FROM archive_entries WHERE seq > \(floor) ORDER BY op_id"
            #expect(try Self.archived(b, window) == Self.archived(c, window), "the evidence after the floor a pulled phone has")
            // The snapshot's frontier, a delta's or a full one's, is the server's, which the phone's next changes depend on (§17.11).
            let frontier = "SELECT node_id FROM ntp_nodes WHERE frontier = 1 AND kind = 'pulled' ORDER BY node_id"
            let served = answers.all.flatMap { $0["items"]?.arrayValue ?? [] }.flatMap { $0["frontier"]?.arrayValue ?? [] }
                .compactMap(\.stringValue).sorted()
            #expect(try b.rows(frontier).compactMap { $0[0] } == served, "the server's frontier")
            let head = try #require(try await b.store.serverExchangeState().cursor)
            #expect(head == (try await c.store.serverExchangeState().cursor))
            #expect(try await b.engine.syncStampForTesting()?["head_seq"]?.integerValue == head.seq)
            #expect(try await b.engine.reconnectionForTesting() != nil, "its change is not merged yet")

            b.transport.handler = nil
            b.playing.value = false
            await b.exchange()
            let log = try await b.engine.logEntries()
            #expect(log.contains { $0.kind == "reconnected" && $0.detail.hasPrefix("Reconnected after 32 days away; 1 change made on this iPhone was merged.") },
                    "\(log.map(\.detail))")
            #expect(try await b.engine.reconnectionForTesting() == nil)
            await c.exchange()
            #expect(try await c.view().episodes[wire]?.favorite == true, "merged")
        }
    }

    /// Phone B away below the log floor while A made several commits: the server comes back 32 days after B's last pull and
    /// compacts the account, its log floor past them all. With `delta`, a daily backup taken a day after B's pull holds B's
    /// cursor, so the recovery floor stays there and B's `state` snapshot is a delta from it; otherwise the floor is the head
    /// and the snapshot is full (PROTOCOL §17.6, §17.9). `pulledAlongside`: phone C, attached with B, pulled every commit A
    /// made before the server went away. Returns A, B, A's podcast and B's cursor; B's reconnection begins with its next
    /// exchange.
    static func awayBelowTheFloor(_ world: ExchangeWorld, delta: Bool, pulledAlongside: Bool = false)
        async throws -> (a: ExchangePhone, b: ExchangePhone, one: LibraryFeed, since: SyncCursor) {
        let a = try await world.attach("A")
        let one = try await Push.subscribed(world, a, count: 8)
        await a.exchange()
        let b = try await world.attach("B")
        await b.exchange()
        let c = pulledAlongside ? try await world.attach("C") : nil
        await c?.exchange()
        let since = try #require(try await b.store.serverExchangeState().cursor)
        if delta { try await world.server.comeBack(afterDays: 1, running: true) }
        for episode in one.episodes.prefix(4) {
            try await a.store.setFavorite(episodeID: episode.id, favorite: true)
            await a.exchange()
        }
        try await a.store.setFavorite(episodeID: one.episodes[0].id, favorite: false)
        await a.exchange()
        #expect(try await a.store.serverExchangeState().cursor!.seq > since.seq + 2)
        await c?.exchange()
        try await world.server.comeBack(afterDays: delta ? 31 : 32, running: true)
        return (a, b, one, since)
    }

    /// The §17.9 order: B's unsent change is merged (pushed with consent), then the `state` snapshot from its cursor brings
    /// the head, past the commit that took it. That change retires with the snapshot's activation, as a pulled commit
    /// retires it: nothing of it stays in the outbox or as an overlay, so a later change from another device shows.
    @Test(arguments: [true, false]) func aStateSnapshotRetiresWhatTheServerHolds(delta: Bool) async throws {
        try await ExchangeWorld.run { world in
            let (a, b, one, _) = try await Self.awayBelowTheFloor(world, delta: delta)
            let wire = try #require(try await a.store.wireEpisodeForTesting(one.episodes[7].id))
            try await b.store.setFavorite(episodeID: try await Self.local(b, wire: wire), favorite: true)
            let report = await b.exchange()
            #expect(report.error == nil && report.unsentChanges == 0, "\(report)")
            #expect(try b.rows("SELECT count(*) FROM ntp_outbox") == [["0"]], "the merged change retired")
            #expect(try b.rows("SELECT count(*) FROM ntp_overlays") == [["0"]], "and its overlay")
            #expect(try await b.engine.reconnectionForTesting() == nil)
            try await a.store.setFavorite(episodeID: one.episodes[7].id, favorite: false)
            await a.exchange()
            await b.exchange()
            #expect(try await b.view().episodes[wire]?.favorite == false, "A's later change shows on B")
            #expect(try await b.view() == a.view())
        }
    }

    /// A full snapshot whose switch waits for a pause (a large library while audio plays) changes nothing meanwhile: the
    /// cursor, the known frontier, the fork floor and the commit keys stay as they were; at the pause the switch publishes
    /// and they all move to the snapshot's head together, its stamp then kept.
    @Test func aFullSnapshotChangesNothingUntilItsSwitchPublishes() async throws {
        try await ExchangeWorld.run { world in
            let (_, b, _, since) = try await Self.awayBelowTheFloor(world, delta: false)
            let kept = """
                SELECT (SELECT CAST(value AS TEXT) FROM protocol2_state WHERE key = 'fork_floor'), (SELECT count(*) FROM ntp_commit_keys),
                       (SELECT count(*) FROM commit_seals), (SELECT CAST(value AS TEXT) FROM protocol2_state WHERE key = 'sync_stamp')
                """
            let frontier = "SELECT node_id FROM ntp_nodes WHERE frontier = 1 ORDER BY node_id"
            let before = (try Self.archived(b, kept), try b.rows(frontier))
            await b.engine.setSnapshotTesting(pageLimit: 4, stagingWhilePlaying: 1)
            b.playing.value = true
            let started = b.transport.requests.count
            var waiting = await b.engine.exchange()
            for _ in 0..<2 where !b.transport.requests.dropFirst(started).contains(where: { $0.path == "v1/snapshot" }) {
                waiting = await b.engine.exchange()
            }
            #expect(waiting.waitingForPause, "\(waiting)")
            // Its first page says it is a full snapshot: no later page is asked for while audio plays.
            let pages = b.transport.requests.dropFirst(started).filter { $0.path == "v1/snapshot" }
            #expect(!pages.isEmpty && pages.allSatisfy { $0.body?["page"] == nil }, "\(pages.count) requests")
            #expect(try await b.store.serverExchangeState().cursor == since)
            #expect(try Self.archived(b, kept) == before.0, "the fork ledger and the stamp are as they were")
            #expect(try b.rows(frontier) == before.1, "the known frontier is as it was")
            // While it waits, later exchanges (a playback checkpoint's) neither download, verify nor stage it again: the one rule
            // a full switch follows while a large library plays.
            let steps = Protocol2ClientTests.Bodies()
            await b.engine.setCrashPoint { point in steps.add(.string(point)) }
            let asked = b.transport.requests.count
            #expect(await b.engine.exchange().waitingForPause)
            #expect(!steps.all.contains("full.staged") && !steps.all.contains("full.archived"), "\(steps.all)")
            #expect(!b.transport.requests.dropFirst(asked).contains { $0.path == "v1/snapshot" })
            await b.engine.setCrashPoint(nil)
            b.playing.value = false
            let published = await b.exchange()
            #expect(published.reprojected, "\(published)")
            let head = try #require(try await b.store.serverExchangeState().cursor)
            #expect(head.seq > since.seq)
            #expect(try Self.archived(b, "SELECT CAST(value AS TEXT) FROM protocol2_state WHERE key = 'fork_floor'") == [[String(head.seq)]])
            #expect(try await b.engine.syncStampForTesting()?["head_seq"]?.integerValue == head.seq)
            #expect(try b.rows(frontier) != before.1, "the server's frontier, with the switch")
            #expect(try await b.engine.reconnectionForTesting() == nil)
        }
    }

    /// A delta whose unit waits (over the budget while the app is in use) leaves the reconnection open and keeps no stamp: the
    /// next exchange in the background applies it, and only then is its stamp kept and the reconnection's one line written.
    @Test func aDeferredDeltaEndsTheReconnectionOnlyWhenItApplies() async throws {
        try await ExchangeWorld.run { world in
            let (_, b, _, since) = try await Self.awayBelowTheFloor(world, delta: true)
            let attached = try await b.engine.syncStampForTesting()
            await b.engine.setBudgets(direct: 0, publish: 0)
            b.foreground.value = true
            let waiting = await b.engine.exchange()
            #expect(waiting.waitingForBackground, "\(waiting)")
            #expect(try await b.store.serverExchangeState().cursor == since)
            #expect(try await b.engine.reconnectionForTesting() != nil, "the reconnection stays open while its delta waits")
            #expect(try await b.engine.syncStampForTesting() == attached, "no stamp before the delta applies")
            b.foreground.value = false
            await b.exchange()
            let head = try #require(try await b.store.serverExchangeState().cursor)
            #expect(head.seq > since.seq)
            #expect(try await b.engine.syncStampForTesting()?["head_seq"]?.integerValue == head.seq)
            #expect(try await b.engine.reconnectionForTesting() == nil)
            #expect(try await b.engine.logEntries().filter { $0.kind == "reconnected" }.count == 1)
        }
    }

    /// A reconnection's `state` snapshot keeps the server's cut answers as a pull keeps them (PROTOCOL §17.12, §17.18): after the
    /// floor A listens to an episode, removes it from its history and clears the history; B, away below the log floor, catches
    /// up by a `state` snapshot (a delta or in full) and holds each answer the snapshot carried: the removal's covered list,
    /// the clear's `through` and uncovered nodes.
    @Test(arguments: [true, false]) func aStateSnapshotKeepsItsCutAnswers(delta: Bool) async throws {
        try await ExchangeWorld.run { world in
            let (a, b, one, _) = try await Self.awayBelowTheFloor(world, delta: delta)
            await a.exchange()
            let episode = one.episodes[5].id
            let player = StorePlayer(a.store, realTime: ())
            try await player.load(episode); try await player.play(); try await player.listen(10); try await player.pause()
            await a.exchange()
            try await a.store.projectForTesting(episode) { $0.userState.lastPlayedHistoryMilliseconds = 1_000 }
            let removal = try #require(try await a.store.removeFromPlaybackHistoryWithUndo(episode))
            await a.store.releaseHistoryRemoval(removal)
            await a.exchange()
            _ = try await a.store.clearPlaybackHistory()
            await a.exchange()
            let answers = Protocol2ClientTests.Bodies()
            b.transport.handler = { method, path, body, server in
                let answer = try await server.send(method, path, body: body)
                if path == "v1/snapshot" { answers.add(answer) }
                return answer
            }
            for _ in 0..<3 {
                if !answers.all.isEmpty, try await b.engine.reconnectionForTesting() == nil { break }
                await b.exchange()
            }
            #expect(answers.all.first?["delta"] == .bool(delta))
            let coverage = answers.all.flatMap { $0["items"]?.arrayValue ?? [] }.compactMap { $0["cut_coverage"] }
            #expect(coverage.contains { $0["covered"] != nil } && coverage.contains { $0["through"] != nil }, "\(coverage)")
            for answer in coverage {
                let cut = try #require(answer["cut"]?.stringValue)
                if let covered = answer["covered"]?.arrayValue {
                    let held = try Self.archived(b, "SELECT node FROM ntp_removal_covered WHERE removal = '\(cut)' ORDER BY node").compactMap { $0[0] }
                    #expect(try Self.archived(b, "SELECT count(*) FROM ntp_cut_answers WHERE cut = '\(cut)' AND through IS NULL") == [["1"]], "\(cut)")
                    #expect(held == covered.compactMap { $0["node"]?.stringValue }.sorted(), "\(cut)")
                } else {
                    let through = try #require(answer["through"]?.arrayValue?.last?.integerValue)
                    #expect(try Self.archived(b, "SELECT through FROM ntp_cut_answers WHERE cut = '\(cut)'") == [[String(through)]], "\(cut)")
                }
            }
        }
    }

    /// Every snapshot download passes the gate before each page (PROTOCOL §17.20): a Force full synchronization whose first page
    /// arrived as audio starts asks for no later page while a large library plays; at the pause it goes on from its next page.
    @Test func forceFullSynchronizationAsksForNoLaterPageOncePlaybackStarts() async throws {
        try await ExchangeWorld.run { world in
            let a = try await world.attach("A")
            _ = try await Push.subscribed(world, a, count: 8)
            await a.exchange()
            await a.engine.setSnapshotTesting(pageLimit: 4, stagingWhilePlaying: 1)
            let playing = a.playing
            a.transport.handler = { method, path, body, server in
                let answer = try await server.send(method, path, body: body)
                if path == "v1/snapshot", body?["page"] == nil, answer["has_more"] == true { playing.value = true }
                return answer
            }
            let started = a.transport.requests.count
            let waiting = await a.engine.forceFullSynchronization()
            #expect(waiting.waitingForPause && !waiting.reprojected, "\(waiting)")
            let pages = a.transport.requests.dropFirst(started).filter { $0.path == "v1/snapshot" }
            #expect(!pages.isEmpty && pages.allSatisfy { $0.body?["page"] == nil }, "\(pages.count) requests")
            a.transport.handler = nil
            a.playing.value = false
            let published = await a.engine.forceFullSynchronization()
            #expect(published.reprojected, "\(published)")
            #expect(a.transport.requests.dropFirst(started).contains { $0.path == "v1/snapshot" && $0.body?["page"] != nil }, "it went on from its next page")
        }
    }

    /// The real transport forgets the version it negotiated when the server refuses it (`426`, PROTOCOL §17.1): it spoke
    /// protocol 1 with a server that then took protocol 2, and the next request asks `GET /v1/info` again and speaks 2.
    @Test func theTransportAsksTheVersionAgainAfterARefusal() async throws {
        final class Upgrading: SynchronizationHTTPTransport, @unchecked Sendable {
            private let lock = NSLock()
            private var max = 1
            private var sent: [(path: String, version: String?)] = []
            var requests: [(path: String, version: String?)] { lock.withLock { sent } }
            func upgrade() { lock.withLock { max = 2 } }
            func send(_ request: URLRequest) async throws -> SynchronizationHTTPResponse {
                let path = request.url?.path ?? "", version = request.value(forHTTPHeaderField: "NotTennaPod-Protocol")
                let max = lock.withLock { sent.append((path, version)); return self.max }
                if path.hasSuffix("/v1/info") {
                    return .init(status: 200, body: Data(#"{"server_id":"s","protocol":{"min":\#(max),"max":\#(max)}}"#.utf8))
                }
                if version != String(max) { return .init(status: 426, body: Data(#"{"error":"version_unsupported","message":"m"}"#.utf8)) }
                return .init(status: 200, body: Data("{}".utf8))
            }
        }
        let http = Upgrading()
        let transport = HTTPServerExchangeTransport(base: URL(string: "http://127.0.0.1:1")!, transport: http, token: { "t" })
        _ = try await transport.send("POST", "v1/push", body: [:])
        #expect(try await transport.protocolVersion() == 1)
        http.upgrade()
        await #expect(throws: (any Error).self) { _ = try await transport.send("POST", "v1/push", body: [:]) }
        _ = try await transport.send("POST", "v1/push", body: [:])
        #expect(try await transport.protocolVersion() == 2)
        let infos = http.requests.filter { $0.path.hasSuffix("/v1/info") }.count
        #expect(infos == 2 && http.requests.last?.version == "2", "\(http.requests)")
    }

    /// A `state` snapshot's frontier becomes the known frontier, all of it (PROTOCOL §17.11): B's own change, sent and pulled
    /// back before B went away, is a node A's later changes and A's clear of its history depend on; once B caught up by a `state`
    /// snapshot (a delta or in
    /// full), the nodes B's next change depends on are exactly the server's frontier, its own old node no longer among them.
    @Test(arguments: [true, false]) func aStateSnapshotsFrontierIsTheKnownFrontier(delta: Bool) async throws {
        try await ExchangeWorld.run { world in
            let a = try await world.attach("A")
            let one = try await Push.subscribed(world, a, count: 8)
            await a.exchange()
            let b = try await world.attach("B")
            await b.exchange()
            try await b.store.setFavorite(episodeID: try await Self.local(b, of: a, one.episodes[6].id), favorite: true)
            await b.exchange()
            await b.exchange()
            let own = try b.rows("SELECT node_id FROM ntp_nodes WHERE kind = 'local' AND frontier = 1").compactMap { $0[0] }
            #expect(own.count == 1, "B's own node is on its frontier: \(own)")
            await a.exchange()
            if delta { try await world.server.comeBack(afterDays: 1, running: true) }
            for episode in one.episodes.prefix(4) {
                try await a.store.setFavorite(episodeID: episode.id, favorite: true)
                await a.exchange()
            }
            // A clear depends on the whole frontier A knows: B's node leaves the server's.
            _ = try await a.store.clearPlaybackHistory()
            await a.exchange()
            try await world.server.comeBack(afterDays: delta ? 31 : 32, running: true)
            let answers = Protocol2ClientTests.Bodies()
            b.transport.handler = { method, path, body, server in
                let answer = try await server.send(method, path, body: body)
                if path == "v1/snapshot" { answers.add(answer) }
                return answer
            }
            for _ in 0..<3 {
                if !answers.all.isEmpty, try await b.engine.reconnectionForTesting() == nil { break }
                await b.exchange()
            }
            #expect(answers.all.first?["delta"] == .bool(delta))
            let served = answers.all.flatMap { $0["items"]?.arrayValue ?? [] }.flatMap { $0["frontier"]?.arrayValue ?? [] }.compactMap(\.stringValue).sorted()
            let known = try b.rows("SELECT node_id FROM ntp_nodes WHERE frontier = 1 AND kind != 'draft' ORDER BY node_id").compactMap { $0[0] }
            #expect(!served.isEmpty && known == served, "known \(known), served \(served)")
            #expect(try b.rows("SELECT count(*) FROM ntp_outbox") == [["0"]])
        }
    }

    /// A full `state` snapshot's switch cuts this phone's open listening sessions at the statistics resets it brings, as a
    /// pulled commit's unit does (PROTOCOL §8.8, §17.11): B listens 20 s and pauses, its session open; away below the log floor
    /// (A's later changes passed it), it misses A's reset of the statistics, made after the floor. Caught up by a full `state` snapshot, B shows no played
    /// time for the episode, as A does.
    @Test func aFullStateSnapshotCutsOpenSessionsAtItsResets() async throws {
        try await ExchangeWorld.run { world in
            let a = try await world.attach("A")
            let one = try await Push.subscribed(world, a, count: 4)
            await a.exchange()
            let b = try await world.attach("B")
            await b.exchange()
            let episode = one.episodes[1].id
            let onB = try await Self.local(b, of: a, episode)
            let player = StorePlayer(b.store, realTime: ())
            try await player.load(onB); try await player.play(); try await player.listen(20); try await player.pause()
            await b.exchange()
            await b.exchange()
            await a.exchange()
            #expect(try await a.store.episode(id: episode)?.userState.playedDurationMilliseconds == 20_000)
            // A's commits after B's cursor: the compaction's log floor passes it.
            for other in [one.episodes[2], one.episodes[3]] {
                try await a.store.setFavorite(episodeID: other.id, favorite: true)
                await a.exchange()
            }
            try await world.server.comeBack(afterDays: 32, running: true)
            await a.exchange()
            try await a.store.resetPlayedDurationStatistics()
            await a.exchange()
            #expect(try await a.store.episode(id: episode)?.userState.playedDurationMilliseconds == 0)
            var reprojected = false
            for _ in 0..<3 where !reprojected { reprojected = await b.exchange().reprojected }
            #expect(reprojected, "B caught up by a full state snapshot")
            #expect(try await b.store.episode(id: onB)?.userState.playedDurationMilliseconds == 0, "the reset cut B's open session")
            await b.exchange()
            #expect(try await b.store.episode(id: onB)?.userState.playedDurationMilliseconds == 0)
        }
    }

    /// The server's data folder copied to a new folder and the server started there (PROTOCOL §17.15, P11): the phone's next
    /// synchronization is ordinary: no recovery, no sign-in, its change sent and the other phone's taken.
    @Test func aServerMovedToAnotherFolderIsOrdinarySync() async throws {
        try await ExchangeWorld.run { world in
            let a = try await world.attach("A")
            let one = try await Push.subscribed(world, a)
            await a.exchange()
            let b = try await world.attach("B")
            await b.exchange()
            world.server.stop(keepingData: true)
            let moved = world.server.directory.appendingPathComponent("data-before-the-move")
            try FileManager.default.moveItem(at: world.server.data, to: moved)
            try FileManager.default.copyItem(at: moved, to: world.server.data)
            try FileManager.default.removeItem(at: moved)
            try await world.server.launch()
            try await a.store.setFavorite(episodeID: one.episodes[0].id, favorite: true)
            let sent = await a.exchange()
            let taken = await b.exchange()
            for report in [sent, taken] {
                #expect(report.completed && report.recovery == nil && report.pause == nil, "\(report)")
            }
            #expect(try await b.view() == a.view())
        }
    }

    /// Use the server's library, end to end: the changes this phone has not sent are listed, discarded by the server under
    /// `discard` consent, and the phone shows the server's library.
    @Test func useTheServerLibraryDiscardsWhatItListedAndShowsTheServers() async throws {
        try await ExchangeWorld.run { world in
            let a = try await world.attach("A")
            let one = try await Push.subscribed(world, a)
            await a.exchange()
            let b = try await world.attach("B")
            await b.exchange()
            b.transport.handler = { method, path, body, server in
                if path == "v1/push" { throw ServerExchangeError.server(status: 503, code: "server_busy", retryAfter: 1) }
                return try await server.send(method, path, body: body)
            }
            let wire = try #require(try await a.store.wireEpisodeForTesting(one.episodes[0].id))
            try await b.store.setFavorite(episodeID: try await Self.local(b, wire: wire), favorite: true)
            await b.exchange()
            let summary = try #require(await b.engine.discardSummary())
            #expect(summary.count == 1 && summary.lines.first?.hasPrefix("Favourites: 1 added") == true, "\(summary.lines)")
            await b.engine.useServerLibrary(summary)
            b.transport.handler = nil
            let report = await b.exchange()
            #expect(report.completed && report.unsentChanges == 0, "\(report)")
            #expect(b.transport.requests.last { $0.path == "v1/push" }?.body?["stale"]?["decision"] == "discard")
            #expect(try b.rows("SELECT count(*) FROM ntp_outbox WHERE receipt IS NULL") == [["0"]])
            await a.exchange()
            #expect(try await b.view() == a.view(), "B shows the server's library")
            #expect(try await b.view().episodes[wire]?.favorite == false)
            // The log names what was discarded, as the web logs it.
            let logged = try await b.engine.logEntries().last { $0.kind == "discard" }?.detail
            #expect(logged == """
                1 change made on this iPhone was discarded. After switching, 1 episode and 0 subscriptions differ from what this iPhone showed.
                Favourites: 1 added
                """, "\(logged ?? "")")
        }
    }
}
