import Foundation
import Testing
@testable import NotTennaPodCore

/// Recovery on the protocol-2 server (PROTOCOL §17.14) and what a protocol-2 phone keeps (§17.18): the fork found from the
/// chain the phone sends, its evidence uploaded with seals and the last request `final`, the catch-up from the fork once
/// the server's derivation published, the restore's report in the Synchronization log, merging what can't rejoin, pruning
/// on an applied floor, and a first attachment by a `state` snapshot. Against the pinned server, restored with its own
/// commands while stopped and compacted by its own daily job on a moved clock (`ExchangeServer.comeBack`). The test's proxy
/// reshapes an answer only where the real server can't be brought to give it in a test: a floor at an arbitrary position
/// (between a change's receipt and its publication), a floor ahead of a cursor it still serves, and a change the restored
/// server can still place answered `before_floor`.
@Suite(.serialized) struct ServerProtocol2RecoveryTests {
    typealias Copies = ServerCopiesTests
    typealias Push = ServerExchangePushPullTests

    /// The answers the proxy saw, by path.
    final class Answers: @unchecked Sendable {
        private let lock = NSLock()
        private var list: [(path: String, body: ContractJSON?, answer: ContractJSON)] = []
        func add(_ path: String, _ body: ContractJSON?, _ answer: ContractJSON) { lock.withLock { list.append((path, body, answer)) } }
        var all: [(path: String, body: ContractJSON?, answer: ContractJSON)] { lock.withLock { list } }
        func bytes(_ path: String, where test: (ContractJSON?) -> Bool = { _ in true }) -> Int {
            all.filter { $0.path == path && test($0.body) }.reduce(0) { $0 + ((try? $1.answer.canonicalBytes().count) ?? 0) }
        }
    }

    /// Exchanges until the recovery finished (the derivation may take a moment), at most `limit` times.
    static func recover(_ phone: DevicePhone, limit: Int = 8, sourceLocation: SourceLocation = #_sourceLocation) async throws -> [ServerExchangeReport] {
        var reports: [ServerExchangeReport] = []
        for _ in 0..<limit {
            let report = await phone.engine.exchange()
            reports.append(report)
            #expect(report.pause == nil, "\(phone.name): \(String(describing: report.pause))", sourceLocation: sourceLocation)
            if try await phone.store.serverRecovery()?.finished == true { break }
            if let wait = report.retryAfter { try await Task.sleep(for: .milliseconds(min(wait, 2) * 250)) }
        }
        return reports
    }

    static func syncRows(_ phone: DevicePhone, _ sql: String) throws -> [[String?]] {
        try ServerLibraryFixture.rows(at: try #require(phone.location.syncDatabase), sql)
    }

    /// Keeps a second receipt version of an archived fact in `superseded_receipts`, as a replaced receipt is kept: its own,
    /// placed one index later. Returns it.
    static func keepSuperseded(_ phone: DevicePhone, _ op: String) throws -> ContractJSON {
        let archive = try ServerArchive(url: try #require(phone.location.syncDatabase))
        defer { try? archive.close() }
        guard case .object(var receipt) = try #require(try archive.receipt(opID: op)) else { throw HarnessError.server("no receipt") }
        receipt["index"] = .integer((receipt["index"]?.integerValue ?? 0) + 1)
        try archive.database.execute("INSERT INTO superseded_receipts(op_id, receipt, replaced_at) VALUES (?, ?, 0)",
                                     [.text(op), .blob(try ServerArchive.compress(try ContractJSON.object(receipt).canonicalBytes()))])
        return .object(receipt)
    }

    /// iOSRecoveryForkKeys, iOSDeltaReplacesFrontierAndEvidence (its recovery half), iOSSealsKeptAndUploaded,
    /// iOSRecoveryStatusNotHeldByOutbox, iOSRestoreWithoutSignIn: the server restored from yesterday's backup while phone B,
    /// five commits ahead of it, plays nothing and has an unsent change. B keeps its token and never asks anyone to sign in;
    /// its opening sends its chain and finds its fork at the backup's head, without a view; it inventories only what came
    /// after the fork, uploads it with its seals, the last request `final`; while the server derives, B's catch-up is busy
    /// and B keeps showing its own changes, its cursor unmoved; then a delta from the fork with the keys B's copy changed
    /// brings the server's records, frontier, seals and keys after the fork. "Restoring synchronization" ends at `finish`
    /// while B's own change still waits to be pushed, and the log has the report, naming the backup's date.
    @Test func aPhoneAheadOfTheBackupRecoversFromItsFork() async throws {
        try await ExchangeWorld.run { world in
            let (a, ids) = try await Copies.subscribed(world)
            await a.exchange()
            let b = try await world.device("B")
            await b.exchange()
            let backup = try await world.backUp()
            let atBackup = try #require(try await b.store.serverExchangeState().cursor)
            var wires: [String] = []
            for id in ids {
                try await a.store.setFavorite(episodeID: id, favorite: true)
                await a.exchange()
                wires.append(try #require(try await a.store.wireEpisodeForTesting(id)))
            }
            await b.exchange()
            let ahead = try #require(try await b.store.serverExchangeState().cursor)
            #expect(ahead.seq == atBackup.seq + 5, "five commits ahead of the backup")
            let shown = try await b.view()
            let unsent = try await ServerRecoveryTests.same(ids[0], from: a, on: b)
            // A receipt version B holds beside one of the lost facts' (as a replaced receipt is kept, PROTOCOL §17.18).
            let versioned = try #require(try Self.syncRows(b, "SELECT op_id FROM archive_entries WHERE seq = \(ahead.seq)").first?.first ?? nil)
            let superseded = try Self.keepSuperseded(b, versioned)
            await a.close()
            try await world.restore(backup)
            let predecessor = try await b.installID()

            // B's own change can't be pushed yet; the server's first two answers to its catch-up say the derivation runs. B waits
            // them out and, meanwhile, keeps showing its own changes on its unmoved base.
            try await b.store.markEpisodePlayed(episodeID: unsent, played: true)
            let answers = Answers()
            let whileDeriving = Protocol2ClientTests.Bodies()
            let last = wires[4]
            b.transport.handler = { method, path, body, server in
                if path == "v1/push" { throw ServerExchangeError.server(status: 503, code: "server_busy", retryAfter: 1) }
                if path == "v1/snapshot", body?["mode"] == "state", whileDeriving.all.count < 2 {
                    let favorite = try await b.view().episodes[last]?.favorite
                    let cursor = try await b.store.serverExchangeState().cursor?.seq
                    whileDeriving.add(["favorite": .bool(favorite == true), "cursor": cursor.map(ContractJSON.integer) ?? .null])
                    throw ServerExchangeError.server(status: 503, code: ServerExchangeError.deriving, retryAfter: 1)
                }
                let answer = try await server.send(method, path, body: body)
                answers.add(path, body, answer)
                return answer
            }
            let reports = try await Self.recover(b)
            #expect(whileDeriving.all == [["favorite": true, "cursor": .integer(ahead.seq)], ["favorite": true, "cursor": .integer(ahead.seq)]],
                    "\(whileDeriving.all)")
            #expect(reports.allSatisfy { $0.pause != .signIn }, "never asked to sign in")
            #expect(try await b.installID() != predecessor, "a successor installation, issued with the token B held")

            let sent = b.transport.requests
            let opening = try #require(sent.first { $0.path == "v1/snapshot" && $0.body?["mode"] == "recovery" }?.body)
            let chain = opening["chain"]?.arrayValue ?? []
            #expect(opening["limit"] == 1 && chain.first?["seq"]?.integerValue == ahead.seq, "\(chain)")
            #expect(chain.contains { $0["seq"]?.integerValue == atBackup.seq }, "the chain reaches the backup's head: \(chain)")
            #expect(try await b.log().contains { $0.kind == "recovery" && $0.detail == "this library's history forks from the server's at \(atBackup.seq)" })
            // The inventory lists only what came after the fork.
            let listed = sent.filter { $0.path == "v1/sync/recovery/inventory" }.flatMap { $0.body?["entries"]?.arrayValue ?? [] }
            #expect(!listed.isEmpty && listed.allSatisfy { ($0["position"]?.arrayValue?[1].integerValue ?? 0) > atBackup.seq }, "\(listed.count)")
            // Seals, and the last upload marked final.
            let uploads = sent.filter { $0.path == "v1/sync/recovery/upload" }
            let seals = uploads.flatMap { $0.body?["entries"]?.arrayValue ?? [] }.compactMap { $0["seal"]?["seq"]?.integerValue }
            #expect(Set(seals) == Set(atBackup.seq + 1...ahead.seq), "the seals of the commits after the fork: \(seals)")
            #expect(uploads.last?.body?["final"] == true && uploads.dropLast().allSatisfy { $0.body?["final"] == nil })
            // iOSSupersededVersionsKeptAndUploaded: the version kept beside the fact goes with the seals.
            let versions = uploads.flatMap { $0.body?["entries"]?.arrayValue ?? [] }.compactMap { $0["superseded"] }
            #expect(versions == [superseded], "\(versions)")
            // The catch-up: a delta from the fork, with the keys B's copy changed after it.
            let delta = try #require(answers.all.first { $0.path == "v1/snapshot" && $0.body?["mode"] == "state" })
            #expect(delta.body?["since"]?["seq"]?.integerValue == atBackup.seq && delta.body?["since"]?["digest"]?.stringValue == atBackup.digest)
            let keys = delta.body?["keys"]?.arrayValue ?? []
            #expect(keys.filter { $0["field_group"] == "favorite" }.count == 5, "\(keys)")
            #expect(delta.answer["delta"] == true)
            let bytes = answers.bytes("v1/snapshot") { $0?["mode"] == "state" }
            print("MEASURE recovery catch-up for a phone 5 commits ahead: \(bytes) bytes of state snapshot JSON (\(keys.count) keys sent)")
            let inventoryBytes = sent.filter { $0.path == "v1/sync/recovery/inventory" }.reduce(0) { $0 + ((try? $1.body?.canonicalBytes().count) ?? 0) }
            let uploadBytes = uploads.reduce(0) { $0 + ((try? $1.body?.canonicalBytes().count) ?? 0) }
            print("MEASURE recovery inventory: \(listed.count) entries, \(inventoryBytes) bytes sent, \(answers.bytes("v1/sync/recovery/inventory")) answered;"
                  + " uploads: \(uploads.count) requests, \(uploadBytes) bytes")

            // What B holds after the fork is the delta's: the frontier, the seals and keys of the server's chain.
            let head = try #require(try await b.store.serverExchangeState().cursor)
            #expect(head.epoch > atBackup.epoch)
            let frontier = answers.all.filter { $0.path == "v1/snapshot" && $0.body?["mode"] == "state" }
                .flatMap { $0.answer["items"]?.arrayValue ?? [] }.flatMap { $0["frontier"]?.arrayValue ?? [] }.compactMap(\.stringValue)
            let known = try b.rows("SELECT node_id FROM ntp_nodes WHERE frontier = 1 AND kind = 'pulled' ORDER BY node_id").compactMap { $0[0] }
            #expect(Set(known).isSuperset(of: frontier) && !frontier.isEmpty, "the server's frontier: \(frontier), known \(known)")
            let held = try Self.syncRows(b, "SELECT seq FROM commit_seals WHERE seq > \(atBackup.seq) ORDER BY seq").compactMap { $0[0].flatMap { Int64($0) } }
            #expect(held.allSatisfy { $0 <= head.seq } && held.last == head.seq, "the server's commits after the fork: \(held)")

            // B shows what it showed (the five changes recovered from B), plus its own unsent change; the recovery is over
            // while that change still waits to be pushed.
            #expect(try await b.view().withoutTitles.differences(from: shown.withoutTitles).count == 1)
            let final = try #require(reports.last)
            #expect(final.recovery == nil && final.unsentChanges == 1, "\(final)")
            let log = try await b.log()
            let restored = try #require(log.last { $0.kind == "restored" }?.detail)
            #expect(restored.hasPrefix("The server was restored from a backup of ") && restored.contains("Everything up to "), "\(restored)")
            #expect(restored.contains("5 changes recovered."), "\(restored)")
            b.transport.handler = nil
            await b.exchange()
            try await world.converge([b], "recovered")
        }
    }

    /// P9, the phone's half (PROTOCOL §17.14, §17.15, §17.20, §17.22): the server restored from yesterday's daily backup, the
    /// one its own daily job took, while B, three commits ahead of it, plays audio in the background with nobody using the
    /// app. B keeps its sign-in and recovers by itself while the audio plays, nothing waiting for a pause, and downloads only
    /// what changed after its fork: a delta from the daily's head. Everything converges.
    @Test func aRestoreOfYesterdaysDailyRecoversInTheBackgroundWhileAudioPlays() async throws {
        try await ExchangeWorld.run { world in
            let (a, ids) = try await Copies.subscribed(world)
            await a.exchange()
            let b = try await world.device("B")
            await b.exchange()
            _ = try await world.backUp()
            try await world.server.comeBack(afterDays: 1, running: true)
            let dailies = world.server.data.appendingPathComponent("backups/daily")
            let daily = try #require(try FileManager.default.contentsOfDirectory(at: dailies, includingPropertiesForKeys: nil)
                .filter { $0.lastPathComponent.hasPrefix("nottennapod-") }.sorted { $0.lastPathComponent < $1.lastPathComponent }.last)
            let atDaily = try #require(try await b.store.serverExchangeState().cursor)
            for id in ids.prefix(3) {
                try await b.store.setFavorite(episodeID: try await ServerRecoveryTests.same(id, from: a, on: b), favorite: true)
                #expect(await b.exchange().error == nil)
            }
            #expect(try await b.store.serverExchangeState().cursor?.seq == atDaily.seq + 3, "three commits ahead of the daily")
            await a.close()
            try await world.restore(daily)
            b.playing.value = true
            let answers = Answers()
            b.transport.handler = { method, path, body, server in
                let answer = try await server.send(method, path, body: body)
                answers.add(path, body, answer)
                return answer
            }
            let reports = try await Self.recover(b)
            #expect(reports.allSatisfy { $0.pause != .signIn && !$0.waitingForPause }, "\(reports)")
            #expect(try await b.store.serverRecovery()?.finished == true)
            let delta = try #require(answers.all.first { $0.path == "v1/snapshot" && $0.body?["mode"] == "state" })
            #expect(delta.body?["since"]?["seq"]?.integerValue == atDaily.seq && delta.answer["delta"] == true, "a delta from the daily's head")
            #expect(!answers.all.contains { $0.path == "v1/snapshot" && $0.body?["mode"] == "recovery" && $0.answer["items"]?.arrayValue?.isEmpty == false },
                    "no recovery snapshot's pages")
            print("MEASURE yesterday's daily restored, a phone 3 commits ahead: \(answers.bytes("v1/snapshot") { $0?["mode"] == "state" }) bytes of state snapshot JSON")
            b.playing.value = false
            b.transport.handler = nil
            try await world.converge([b], "daily")
            #expect(try await b.log().contains { $0.kind == "restored" && $0.detail.contains("3 changes recovered.") })
        }
    }

    /// The full catch-up (PROTOCOL §17.14): phone C attached after the backup, so its chain lists nothing the restored server
    /// holds. The opening answers that a full snapshot follows; C uploads its evidence, then catches up by a full `state`
    /// snapshot (never a recovery snapshot's pages), switches its base, and its fork floor is the snapshot's head. C signed
    /// in after the backup and is never asked to sign in again: the server re-establishes its credential. Interrupted right
    /// after the switch published, it finishes on relaunch: its seals and fork floor are the snapshot's, nothing of the lost
    /// timeline's is left (the restored server joined C's three changes in fewer commits).
    @Test(arguments: [nil, "full.published"]) func aPhoneWithNothingOnTheChainCatchesUpByAFullStateSnapshot(crash point: String?) async throws {
        try await ExchangeWorld.run { world in
            let (a, ids) = try await Copies.subscribed(world)
            await a.exchange()
            let backup = try await world.backUp()
            // Three commits after the backup, which C's recovery restores in fewer: C's old fork floor is past the new head.
            for id in ids.prefix(3) {
                try await a.store.setFavorite(episodeID: id, favorite: true)
                await a.exchange()
            }
            let c = try await world.device("C")
            await c.exchange()
            let shown = try await c.view()
            await a.close()
            try await world.restore(backup)
            if let point {
                await c.engine.setCrashPoint(Push.crashOnce(at: point))
                var crashed = false
                for _ in 0..<8 {
                    let report = await c.engine.exchange()
                    crashed = report.error == "InjectedCrash()"
                    if crashed { break }
                    if let wait = report.retryAfter { try await Task.sleep(for: .milliseconds(min(wait, 2) * 250)) }
                }
                #expect(crashed, "interrupted at \(point)")
                try await c.relaunch()
            }
            let reports = try await Self.recover(c)
            #expect(reports.allSatisfy { $0.pause != .signIn }, "never asked to sign in")
            let snapshots = c.transport.requests.filter { $0.path == "v1/snapshot" }.compactMap(\.body)
            #expect(snapshots.contains { $0["mode"] == "state" && $0["since"] == nil }, "\(snapshots.map { $0["mode"] })")
            #expect(!snapshots.contains { $0["mode"] == "recovery" && $0["limit"] != 1 }, "no recovery snapshot's pages")
            let head = try #require(try await c.store.serverExchangeState().cursor)
            #expect(try Self.syncRows(c, "SELECT CAST(value AS TEXT) FROM protocol2_state WHERE key = 'fork_floor'").first?.first == String(head.seq))
            #expect(try Self.syncRows(c, "SELECT count(*) FROM commit_seals WHERE seq > \(head.seq)") == [["0"]], "nothing of the lost timeline")
            #expect(try await c.view().withoutTitles.differences(from: shown.withoutTitles).isEmpty, "C shows what it showed, A's change recovered")
            try await world.converge([c], "full")
        }
    }

    /// P12, the phones' half (PROTOCOL §17.14, §17.20, §17.22): three phones recover together after a restore, in the
    /// background (nobody opens the app), C with a large backlog on a slow link (about 1 Mbit/s each way). Each phone's
    /// requests the server refused before it checked this run (the restore's `409`) were at most 64 KiB; every request was answered
    /// (no wait ran out); each finishes its recovery and sends everything; and all three converge with every change.
    @Test func threePhonesRecoverTogetherInTheBackgroundOneWithABacklogOnASlowLink() async throws {
        try await ExchangeWorld.run(feeds: ["/one.xml": ("One", "one", 5), "/big.xml": ("Big", "big", 600)]) { world in
            let (a, ids) = try await Copies.subscribed(world)
            await a.exchange()
            let b = try await world.device("B"), c = try await world.device("C")
            let big = try await c.store.insert(ServerExchangeAgreementTests.fetched(world.url("big.xml"), title: "Big", prefix: "big", count: 600))
            try await Copies.waitForCatalog(c, feedID: big.id)
            for phone in [a, b, c] { await phone.exchange() }
            let backup = try await world.backUp()
            // After the backup each phone makes a change that reaches the server; then C, away from it, a large backlog.
            try await a.store.setFavorite(episodeID: ids[0], favorite: true)
            await a.exchange()
            try await b.store.markEpisodePlayed(episodeID: try await ServerRecoveryTests.same(ids[1], from: a, on: b), played: true)
            await b.exchange()
            _ = try await c.store.enqueue([try await ServerRecoveryTests.same(ids[2], from: a, on: c)])
            await c.exchange()
            for episode in big.episodes { try await c.store.setFavorite(episodeID: episode.id, favorite: true) }
            try await world.restore(backup)
            let wires = [ServerRecoveryUnattendedTests.Wire(), ServerRecoveryUnattendedTests.Wire()]
            wires[0].install(on: a.transport)
            wires[1].install(on: b.transport)
            let slow = ServerRecoveryUnattendedTests.Wire()
            c.transport.handler = { method, path, body, server in
                let sent = (try? body?.canonicalData().count) ?? 0
                try await Task.sleep(for: .milliseconds(sent / 128))
                do {
                    let answer = try await server.send(method, path, body: body)
                    let received = (try? answer.canonicalData().count) ?? 0
                    try await Task.sleep(for: .milliseconds(received / 128))
                    slow.add(.init(path: path, sent: sent, received: received, milliseconds: 0, outcome: "ok"))
                    return answer
                } catch {
                    slow.add(.init(path: path, sent: sent, received: 0, milliseconds: 0, outcome: "\(error)"))
                    throw error
                }
            }
            try await withThrowingTaskGroup(of: Void.self) { group in
                for phone in [a, b, c] {
                    group.addTask {
                        _ = try await Self.recover(phone, limit: 20)
                        var exchanges = 0
                        while try await phone.store.serverUnsentChanges() > 0, exchanges < 20 {
                            #expect(await phone.engine.exchange().pause == nil, "\(phone.name)")
                            exchanges += 1
                        }
                    }
                }
                try await group.waitForAll()
            }
            for (phone, wire) in zip([a, b, c], wires + [slow]) {
                #expect(try await phone.store.serverRecovery()?.finished == true, "\(phone.name) finished its recovery")
                // The restore's lineage check (`409`) or a sign-in (`401`): what was sent before the server checked this run.
                let refused = wire.requests.filter { $0.outcome.contains("409") || $0.outcome.contains("401") }
                #expect(!refused.isEmpty, "\(phone.name) met the restore: \(wire.requests.map(\.outcome))")
                for request in refused {
                    #expect(request.sent <= 64 << 10, "\(phone.name): \(request.sent) B sent into \(request.outcome)")
                }
                let unanswered = wire.requests.filter { [ServerExchangeError.timedOut, .unreachable].map(\.description).contains($0.outcome) }
                #expect(unanswered.isEmpty, "\(phone.name): every request answered: \(unanswered.map(\.outcome))")
            }
            print(slow.summary("P12 C on a slow link"))
            try await world.converge([a, b, c], "together")
            let view = try await b.view()
            let wire = try #require(try await a.store.wireEpisodeForTesting(ids[0]))
            #expect(view.episodes[wire]?.favorite == true, "A's change")
            var bigWires: [String] = []
            for episode in big.episodes { bigWires.append(try #require(try await c.store.wireEpisodeForTesting(episode.id))) }
            #expect(bigWires.allSatisfy { view.episodes[$0]?.favorite == true }, "C's backlog, every change")
        }
    }

    /// Merging after a restore (PROTOCOL §17.14), BeforeFloorOwnAdmittedAgainstKnownRejection, iOSMergeAfterRecoveryClosed,
    /// iOSMergeLogAndStatusNote, P6: the restored server's recovery was closed and its floor moved past the restore, so it
    /// can't place two of B's lost changes at their place (`before_floor`). B's own change is sent again by itself as a
    /// late change, the same fact with `merge` consent, and admitted; another device's can't be recovered: nothing is sent for
    /// it, and B's change made since on the same episode, which depends on it, can never reach the server either: kept on B
    /// only, it never holds B's outbox. The log says what was sent again and lists what couldn't be recovered, each change
    /// once; the status line's note counts them in place of an incomplete recovery and goes once the log has been seen.
    /// Nothing is asked, and B's next change reaches the server.
    @Test func whatCantRejoinIsMergedByItselfAndWhatCantBeRecoveredIsListed() async throws {
        try await ExchangeWorld.run { world in
            let (a, ids) = try await Copies.subscribed(world)
            await a.exchange()
            let b = try await world.device("B")
            await b.exchange()
            let backup = try await world.backUp()
            try await a.store.setFavorite(episodeID: ids[1], favorite: true)
            await a.exchange()
            let other = try #require(try await a.store.wireEpisodeForTesting(ids[1]))
            await b.exchange()
            // B's own change reaches the server, which acknowledges it; B never pulls it back (it is kept as retained).
            b.transport.handler = { method, path, body, server in
                if path == "v1/pull" { throw ServerExchangeError.server(status: 503, code: "server_busy", retryAfter: 1) }
                return try await server.send(method, path, body: body)
            }
            let mine = try await ServerRecoveryTests.same(ids[2], from: a, on: b)
            let otherOnB = try await ServerRecoveryTests.same(ids[1], from: a, on: b), next = try await ServerRecoveryTests.same(ids[4], from: a, on: b)
            try await b.store.setFavorite(episodeID: mine, favorite: true)
            _ = await b.engine.exchange()
            let own = try #require(try b.rows("SELECT op_id FROM ntp_outbox WHERE receipt IS NOT NULL").first?.first ?? nil)
            await a.close()
            try await world.restore(backup)
            let asked = b.transport.requests.count
            let theirs = try #require(try Self.syncRows(b, "SELECT op_id FROM archive_entries WHERE type = 'favorite.set'").compactMap { $0[0] }
                .first { $0 != own })
            // Made since, on the episode A's lost change favorited: it depends on that change.
            try await b.store.setFavorite(episodeID: otherOnB, favorite: false)
            let dependent = try #require(try b.rows("SELECT op_id FROM ntp_outbox WHERE receipt IS NULL").last?.first ?? nil)
            b.transport.handler = nil
            try await Self.floorPassesTheRestore(world)
            let answered = Protocol2ClientTests.Bodies()
            b.transport.handler = { method, path, body, server in
                let answer = try await server.send(method, path, body: body)
                if path == "v1/sync/recovery/inventory" { answered.add(answer) }
                return answer
            }
            let reports = try await Self.recover(b)
            let floored = answered.all.flatMap { $0["results"]?.arrayValue ?? [] }.filter { $0["status"] == "before_floor" }.compactMap { $0["id"]?.stringValue }
            #expect(Set(floored) == [own, theirs], "the server answers both lost changes `before_floor`: \(floored)")
            #expect(reports.last?.recovery == nil, "no incomplete recovery stands for the note")
            let uploaded = b.transport.requests.dropFirst(asked).filter { $0.path == "v1/sync/recovery/upload" }
                .flatMap { $0.body?["entries"]?.arrayValue ?? [] }.compactMap { $0["receipt"]?["op_id"]?.stringValue }
            #expect(!uploaded.contains(own) && !uploaded.contains(theirs), "neither is uploaded")
            b.transport.handler = nil
            await b.exchange()
            let pushed = b.transport.requests.dropFirst(asked).filter { $0.path == "v1/push" }.compactMap(\.body)
            let late = try #require(pushed.first { $0["operations"]?.arrayValue?.contains { $0["fact"]?["op_id"]?.stringValue == own } == true })
            #expect(late["stale"]?["decision"] == "merge", "sent again with merge consent: \(String(describing: late["stale"]))")
            #expect(!pushed.contains { $0["operations"]?.arrayValue?.contains { $0["fact"]?["op_id"]?.stringValue == theirs } == true },
                    "another device's change is never sent by B")
            #expect(try b.rows("SELECT count(*) FROM ntp_outbox") == [["0"]], "nothing holds the outbox")
            #expect(try b.rows("SELECT count(*) FROM ntp_retained WHERE op_id = '\(dependent)' AND CAST(lineage AS TEXT) LIKE '%unrestored%'") == [["1"]],
                    "the change that depends on it is kept on B only")
            let log = try await b.log()
            let restored = try #require(log.last { $0.kind == "restored" }?.detail, "\(log.map { "\($0.kind): \($0.detail)" })")
            #expect(restored.contains("1 change was sent again.") && restored.contains("Some changes could not be recovered: Favourites:"), "\(restored)")
            #expect(!log.contains { $0.detail.contains("every change was restored") })
            let noted = await b.engine.exchange()
            #expect(noted.unrecoveredChanges == 2 && noted.recovery == nil, "the status line's note, each change once (\(reports.map(\.unrecoveredChanges)))")
            try ServerSyncLog.noteSeen(syncDatabase: try #require(b.location.syncDatabase))
            let seen = await b.engine.exchange()
            #expect(seen.unrecoveredChanges == 0 && seen.recovery == nil, "it goes once the log was seen")
            try await b.store.setFavorite(episodeID: next, favorite: true)
            await b.exchange()
            let wire = try #require(try await b.store.wireEpisodeForTesting(mine)), nextWire = try #require(try await b.store.wireEpisodeForTesting(next))
            let fresh = try await ExchangePhone.attach(server: world.server, root: world.root, name: "fresh")
            let view = try await fresh.view()
            #expect(view.episodes[wire]?.favorite == true, "B's own change merged")
            #expect(view.episodes[other]?.favorite != true, "the other device's change is not back")
            #expect(view.episodes[nextWire]?.favorite == true, "B's next change reached the server")
            await fresh.close()
        }
    }

    /// Merging after a restore (PROTOCOL §17.14): B's own change that finished syncing before the restore, now only in its
    /// archive, can't be placed past the restored server's floor (`before_floor`); B made another change since, still unsent,
    /// which follows it. B sends its
    /// change again by itself, in the slot before the unsent one, which may depend on it: sync never stops, both reach the
    /// server, the outbox empties, and the log says one change was sent again.
    @Test func ownChangesTheServerCantPlaceAreSentAgainBeforeTheUnsentOnes() async throws {
        try await ExchangeWorld.run { world in
            let (a, ids) = try await Copies.subscribed(world)
            await a.exchange()
            let b = try await world.device("B")
            await b.exchange()
            let backup = try await world.backUp()
            let first = try await ServerRecoveryTests.same(ids[0], from: a, on: b), second = try await ServerRecoveryTests.same(ids[1], from: a, on: b)
            try await b.store.setFavorite(episodeID: first, favorite: true)
            await b.exchange()
            let synced = try #require(try Self.syncRows(b, "SELECT op_id FROM archive_entries WHERE type = 'favorite.set'").first?.first ?? nil)
            #expect(try b.rows("SELECT (SELECT count(*) FROM ntp_outbox) + (SELECT count(*) FROM ntp_retained)") == [["0"]], "only in B's archive")
            await a.close()
            try await world.restore(backup)
            try await b.store.setFavorite(episodeID: second, favorite: true)
            try await Self.floorPassesTheRestore(world)
            _ = try await Self.recover(b)
            var tries = 0
            while try b.rows("SELECT count(*) FROM ntp_outbox") != [["0"]], tries < 3 {
                tries += 1
                #expect(await b.engine.exchange().pause == nil)
            }
            #expect(try b.rows("SELECT count(*) FROM ntp_outbox") == [["0"]], "the outbox empties")
            #expect(try await b.log().contains { $0.kind == "restored" && $0.detail.contains("1 change was sent again.") })
            let wires = [try #require(try await b.store.wireEpisodeForTesting(first)), try #require(try await b.store.wireEpisodeForTesting(second))]
            let fresh = try await ExchangePhone.attach(server: world.server, root: world.root, name: "fresh")
            let view = try await fresh.view()
            #expect(wires.allSatisfy { view.episodes[$0]?.favorite == true }, "both of B's changes reached the server")
            await fresh.close()
        }
    }

    /// iOSPruneOnlyOnAppliedFloor: a pull's floor (a compacted account's answer) is pruned on only once its commits are applied
    /// (apply first, then prune): the archive's entries published at or before it go, their nodes stay known, the next pull
    /// names the floor as `pruned_through`, and what B shows is unchanged. A phone speaking protocol 1 never prunes. The floor
    /// comes from the proxy: the server's own floor lies ahead of a cursor it still serves only when the log floor and the
    /// recovery floor meet at one commit, and a compacted account refuses protocol 1.
    @Test func pruningRunsOnlyOnAnAppliedFloor() async throws {
        try await ExchangeWorld.run { world in
            let a = try await world.attach("A")
            let one = try await Push.subscribed(world, a, count: 4)
            await a.exchange()
            let b = try await world.attach("B"), old = try await world.attach("P1", protocol1: true)
            for episode in one.episodes.prefix(3) {
                try await a.store.setFavorite(episodeID: episode.id, favorite: true)
                await a.exchange()
            }
            let floor = try #require(try await a.store.serverExchangeState().cursor)
            for phone in [b, old] {
                phone.transport.handler = { method, path, body, server in
                    let answer = try await server.send(method, path, body: body)
                    guard path == "v1/pull", answer["has_more"] != true, case .object(var page) = answer else { return answer }
                    page["floor"] = ["recovery_floor": [.integer(floor.epoch), .integer(floor.seq)], "horizon": 0]
                    return .object(page)
                }
            }
            let retained = "SELECT count(*) FROM archive_entries WHERE seq <= \(floor.seq) AND outcome != 'rejected'"
            // The commits wait (over the budget while the app is in use): nothing is pruned.
            await b.engine.setBudgets(direct: 0, publish: 0)
            b.foreground.value = true
            #expect(await b.engine.exchange().waitingForBackground)
            #expect(try await b.store.serverExchangeState().cursor != floor)
            #expect(try ServerProtocol2ExchangeTests.archived(b, retained) != [["0"]], "nothing pruned before the floor's commits apply")
            #expect(try ServerProtocol2ExchangeTests.archived(b, "SELECT count(*) FROM protocol2_state WHERE key = 'applied_floor'") == [["0"]])
            b.foreground.value = false
            await b.exchange()
            #expect(try await b.store.serverExchangeState().cursor == floor)
            #expect(try ServerProtocol2ExchangeTests.archived(b, retained) == [["0"]], "pruned once applied")
            #expect(try b.rows("SELECT count(*) FROM ntp_nodes WHERE publication_seq IS NULL AND kind = 'pulled'") != [["0"]], "their nodes stay known")
            #expect(try await b.view() == a.view(), "what B shows is unchanged")
            await b.exchange()
            #expect(b.transport.requests.last { $0.path == "v1/pull" }?.body?["pruned_through"] == [.integer(floor.epoch), .integer(floor.seq)])
            await old.exchange()
            #expect(try ServerProtocol2ExchangeTests.archived(old, retained) != [["0"]], "a protocol-1 phone keeps its whole archive")
        }
    }

    /// The server's own floor (PROTOCOL §17.6, §17.18): the account compacted by the daily job, A's reconnection pull brings
    /// the recovery floor, at the daily backup's head, and A prunes what was published at or before it once its pull is
    /// applied, wherever the library got it: its own changes, pulled back, go as another device's do. Their nodes stay
    /// known, what A shows is unchanged, and its next pull names the floor as `pruned_through`.
    @Test func theServersFloorPrunesThisPhonesOwnChangesOncePulledBack() async throws {
        try await ExchangeWorld.run { world in
            let a = try await world.attach("A")
            let one = try await Push.subscribed(world, a, count: 4)
            for episode in one.episodes.prefix(3) { try await a.store.setFavorite(episodeID: episode.id, favorite: true) }
            await a.exchange()
            await a.exchange()
            let own = "SELECT count(*) FROM archive_entries WHERE type = 'favorite.set'"
            #expect(try ServerProtocol2ExchangeTests.archived(a, own) == [["3"]])
            let floor = try #require(try await a.store.serverExchangeState().cursor)
            let shown = try await a.view()
            try await world.server.comeBack(afterDays: 31, running: true)
            await a.exchange()
            #expect(try ServerProtocol2ExchangeTests.archived(a, own) == [["0"]], "pruned as pulled ones are")
            #expect(try ServerProtocol2ExchangeTests.archived(a, "SELECT count(*) FROM archive_entries WHERE seq <= \(floor.seq)") == [["0"]])
            #expect(try a.rows("SELECT count(*) FROM ntp_nodes WHERE publication_seq IS NULL AND kind != 'draft'") != [["0"]], "their nodes stay known")
            #expect(try await a.view() == shown, "what A shows is unchanged")
            await a.exchange()
            #expect(a.transport.requests.last { $0.path == "v1/pull" }?.body?["pruned_through"] == [.integer(floor.epoch), .integer(floor.seq)])
        }
    }

    /// A change recovered after a restore is published on the restored timeline later than its receipt (PROTOCOL §17.18 rule
    /// 1 reads the publication): A's favorite, received before the restore, rejoins after B's three changes on the restored
    /// server. A floor between its receipt and its publication keeps it on every phone (A, which recovered it; B, which
    /// pulled it; S, attached by a `state` snapshot), as evidence a later restore needs.
    @Test func aRecoveredChangeIsKeptUntilAFloorPassesItsPublication() async throws {
        try await ExchangeWorld.run { world in
            let (a, ids) = try await Copies.subscribed(world)
            await a.exchange()
            let b = try await world.device("B")
            await b.exchange()
            let onB = try await ids.asyncMap { try await ServerRecoveryTests.same($0, from: a, on: b) }
            let backup = try await world.backUp()
            try await a.store.setFavorite(episodeID: ids[0], favorite: true)
            await a.exchange()
            let change = try #require(try Self.syncRows(a, "SELECT op_id FROM archive_entries WHERE type = 'favorite.set'").first?.first ?? nil)
            let receipt = try #require(try Self.syncRows(a, "SELECT seq FROM archive_entries WHERE op_id = '\(change)'").first?.first.flatMap { $0.flatMap { Int64($0) } })
            try await world.restore(backup)
            _ = try await Self.recover(b)
            for id in onB[1...3] {
                try await b.store.setFavorite(episodeID: id, favorite: true)
                await b.exchange()
            }
            _ = try await Self.recover(a)
            await b.exchange()
            let s = try await world.attach("S", stateAttach: true)
            let published = try #require(try b.rows("SELECT publication_seq FROM ntp_nodes WHERE node_id = '\(change)'").first?.first.flatMap { $0.flatMap { Int64($0) } })
            let head = try #require(try await b.store.serverExchangeState().cursor)
            let floor = try SyncCursor(logID: head.logID, epoch: head.epoch, seq: published - 1, digest: head.digest)
            #expect(receipt < floor.seq, "the floor lies between the receipt (\(receipt)) and the publication (\(published))")
            let held = "SELECT count(*) FROM archive_entries WHERE op_id = '\(change)'"
            a.transport.handler = Self.floorOnLastPull(floor)
            b.transport.handler = Self.floorOnLastPull(floor)
            s.transport.handler = Self.floorOnLastPull(floor)
            await a.exchange(); await b.exchange(); await s.exchange()
            #expect(try Self.syncRows(a, held) == [["1"]], "A keeps it")
            #expect(try Self.syncRows(b, held) == [["1"]], "B keeps it")
            #expect(try ServerProtocol2ExchangeTests.archived(s, held) == [["1"]], "S keeps it")
            #expect(try Self.syncRows(b, "SELECT count(*) FROM archive_entries WHERE seq <= \(receipt) AND op_id != '\(change)'") == [["0"]],
                    "what was published at or before the floor went")
        }
    }

    /// A change recovered after a restore is published on the restored timeline later than its receipt, and a second restore's
    /// recovery inventories it by its publication (PROTOCOL §17.14): A's favorite, received before the first restore, rejoins
    /// after the second backup's head; B pulls it, and A is gone. The server is restored from the second backup: B, the only
    /// phone that holds the change, recovers it from its fork at that backup's head, and it shows on B and on the server.
    @Test func aSecondRestoreRecoversWhatTheFirstRecoveryPublishedLater() async throws {
        try await ExchangeWorld.run { world in
            let (a, ids) = try await Copies.subscribed(world)
            await a.exchange()
            let b = try await world.device("B")
            await b.exchange()
            let onB = try await ids.asyncMap { try await ServerRecoveryTests.same($0, from: a, on: b) }
            let first = try await world.backUp()
            try await a.store.setFavorite(episodeID: ids[0], favorite: true)
            await a.exchange()
            let wire = try #require(try await a.store.wireEpisodeForTesting(ids[0]))
            try await world.restore(first)
            _ = try await Self.recover(b)
            try await b.store.setFavorite(episodeID: onB[1], favorite: true)
            await b.exchange()
            let second = try await world.backUp()
            let head = try #require(try await b.store.serverExchangeState().cursor)
            _ = try await Self.recover(a)
            await b.exchange()
            #expect(try await b.view().episodes[wire]?.favorite == true, "B pulled A's recovered change")
            let change = try #require(try Self.syncRows(b, "SELECT op_id, seq FROM archive_entries WHERE type = 'favorite.set' AND epoch < \(head.epoch)").first)
            let published = try b.rows("SELECT publication_seq FROM ntp_nodes WHERE node_id = '\(change[0] ?? "")'").first?.first ?? nil
            #expect(published.flatMap { Int64($0) }.map { $0 > head.seq } == true, "received at \(change[1] ?? "-"), published at \(published ?? "-")")
            await a.close()
            try await world.restore(second)
            _ = try await Self.recover(b)
            #expect(try await b.view().episodes[wire]?.favorite == true, "B recovered it")
            try await world.converge([b], "restored twice")
        }
    }

    /// A listening session this phone sends again after a restore is on its frontier, as an unsent change is, so a later Reset
    /// statistics covers it (PROTOCOL §17.11, §17.14): B subscribes and listens before its registration resolves (the session is
    /// its registration author's) and listens on after the backup. The server is restored and its floor passes the restore, so
    /// B's later listening is sent again; then the person resets the statistics on B. The episode shows no played time on B
    /// or on the server.
    @Test func aSessionSentAgainAfterARestoreIsCoveredByALaterReset() async throws {
        try await ExchangeWorld.run { world in
            let b = try await world.device("B")
            let feed = try await b.store.insert(ServerExchangeAgreementTests.fetched(world.url("one.xml"), title: "One", prefix: "one", count: 5))
            let ids = feed.episodes.map(\.id).sorted()
            let player = StorePlayer(b.store, realTime: ())
            try await player.load(ids[0]); try await player.play(); try await player.listen(5); try await player.pause()
            try await Copies.waitForCatalog(b, feedID: feed.id)
            await b.exchange()
            await b.exchange()
            let backup = try await world.backUp()
            try await player.play(); try await player.listen(20); try await player.pause()
            await b.exchange()
            await b.exchange()
            try await world.restore(backup)
            try await Self.floorPassesTheRestore(world)
            _ = try await Self.recover(b)
            for _ in 0..<2 { await b.exchange() }
            let log = try await b.log().map(\.detail)
            #expect(log.contains { $0.contains("sent again") }, "\(log)")
            #expect(try await b.store.episode(id: ids[0])?.userState.playedDurationMilliseconds == 25_000)
            try await b.store.resetPlayedDurationStatistics()
            for _ in 0..<2 { await b.exchange() }
            #expect(try await b.store.episode(id: ids[0])?.userState.playedDurationMilliseconds == 0, "on B")
            let wire = try #require(try await b.store.wireEpisodeForTesting(ids[0]))
            let fresh = try await ExchangePhone.attach(server: world.server, root: world.root, name: "fresh")
            let onFresh = try await ServerProtocol2ExchangeTests.local(fresh, wire: wire)
            #expect(try await fresh.store.episode(id: onFresh)?.userState.playedDurationMilliseconds == 0, "on the server")
            await fresh.close()
        }
    }

    /// Every snapshot download passes the gate before each page (PROTOCOL §17.14, §17.20): a recovery's catch-up whose first page
    /// arrived as audio starts asks for no later page while the library plays; at the pause it goes on and finishes.
    @Test func aRecoveryAsksForNoLaterPageOncePlaybackStarts() async throws {
        try await ExchangeWorld.run { world in
            let (a, ids) = try await Copies.subscribed(world)
            await a.exchange()
            let b = try await world.device("B")
            await b.exchange()
            let backup = try await world.backUp()
            for id in ids {
                try await a.store.setFavorite(episodeID: id, favorite: true)
                await a.exchange()
            }
            await b.exchange()
            await a.close()
            try await world.restore(backup)
            await b.engine.setSnapshotTesting(pageLimit: 2, stagingWhilePlaying: 1)
            let playing = b.playing
            b.transport.handler = { method, path, body, server in
                let answer = try await server.send(method, path, body: body)
                if path == "v1/snapshot", body?["mode"] == "state", body?["page"] == nil, answer["has_more"] == true { playing.value = true }
                return answer
            }
            var waiting = false
            for _ in 0..<8 where !waiting {
                let report = await b.engine.exchange()
                waiting = report.waitingForPause
                if let wait = report.retryAfter { try await Task.sleep(for: .milliseconds(min(wait, 2) * 250)) }
            }
            #expect(waiting, "the recovery waits for the pause")
            let pages = b.transport.requests.filter { $0.path == "v1/snapshot" && $0.body?["mode"] == "state" }
            #expect(!pages.isEmpty && pages.allSatisfy { $0.body?["page"] == nil }, "\(pages.count) requests")
            b.transport.handler = nil
            b.playing.value = false
            _ = try await Self.recover(b)
            #expect(try await b.store.serverRecovery()?.finished == true)
            #expect(b.transport.requests.contains { $0.path == "v1/snapshot" && $0.body?["page"] != nil }, "it went on from its next page")
            try await world.converge([b], "recovered at the pause")
        }
    }

    /// Pruning keeps what this phone's unsent changes still need (PROTOCOL §17.18 rules 2 and 3), through the live engine: B's
    /// removal of an episode from its history was sent, its undo is not yet; A's later changes reach B meanwhile. On a floor
    /// past them all, B prunes what it learned before its unsent undo, nothing it learned after (rule 2), and keeps the removal
    /// the undo names (rule 3).
    @Test func pruningKeepsWhatTheUnsentChangesNeed() async throws {
        try await ExchangeWorld.run { world in
            let a = try await world.attach("A")
            let one = try await Push.subscribed(world, a, count: 4)
            await a.exchange()
            let b = try await world.attach("B")
            await b.exchange()
            let episode = try await ServerProtocol2ExchangeTests.local(b, of: a, one.episodes[0].id)
            try await b.store.projectForTesting(episode) { $0.userState.lastPlayedHistoryMilliseconds = 1_000 }
            let removal = try #require(try await b.store.removeFromPlaybackHistoryWithUndo(episode))
            await b.exchange()
            let removed = try #require(try ServerProtocol2ExchangeTests.archived(b, "SELECT op_id FROM archive_entries WHERE type = 'history.remove'").first?.first ?? nil)
            #expect(try await b.store.undoHistoryRemoval(removal).status == .restored)
            #expect(try b.rows("SELECT count(*) FROM ntp_outbox WHERE type = 'history.restore'") == [["1"]], "the undo is unsent")
            for other in one.episodes.prefix(3) {
                try await a.store.setFavorite(episodeID: other.id, favorite: true)
                await a.exchange()
            }
            let floor = try #require(try await a.store.serverExchangeState().cursor)
            b.transport.handler = Self.floorOnLastPull(floor)
            _ = await b.engine.run([.pull, .apply])
            #expect(try await b.store.serverExchangeState().cursor == floor)
            let before = try ServerProtocol2ExchangeTests.archived(b, "SELECT count(*) FROM archive_entries")
            try await b.engine.pruneOnAppliedFloor()
            #expect(try ServerProtocol2ExchangeTests.archived(b, "SELECT count(*) FROM protocol2_state WHERE key = 'applied_floor'") == [["1"]])
            #expect(try ServerProtocol2ExchangeTests.archived(b, "SELECT count(*) FROM archive_entries") != before, "what B learned before its undo went")
            #expect(try ServerProtocol2ExchangeTests.archived(b, "SELECT count(*) FROM archive_entries WHERE type = 'favorite.set'") == [["3"]],
                    "rule 2: what B learned after its unsent undo stays")
            #expect(try ServerProtocol2ExchangeTests.archived(b, "SELECT count(*) FROM archive_entries WHERE op_id = '\(removed)'") == [["1"]],
                    "rule 3: the removal the undo names stays")
        }
    }

    /// Pruning waits for this library's recovery (PROTOCOL §17.18): a floor that arrives while a recovery is open prunes
    /// nothing and is not applied; once the recovery finished, it prunes.
    @Test func aFloorDuringAnOpenRecoveryPrunesNothingUntilItFinishes() async throws {
        let fixture = try await ServerLibraryFixture()
        let engine = try await ServerSyncEngineUnitTests.engine(fixture, .init(version: 2) { _, _ in throw CancellationError() })
        let archive = try ServerArchive(url: fixture.directory.appendingPathComponent("sync.sqlite"))
        try await fixture.store.executeForTesting("INSERT INTO ntp_nodes(node_id, knowledge_clock, publication_seq, frontier, kind) VALUES ('node', 1, 1, 0, 'pulled')", [])
        try archive.database.execute("""
            INSERT INTO archive_entries(op_id, content_hash, epoch, seq, idx, outcome, type, normalized_time, fact, receipt)
            VALUES ('node', 'hash', 1, 1, 0, 'applied', 'favorite.set', 1, x'00', x'00')
            """)
        try await fixture.store.setCursorForTesting(try SyncCursor(logID: ContractIdentity.randomUUID(), epoch: 1, seq: 1, digest: String(repeating: "0", count: 64)))
        try archive.setProtocol2Value(.pulledFloor, [1, 1])
        try await fixture.store.withDatabaseForTesting { try FeedLibraryStore.storeRecovery(ServerRecoveryRecord.forTesting(), $0) }
        try await engine.pruneOnAppliedFloor()
        #expect(try archive.database.scalar("SELECT count(*) FROM archive_entries") == 1, "nothing pruned while the recovery is open")
        #expect(try archive.appliedRecoveryFloor() == nil)
        try await fixture.store.updateServerRecovery { $0.finished = true }
        try await engine.pruneOnAppliedFloor()
        #expect(try archive.database.scalar("SELECT count(*) FROM archive_entries") == 0, "pruned once it finished")
        #expect(try archive.appliedRecoveryFloor().map { [$0.epoch, $0.seq] } == [1, 1])
        try archive.close()
        await engine.close()
        await fixture.close()
    }

    /// A fork delta lists the keys this phone's copy changed after the fork, at most `maxSnapshotKeys` and within the server's
    /// request bound (PROTOCOL §17.11, §17.14): B's copy changed 40,000 records after the backup (as a large import does), so
    /// its catch-up asks for the server's library in full, never a request the server refuses as too large, and it recovers.
    @Test func aForkDeltaOverTheKeyBoundAsksForTheServersLibraryInFull() async throws {
        try await ExchangeWorld.run { world in
            let (a, ids) = try await Copies.subscribed(world)
            await a.exchange()
            let b = try await world.device("B")
            await b.exchange()
            let backup = try await world.backUp()
            try await a.store.setFavorite(episodeID: ids[0], favorite: true)
            await a.exchange()
            let wire = try #require(try await a.store.wireEpisodeForTesting(ids[0]))
            await b.exchange()
            let ahead = try #require(try await b.store.serverExchangeState().cursor)
            let archive = try ServerArchive(url: try #require(b.location.syncDatabase))
            try archive.database.execute("""
                WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 40000)
                INSERT INTO ntp_commit_keys(seq, entity, id, field_group) SELECT ?, 'episode', printf('imported-%05d', i), 'metadata' FROM n
                """, [.integer(ahead.seq)])
            try archive.close()
            await a.close()
            try await world.restore(backup)
            let reports = try await Self.recover(b)
            #expect(try await b.store.serverRecovery()?.finished == true, "\(reports)")
            let catchUp = b.transport.requests.filter { $0.path == "v1/snapshot" && $0.body?["mode"] == "state" }
            #expect(!catchUp.isEmpty && catchUp.allSatisfy { $0.body?["since"] == nil && $0.body?["keys"] == nil },
                    "\(catchUp.map { ($0.body?["keys"]?.arrayValue?.count ?? 0) })")
            #expect(try await b.view().episodes[wire]?.favorite == true, "B's copy of A's change is restored")
            try await world.converge([b], "recovered in full")
        }
    }

    /// Merging after a restore (PROTOCOL §17.14): B's own change the server can't place is sent again once, however long the
    /// recovery then waits for another device's change (held back by the server for two exchanges here): one push, and the
    /// log says one change was sent again. The other device's change must still be placeable while B's is not, which no real
    /// floor gives (a floor past one lost change is past every change the restore lost), so the proxy answers B's
    /// `before_floor`.
    @Test func aChangeSentAgainIsSentOnceWhileTheRecoveryWaits() async throws {
        try await ExchangeWorld.run { world in
            let (a, ids) = try await Copies.subscribed(world)
            await a.exchange()
            let b = try await world.device("B")
            await b.exchange()
            let mine = try await ServerRecoveryTests.same(ids[1], from: a, on: b)
            let backup = try await world.backUp()
            try await a.store.setFavorite(episodeID: ids[0], favorite: true)
            await a.exchange()
            try await b.store.setFavorite(episodeID: mine, favorite: true)
            await b.exchange()
            let favorites = try Self.syncRows(b, "SELECT op_id, author_id FROM archive_entries WHERE type = 'favorite.set'")
            let authors = Set(try b.rows("SELECT author_id FROM ntp_authors").compactMap { $0[0] })
            let own = try #require(favorites.first { authors.contains($0[1] ?? "") }?[0] ?? nil)
            let theirs = try #require(favorites.first { !authors.contains($0[1] ?? "") }?[0] ?? nil)
            await a.close()
            try await world.restore(backup)
            let asked = b.transport.requests.count
            let holds = Tally(2)
            b.transport.handler = { method, path, body, server in
                let answer = try await server.send(method, path, body: body)
                guard case .object(var object) = answer else { return answer }
                if path == "v1/sync/recovery/inventory" {
                    object["results"] = .array((answer["results"]?.arrayValue ?? []).map { result -> ContractJSON in
                        guard case .object(var entry) = result, entry["id"]?.stringValue == own else { return result }
                        entry["status"] = "before_floor"
                        entry["reason"] = "floor"
                        return .object(entry)
                    })
                } else if path == "v1/sync/recovery/upload", answer["results"]?.arrayValue?.contains(where: { $0["id"]?.stringValue == theirs }) == true,
                          holds.take() {
                    // The server answers as if A's change still waited for a change nobody restored yet.
                    object["results"] = .array((answer["results"]?.arrayValue ?? []).map { result -> ContractJSON in
                        guard result["id"]?.stringValue == theirs else { return result }
                        return ["kind": "fact", "id": .string(theirs), "status": "dependency_missing", "missing": [.string(ContractIdentity.randomUUID())]]
                    })
                } else { return answer }
                return .object(object)
            }
            _ = try await Self.recover(b)
            b.transport.handler = nil
            await b.exchange()
            #expect(holds.left == 0, "the recovery waited")
            let pushes = b.transport.requests.dropFirst(asked).filter { $0.path == "v1/push" }
                .filter { $0.body?["operations"]?.arrayValue?.contains { $0["fact"]?["op_id"]?.stringValue == own } == true }
            #expect(pushes.count == 1, "sent once, not \(pushes.count) times")
            #expect(try await b.store.serverRecovery()?.sentAgain == 1)
            #expect(try await b.log().contains { $0.kind == "restored" && $0.detail.contains("1 change was sent again.") })
        }
    }

    /// A count handed out once per `take()`.
    final class Tally: @unchecked Sendable {
        private let lock = NSLock()
        private var count: Int
        init(_ count: Int) { self.count = count }
        var left: Int { lock.withLock { count } }
        func take() -> Bool { lock.withLock { guard count > 0 else { return false }; count -= 1; return true } }
    }

    /// The restored server's recovery floor moves past everything the restore lost (PROTOCOL §17.6, §17.14 "Closure"): a phone
    /// attached after the restore commits on the restored timeline, the owner ends the account's recovery from the service
    /// page, and the server comes back 31 days later, its daily job taking the restored timeline's first daily backup as the
    /// floor. A lost change recovered after that can't rejoin at its place: it is answered `before_floor`.
    static func floorPassesTheRestore(_ world: ExchangeWorld) async throws {
        let d = try await world.attach("D-\(UUID().uuidString.prefix(4))")
        _ = try await Push.subscribed(world, d, "two.xml", title: "Two", prefix: "two", count: 3)
        #expect(await d.exchange().error == nil)
        _ = try await world.server.owner("POST", "v1/admin/recovery/end", ["account_id": .string(d.installation.accountID)])
        try await world.server.comeBack(afterDays: 31, running: true)
    }

    /// A proxy answer: the last page of every pull carries `floor` as the recovery floor, as a compacted account answers.
    static func floorOnLastPull(_ floor: SyncCursor) -> ProxyTransport.Handler {
        { method, path, body, server in
            let answer = try await server.send(method, path, body: body)
            guard path == "v1/pull", answer["has_more"] != true, case .object(var page) = answer else { return answer }
            page["floor"] = ["recovery_floor": [.integer(floor.epoch), .integer(floor.seq)], "horizon": 0]
            return .object(page)
        }
    }

    /// iOSExportByteIdenticalAcrossPruning: B's Android database export is byte-identical before and after B prunes its history
    /// on an applied floor. Then A listens again to the episode whose earlier listening B pruned and marks another played; B and
    /// C (which never pruned) pull it, and their exports are the same, but for each device's own refresh times: the record
    /// stands for the pruned entries.
    @Test func anExportIsTheSameAcrossPruning() async throws {
        try await ExchangeWorld.run { world in
            let a = try await world.attach("A")
            let one = try await Push.subscribed(world, a, count: 3)
            await a.exchange()
            var first = RemoteSession(store: a.store, episode: one.episodes[0].id)
            try await first.start(at: 0)
            try await first.end(position: 60_000, contribution: 60_000, completed: false)
            await a.exchange()
            let b = try await world.attach("B"), c = try await world.attach("C")
            let floor = try #require(try await a.store.serverExchangeState().cursor)
            let at = Date(timeIntervalSince1970: 1_800_000_000)
            func export(_ phone: ExchangePhone) async throws -> Data {
                let identity = try await phone.store.libraryIdentity().identity
                return try await LibraryExport.collect(identity: identity, root: world.root, open: .init(store: phone.store, identity: identity, speeds: .init()),
                                                       vault: phone.vault, gate: LibraryGate()).databaseData(now: at)
            }
            let unpruned = try await export(b)
            b.transport.handler = { method, path, body, server in
                let answer = try await server.send(method, path, body: body)
                guard path == "v1/pull", answer["has_more"] != true, case .object(var page) = answer else { return answer }
                page["floor"] = ["recovery_floor": [.integer(floor.epoch), .integer(floor.seq)], "horizon": 0]
                return .object(page)
            }
            await b.exchange()
            #expect(try ServerProtocol2ExchangeTests.archived(b, "SELECT count(*) FROM archive_history") == [["0"]], "B pruned its history")
            #expect(try await export(b) == unpruned, "byte-identical across pruning")
            var second = RemoteSession(store: a.store, episode: one.episodes[0].id)
            try await second.start(at: 60_000)
            try await second.end(position: 120_000, contribution: 60_000, completed: true)
            try await a.store.markEpisodePlayed(episodeID: one.episodes[1].id, played: true)
            await a.exchange()
            await b.exchange()
            await c.exchange()
            let work = world.root.appendingPathComponent("exports-\(UUID())", isDirectory: true)
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            let pruned = work.appendingPathComponent("pruned.db"), whole = work.appendingPathComponent("whole.db")
            try await export(b).write(to: pruned)
            try await export(c).write(to: whole)
            let differences = try ExportComparison.compare(pruned, leftRoles: try ExportComparison.roles(of: pruned), whole,
                                                           rightRoles: try ExportComparison.roles(of: whole), ignore: ["device-only"], work: work)
            #expect(differences.isEmpty, "\(differences)")
        }
    }

    /// iOSStateOnlyAttachmentWithEvidence: a first attachment to an account the daily job compacted is answered by a `state`
    /// snapshot (the account refuses protocol 1) and builds the library from it, through the applier as the app builds it,
    /// speaking the version both sides speak throughout: the records, the server's frontier, the evidence published after
    /// the floor and none before it, each commit's seal and the stamp. The phone shows what a phone that pulled every commit
    /// shows, its next change is admitted, and it is a recovery source for what followed the floor: its archive holds the
    /// evidence the snapshot carried.
    @Test func aFirstAttachmentByAStateSnapshotKeepsItsEvidence() async throws {
        try await ExchangeWorld.run { world in
            let a = try await world.attach("A")
            let one = try await Push.subscribed(world, a, count: 4)
            await a.exchange()
            let floor = try #require(try await a.store.serverExchangeState().cursor)
            try await world.server.comeBack(afterDays: 31, running: true)
            for episode in one.episodes.prefix(2) {
                try await a.store.setFavorite(episodeID: episode.id, favorite: true)
                #expect(await a.exchange().error == nil)
            }
            let s = try await world.attach("S")
            #expect(try await s.view() == a.view())
            let after = "SELECT op_id FROM archive_entries WHERE seq > \(floor.seq) ORDER BY op_id"
            #expect(try ServerProtocol2ExchangeTests.archived(s, after).count == 2, "the evidence after the floor")
            #expect(try ServerProtocol2ExchangeTests.archived(s, after) == ServerProtocol2ExchangeTests.archived(a, after))
            #expect(try ServerProtocol2ExchangeTests.archived(s, "SELECT count(*) FROM archive_entries WHERE seq <= \(floor.seq)") == [["0"]],
                    "none before it")
            #expect(try ServerProtocol2ExchangeTests.archived(s, "SELECT count(*) FROM commit_seals WHERE seal IS NOT NULL") != [["0"]], "the seals")
            #expect(try await s.engine.syncStampForTesting() != nil, "the stamp")
            let head = try #require(try await s.store.serverExchangeState().cursor)
            #expect(try ServerProtocol2ExchangeTests.archived(s, "SELECT CAST(value AS TEXT) FROM protocol2_state WHERE key = 'fork_floor'") == [[String(head.seq)]])
            try await s.store.setFavorite(episodeID: try await ServerProtocol2ExchangeTests.local(s, of: a, one.episodes[2].id), favorite: true)
            let report = await s.exchange()
            #expect(report.completed && report.unsentChanges == 0, "\(report)")
            await a.exchange()
            #expect(try await a.view() == s.view())
        }
    }

    /// iOSProtocol1ServerUnchanged, for recovery: against a server that speaks protocol 1 only, a phone recovers as before:
    /// no chain, no seals, no `final`, no `state` snapshot, nothing of protocol 2 kept, and it shows what it showed.
    @Test func aProtocol1ServerRecoversAsBefore() async throws {
        try await ExchangeWorld.run { world in
            let (a, ids) = try await Copies.subscribed(world)
            await a.exchange()
            let b = try await world.device("B", protocol1: true)
            await b.exchange()
            let backup = try await world.backUp()
            try await a.store.setFavorite(episodeID: ids[0], favorite: true)
            await a.exchange()
            await b.exchange()
            let shown = try await b.view()
            await a.close()
            try await world.restore(backup)
            let reports = try await Self.recover(b)
            #expect(reports.last?.recovery == nil, "\(String(describing: reports.last))")
            let members = Set(b.transport.requests.compactMap { $0.body?.objectValue?.names }.joined())
            #expect(members.isDisjoint(with: ["chain", "final", "since", "keys", "sync_stamp", "pruned_through"]), "\(members)")
            #expect(!b.transport.requests.contains { $0.body?["mode"] == "state" })
            #expect(try Self.syncRows(b, "SELECT count(*) FROM commit_seals") == [["0"]], "nothing of protocol 2 is kept")
            #expect(try await b.view().withoutTitles.differences(from: shown.withoutTitles).isEmpty)
            try await world.converge([b], "protocol 1")
        }
    }
}
