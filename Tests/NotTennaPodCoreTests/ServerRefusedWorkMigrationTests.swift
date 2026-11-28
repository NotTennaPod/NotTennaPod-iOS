import Foundation
import Testing
@testable import NotTennaPodCore

/// A library holding work the server refused as too large in the encodings stored before the one refused-work record
/// (`ntp_refused`): built through the product's own writes, then marked as that code marked it. Opening it again shows
/// what the code shows of it.
struct OldEncodingLibrary {
    let fixture: ServerLibraryFixture
    /// The podcast "Show": Episode 1 … Episode 10, by number.
    let episodes: [Int64]
    /// The pending podcast "Pea" whose favorite draft was refused when it resolved.
    let pea: Int64
    let peaRegistration: String

    /// The created times of the listed items (newest first): the refused session, the refused leave, the refused add,
    /// the refused add that is the later action of a refused and a kept one, the refused draft; and those the upgrade
    /// drops: an attention row whose draft is gone, the refused add superseded by a later live add.
    static let sessionTime: Int64 = 5_000, leaveTime: Int64 = 4_000, addTime: Int64 = 3_000, laterRefusedTime: Int64 = 2_400
    static let draftTime: Int64 = 1_000, orphanTime: Int64 = 6_000, supersededTime: Int64 = 2_700
    /// The local history cut of kept listening: after every entry.
    static let cut: Int64 = 9_000_000_000_000

    static func build() async throws -> OldEncodingLibrary {
        let fixture = try await ServerLibraryFixture()
        let store = fixture.store
        let feed = try await fixture.subscribeRegistered(ServerLibraryFixture.fetched(count: 10)).feed
        let episodes = try (1...10).map { number in try #require(feed.episodes.first { $0.details.identifier == "guid-\(number)" }).id }
        try await ServerOwedReplayTests.setCursor(store)
        // A pending podcast's favorite, refused when the registration resolves under a small bound.
        let pea = try await store.insert(ServerLibraryFixture.fetched("https://example.test/pea.xml", title: "Pea", count: 2))
        let peaEpisode = try #require(pea.episodes.first { $0.details.identifier == "guid-1" }).id
        let registration = try fixture.registrationOp(feedID: pea.id)
        try await store.setFavorite(episodeID: peaEpisode, favorite: true)
        await store.setServerFactBoundForTesting(400)
        let ids = try fixture.created(registration)
        try await store.resolveRegistration(opID: registration, .init(podcastID: ids.podcast, generationID: ids.generation, mode: "created", decisionID: nil))
        await store.setServerFactBoundForTesting(nil)
        let draft = try #require(try RefusedWork.drafts(fixture, registration: registration).first).opID
        // Listening and queue additions no fact carries yet: every recording of this part fails (a playback write still commits).
        let player = StorePlayer(store)
        await store.injectRecorderFailure(after: 1)
        try await player.load(episodes[0]); try await player.play(); try await player.listen(20); try await player.pause()
        try await player.load(episodes[1]); try await player.play(); try await player.listen(20); try await player.pause()
        try await player.load(episodes[2])
        try await player.load(episodes[3])
        try await player.load(episodes[4])
        for index in 5...9 { _ = try await store.beginPlayback(episodeID: episodes[index]) }
        await store.injectRecorderFailure(after: nil)
        // The old encodings, before anything records what is owed.
        let library = OldEncodingLibrary(fixture: fixture, episodes: episodes, pea: peaEpisode, peaRegistration: registration)
        try await library.markSession(episodes[0], "too_large", title: "Episode 1", time: sessionTime)
        try await library.markSession(episodes[1], "kept_local", title: nil, time: 0)
        try await library.markLeave(episodes[2], "too_large", title: "Episode 3", time: leaveTime)
        try await library.markLeave(episodes[3], "kept_local", title: nil, time: 0)
        try await library.addKeptFinalization(of: episodes[1], copying: episodes[3])
        try await library.markAdd(episodes[5], "queue.add.refused", title: "Episode 6", time: addTime)
        try await library.markAdd(episodes[6], "queue.add.kept", title: nil, time: 2_900)
        try await library.insertAdd(episodes[7], "queue.add.refused", title: "Episode 8", time: supersededTime)
        try await library.markAdd(episodes[7], "queue.add", title: nil, time: 2_800)
        try await library.insertAdd(episodes[8], "queue.add.kept", title: nil, time: 2_500)
        try await library.markAdd(episodes[8], "queue.add", title: nil, time: 2_600)
        try await library.markAdd(episodes[9], "queue.add.refused", title: "Episode 10", time: laterRefusedTime)
        try await library.insertAdd(episodes[9], "queue.add.kept", title: nil, time: 2_300)
        try await store.executeForTesting("UPDATE ntp_drafts SET state = 'refused_too_large' WHERE op_id = ?", [.text(draft)])
        try await store.executeForTesting("INSERT OR REPLACE INTO ntp_attention(id, kind, record, created_at) VALUES (?, 'draft_refused', CAST(json_object('registration', ?, 'title', 'Pea') AS BLOB), ?)",
                                          [.text(draft), .text(registration), .integer(draftTime)])
        try await store.executeForTesting("INSERT INTO ntp_attention(id, kind, record, created_at) VALUES (?, 'draft_refused', CAST(json_object('title', 'Gone') AS BLOB), ?)",
                                          [.text(ContractIdentity.randomUUID()), .integer(orphanTime)])
        try await Self.dropRefusedRecord(store)
        try await store.close()
        return library
    }

    /// The refused-work record is taken out again, so the library is as the code before it left one.
    static func dropRefusedRecord(_ store: FeedLibraryStore) async throws {
        for trigger in ["ntp_refused_session_gone", "ntp_refused_draft_gone", "ntp_refused_owed_gone", "ntp_refused_episode_gone"] {
            try await store.executeForTesting("DROP TRIGGER IF EXISTS \(trigger)")
        }
        try await store.executeForTesting("DROP TABLE IF EXISTS ntp_refused")
    }

    var store: FeedLibraryStore { fixture.store }

    /// The episode's (non-pending) session marked `refusal`; a refused one listed by its episode, a kept one with a local
    /// history cut after its entries.
    func markSession(_ episode: Int64, _ refusal: String, title: String?, time: Int64) async throws {
        try await store.executeForTesting("UPDATE ntp_sessions SET record = CAST(json_set(CAST(record AS TEXT), '$.exportRefused', ?) AS BLOB) WHERE episode_id = ? AND state != 'pending'",
                                          [.text(refusal), .integer(episode)])
        if refusal == "kept_local" {
            try await store.executeForTesting("UPDATE ntp_sessions SET record = CAST(json_set(CAST(record AS TEXT), '$.localHistoryCut', ?) AS BLOB) WHERE episode_id = ? AND state != 'pending'",
                                              [.integer(Self.cut), .integer(episode)])
        }
        if let title {
            try await store.executeForTesting("INSERT INTO ntp_attention(id, kind, record, created_at) SELECT session_id, 'listening_refused', CAST(json_object('episode', episode_id, 'title', ?) AS BLOB), ? FROM ntp_sessions WHERE episode_id = ? AND state != 'pending'",
                                              [.text(title), .integer(time), .integer(episode)])
        }
    }

    /// The index in `pending_transition.due` of the episode's fact of `kind`.
    func dueIndex(_ episode: Int64, kind: String) throws -> Int {
        let text = try fixture.rows("SELECT pending_transition FROM ntp_library WHERE id = 1").first?.first ?? nil
        let data = try #require(text.flatMap { Data(base64Encoded: $0) })
        let state = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let due = state["due"] as? [[String: Any]] ?? []
        return try #require(due.firstIndex { fact in
            let transition = fact["transition"] as? [String: Any]
            return (transition?["episodeID"] as? NSNumber)?.int64Value == episode && transition?["kind"] as? String == kind
        })
    }

    /// The episode's due leave marked `refusal`; a refused one listed, a kept one with a local history cut.
    func markLeave(_ episode: Int64, _ refusal: String, title: String?, time: Int64) async throws {
        let index = try dueIndex(episode, kind: "leave")
        try await store.executeForTesting("UPDATE ntp_library SET pending_transition = CAST(json_set(CAST(pending_transition AS TEXT), '$.due[' || ? || '].refused', ?) AS BLOB) WHERE id = 1",
                                          [.integer(Int64(index)), .text(refusal)])
        if refusal == "kept_local" {
            try await store.executeForTesting("UPDATE ntp_library SET pending_transition = CAST(json_set(CAST(pending_transition AS TEXT), '$.due[' || ? || '].localHistoryCut', ?) AS BLOB) WHERE id = 1",
                                              [.integer(Int64(index)), .integer(Self.cut)])
        }
        if let title {
            try await store.executeForTesting("INSERT INTO ntp_attention(id, kind, record, created_at) SELECT json_extract(CAST(pending_transition AS TEXT), '$.due[' || ? || '].op'), 'listening_refused', CAST(json_object('episode', ?, 'title', ?) AS BLOB), ? FROM ntp_library WHERE id = 1",
                                              [.integer(Int64(index)), .integer(episode), .text(title), .integer(time)])
        }
    }

    /// A finalization of the kept session of `episode`, due and kept on this device (as Keep or a later recording marks it),
    /// made from the kept leave of `source`.
    func addKeptFinalization(of episode: Int64, copying source: Int64) async throws {
        let index = try dueIndex(source, kind: "leave")
        let session = try #require(try fixture.rows("SELECT session_id FROM ntp_sessions WHERE episode_id = \(episode) AND state != 'pending'").first?.first ?? nil)
        try await store.executeForTesting("""
            UPDATE ntp_library SET pending_transition = CAST(json_insert(CAST(pending_transition AS TEXT), '$.due[#]',
              json_set(json_extract(CAST(pending_transition AS TEXT), '$.due[' || ? || ']'), '$.op', ?, '$.transition.kind', 'finalize',
                       '$.transition.session', ?, '$.transition.episodeID', ?, '$.refused', 'kept_local', '$.sequence', 1000000)) AS BLOB)
            WHERE id = 1
            """, [.integer(Int64(index)), .text(ContractIdentity.randomUUID()), .text(session), .integer(episode)])
    }

    /// The episode's owed add renamed to `intent` (refused ones listed), at `time`.
    func markAdd(_ episode: Int64, _ intent: String, title: String?, time: Int64) async throws {
        try await store.executeForTesting("UPDATE ntp_owed SET intent = ?, created_at = ? WHERE intent = 'queue.add' AND subject = ?",
                                          [.text(intent), .integer(time), .text("episode:\(episode)")])
        if let title { try await listAdd(episode, title: title, time: time) }
    }

    /// Another, earlier owed add of the episode as `intent`: placed at the start, with its own time.
    func insertAdd(_ episode: Int64, _ intent: String, title: String?, time: Int64) async throws {
        try await store.executeForTesting("INSERT INTO ntp_owed(intent, subject, record, created_at) VALUES (?, ?, CAST(? AS BLOB), ?)",
                                          [.text(intent), .text("episode:\(episode)"), .text(#"{"client_time":1000,"keep_sorted":false,"place":{"kind":"start"}}"#),
                                           .integer(time)])
        if let title { try await listAdd(episode, title: title, time: time) }
    }

    private func listAdd(_ episode: Int64, title: String, time: Int64) async throws {
        try await store.executeForTesting("INSERT OR REPLACE INTO ntp_attention(id, kind, record, created_at) VALUES (?, 'queue_add_refused', CAST(json_object('episode', ?, 'title', ?) AS BLOB), ?)",
                                          [.text("queue.add:episode:\(episode)"), .integer(episode), .text(title), .integer(time)])
    }
}

extension OldEncodingLibrary {
    /// Stores the refused and kept work of a library this code made as the code before the one record stored it: a session
    /// marked in its record, a due leave or finalization in the pending transition, an owed add by its intent, a draft by
    /// its state, each refused item with its Needs attention row; then the record is taken out. The library is then what
    /// that code would have left, for a state the fixture above does not build (a held episode, a fork).
    static func encodeAsBefore(_ store: FeedLibraryStore, rows: (String) throws -> [[String?]]) async throws {
        func execute(_ sql: String, _ values: [LibrarySQLValue] = []) async throws { try await store.executeForTesting(sql, values) }
        let kept = "CASE r.disposition WHEN 'kept' THEN 'kept_local' ELSE 'too_large' END"
        try await execute("""
            UPDATE ntp_sessions SET record = CAST(json_set(CAST(record AS TEXT), '$.exportRefused',
              (SELECT \(kept) FROM ntp_refused r WHERE r.kind = 'session' AND r.subject = ntp_sessions.session_id)) AS BLOB)
            WHERE session_id IN (SELECT subject FROM ntp_refused WHERE kind = 'session' AND disposition IN ('refused', 'kept'))
            """)
        let transitions = try rows("SELECT subject, disposition FROM ntp_refused WHERE kind = 'transition' AND disposition IN ('refused', 'kept')")
        if !transitions.isEmpty {
            let text = try #require(try rows("SELECT CAST(pending_transition AS TEXT) FROM ntp_library WHERE id = 1").first?.first ?? nil)
            var state = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
            var due = state["due"] as? [[String: Any]] ?? []
            for row in transitions {
                for index in due.indices where due[index]["op"] as? String == row[0] {
                    due[index]["refused"] = row[1] == "kept" ? "kept_local" : "too_large"
                }
            }
            state["due"] = due
            try await execute("UPDATE ntp_library SET pending_transition = ? WHERE id = 1", [.blob(try JSONSerialization.data(withJSONObject: state))])
        }
        try await execute("""
            UPDATE ntp_owed SET intent = (SELECT CASE r.disposition WHEN 'kept' THEN 'queue.add.kept' ELSE 'queue.add.refused' END
              FROM ntp_refused r WHERE r.kind = 'queue_add' AND r.subject = ntp_owed.subject)
            WHERE intent = 'queue.add' AND subject IN (SELECT subject FROM ntp_refused WHERE kind = 'queue_add' AND disposition IN ('refused', 'kept'))
            """)
        try await execute("UPDATE ntp_drafts SET state = 'refused_too_large' WHERE op_id IN (SELECT subject FROM ntp_refused WHERE kind = 'draft')")
        try await execute("""
            INSERT INTO ntp_attention(id, kind, record, created_at)
            SELECT CASE r.kind WHEN 'queue_add' THEN 'queue.add:' || r.subject ELSE r.subject END,
                   CASE r.kind WHEN 'queue_add' THEN 'queue_add_refused' WHEN 'draft' THEN 'draft_refused' ELSE 'listening_refused' END,
                   CAST(CASE r.kind WHEN 'draft' THEN json_object('registration', r.registration_op, 'title', r.title)
                        ELSE json_object('episode', r.local_episode, 'title', r.title) END AS BLOB),
                   r.created_at
            FROM ntp_refused r WHERE r.disposition = 'refused'
            """)
        try await dropRefusedRecord(store)
    }
}

/// An upgrade from the earlier stored encodings of refused and kept work: opened again, the library
/// shows what it showed, holds back the same cuts, keeps kept work here and sends refused work once Try again finds it fits.
@Suite(.serialized) struct ServerRefusedWorkMigrationTests {
    typealias Agreement = ServerExchangeAgreementTests
    typealias Concurrency = ServerExchangeConcurrencyTests
    typealias Scenario = ServerPlaybackScenarioTests
    typealias Refused = ServerOwedReplayRefusedExchangeTests
    typealias Copies = ServerCopiesTests
    static let listening = RefusedWork.listening

    @Test func everyEncodingIsReadAsItWasWritten() async throws {
        let library = try await OldEncodingLibrary.build()
        let fixture = library.fixture
        let episodes = library.episodes
        let store = try FeedLibraryStore(url: fixture.url)
        do {
            let views = try await store.refusedWorkViewsForTesting()
            #expect(views.filter { !["Gone", "Episode 8"].contains($0.title) } == [
                RefusedWorkView(.listening, "Episode 1"), RefusedWorkView(.listening, "Episode 3"), RefusedWorkView(.queueAddition, "Episode 6"),
                RefusedWorkView(.queueAddition, "Episode 10"), RefusedWorkView(.podcastChange, "Pea"),
            ], "\(views)")
            // An item whose draft is gone, and a refused add a later live add superseded, are not listed.
            #expect(!views.contains { ["Gone", "Episode 8"].contains($0.title) }, "\(views)")
            // Kept listening's history is covered by its local cut; refused listening's still shows.
            #expect(try await store.pendingListeningForTesting(episodes[0]).history != nil)
            #expect(try await store.pendingListeningForTesting(episodes[1]).history == nil)
            #expect(try await store.pendingListeningForTesting(episodes[2]).history != nil)
            #expect(try await store.pendingListeningForTesting(episodes[3]).history == nil)
            let differences = try await ServerChangeSetCaptureTests.rebuildDifferences(store, ownedRoot: fixture.directory, archive: nil)
            #expect(differences.isEmpty, "\(differences.prefix(3))")
            #expect(await RefusedWork.blocked { _ = try await store.clearPlaybackHistory() }, "refused listening holds back a history clear")
            #expect(await RefusedWork.blocked { try await store.resetPlayedDurationStatistics() }, "and a statistics reset")
            // What is owed and live replays: the later live adds among them.
            try await store.replayOwedFacts()
            // Kept listening's episode: its history can be removed and the removal undone.
            let receipt = try #require(try await store.removeFromPlaybackHistoryWithUndo(episodes[1]))
            #expect(try await store.undoHistoryRemoval(receipt).status == .restored)
            // Try again, where everything fits now: what was refused is sent; what was kept never is.
            #expect(try await store.retryRefusedWorkForTesting())
            try await store.replayOwedFacts()
            #expect(try await store.refusedWorkViewsForTesting().isEmpty)
            var wires: [Int64: String] = [:]
            for episode in episodes + [library.pea] { wires[episode] = try await RefusedWork.wire(fixture, store, episode) }
            func wire(_ episode: Int64) throws -> String { try #require(wires[episode]) }
            #expect(try RefusedWork.facts(fixture, Self.listening, naming: try wire(episodes[0])).first?.type == "session.start")
            #expect(try RefusedWork.facts(fixture, ["episode.leave"], naming: try wire(episodes[2])).count == 1)
            #expect(try RefusedWork.facts(fixture, ["favorite.set"], naming: try wire(library.pea)).count == 1, "the draft chain is numbered")
            for index in [5, 8, 9] {
                #expect(try RefusedWork.facts(fixture, ["queue.add"], naming: try wire(episodes[index])).count == 1, "Episode \(index + 1)")
            }
            // A refused add a later live add superseded is never sent again.
            #expect(try RefusedWork.facts(fixture, ["queue.add"], naming: try wire(episodes[7])).count == 1)
            #expect(try RefusedWork.facts(fixture, Self.listening, naming: try wire(episodes[1])).isEmpty, "kept listening is never sent")
            #expect(try RefusedWork.facts(fixture, ["episode.leave"], naming: try wire(episodes[3])).isEmpty, "nor a kept leave")
            #expect(try RefusedWork.facts(fixture, ["queue.add"], naming: try wire(episodes[6])).isEmpty, "nor a kept queue add")
            try await store.close(); await fixture.close()
        } catch { try? await store.close(); await fixture.close(); throw error }
    }

    /// A refused session whose episode the earlier code deleted (its subject is gone, its listening can never be named
    /// again): opened again, nothing of it is listed or holds back a history clear.
    @Test func aRefusedSessionOfADeletedEpisodeEndsAtTheUpgrade() async throws {
        let fixture = try await ServerLibraryFixture()
        var store = fixture.store
        do {
            let feed = try await fixture.subscribeRegistered(ServerLibraryFixture.fetched(count: 2)).feed
            let episode = try #require(feed.episodes.first { $0.details.identifier == "guid-1" }).id
            let player = StorePlayer(store)
            await store.injectRecorderFailure(after: 1)
            try await player.load(episode); try await player.play(); try await player.listen(20); try await player.pause()
            await store.injectRecorderFailure(after: nil)
            let library = OldEncodingLibrary(fixture: fixture, episodes: [episode], pea: 0, peaRegistration: "")
            try await library.markSession(episode, "too_large", title: "Episode 1", time: 1_000)
            try await store.executeForTesting("DELETE FROM episodes WHERE id = ?", [.integer(episode)])
            try await OldEncodingLibrary.dropRefusedRecord(store)
            try await store.close()
            store = try FeedLibraryStore(url: fixture.url)
            let reopened = store
            // The refusal of a deleted episode ends with it.
            #expect(try await reopened.refusedWorkViewsForTesting().isEmpty)
            #expect(!(await RefusedWork.blocked { _ = try await reopened.clearPlaybackHistory() }))
            try await store.close(); await fixture.close()
        } catch { try? await store.close(); await fixture.close(); throw error }
    }

    // MARK: - What the upgrade stores

    /// The library's stored state that the upgrade rewrites, read without opening it: each session's record (its JSON, the
    /// old field aside) and the pending transition (its current, its due facts' order and fields, its sequence).
    static func rewritten(_ url: URL) throws -> (sessions: [String: NSDictionary], transition: NSDictionary) {
        var sessions: [String: NSDictionary] = [:]
        for row in try ServerLibraryFixture.rows(at: url, "SELECT session_id, record FROM ntp_sessions") {
            guard let id = row[0], let data = row[1].flatMap({ Data(base64Encoded: $0) }),
                  var object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            object["exportRefused"] = nil
            sessions[id] = object as NSDictionary
        }
        let text = try ServerLibraryFixture.rows(at: url, "SELECT pending_transition FROM ntp_library").first?.first ?? nil
        let data = try #require(text.flatMap { Data(base64Encoded: $0) })
        var transition = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        transition["due"] = (transition["due"] as? [[String: Any]] ?? []).map { fact in
            var fact = fact
            fact["refused"] = nil
            return fact
        }
        return (sessions, transition as NSDictionary)
    }

    /// Opened by this build, the library holds one record per refused or kept item and none of the old encodings; the
    /// sessions and the pending transition are stored as BLOBs that the store's own readers read back after a reopen,
    /// every other field (local cuts, the due facts' order, the sequence, an empty list) as it was.
    @Test func theUpgradeLeavesOneRecordPerItemAndNoOldEncoding() async throws {
        let library = try await OldEncodingLibrary.build()
        let fixture = library.fixture
        let episodes = library.episodes
        let before = try Self.rewritten(fixture.url)
        var store = try FeedLibraryStore(url: fixture.url)
        do {
            func episode(_ index: Int) -> String { "\(episodes[index])" }
            #expect(try fixture.rows("SELECT kind, local_episode, disposition FROM ntp_refused ORDER BY kind, local_episode") == [
                ["draft", nil, "refused"],
                ["queue_add", episode(5), "refused"], ["queue_add", episode(6), "kept"], ["queue_add", episode(9), "refused"],
                ["session", episode(0), "refused"], ["session", episode(1), "kept"],
                ["transition", episode(2), "refused"], ["transition", episode(3), "kept"],
            ], "the kept session's finalization follows its session; the superseded and orphan rows are gone")
            #expect(try fixture.rows("SELECT count(*) FROM ntp_owed WHERE intent NOT IN ('queue.add', 'queue.place', 'queue.settle')") == [["0"]])
            #expect(try fixture.rows("SELECT count(*) FROM ntp_owed WHERE intent = 'queue.add' AND subject IN ('episode:\(episodes[7])', 'episode:\(episodes[8])')") == [["2"]],
                    "the later live adds stay owed")
            #expect(try fixture.rows("SELECT count(*) FROM ntp_drafts WHERE state = 'refused_too_large'") == [["0"]])
            #expect(try fixture.rows("SELECT count(*) FROM ntp_attention WHERE kind IN ('listening_refused', 'queue_add_refused', 'draft_refused')") == [["0"]])
            #expect(try fixture.rows("SELECT DISTINCT typeof(record) FROM ntp_sessions") == [["blob"]])
            #expect(try fixture.rows("SELECT typeof(pending_transition) FROM ntp_library") == [["blob"]])
            let after = try Self.rewritten(fixture.url)
            #expect(after.sessions == before.sessions, "every session field but the old one")
            #expect(after.transition == before.transition, "every transition field but the old one, the due facts in order")
            #expect(try fixture.rows("SELECT count(*) FROM ntp_sessions WHERE json_type(CAST(record AS TEXT), '$.exportRefused') IS NOT NULL") == [["0"]])
            try await store.close()
            store = try FeedLibraryStore(url: fixture.url)
            let reopened = store
            let sessions = try await reopened.syncSessionsForTesting()
            #expect(sessions.count == before.sessions.count)
            let kept = try #require(sessions.first { $0.episodeID == episodes[1] && $0.state != .pending })
            #expect(kept.localHistoryCut == OldEncodingLibrary.cut)
            let state = try await reopened.transitionStateForTesting()
            #expect(state.due.map(\.op) == ((before.transition["due"] as? [[String: Any]]) ?? []).compactMap { $0["op"] as? String })
            #expect(state.sequence == (before.transition["sequence"] as? NSNumber)?.int64Value)
            let finalization = try #require(state.due.first { $0.transition.kind == .finalize && $0.transition.episodeID == episodes[1] })
            #expect(try await reopened.refusalStateForTesting(of: finalization) == .kept, "kept with its session")
            try await store.close(); await fixture.close()
        } catch { try? await store.close(); await fixture.close(); throw error }
    }

    /// The upgrade fails after it moved everything, before it commits: the library does not open, and nothing of it changed;
    /// opened again, the upgrade runs whole.
    @Test func anInterruptedUpgradeChangesNothingAndRunsWholeNextTime() async throws {
        let library = try await OldEncodingLibrary.build()
        let fixture = library.fixture
        do {
            let tables = ["ntp_owed", "ntp_sessions", "ntp_library", "ntp_drafts", "ntp_attention"]
            func stored() throws -> [String: [[String?]]] {
                var result: [String: [[String?]]] = [:]
                for table in tables { result[table] = try fixture.rows("SELECT * FROM \(table) ORDER BY rowid") }
                return result
            }
            let before = try stored()
            ServerRefusedWorkSchema.failsMigrationForTesting = true
            defer { ServerRefusedWorkSchema.failsMigrationForTesting = false }
            #expect(throws: (any Error).self) { _ = try FeedLibraryStore(url: fixture.url) }
            ServerRefusedWorkSchema.failsMigrationForTesting = false
            #expect(try stored() == before, "nothing of the upgrade was kept")
            #expect(try fixture.rows("SELECT count(*) FROM sqlite_master WHERE name = 'ntp_refused'") == [["0"]])
            let store = try FeedLibraryStore(url: fixture.url)
            #expect(try fixture.rows("SELECT count(*) FROM ntp_refused") == [["8"]])
            #expect(try await store.refusedWorkViewsForTesting().map(\.title) == ["Episode 1", "Episode 3", "Episode 6", "Episode 10", "Pea"])
            try await store.close(); await fixture.close()
        } catch { await fixture.close(); throw error }
    }

    // MARK: - Owed adds: every combination, whatever the clock did

    enum Order: String, CaseIterable, CustomStringConvertible, Sendable {
        /// The later action's stored time after, equal to, or (a clock set back) before the earlier one's.
        case after, equal, before
        var description: String { rawValue }
    }

    /// Each episode holds two or three owed adds as the earlier code can leave them: live and refused, live and kept,
    /// refused and kept, all three. The later action carries its own time and place (the back of the queue); the earlier
    /// ones the front. Opened again, only the later action is outstanding: the live ones replay, the refused one is listed
    /// and sent by Try again, and each reaches a fresh attachment once, at its own place, with its own time.
    @Test(arguments: Order.allCases) func everyOwedAddCombinationKeepsItsLaterAction(order: Order) async throws {
        try await ExchangeWorld.run(feeds: ["/one.xml": ("One", "one", 5)]) { w in
            let a = try await w.attach("A")
            let feed = try await a.store.insert(Agreement.fetched(w.url("one.xml"), title: "One", prefix: "one", count: 5))
            try await Agreement.waitForCatalog(a, feedID: feed.id)
            let episodes = try (1...5).map { number in try #require(feed.episodes.first { $0.details.identifier == "one-\(number)" }).id }
            let anchor = episodes[0]
            _ = try await a.store.enqueue([anchor])
            await a.exchange()
            await a.store.injectRecorderFailure(after: 1)
            for episode in episodes.dropFirst() { _ = try await a.store.beginPlayback(episodeID: episode) }
            await a.store.injectRecorderFailure(after: nil)
            let later: Int64 = switch order { case .after: 2_000; case .equal: 1_000; case .before: 500 }
            let liveRefused = episodes[1], liveKept = episodes[2], refusedKept = episodes[3], all = episodes[4]
            func execute(_ sql: String, _ values: [LibrarySQLValue]) async throws { try await a.store.executeForTesting(sql, values) }
            func payload(_ time: Int64, _ place: String) -> LibrarySQLValue {
                .text(#"{"client_time":\#(time),"keep_sorted":false,"place":{"kind":"\#(place)"}}"#)
            }
            func insert(_ episode: Int64, _ intent: String, _ created: Int64) async throws {
                try await execute("INSERT INTO ntp_owed(intent, subject, record, created_at) VALUES (?, ?, CAST(? AS BLOB), ?)",
                                  [.text(intent), .text("episode:\(episode)"), payload(1_000_000 + created, "start"), .integer(created)])
                if intent == "queue.add.refused" { try await list(episode, created) }
            }
            func list(_ episode: Int64, _ created: Int64) async throws {
                try await execute("INSERT OR REPLACE INTO ntp_attention(id, kind, record, created_at) VALUES (?, 'queue_add_refused', CAST(json_object('episode', ?, 'title', ?) AS BLOB), ?)",
                                  [.text("queue.add:episode:\(episode)"), .integer(episode),
                                   .text(try #require(try await a.store.episode(id: episode)?.details.title)), .integer(created)])
            }
            // The later action: the play load's own owed add, with its own time and the back of the queue.
            for episode in episodes.dropFirst() {
                try await execute("UPDATE ntp_owed SET record = CAST(? AS BLOB), created_at = ? WHERE intent = 'queue.add' AND subject = ?",
                                  [payload(2_000_000 + episode, "end"), .integer(later), .text("episode:\(episode)")])
            }
            try await insert(liveRefused, "queue.add.refused", 1_000)
            try await insert(liveKept, "queue.add.kept", 1_000)
            try await execute("UPDATE ntp_owed SET intent = 'queue.add.refused' WHERE intent = 'queue.add' AND subject = ?", [.text("episode:\(refusedKept)")])
            try await list(refusedKept, later)
            try await insert(refusedKept, "queue.add.kept", 1_000)
            try await insert(all, "queue.add.kept", 900)
            try await insert(all, "queue.add.refused", 1_000)
            try await OldEncodingLibrary.dropRefusedRecord(a.store)
            try await a.relaunch()
            let refusedTitle = try #require(try await a.store.episode(id: refusedKept)?.details.title)
            let views = try await a.store.refusedWorkViewsForTesting()
            #expect(views.contains(RefusedWorkView(.queueAddition, refusedTitle)), "the later refused action is listed: \(views)")
            // The refused adds a later live add superseded are not listed.
            #expect(views == [RefusedWorkView(.queueAddition, refusedTitle)], "\(views)")
            try await a.store.replayOwedFacts()
            await a.exchange()
            await a.engine.retryRefusedChanges()
            try await a.store.replayOwedFacts()
            await a.exchange()
            #expect(try await a.store.refusedWorkViewsForTesting().isEmpty)
            let fresh = try await w.attach("fresh")
            let queue = try await fresh.view().queue
            let anchorWire = try #require(try await a.store.wireEpisodeForTesting(anchor))
            let sent = try RefusedWork.numbered(a)
            func adds(_ episode: Int64) async throws -> [ContractJSON] {
                let wire = try #require(try await a.store.wireEpisodeForTesting(episode))
                return sent.filter { $0["type"]?.stringValue == "queue.add" && "\($0)".contains(wire) }
            }
            func atItsPlace(_ episode: Int64) async throws -> Bool {
                let wire = try #require(try await a.store.wireEpisodeForTesting(episode))
                guard let at = queue.firstIndex(of: wire), let anchorAt = queue.firstIndex(of: anchorWire) else { return false }
                return at > anchorAt
            }
            for episode in [liveKept, refusedKept] {
                let facts = try await adds(episode)
                #expect(facts.count == 1 && facts.first?["client_time"]?.integerValue == 2_000_000 + episode, "its own time: \(facts.count)")
                #expect(try await atItsPlace(episode), "at the later add's place")
            }
            // The earlier refused add a later live add superseded is never sent.
            for episode in [liveRefused, all] {
                let facts = try await adds(episode)
                #expect(facts.count == 1 && facts.first?["client_time"]?.integerValue == 2_000_000 + episode, "once, its own time: \(facts.count)")
                #expect(try await atItsPlace(episode), "at the later add's place")
            }
            await fresh.close()
        }
    }

    // MARK: - The lifecycle states the upgrade meets

    enum Then: String, CaseIterable, CustomStringConvertible, Sendable {
        /// Try again, once the work fits.
        case retry
        /// Another phone removes the podcast.
        case remove
        var description: String { rawValue }
    }

    nonisolated static let heldCases: [(then: Then, emptyDue: Bool)] = Then.allCases.flatMap { then in [true, false].map { (then, $0) } }

    /// B's player holds an episode whose listening the server refused, stored as the code before the one record stored it;
    /// with `emptyDue` false, a refused leave of the episode it played before is due too (so the whole transition, the held
    /// selection with it, is stored again), with `emptyDue` true nothing is due. B is relaunched (the upgrade): the player
    /// resumes the same episode at its position, the work is listed as before, nothing of it is numbered as B plays on, and
    /// a history clear waits for it. Then Try again sends it once it fits, B's facts in author order; or A removes the
    /// podcast and it ends with the removal, never sent. Both phones then equal a fresh attachment.
    @Test(arguments: Self.heldCases) func aHeldRefusedSessionStoredAsBeforeUpgrades(then: Then, emptyDue: Bool) async throws {
        try await ExchangeWorld.run { world in
            let (a, b, feedA, ids, _) = try await Concurrency.twoPhones(world)
            for _ in 0..<2 { await a.exchange(); await b.exchange() }
            let held = try await Concurrency.same(ids[0], from: a, on: b)
            let before = try await Concurrency.same(ids[1], from: a, on: b)
            let wire = try #require(try await b.store.wireEpisodeForTesting(held))
            let beforeWire = try #require(try await b.store.wireEpisodeForTesting(before))
            // Queued while every fact fits, so the play loads below add nothing.
            _ = try await b.store.enqueue([held, before])
            await b.exchange()
            let player = StorePlayer(b.store, realTime: ())
            if !emptyDue { try await player.load(before) }
            await b.store.setServerFactBoundForTesting(400)
            try await player.load(held)                                                       // the earlier episode's leave is refused
            try await player.play(); try await player.listen(10); try await player.pause()   // the held episode's session is refused
            let listed = try await b.store.refusedWorkViewsForTesting()
            let variants: [RefusedWorkView.Variant] = emptyDue ? [.listening] : [.listening, .listening]
            #expect(listed.map(\.variant) == variants, "\(listed)")
            let position = try #require(try await b.store.episode(id: held)?.userState.positionMilliseconds)
            let refusedSession = try #require(try b.rows("SELECT subject FROM ntp_refused WHERE kind = 'session'").first?.first ?? nil)
            try await OldEncodingLibrary.encodeAsBefore(b.store, rows: b.rows)
            #expect(try b.rows("SELECT count(*) FROM sqlite_master WHERE name = 'ntp_refused'") == [["0"]])
            let dueCount: String? = emptyDue ? "0" : "1"
            #expect(try b.rows("SELECT json_array_length(CAST(pending_transition AS TEXT), '$.due') FROM ntp_library") == [[dueCount]])
            try await b.relaunch()
            await b.store.setServerFactBoundForTesting(400)
            let state = try await b.store.transitionStateForTesting()
            #expect(state.current?.episodeID == held, "the selection is still the held episode")
            #expect(state.due.count == (emptyDue ? 0 : 1))
            #expect(try await b.store.refusedWorkViewsForTesting() == listed, "listed as before")
            let restored = try await StorePlayer.restored(b.store)
            #expect(restored.session?.episodeID == held && restored.position == position, "the player resumes it where it was")
            let mark = b.transport.requests.count
            try await restored.play(); try await restored.listen(5); try await restored.pause()
            await b.exchange()
            // The refused session's facts (B playing on may start a session of its own, which is ordinary listening), and
            // the earlier episode's leave.
            func ofRefused(since mark: Int) -> [ContractJSON] {
                Scenario.pushed(b, since: mark).compactMap { $0["fact"] }.filter { "\($0)".contains(refusedSession) }
            }
            func leaves(since mark: Int) -> [ContractJSON] {
                Scenario.pushed(b, since: mark).compactMap { $0["fact"] }
                    .filter { $0["type"]?.stringValue == "episode.leave" && "\($0)".contains(beforeWire) }
            }
            #expect(ofRefused(since: mark).isEmpty, "nothing of it is numbered as B plays on")
            #expect(await RefusedWork.blocked { _ = try await b.store.clearPlaybackHistory() }, "a history clear waits for it")
            switch then {
            case .retry:
                await b.store.setServerFactBoundForTesting(nil)
                await b.engine.retryRefusedChanges()
                await b.exchange()
                #expect(try await b.store.refusedWorkViewsForTesting().isEmpty)
                let sent = ofRefused(since: mark)
                #expect(sent.first?["type"]?.stringValue == "session.start" && sent.count >= 2, "\(sent.compactMap { $0["type"]?.stringValue })")
                #expect(sent.allSatisfy { "\($0)".contains(wire) }, "under its own episode")
                if !emptyDue { #expect(leaves(since: 0).count == 1, "the earlier episode's leave, once") }
                let main = try #require(try b.rows("SELECT main_author FROM ntp_library").first?.first ?? nil)
                let seqs = try RefusedWork.numbered(b).filter { $0["author_id"]?.stringValue == main }.compactMap { $0["author_seq"]?.integerValue }
                #expect(seqs == Array(1...Int64(max(seqs.count, 1))).prefix(seqs.count).map { $0 }, "B's facts once each, in author order: \(seqs)")
                try await Concurrency.converge(world, [a, b], "held refused, stored as before, tried again")
                #expect(!(await RefusedWork.blocked { _ = try await b.store.clearPlaybackHistory() }), "a history clear goes through")
            case .remove:
                _ = try await a.store.requestFeedDeletion(feedID: feedA.id)
                await a.exchange()
                await b.exchange()
                #expect(try await b.store.refusedWorkViewsForTesting().isEmpty, "it ends with the removal")
                await b.store.setServerFactBoundForTesting(nil)
                restored.skipKeepsEpisode = true
                _ = try await restored.end(.skipped)
                await b.engine.releasePins()
                #expect(try await b.store.episode(id: held) == nil, "released")
                #expect(ofRefused(since: mark).isEmpty && leaves(since: mark).isEmpty, "nothing of it is sent")
                try await Concurrency.converge(world, [a, b], "held refused, stored as before, removed")
                #expect(!(await RefusedWork.blocked { _ = try await b.store.clearPlaybackHistory() }), "a history clear goes through")
                #expect(!(await RefusedWork.blocked { try await b.store.resetPlayedDurationStatistics() }), "a statistics reset goes through")
            }
        }
    }

    /// A backup restored on another device while a pending podcast's draft chain is refused (the copy's `installation.fork`
    /// names the chain's writing tip), the refusal stored as the code before the one record stored it; the copy is
    /// relaunched (the upgrade) and lists the chain with Try again. When another phone removes the podcast, nothing the
    /// fork depends on is deleted or renumbered and it stays listed; Try again, once it fits, sends the chain in author
    /// order. No fact or draft on either phone names a node it does not know.
    @Test(arguments: Then.allCases) func aRefusedDraftAForkDependsOnStoredAsBeforeUpgrades(then: Then) async throws {
        try await ExchangeWorld.run(feeds: ["/one.xml": ("One", "one", 3)]) { world in
            let a = try await world.device("A"), c = try await world.device("C")
            let feed = try await a.store.insert(Refused.fetched(world.url("one.xml")))
            let large = try #require(feed.episodes.first { $0.details.identifier == "one-3" }).id
            try await a.store.setFavorite(episodeID: large, favorite: true)
            await a.store.setServerFactBoundForTesting(Refused.smallBound)
            try await Copies.waitForCatalog(a, feedID: feed.id)
            let copy = try await a.copy("A-copy", root: world.root)
            await copy.store.setServerFactBoundForTesting(Refused.smallBound)
            _ = await copy.engine.exchange()
            _ = try await copy.signInAgain()
            try await Copies.waitForCatalog(copy, feedID: feed.id)
            let refusedDrafts = "SELECT count(*) FROM ntp_drafts d JOIN ntp_refused r ON r.kind = 'draft' AND r.subject = d.op_id"
            #expect(try copy.rows(refusedDrafts) == [["1"]], "refused on the copy")
            let chain = try copy.rows("SELECT op_id, author_id, author_seq FROM ntp_drafts ORDER BY author_id, author_seq")
            try await OldEncodingLibrary.encodeAsBefore(copy.store, rows: copy.rows)
            #expect(try copy.rows("SELECT count(*) FROM ntp_drafts WHERE state = 'refused_too_large'") == [["1"]])
            try await copy.relaunch()
            await copy.store.setServerFactBoundForTesting(Refused.smallBound)
            #expect(try await copy.store.serverAttentionItems().map(\.kind) == [.refusedWork(.podcastChange, title: "One")], "listed as before")
            #expect(try copy.rows(refusedDrafts) == [["1"]])
            switch then {
            case .remove:
                await c.exchange()
                let onC = try #require(try await c.store.feeds().first { $0.source.hasSuffix("one.xml") })
                _ = try await c.store.requestFeedDeletion(feedID: onC.id)
                await c.exchange()
                for phone in [a, copy] { for _ in 0..<2 { _ = await phone.engine.exchange() } }
                #expect(try await copy.store.serverAttentionItems().map(\.kind) == [.refusedWork(.podcastChange, title: "One")], "still listed, with Try again")
                #expect(try copy.rows("SELECT op_id, author_id, author_seq FROM ntp_drafts ORDER BY author_id, author_seq") == chain,
                        "nothing the fork depends on is deleted or renumbered")
            case .retry:
                await copy.store.setServerFactBoundForTesting(nil)
                await copy.engine.retryRefusedChanges()
                for _ in 0..<2 { _ = await copy.engine.exchange() }
                #expect(try await copy.store.serverAttentionItems().isEmpty)
                #expect(try copy.rows("SELECT count(*) FROM ntp_drafts") == [["0"]], "the whole chain is numbered")
                var seen = Set<String>()
                let pushed = copy.transport.requests.filter { $0.path == "v1/push" }.flatMap { $0.body?["operations"]?.arrayValue ?? [] }
                    .compactMap { $0["fact"] }.filter { seen.insert($0["op_id"]?.stringValue ?? "").inserted }
                for author in Set(chain.compactMap { $0[1] }) {
                    let facts = pushed.filter { $0["author_id"]?.stringValue == author }
                    let seqs = facts.compactMap { $0["author_seq"]?.integerValue }
                    #expect(zip(seqs, seqs.dropFirst()).allSatisfy { $1 == $0 + 1 }, "\(author): in author order, once each: \(seqs)")
                    let ops = Set(facts.compactMap { $0["op_id"]?.stringValue })
                    #expect(chain.filter { $0[1] == author }.allSatisfy { ops.contains($0[0] ?? "") }, "\(author): every draft of the chain is sent")
                }
            }
            for phone in [a, copy] {
                let missing = try Copies.missingDependencies(phone)
                #expect(missing.isEmpty, "\(phone.name): \(missing)")
            }
            await copy.close(); await a.close(); await c.close()
        }
    }

    /// The upgrade run inside an open write transaction (as the recorder and recovery paths first create the tables) fails
    /// before it commits: only its savepoint rolls back, so the old work is as it was, and the enclosing transaction goes on
    /// and commits its own writes, delivered as one change. Run again inside a transaction, the upgrade completes, and the
    /// change capture delivers what is written to the new record from then on. Opened as a store, the library shows it.
    @Test func anUpgradeInsideATransactionRollsBackAloneAndRunsAgain() async throws {
        let library = try await OldEncodingLibrary.build()
        let fixture = library.fixture
        let episodes = library.episodes
        do {
            func stored() throws -> [[[String?]]] {
                try ["ntp_owed", "ntp_sessions", "ntp_drafts", "ntp_attention"].map { try fixture.rows("SELECT * FROM \($0) ORDER BY rowid") }
                    + [try fixture.rows("SELECT pending_transition FROM ntp_library")]
            }
            let before = try stored()
            let db = try LibrarySQLite(url: fixture.url)
            try db.enableChangeCapture()
            final class Commits: @unchecked Sendable { var all: [LibraryCommit] = [] }
            let commits = Commits()
            db.onCommit = { commits.all.append($0) }
            func favorite(_ episode: Int64) throws {
                try db.execute("UPDATE episodes SET record = CAST(json_set(CAST(record AS TEXT), '$.userState.isFavorite', json('true')) AS BLOB) WHERE id = ?",
                               [.integer(episode)])
            }
            ServerRefusedWorkSchema.failsMigrationForTesting = true
            defer { ServerRefusedWorkSchema.failsMigrationForTesting = false }
            try db.transaction {
                try favorite(episodes[4])
                #expect(throws: (any Error).self) { try ServerExchangeTables.create(db) }
                #expect(db.isInTransaction, "the enclosing transaction is still open")
                #expect(try db.scalar("SELECT count(*) FROM sqlite_master WHERE name = 'ntp_refused'") == 0)
                try favorite(episodes[1])
            }
            #expect(try stored() == before, "nothing of the upgrade was kept")
            #expect(commits.all.count == 1, "the enclosing transaction committed once")
            #expect(commits.all.last?.set?.episodes[episodes[4]] != nil && commits.all.last?.set?.episodes[episodes[1]] != nil,
                    "both of its writes are delivered")
            ServerRefusedWorkSchema.failsMigrationForTesting = false
            try db.transaction { try ServerExchangeTables.create(db) }
            #expect(try db.scalar("SELECT count(*) FROM ntp_refused") == 8)
            // Keep, written to the new record, is delivered as knowledge of its episode.
            try db.transaction {
                try db.execute("UPDATE ntp_refused SET disposition = 'kept' WHERE kind = 'session' AND local_episode = ?", [.integer(episodes[0])])
            }
            #expect(commits.all.last?.knowledge?.episodes.contains(episodes[0]) == true, "change delivery goes on")
            try db.close()
            let store = try FeedLibraryStore(url: fixture.url)
            #expect(try await store.refusedWorkViewsForTesting().map(\.title) == ["Episode 3", "Episode 6", "Episode 10", "Pea"])
            let fourth = try await store.episode(id: episodes[4])?.userState.isFavorite, second = try await store.episode(id: episodes[1])?.userState.isFavorite
            #expect(fourth == true && second == true, "the enclosing transaction's writes are kept")
            try await store.close(); await fixture.close()
        } catch { await fixture.close(); throw error }
    }
}
