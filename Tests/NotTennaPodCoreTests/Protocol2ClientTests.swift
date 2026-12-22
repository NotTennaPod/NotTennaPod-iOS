import Foundation
import Testing
@testable import NotTennaPodCore

/// The protocol-2 client rules that need no server (PROTOCOL §17.7, §17.9, §17.20): the reconnection's log lines, the push's
/// `stale` consent after a `late` answer and from Use the server's library, its grouped list, and the small first request.
@Suite struct Protocol2ClientTests {
    // MARK: - Reconnection (PROTOCOL §17.9)

    @Test func theSynchronizationLogSaysWhatTheServerAnswered() throws {
        func line(_ reason: ServerHistoryExpired.Reason, away: Int?, down: Int?, merged: Int) -> String {
            let days = away.flatMap { away in down.map { away + $0 } }
            return ServerReconnection(expired: .init(reason: reason, days: days, awayDays: away, unavailableDays: down, floorSeq: 10, installWatermark: 0),
                               unsent: merged).logLine(merged: merged, device: "iPhone")
        }
        #expect(line(.away, away: 45, down: 0, merged: 0) == "Reconnected after 45 days away; nothing was waiting to be sent.")
        #expect(line(.away, away: 45, down: 0, merged: 23)
                == "Reconnected after 45 days away; 23 changes made on this iPhone were merged. Where the same thing changed on both, the later change won.")
        #expect(line(.outage, away: 3, down: 38, merged: 23)
                == "The server was unavailable for 38 of the 41 days since this iPhone last synchronized; its 23 changes were merged.")
        #expect(line(.outage, away: 3, down: 38, merged: 0)
                == "The server was unavailable for 38 of the 41 days since this iPhone last synchronized; nothing was waiting to be sent.")
        // A cursor below the log floor without a counted stamp: the server gives no days.
        #expect(line(.floor, away: nil, down: nil, merged: 1)
                == "Reconnected after more than 30 days away; 1 change made on this iPhone was merged. Where the same thing changed on both, the later change won.")
        #expect(ServerReconnection.lateLogLine(merged: 1) == "1 change older than 30 days was merged.")
        #expect(ServerReconnection.lateLogLine(merged: 3) == "3 changes older than 30 days were merged.")
    }

    /// A transport that answers each request from `answers` in turn, throwing the errors among them.
    final class Scripted: ServerExchangeTransport, @unchecked Sendable {
        private let lock = NSLock()
        private var answers: [Result<ContractJSON, ServerExchangeError>]
        private(set) var paths: [String] = []
        init(_ answers: [Result<ContractJSON, ServerExchangeError>]) { self.answers = answers }
        func send(_ method: String, _ path: String, body: ContractJSON?) async throws -> ContractJSON {
            try lock.withLock { () -> Result<ContractJSON, ServerExchangeError> in
                paths.append(path)
                return answers.isEmpty ? .success(["ok": true]) : answers.removeFirst()
            }.get()
        }
    }

    /// Work the server does for the very request is waited out within the exchange, as a slow answer is (PROTOCOL §17.10,
    /// §17.14, §17.20): a recovering device's catch-up while the server derives its recovered changes (`503 server_busy` with
    /// the derivation's progress), and a recovery request answered `server_busy` while the account derives; each repeated
    /// after its `retry_after`. A push's `server_busy` is not waited out here: the exchange comes back for it.
    @Test func theServersOwnWorkForARequestIsWaitedOut() async throws {
        let deriving = try HTTPServerExchangeTransport.decodeError(status: 503, body: ["error": "server_busy", "retry_after": 1,
                                                                                       "derivation": ["state": "running", "done": 3, "total": 9]])
        #expect(deriving == .server(status: 503, code: ServerExchangeError.deriving, retryAfter: 1))
        let busy = ServerExchangeError.server(status: 503, code: "server_busy", retryAfter: 1)
        let pull = Scripted([.failure(deriving), .success(["items": []])]), upload = Scripted([.failure(busy), .success(["results": []])])
        async let pulled = pull.pull(["cursor": "c"])
        async let uploaded = upload.recovery("upload", body: ["entries": []])
        #expect(try await pulled == ["items": []])
        #expect(pull.paths == ["v1/pull", "v1/pull"])
        #expect(try await uploaded == ["results": []])
        #expect(upload.paths == ["v1/sync/recovery/upload", "v1/sync/recovery/upload"])
        let push = Scripted([.failure(busy)])
        await #expect(throws: busy) { _ = try await push.push(["operations": []]) }
    }

    @Test func aHistoryExpiredAnswerIsReadFromItsBody() throws {
        let body: ContractJSON = ["error": "history_expired", "message": "m", "reason": "outage", "last_synced_at": 1, "days": 41, "away_days": 3,
                                  "unavailable_days": 38, "floor_time": 2, "floor_seq": 800, "window_days": 30, "install_watermark": 41]
        let expired = try #require(ServerHistoryExpired(body: body))
        #expect(expired == ServerHistoryExpired(reason: .outage, days: 41, awayDays: 3, unavailableDays: 38, floorSeq: 800,
                                                      installWatermark: 41))
        #expect(expired.days == 41)
        #expect(ServerHistoryExpired(body: ["error": "cursor_expired", "message": "m"]) == nil, "cursor_expired keeps meaning restart the page")
        let cursor = try SyncCursor(logID: ContractIdentity.randomUUID(), epoch: 1, seq: 799, digest: String(repeating: "0", count: 64))
        let reconnection = ServerReconnection(expired: expired, unsent: 0)
        #expect(reconnection.catchUp(from: cursor) == .pull, "the commit before the log floor is still served")
        let older = try SyncCursor(logID: cursor.logID, epoch: 1, seq: 798, digest: cursor.digest)
        #expect(reconnection.catchUp(from: older) == .snapshot(since: older))
        #expect(!reconnection.merges, "nothing to send: it reconnects silently")
    }

    // MARK: - Consent (PROTOCOL §17.7)

    /// A library at seq 0 whose server answers each push by `answer` (per operation) and records each push's body.
    final class Bodies: @unchecked Sendable {
        private let lock = NSLock()
        private var list: [ContractJSON] = []
        func add(_ body: ContractJSON) { lock.withLock { list.append(body) } }
        var all: [ContractJSON] { lock.withLock { list } }
    }

    static func engine(_ fixture: ServerLibraryFixture, _ bodies: Bodies,
                       answer: @escaping @Sendable (ContractJSON, ContractJSON) -> ContractJSON) async throws -> ServerSyncEngine {
        let head = TokenBox("")
        let engine = try await ServerSyncEngineUnitTests.engine(fixture, .init { path, body in
            switch path {
            case "v1/pull": return ["head": .string(head.value), "has_more": false, "items": [], "install_watermark": 0]
            case "v1/push":
                let body = body ?? [:]
                bodies.add(body)
                return ["results": .array((body["operations"]?.arrayValue ?? []).map { answer(body, $0) })]
            default: return [:]
            }
        })
        head.value = try await fixture.store.serverExchangeState().cursor?.encoded ?? ""
        return engine
    }

    /// A change made offline long ago is answered `late`: it is pushed again at once with `merge` consent through that change,
    /// admitted, and the log says so; the consent ends once it is acknowledged, so the next change is pushed without it.
    @Test func aLateAnswerIsMergedByItselfAtOnce() async throws {
        let fixture = try await ServerLibraryFixture()
        let bodies = Bodies()
        let engine = try await Self.engine(fixture, bodies) { body, operation in
            let seq = operation["install_seq"] ?? 0
            guard body["stale"] != nil else { return ["install_seq": seq, "status": "late"] }
            return ["install_seq": seq, "status": "op_id_conflict"]
        }
        try await ServerSyncEngineUnitTests.acknowledgeAll(fixture)
        let seq = try await ServerSyncEngineUnitTests.appendFact(fixture.store, bytes: 100)
        _ = await engine.exchange()
        let pushes = bodies.all
        #expect(pushes.count == 2, "pushed, answered late, pushed again at once: \(pushes.count)")
        #expect(pushes.first?["stale"] == nil)
        #expect(pushes.last?["stale"] == ["decision": "merge", "through_install_seq": .integer(seq)])
        let log = try await engine.logEntries()
        #expect(log.contains { $0.kind == "late" && $0.detail == "1 change older than 30 days was merged." }, "\(log.map(\.detail))")
        #expect(try await engine.staleConsentForTesting() == nil, "the consent ends with its acknowledgement")
        _ = try await ServerSyncEngineUnitTests.appendFact(fixture.store, bytes: 100)
        _ = await engine.exchange()
        #expect(bodies.all.count == 4 && bodies.all[2]["stale"] == nil, "a later change pushes without consent first")
        await engine.close()
        await fixture.close()
    }

    /// Use the server's library, confirmed: the outbox up to its tip then is pushed with `discard` consent and the discarded
    /// changes are kept in the log; a change made afterwards is beyond the consent.
    @Test func useTheServerLibraryPushesTheOutboxWithDiscardConsent() async throws {
        let fixture = try await ServerLibraryFixture()
        let bodies = Bodies()
        let engine = try await Self.engine(fixture, bodies) { _, operation in
            ["install_seq": operation["install_seq"] ?? 0, "status": "op_id_conflict"]
        }
        try await ServerSyncEngineUnitTests.acknowledgeAll(fixture)
        try await fixture.store.appendFactForTesting(type: "favorite.set", targets: [], payload: ["on": true])
        let tip = try await ServerSyncEngineUnitTests.appendFact(fixture.store, bytes: 10)
        let summary = try #require(await engine.discardSummary())
        #expect(summary.count == 2 && summary.lines == ["Favourites: 1 added, 1 removed"], "\(summary.lines)")
        await engine.useServerLibrary(summary)
        let later = try await ServerSyncEngineUnitTests.appendFact(fixture.store, bytes: 10)
        _ = await engine.exchange()
        let push = try #require(bodies.all.first)
        #expect(push["stale"] == ["decision": "discard", "through_install_seq": .integer(tip)], "\(String(describing: push["stale"]))")
        #expect(later > tip)
        let log = try await engine.logEntries()
        #expect(log.contains { $0.kind == "discard" && $0.detail.hasPrefix("2 changes made on this iPhone were discarded. ") }, "\(log.map(\.detail))")
        #expect(try await engine.staleConsentForTesting() == nil, "done once what it covers is acknowledged")
        await engine.close()
        await fixture.close()
    }

    // MARK: - The small first request (PROTOCOL §17.20)

    /// The first push of every exchange carries at most 10 operations and 64 KiB; quick answers let the next ones grow.
    @Test func theFirstPushOfAnExchangeIsSmall() async throws {
        let fixture = try await ServerLibraryFixture()
        let pushes = ServerSyncEngineUnitTests.Pushes()
        let engine = try await ServerSyncEngineUnitTests.pushEngine(fixture, pushes) { _ in }
        for _ in 0..<200 { _ = try await ServerSyncEngineUnitTests.appendFact(fixture.store, bytes: 50) }
        _ = await engine.exchange()
        let first = pushes.of(0)
        #expect(first.first.map { $0.operations <= ServerProtocol2.smallRequestOperations && $0.sent <= ServerProtocol2.smallRequestBytes } == true,
                "\(first.map(\.operations))")
        #expect(first.contains { $0.operations > ServerProtocol2.smallRequestOperations }, "batches grow from there: \(first.map(\.operations))")
        #expect(try await fixture.store.serverUnsentChanges() == 0)
        pushes.nextExchange()
        for _ in 0..<40 { _ = try await ServerSyncEngineUnitTests.appendFact(fixture.store, bytes: 50) }
        _ = await engine.exchange()
        #expect(pushes.of(1).first.map { $0.operations <= ServerProtocol2.smallRequestOperations } == true, "\(pushes.of(1).map(\.operations))")
        await engine.close()
        await fixture.close()
    }

    // MARK: - Use the server's library's list (PROTOCOL §17.9)

    @Test func theDiscardListGroupsAndCountsAtMostFiveNamesPerGroup() {
        let names = (1...7).map { "Podcast \($0)" }
        let summary = ServerDiscardSummary(names.map { .init(op: UUID().uuidString, type: "podcast.subscribe", payload: [:], podcastTitle: $0) }
                                           + [.init(op: UUID().uuidString, type: "statistics.reset", payload: [:]), .init(op: UUID().uuidString, type: "podcast.set_policy", payload: [:])])
        #expect(summary.count == 9)
        #expect(summary.lines == ["Subscriptions: subscribed to Podcast 1; subscribed to Podcast 2; subscribed to Podcast 3; subscribed to Podcast 4; subscribed to Podcast 5; 2 more",
                                  "History and statistics: statistics reset", "Other: 1 change"])
        // The log's entry counts the episodes and podcasts the changes touch (a subscription by its address), as the web does.
        #expect(summary.logEntry(device: "iPhone").hasPrefix("""
            9 changes made on this iPhone were discarded. After switching, 0 episodes and 0 subscriptions differ from what this iPhone showed.
            Subscriptions: subscribed to Podcast 1;
            """), "\(summary.logEntry(device: "iPhone"))")
        let episode: ContractJSON = ["entity": "episode", "id": "e1"], podcast: ContractJSON = ["entity": "podcast", "id": "p1"]
        let touched = ServerDiscardSummary([.init(op: "a", type: "favorite.set", payload: ["on": true], targets: [episode]),
                                            .init(op: "b", type: "episode.mark_played", payload: [:], targets: [episode, podcast]),
                                            .init(op: "c", type: "podcast.subscribe", payload: ["feed_url": "https://example.com/feed"])])
        #expect(touched.logEntry(device: "iPhone").hasPrefix(
            "3 changes made on this iPhone were discarded. After switching, 1 episode and 2 subscriptions differ from what this iPhone showed.\n"))
    }
    // MARK: - History after pruning (PROTOCOL §17.18)

    /// Pending listening on an episode whose entries the library pruned: the history shown is the later of the server's record
    /// (which holds the pruned entries) and the pending entry; a pending clear authored after the pruning covers the record.
    @Test func theRecordStandsForPrunedEntriesUnderPendingListening() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("protocol2-base-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let episode = "e1:" + String(repeating: "a", count: 64)
        let entry = "5c0c0014-0000-4000-8000-000000000001", later = "5c0c0014-0000-4000-8000-000000000002"
        var phone = try Protocol2VectorTests.CoveragePhone(folder: folder)
        defer { phone.close() }
        try phone.apply(["pull": ["seq": 1, "nodes": [["id": .string(entry), "time": 5_000, "edges": [], "pub": 1, "entry": true, "episode": .string(episode)]],
                                  "history": [episode: 5_000], "merged": [:], "cut_coverage": []]])
        try phone.apply(["pull": ["seq": 2, "floor": 1, "nodes": [["id": .string(later), "time": 6_000, "edges": [], "pub": 2]],
                                  "history": [episode: 5_000], "merged": [:], "cut_coverage": []]])
        #expect(try !phone.archive.isRetained(entry), "pruned at the floor")
        try phone.apply(["pending": ["id": "5c0c0014-0000-4000-8000-000000000003", "episode": .string(episode), "entry": true, "time": 4_000]])
        #expect(try phone.displayedHistory(episode) == 5_000, "the record, not only the pending entry")
        try phone.apply(["pending": ["id": "5c0c0014-0000-4000-8000-000000000004", "clear": true]])
        #expect(try phone.displayedHistory(episode) == nil, "a pending clear covers what was known before it")
    }
    /// A pruning in batches settles each retained clear's coverage over everything that goes before any batch is deleted
    /// (PROTOCOL §17.18): a clear that covers a chain of listening still covers every entry of it once pruned, whichever
    /// batch each went in.
    @Test func aPruningInBatchesKeepsWhatAClearCovers() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("protocol2-batches-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let archive = try ServerArchive(url: folder.appendingPathComponent("sync.sqlite"))
        defer { try? archive.close() }
        let episode = "e1:" + String(repeating: "c", count: 64)
        let ids = (1...4).map { "5c0c0014-0000-4000-8000-00000000002\($0)" }
        let clear = ids[3]
        for (index, id) in ids.enumerated() {
            let cut = id == clear
            try archive.database.execute("INSERT INTO archive_entries(op_id, content_hash, epoch, seq, idx, outcome, reason, type, author_id, normalized_time, fact, receipt) VALUES (?, '', 1, ?, 0, 'applied', NULL, ?, NULL, ?, x'', x'')",
                                         [.text(id), .integer(Int64(index + 1)), .text(cut ? "history.clear" : "session.start"), .integer(Int64(index + 1) * 1_000)])
            try archive.database.execute("INSERT INTO archive_history(episode_id, node_id, kind, time, removal) VALUES (?, ?, ?, ?, NULL)",
                                         [.text(cut ? "*" : episode), .text(id), .text(cut ? "clear" : "activity"), .integer(Int64(index + 1) * 1_000)])
            if index > 0 { try archive.database.execute("INSERT INTO archive_edges(node_id, dependency_id) VALUES (?, ?)", [.text(id), .text(ids[index - 1])]) }
        }
        // The clear (kept) covers the chain through the newest entry; the entries go one per batch, the newest first.
        try archive.prune([ids[2], ids[0], ids[1]], floor: 3, batch: 1)
        #expect(try ids.prefix(3).allSatisfy { try !archive.isRetained($0) } && archive.isRetained(clear))
        #expect(try archive.database.rows("SELECT node FROM ntp_cut_uncovered").isEmpty, "the clear covers every entry it covered")
        #expect(try archive.database.rows("SELECT through FROM ntp_cut_answers WHERE cut = ?", [.text(clear)]).first?.first?.integer == 3)
    }

    /// A report's time of 0 (an empty account restored) is no time: never shown as a date.
    @Test func aRecoveryReportShowsNoTimeForZero() throws {
        let report = try #require(ServerRecoveryReport(["report": ["backup_time": 0, "proved": ["time": 0], "unseen_after": 0]]))
        #expect(report.lines == ["The server was restored from a backup."])
    }

    // MARK: - Unsent changes are never covered (PROTOCOL §17.12, §17.18)

    /// Listening this phone hasn't sent yet stays shown under another device's history clear that arrived with its answer:
    /// the clear covers only what the server held.
    @Test func anUnsentEntryStaysShownUnderAnAnsweredClear() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("protocol2-unsent-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let episode = "e1:" + String(repeating: "b", count: 64)
        var phone = try Protocol2VectorTests.CoveragePhone(folder: folder)
        defer { phone.close() }
        try phone.apply(["pending": ["id": "5c0c0014-0000-4000-8000-000000000011", "episode": .string(episode), "entry": true, "time": 9_000]])
        try phone.apply(["pull": ["seq": 1, "nodes": [["id": "5c0c0014-0000-4000-8000-000000000012", "time": 9_500, "edges": [], "pub": 1, "cut": "clear"]],
                                  "history": [episode: .null], "merged": [:],
                                  "cut_coverage": [["cut": "5c0c0014-0000-4000-8000-000000000012", "through": [1, 1], "uncovered": []]]]])
        #expect(try phone.displayedHistory(episode) == 9_000)
    }

    /// Another device's statistics reset, with its answer, cuts this phone's session at the newest save the server held, never
    /// at one it has not accepted: still in the outbox, or parked behind changes another device may restore.
    @Test(arguments: ["outbox", "parked"])
    func anUnsentSaveIsNeverCutByAnAnsweredReset(held: String) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("protocol2-unsent-save-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let fixture = try await ServerLibraryFixture()
        let save = "5c0c0014-0000-4000-8000-000000000021", unsent = "5c0c0014-0000-4000-8000-000000000022"
        let reset = "5c0c0014-0000-4000-8000-000000000023"
        var phone = try Protocol2VectorTests.CoveragePhone(folder: folder)
        defer { phone.close() }
        try phone.apply(["pull": ["seq": 2, "nodes": [
            ["id": .string(save), "time": 1_000, "edges": [], "pub": 1, "entry": true, "episode": "e1:c", "own": true,
             "export": ["session": "s", "ordinal": 1]],
            ["id": .string(reset), "time": 2_000, "edges": [.string(save)], "pub": 2, "cut": "reset"]],
            "history": [:], "merged": [:], "cut_coverage": [["cut": .string(reset), "through": [1, 2], "uncovered": []]]]])
        if held == "outbox" {
            let seq = try await ServerSyncEngineUnitTests.appendFact(fixture.store, bytes: 10)
            try await fixture.store.executeForTesting("UPDATE ntp_outbox SET op_id = ? WHERE install_seq = ?", [.text(unsent), .integer(seq)])
        } else {
            try await fixture.store.executeForTesting("""
                INSERT INTO ntp_retained(op_id, transport, slot, fact, receipt, lineage, secret_ids)
                VALUES (?, 'earlier-installation', 7, CAST('{}' AS BLOB), NULL, CAST('{"parked":"dependency_missing","at":1000}' AS BLOB), NULL)
                """, [.text(unsent)])
        }
        var session = ServerSyncSession(localSession: UUID(), episodeID: 0, incarnation: "", start: 0)
        session.exports = [.init(op: save, ordinal: 1, contribution: 300_000), .init(op: unsent, ordinal: 2, contribution: 1_800_000)]
        session = try await fixture.store.noteAcceptedCutForTesting(session, reset: reset, archive: phone.archive.url)
        #expect(session.cutAccepted == .init(op: reset, ordinal: 1, contribution: 300_000))
        await fixture.close()
    }

    /// Use the server's library waits on a draft; meanwhile a change made later is answered `late`: it gets `merge` of its own
    /// and is pushed again at once, then the draft, once it lands behind it, goes with `discard`. Nothing stalls.
    @Test func aLateChangeIsMergedWhileADiscardWaits() async throws {
        let fixture = try await ServerLibraryFixture()
        let bodies = Bodies(), lateSeq = TokenBox("")
        let engine = try await Self.engine(fixture, bodies) { body, operation in
            let seq = operation["install_seq"] ?? 0
            if body["stale"] == nil, seq.integerValue.map { "\($0)" } == lateSeq.value { return ["install_seq": seq, "status": "late"] }
            return ["install_seq": seq, "status": "op_id_conflict"]
        }
        try await ServerSyncEngineUnitTests.acknowledgeAll(fixture)
        let draft = ContractIdentity.randomUUID()
        try await fixture.store.executeForTesting("""
            INSERT INTO ntp_drafts(op_id, author_id, author_seq, previous_op_id, client_time, registration_op, kind, template, dependencies, created_at)
            VALUES (?, 'registration-author', 1, NULL, 0, 'registration-op', 'fact', ?, NULL, 0)
            """, [.text(draft), .blob(try (["type": "favorite.set", "targets": [], "payload": ["on": true]] as ContractJSON).canonicalData())])
        let summary = try #require(await engine.discardSummary())
        await engine.useServerLibrary(summary)
        // A change made after the confirmation, older than the server's window; then the draft lands behind it.
        let late = try await ServerSyncEngineUnitTests.appendFact(fixture.store, bytes: 10)
        lateSeq.value = String(late)
        let landed = try await ServerSyncEngineUnitTests.appendFact(fixture.store, bytes: 10)
        try await fixture.store.executeForTesting("DELETE FROM ntp_drafts WHERE op_id = ?", [.text(draft)])
        try await fixture.store.executeForTesting("UPDATE ntp_outbox SET op_id = ? WHERE install_seq = ?", [.text(draft), .integer(landed)])
        _ = await engine.exchange()
        let stales = bodies.all.map { $0["stale"] }
        #expect(stales.contains(["decision": "merge", "through_install_seq": .integer(late)]), "\(stales)")
        #expect(stales.contains(["decision": "discard", "through_install_seq": .integer(landed)]), "\(stales)")
        #expect(try await fixture.store.serverUnsentChanges() == 0)
        #expect(try await engine.staleConsentForTesting() == nil)
        await engine.close()
        await fixture.close()
    }

    // MARK: - One set of unsent changes (PROTOCOL §15.5, §17.9, §17.19)

    /// Use the server's library discards exactly what its confirmation listed, drafts included: a draft that becomes an outbox
    /// entry after the confirmation is still pushed with `discard`, and the consent lasts until it has gone.
    @Test func theDiscardCoversTheDraftsTheConfirmationListed() async throws {
        let fixture = try await ServerLibraryFixture()
        let bodies = Bodies()
        let engine = try await Self.engine(fixture, bodies) { _, operation in
            ["install_seq": operation["install_seq"] ?? 0, "status": "op_id_conflict"]
        }
        try await ServerSyncEngineUnitTests.acknowledgeAll(fixture)
        _ = try await ServerSyncEngineUnitTests.appendFact(fixture.store, bytes: 10)
        let draft = ContractIdentity.randomUUID()
        try await fixture.store.executeForTesting("""
            INSERT INTO ntp_drafts(op_id, author_id, author_seq, previous_op_id, client_time, registration_op, kind, template, dependencies, created_at)
            VALUES (?, 'registration-author', 1, NULL, 0, 'registration-op', 'fact', ?, NULL, 0)
            """, [.text(draft), .blob(try (["type": "favorite.set", "targets": [], "payload": ["on": true]] as ContractJSON).canonicalData())])
        let summary = try #require(await engine.discardSummary())
        #expect(summary.count == 2 && summary.ops.contains(draft))
        #expect(try await fixture.store.serverUnsentChanges() == summary.count, "the page counts what the confirmation lists")
        await engine.useServerLibrary(summary)
        _ = await engine.exchange()
        #expect(try await engine.staleConsentForTesting()?.discard == [draft], "the sent change's decision has ended; the draft's stays")
        // The registration resolves: the draft becomes an outbox entry under its own op ID.
        let seq = try await ServerSyncEngineUnitTests.appendFact(fixture.store, bytes: 10)
        try await fixture.store.executeForTesting("DELETE FROM ntp_drafts WHERE op_id = ?", [.text(draft)])
        try await fixture.store.executeForTesting("UPDATE ntp_outbox SET op_id = ? WHERE install_seq = ?", [.text(draft), .integer(seq)])
        _ = await engine.exchange()
        #expect(bodies.all.last?["stale"] == ["decision": "discard", "through_install_seq": .integer(seq)], "\(String(describing: bodies.all.last?["stale"]))")
        #expect(try await engine.staleConsentForTesting() == nil)
        await engine.close()
        await fixture.close()
    }

    /// A change Use the server's library discarded retires without "Needs attention"; a refused one still asks for it.
    @Test func aDiscardedChangeIsNotARefusal() async throws {
        let fixture = try await ServerLibraryFixture()
        try await ServerSyncEngineUnitTests.acknowledgeAll(fixture)
        let discarded = try await ServerSyncEngineUnitTests.appendFact(fixture.store, bytes: 10)
        let refused = try await ServerSyncEngineUnitTests.appendFact(fixture.store, bytes: 10)
        for (seq, reason) in [(discarded, "discarded"), (refused, "invalid")] {
            try await fixture.store.executeForTesting(
                "UPDATE ntp_outbox SET receipt = CAST(json_object('op_id', op_id, 'outcome', 'rejected', 'reason', ?) AS BLOB) WHERE install_seq = ?",
                [.text(reason), .integer(seq)])
        }
        _ = try await fixture.store.retireForTesting([discarded, refused])
        let items = try await fixture.store.serverAttentionItems()
        #expect(items.map(\.kind) == [.refusedChanges(count: 1)], "\(items)")
        await fixture.close()
    }

    /// The confirmation names each podcast as the app does: a new subscription by its feed's title, an unsubscribe by the
    /// podcast's name the server holds, never by an address or a question mark.
    @Test func theConfirmationNamesEachPodcast() async throws {
        let fixture = try await ServerLibraryFixture()
        let store = fixture.store
        let registered = try await fixture.subscribeRegistered()
        try await store.executeForTesting("INSERT OR REPLACE INTO ntp_records(entity, id, field_group, value, provenance) VALUES ('podcast', ?, 'metadata', ?, NULL)",
                                          [.text(registered.podcast), .blob(Data(#"{"title":"The Long Field"}"#.utf8))])
        #expect(try await store.requestFeedDeletion(feedID: registered.feed.id))
        _ = try await store.insert(ServerLibraryFixture.fetched("https://example.test/fresh.xml", title: "Morning Signals"))
        let lines = ServerDiscardSummary(try await store.serverDiscardChanges()).lines
        let subscriptions = try #require(lines.first { $0.hasPrefix("Subscriptions: ") })
        // The unsubscribed podcast's feed, while it is still on this device, else the server's name for it.
        let unsubscribed = try await store.feed(id: registered.feed.id)?.title ?? "The Long Field"
        #expect(subscriptions.contains("subscribed to Morning Signals") && subscriptions.contains("unsubscribed from \(unsubscribed)"), "\(subscriptions)")
        #expect(!subscriptions.contains("?") && !subscriptions.contains("https://"), "\(subscriptions)")
        await fixture.close()
    }

    // MARK: - After a restore (PROTOCOL §17.10, §17.14)

    /// A fork delta replaces what the phone held after the fork, a full snapshot everything it held: no seal or key of the lost
    /// timeline reaches a later chain or fork delta. The applied floor keeps its epoch for `pruned_through`.
    @Test func aSnapshotAfterARestoreDropsTheLostTimeline() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("protocol2-fork-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let archive = try ServerArchive(url: folder.appendingPathComponent("sync.sqlite"))
        defer { try? archive.close() }
        let log = ContractIdentity.randomUUID()
        func digest(_ name: String) -> String { ContractIdentity.sha256Hex(Array(name.utf8)) }
        let old = ServerRecordKey(entity: "episode", id: "e1:old", fieldGroup: "played")
        let new = ServerRecordKey(entity: "episode", id: "e1:new", fieldGroup: "played")
        try archive.beginProtocol2(at: try SyncCursor(logID: log, epoch: 1, seq: 90, digest: digest("90")))
        for seq in Int64(91)...110 { try archive.recordPulledCommit(seq: seq, digest: digest("\(seq) lost"), keys: seq == 108 ? [old] : [], seal: nil) }
        // Restored to a backup at 100; the fork delta from 100 brings the server's head 105.
        try archive.recordDelta(since: 100, head: 105, digest: digest("105 epoch 2"), keys: [new], seals: [])
        #expect(try archive.forkKeys(after: 100) == [new], "the lost timeline's keys are gone")
        try archive.recordPulledCommit(seq: 115, digest: digest("115 epoch 2"), keys: [], seal: nil)
        let chain = try archive.forkChain(cursor: try SyncCursor(logID: log, epoch: 2, seq: 115, digest: digest("115 epoch 2")))
        #expect(!chain.contains { (101...114).contains($0.seq) && $0.seq != 105 }, "no lost commit is listed: \(chain.map(\.seq))")
        try archive.recordFullSnapshot(head: 105, digest: digest("105 epoch 2"), seals: [(seq: 104, digest: digest("104 epoch 2"), seal: nil)])
        let held = try archive.database.rows("SELECT seq FROM commit_seals ORDER BY seq").compactMap { $0[0].integer }
        #expect(held == [104, 105], "\(held)")
        try archive.applyRecoveryFloor(epoch: 2, seq: 100, cursor: 105)
        #expect(try archive.appliedRecoveryFloor().map { [$0.epoch, $0.seq] } == [2, 100])
    }

    // MARK: - Consent changes only when it changes (PROTOCOL §17.7)

    /// A `late` answer for a change its push already covered changes nothing, so the push is not repeated.
    @Test func aLateAnswerUnderConsentIsNotPushedAgain() async throws {
        let fixture = try await ServerLibraryFixture()
        let bodies = Bodies()
        let engine = try await Self.engine(fixture, bodies) { _, operation in ["install_seq": operation["install_seq"] ?? 0, "status": "late"] }
        try await ServerSyncEngineUnitTests.acknowledgeAll(fixture)
        _ = try await ServerSyncEngineUnitTests.appendFact(fixture.store, bytes: 10)
        _ = await engine.exchange()
        // Once without consent, then with it once in each of the exchange's push phases; never again and again.
        #expect(bodies.all.count <= 3 && bodies.all.dropFirst().allSatisfy { $0["stale"] != nil }, "\(bodies.all.count) pushes")
        await engine.close()
        await fixture.close()
    }
}

extension FeedLibraryStore {
    /// An accepted statistics reset's cut of `session`, read against the archive at `archive` and this library's unsent changes.
    func noteAcceptedCutForTesting(_ session: ServerSyncSession, reset: String, archive: URL) throws -> ServerSyncSession {
        let reader = try ServerArchiveReader(url: archive)
        defer { reader.close() }
        var session = session
        try session.noteAcceptedCut(by: reset, reader, unsentIn: database)
        return session
    }

    /// A commit consuming this library's slots `seqs` (their stored receipts stand), on the live lineage.
    func retireForTesting(_ seqs: [Int64]) throws -> ServerUnitResult {
        if try serverExchangeState().cursor == nil {
            try setCursorForTesting(try SyncCursor(logID: ContractIdentity.randomUUID(), epoch: 1, seq: 0, digest: String(repeating: "0", count: 64)))
        }
        let state = try serverExchangeState()
        let live = try #require(state.cursor)
        let slots = try seqs.map { seq in
            let op = try #require(try database.rows("SELECT op_id FROM ntp_outbox WHERE install_seq = ?", [.integer(seq)]).first?[0].text)
            return try ServerSlot(["install_id": .string(state.installID), "install_seq": .integer(seq), "op_id": .string(op), "result": "accepted"])
        }
        let cursor = try SyncCursor(logID: live.logID, epoch: 1, seq: live.seq + 1, digest: ContractIdentity.sha256Hex(Array("\(live.seq + 1)".utf8)))
        return try applyServerUnit(ServerUnitInput(commit: ServerCommit(epoch: 1, seq: live.seq + 1, slots: slots), cursor: cursor, watermark: nil,
                                                   now: 1_760_000_000_000), history: nil, maxWork: nil)
    }
}
