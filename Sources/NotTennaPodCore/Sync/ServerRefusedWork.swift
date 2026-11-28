import Foundation

/// Work the server refuses as too large (PROTOCOL §6.13): a session's listening, a leave or finalization, a play load's
/// owed queue add, a draft that grew too large when its registration resolved. Each kind keeps its own work on its owner
/// (the session, the transition fact, the owed row, the draft); whether that work is refused, kept on this device or
/// ended with its subject is said in one place, `ntp_refused`, one row per item:
/// - `refused`: listed under Needs attention, tried again only by "Try again" (Synchronize now, Force full
///   synchronization); refused listening holds back history and statistics cuts;
/// - `kept`: "Keep only on this device" (listening, a queue addition; never a draft): this device's own, never sent;
/// - `ended`: its episode's row was deleted, so it can never be named again: never sent, listed or blocking.
/// A record goes with its owner's row (the triggers below); a deleted episode's records end with it.
enum ServerRefusedKind: String, Sendable {
    case session, transition, queueAdd = "queue_add", draft
}

enum ServerRefusedDisposition: String, Sendable {
    case refused, kept, ended
}

/// The listening kinds' records, read once by a recording, a cut or a projection.
struct ServerRefusals: Sendable {
    var sessions: [String: ServerRefusedDisposition] = [:]
    var transitions: [String: ServerRefusedDisposition] = [:]

    func state(session id: String) -> ServerRefusedDisposition? { sessions[id] }

    /// A leave or finalization's own record; else a finalization follows its session's (kept with a kept session whenever
    /// it was made, waiting with a refused one).
    func state(of fact: ServerTransitionFact) -> ServerRefusedDisposition? {
        if let own = transitions[fact.op] { return own }
        guard fact.transition.kind == .finalize, let session = fact.transition.session else { return nil }
        return sessions[session]
    }

    static func read(_ database: LibrarySQLite) throws -> ServerRefusals {
        var refusals = ServerRefusals()
        for row in try database.rows("SELECT kind, subject, disposition FROM ntp_refused WHERE kind IN ('session', 'transition')") {
            guard let subject = row[1].text, let disposition = row[2].text.flatMap(ServerRefusedDisposition.init(rawValue:)) else { continue }
            if row[0].text == ServerRefusedKind.session.rawValue { refusals.sessions[subject] = disposition }
            else { refusals.transitions[subject] = disposition }
        }
        return refusals
    }
}

/// `ntp_refused` and the step that makes it from the encodings stored before it (a server library's own migration step,
/// run by `ServerExchangeTables.create` when the table is missing).
enum ServerRefusedWorkSchema {
    static let table = """
        CREATE TABLE ntp_refused (
            kind TEXT NOT NULL CHECK(kind IN ('session', 'transition', 'queue_add', 'draft')),
            subject TEXT NOT NULL, local_episode INTEGER, registration_op TEXT,
            disposition TEXT NOT NULL DEFAULT 'refused' CHECK(disposition IN ('refused', 'kept', 'ended') AND (kind != 'draft' OR disposition = 'refused')),
            title TEXT, created_at INTEGER NOT NULL,
            PRIMARY KEY(kind, subject))
        """

    static let indexes = [
        "CREATE INDEX ntp_refused_by_episode ON ntp_refused(local_episode) WHERE local_episode IS NOT NULL",
        "CREATE INDEX ntp_refused_by_registration ON ntp_refused(registration_op) WHERE registration_op IS NOT NULL",
    ]

    /// A record goes with its owner's row: the session, the draft, the owed add. An episode's deletion ends its records:
    /// they stay (so what they cover is never recorded, in that transaction or later) but nothing lists them.
    static let triggers = [
        "CREATE TRIGGER ntp_refused_session_gone AFTER DELETE ON ntp_sessions BEGIN DELETE FROM ntp_refused WHERE kind = 'session' AND subject = OLD.session_id; END",
        "CREATE TRIGGER ntp_refused_draft_gone AFTER DELETE ON ntp_drafts BEGIN DELETE FROM ntp_refused WHERE kind = 'draft' AND subject = OLD.op_id; END",
        "CREATE TRIGGER ntp_refused_owed_gone AFTER DELETE ON ntp_owed WHEN OLD.intent = 'queue.add' BEGIN DELETE FROM ntp_refused WHERE kind = 'queue_add' AND subject = OLD.subject; END",
        "CREATE TRIGGER ntp_refused_episode_gone AFTER DELETE ON episodes BEGIN UPDATE ntp_refused SET disposition = 'ended' WHERE local_episode = OLD.id AND disposition != 'ended'; END",
    ]

#if NTP_TEST_SEAMS
    /// Test builds: the migration fails after it moved every encoding, before it commits (an interrupted upgrade).
    nonisolated(unsafe) static var failsMigrationForTesting = false
#endif

    /// Whether the owed add of `owed` (an alias of `ntp_owed`) is refused or kept: then it is never replayed.
    static func refusedAdd(_ owed: String) -> String {
        "EXISTS (SELECT 1 FROM ntp_refused r WHERE r.kind = 'queue_add' AND r.subject = \(owed).subject)"
    }

    /// Creates the table from the encodings stored before it, at once: the owed adds' intents, the sessions' and
    /// transitions' JSON fields, the drafts' state column and their Needs attention rows. Commits whole or not at all.
    static func migrate(_ database: LibrarySQLite, now: Int64 = Int64(Date().timeIntervalSince1970 * 1_000)) throws {
        let missing = "SELECT count(*) FROM sqlite_master WHERE type = 'table' AND name = 'ntp_refused'"
        guard try database.scalar(missing) == 0 else { return }
        let body = {
            guard try database.scalar(missing) == 0 else { return }
            try database.execute(table)
            for index in indexes { try database.execute(index) }
            try moveOwedAdds(database)
            try moveSessions(database, now: now)
            try moveTransitions(database, now: now)
            try moveDrafts(database)
#if NTP_TEST_SEAMS
            if failsMigrationForTesting { throw ServerRecordingError.injectedFailure }
#endif
            try database.execute("DELETE FROM ntp_attention WHERE kind IN ('listening_refused', 'queue_add_refused', 'draft_refused')")
            for trigger in triggers { try database.execute(trigger) }
        }
        if database.isInTransaction { try database.savepoint("ntp_refused") { try body() } } else { try database.transaction { try body() } }
        // The change capture watches the new table from now on.
        try database.refreshChangeCapture()
    }

    /// The title of the episode `id` (an SQL expression), as its record holds it.
    private static func episodeTitle(_ id: String) -> String {
        "(SELECT json_extract(CAST(e.record AS TEXT), '$.details.title') FROM episodes e WHERE e.id = \(id))"
    }

    /// An episode's add rows reduce to its one outstanding action first. Rows of an episode no longer queued owe nothing
    /// (the replay's own rule). Then intent precedence decides, never the stored times (a clock may have gone back): only
    /// one row of an intent can exist per episode, and a refused or kept row is a live row renamed, so a live row beside
    /// one is the later action, and a refused row beside a kept one is. The survivor keeps its own
    /// payload; refused and kept survivors get their records; then every add has one intent.
    private static func moveOwedAdds(_ database: LibrarySQLite) throws {
        let adds = "('queue.add', 'queue.add.refused', 'queue.add.kept')"
        try database.execute("DELETE FROM ntp_owed WHERE intent IN \(adds) AND NOT EXISTS (SELECT 1 FROM queue WHERE queue.episode_id = CAST(substr(ntp_owed.subject, 9) AS INTEGER))")
        try database.execute("DELETE FROM ntp_owed WHERE intent IN ('queue.add.refused', 'queue.add.kept') AND EXISTS (SELECT 1 FROM ntp_owed o WHERE o.subject = ntp_owed.subject AND o.intent = 'queue.add')")
        try database.execute("DELETE FROM ntp_owed WHERE intent = 'queue.add.kept' AND EXISTS (SELECT 1 FROM ntp_owed o WHERE o.subject = ntp_owed.subject AND o.intent = 'queue.add.refused')")
        try database.execute("""
            INSERT INTO ntp_refused(kind, subject, local_episode, disposition, title, created_at)
            SELECT 'queue_add', o.subject, CAST(substr(o.subject, 9) AS INTEGER), CASE o.intent WHEN 'queue.add.kept' THEN 'kept' ELSE 'refused' END,
                   coalesce(json_extract(CAST(a.record AS TEXT), '$.title'), \(episodeTitle("CAST(substr(o.subject, 9) AS INTEGER)"))),
                   coalesce(a.created_at, o.created_at)
            FROM ntp_owed o LEFT JOIN ntp_attention a ON a.id = 'queue.add:' || o.subject AND a.kind = 'queue_add_refused'
            WHERE o.intent IN ('queue.add.refused', 'queue.add.kept')
            """)
        try database.execute("UPDATE ntp_owed SET intent = 'queue.add' WHERE intent IN ('queue.add.refused', 'queue.add.kept')")
    }

    /// A session marked in its record becomes a record (ended if its episode is gone), and its record is stored again
    /// without the field, encoded as the store encodes it (a BLOB).
    private static func moveSessions(_ database: LibrarySQLite, now: Int64) throws {
        let marked = "json_extract(CAST(s.record AS TEXT), '$.exportRefused') IN ('too_large', 'kept_local')"
        try database.execute("""
            INSERT INTO ntp_refused(kind, subject, local_episode, disposition, title, created_at)
            SELECT 'session', s.session_id, s.episode_id,
                   CASE WHEN NOT EXISTS (SELECT 1 FROM episodes e WHERE e.id = s.episode_id) THEN 'ended'
                        WHEN json_extract(CAST(s.record AS TEXT), '$.exportRefused') = 'kept_local' THEN 'kept' ELSE 'refused' END,
                   coalesce(json_extract(CAST(a.record AS TEXT), '$.title'), \(episodeTitle("s.episode_id"))),
                   coalesce(a.created_at, ?)
            FROM ntp_sessions s LEFT JOIN ntp_attention a ON a.id = s.session_id AND a.kind = 'listening_refused'
            WHERE \(marked)
            """, [.integer(now)])
        for row in try database.rows("SELECT session_id, record FROM ntp_sessions s WHERE json_type(CAST(s.record AS TEXT), '$.exportRefused') IS NOT NULL") {
            guard let id = row[0].text, let data = row[1].data else { continue }
            let session = try JSONDecoder().decode(ServerSyncSession.self, from: data)
            try database.execute("UPDATE ntp_sessions SET record = ? WHERE session_id = ?", [.blob(try JSONEncoder().encode(session)), .text(id)])
        }
    }

    /// A due leave or finalization marked in `pending_transition` becomes a record (ended if its episode is gone), except a
    /// finalization whose session has one: its state is its session's. The whole transition state is then stored again
    /// without the field, encoded as the store encodes it (a BLOB, its due facts in their order).
    private static func moveTransitions(_ database: LibrarySQLite, now: Int64) throws {
        guard let data = try database.rows("SELECT pending_transition FROM ntp_library WHERE id = 1").first?.first?.data,
              let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        let due = object["due"] as? [[String: Any]] ?? []
        guard due.contains(where: { $0["refused"] is String }) else { return }
        for fact in due {
            guard let refusal = fact["refused"] as? String, let op = fact["op"] as? String,
                  let transition = fact["transition"] as? [String: Any], let episode = (transition["episodeID"] as? NSNumber)?.int64Value else { continue }
            if transition["kind"] as? String == "finalize", let session = transition["session"] as? String,
               try database.scalar("SELECT count(*) FROM ntp_refused WHERE kind = 'session' AND subject = ?", [.text(session)]) > 0 { continue }
            try database.execute("""
                INSERT INTO ntp_refused(kind, subject, local_episode, disposition, title, created_at)
                SELECT 'transition', ?, ?, CASE WHEN NOT EXISTS (SELECT 1 FROM episodes WHERE id = ?) THEN 'ended' WHEN ? = 'kept_local' THEN 'kept' ELSE 'refused' END,
                       coalesce((SELECT json_extract(CAST(record AS TEXT), '$.title') FROM ntp_attention WHERE id = ? AND kind = 'listening_refused'),
                                (SELECT json_extract(CAST(record AS TEXT), '$.details.title') FROM episodes WHERE id = ?)),
                       coalesce((SELECT created_at FROM ntp_attention WHERE id = ? AND kind = 'listening_refused'), ?)
                """, [.text(op), .integer(episode), .integer(episode), .text(refusal), .text(op), .integer(episode), .text(op), .integer(now)])
        }
        let state = try JSONDecoder().decode(ServerTransitionState.self, from: data)
        try database.execute("UPDATE ntp_library SET pending_transition = ? WHERE id = 1", [.blob(try JSONEncoder().encode(state))])
    }

    /// A draft too large when its registration resolved becomes a record, and the drafts' state column is set back (it stays,
    /// unread and never written again).
    private static func moveDrafts(_ database: LibrarySQLite) throws {
        guard try database.rows("PRAGMA table_info(ntp_drafts)").contains(where: { $0[1].text == "state" }) else { return }
        try database.execute("""
            INSERT INTO ntp_refused(kind, subject, registration_op, disposition, title, created_at)
            SELECT 'draft', d.op_id, d.registration_op, 'refused',
                   coalesce(json_extract(CAST(a.record AS TEXT), '$.title'),
                            (SELECT f.title FROM feeds f JOIN ntp_registrations g ON g.feed_id = f.id WHERE g.op_id = d.registration_op)),
                   coalesce(a.created_at, d.created_at)
            FROM ntp_drafts d LEFT JOIN ntp_attention a ON a.id = d.op_id AND a.kind = 'draft_refused'
            WHERE d.state = 'refused_too_large'
            """)
        try database.execute("UPDATE ntp_drafts SET state = 'waiting' WHERE state = 'refused_too_large'")
    }
}

extension FeedLibraryStore {
    /// The one place a refusal is recorded, called where each kind's fact is built: the recorder (a session, a leave or
    /// finalization), the owed replay (a queue add), the materializer (a draft). In the transaction or savepoint of the
    /// refusal, so a rolled-back recording takes it with it. Listed by its episode (or its registration's podcast); ended
    /// at once if the episode's row is gone (a deletion's own recording), so nothing of a deleted episode is listed.
    /// Listening refused in a recording is noted in the sync log once that write commits; the others at once.
    func noteRefused(_ kind: ServerRefusedKind, subject: String, episode: Int64? = nil, registration: String? = nil,
                     type: String, bytes: Int, createdAt: Int64, _ s: RecordingSession? = nil) throws {
        var title: String?
        var disposition = ServerRefusedDisposition.refused
        if let episode {
            if let loaded = try loadEpisode(episode) { title = loaded.details.title } else { disposition = .ended }
        } else if let registration,
                  let feed = try database.rows("SELECT feed_id FROM ntp_registrations WHERE op_id = ?", [.text(registration)]).first?.first?.integer {
            title = try loadFeedHeader(feed)?.title
        }
        try database.execute("INSERT INTO ntp_refused(kind, subject, local_episode, registration_op, disposition, title, created_at) VALUES (?, ?, ?, ?, ?, ?, ?) ON CONFLICT(kind, subject) DO NOTHING",
                             [.text(kind.rawValue), .text(subject), episode.map(LibrarySQLValue.integer) ?? .null,
                              registration.map(LibrarySQLValue.text) ?? .null, .text(disposition.rawValue), title.map(LibrarySQLValue.text) ?? .null,
                              .integer(createdAt)])
        let size = "\(ServerLogValue.type(type)) \(bytes) bytes"
        switch kind {
        case .session, .transition:
            s?.capture.refusedExport = true
            s?.capture.afterCommit.append { $0.noteServerDiagnostic("too_large", "\(size): listening kept on this device") }
        case .queueAdd:
            noteServerDiagnostic("too_large", "\(size): kept in this device's queue")
        case .draft:
            noteServerDiagnostic("too_large", "\(size): kept on this device; later changes to its podcast wait")
        }
    }

    func refusals() throws -> ServerRefusals { try ServerRefusals.read(database) }

    /// Needs attention's refused work (PROTOCOL §15.5), newest first: one item per refused record. Internal on purpose: its
    /// only caller is `serverAttentionItems()`, after that reader's kind check, so it has no standalone decision of its own;
    /// library and App code read the merged list.
    func refusedWorkItems() throws -> [ServerAttentionItem] {
        try database.rows("SELECT kind, subject, title, created_at FROM ntp_refused WHERE disposition = 'refused' ORDER BY created_at DESC, subject").compactMap { row in
            guard let kind = row[0].text.flatMap(ServerRefusedKind.init(rawValue:)), let subject = row[1].text else { return nil }
            let work: ServerAttentionItem.RefusedWork = switch kind {
            case .session, .transition: .listening
            case .queueAdd: .queueAddition
            case .draft: .podcastChange
            }
            return ServerAttentionItem(kind: .refusedWork(work, title: row[2].text), ids: [subject], createdAt: row[3].integer ?? 0)
        }
    }

    /// "Try again" (and Synchronize now, Force full synchronization): everything the server refused as too large is tried
    /// once more now, in one transaction (PROTOCOL §6.13). Listening is tried by this write's own recording, an owed add by
    /// the next replay; a draft chain is materialized again from where it stopped, in author order, before this write
    /// records anything, so whatever its author records follows it. A draft is tried only when its registration's
    /// continuation can be (a resolved registration with a podcast and a generation): otherwise its refusal stays, and
    /// so does its chain's wait. Refused again, an item is listed again in the same transaction; a failure undoes it all.
    /// Returns whether there was any.
    @discardableResult
    func retryRefusedWork() throws -> Bool {
        let context = try serverLibraryContext()
        return try write(.local) {
            let rows = try database.rows("SELECT kind, subject, registration_op FROM ntp_refused WHERE disposition = 'refused' ORDER BY registration_op, subject")
            guard !rows.isEmpty else { return false }
            var listening = false
            var registrations: [(op: String, author: String, podcast: String, generation: String, decision: String?)] = []
            for row in rows {
                switch row[0].text.flatMap(ServerRefusedKind.init(rawValue:)) {
                case .session?, .transition?: listening = true
                case .draft?:
                    guard let op = row[2].text, !registrations.contains(where: { $0.op == op }),
                          let resolved = try database.rows("SELECT author_id, podcast_id, generation_id, decision_id FROM ntp_registrations WHERE op_id = ? AND state = 'resolved'",
                                                           [.text(op)]).first,
                          let author = resolved[0].text, let podcast = resolved[1].text, let generation = resolved[2].text else { continue }
                    registrations.append((op, author, podcast, generation, resolved[3].text))
                default: break
                }
            }
            try database.execute("DELETE FROM ntp_refused WHERE disposition = 'refused' AND kind != 'draft'")
            for registration in registrations {
                try database.execute("DELETE FROM ntp_refused WHERE kind = 'draft' AND registration_op = ?", [.text(registration.op)])
            }
            if listening { try database.execute("UPDATE ntp_library SET export_owed = 1 WHERE id = 1") }
            if !registrations.isEmpty {
                let writer = outboxWriter(context)
                var numbered = false
                for registration in registrations {
                    numbered = try materializeChains(registration.op, author: registration.author, podcast: registration.podcast,
                                                     generation: registration.generation, decision: registration.decision, writer: writer) || numbered
                }
                if numbered { activeCapture?.afterCommit.append { $0.noteServerOutboxChanged() } }
            }
            return true
        }
    }

    /// "Keep only on this device" (PROTOCOL §6.13): the person's consent that refused listening or a queue addition stays
    /// here. Listening becomes this device's own, shown as now and covered by later history and statistics cuts here, its
    /// session's every finalization included whenever it is made; an owed queue add keeps its episode in this device's
    /// queue. Never sent. A draft is not kept (nothing else here gives it a meaning on this device alone).
    public func keepRefusedWork(_ item: ServerAttentionItem) throws {
        guard isServerLibrary, case .refusedWork(let work, _) = item.kind, work.keepable, let subject = item.ids.first else { return }
        let kinds = work == .listening ? "('session', 'transition')" : "('queue_add')"
        try write(.local) {
            try database.execute("UPDATE ntp_refused SET disposition = 'kept' WHERE subject = ? AND disposition = 'refused' AND kind IN \(kinds)",
                                 [.text(subject)])
        }
    }
}
