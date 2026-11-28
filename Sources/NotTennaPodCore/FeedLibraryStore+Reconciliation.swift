import Foundation

/// Schema 24: the upgrade reconciliation's state, the library database's own. `legacy_parse_episodes` flags each
/// episode a standalone library stored without a GUID by an earlier version (its identity rests on a title that
/// version's parser made); `episode_encounter_keys` keeps, for each row the reconciliation identified or held, the
/// digest of the item last merged into it and whether it was held conservatively. Both cascade with real row deletes;
/// nothing but a refresh merge writes them, and a server library never has rows in them.
enum LibrarySchema24 {
    static let statements = [
        "CREATE TABLE IF NOT EXISTS legacy_parse_episodes (episode_id INTEGER PRIMARY KEY REFERENCES episodes(id) ON DELETE CASCADE, feed_id INTEGER NOT NULL REFERENCES feeds(id) ON DELETE CASCADE)",
        "CREATE INDEX IF NOT EXISTS legacy_parse_episodes_feed ON legacy_parse_episodes(feed_id)",
        "CREATE TABLE IF NOT EXISTS episode_encounter_keys (episode_id INTEGER PRIMARY KEY REFERENCES episodes(id) ON DELETE CASCADE, feed_id INTEGER NOT NULL REFERENCES feeds(id) ON DELETE CASCADE, content BLOB NOT NULL, conservative INTEGER NOT NULL CHECK(conservative IN (0, 1)))",
        "CREATE INDEX IF NOT EXISTS episode_encounter_keys_feed ON episode_encounter_keys(feed_id, content)",
    ]

    /// The one-time fill, in a standalone library only (no `ntp_library` row): every episode of a remote feed whose GUID
    /// is missing or empty.
    static func migrate(_ database: LibrarySQLite) throws {
        for statement in statements { try database.execute(statement) }
        try database.execute("""
            INSERT OR IGNORE INTO legacy_parse_episodes(episode_id, feed_id)
            SELECT episodes.id, episodes.feed_id FROM episodes JOIN feeds ON feeds.id = episodes.feed_id
            WHERE NOT EXISTS (SELECT 1 FROM ntp_library)
              AND coalesce(json_extract(CAST(episodes.record AS TEXT), '$.details.identifier'), '') = ''
              AND substr(coalesce(json_extract(CAST(feeds.record AS TEXT), '$.source'), ''), 1, ?) IS NOT ?
            """, [.integer(Int64(LibraryFeed.localSourcePrefix.utf8.count)), .text(LibraryFeed.localSourcePrefix)])
    }

    /// The tables whose row naming an episode means a person acted on it (the reconciliation's protected rows).
    static let protectingTables = ["queue", "playback_session", "playback_selection", "download_jobs", "episode_swipe_undo",
                                   "statistics_units"]
}

extension FeedLibraryStore {
    /// A feed's reconciliation state, read in the merge's transaction; the protected rows only when it reconciles and
    /// `protected` asks for them.
    func reconciliationState(feedID: Int64, protected: Bool = true) throws -> FeedReconciliation {
        var state = FeedReconciliation()
        // One keyed read: the flags (no content) and the keys.
        for row in try database.rows("""
            SELECT episode_id, NULL, NULL FROM legacy_parse_episodes WHERE feed_id = ?1
            UNION ALL SELECT episode_id, content, conservative FROM episode_encounter_keys WHERE feed_id = ?1
            """, [.integer(feedID)]) {
            guard let id = row[0].integer else { throw FeedLibraryError.corruptRecord }
            guard case .null = row[1] else {
                guard let content = row[1].data, let conservative = row[2].integer else { throw FeedLibraryError.corruptRecord }
                state.keys[id] = .init(content: content, conservative: conservative == 1)
                continue
            }
            state.flagged.insert(id)
        }
        guard state.isActive, protected else { return state }
        let named = LibrarySchema24.protectingTables.map { "SELECT episode_id FROM \($0) WHERE episode_id IN (SELECT id FROM episodes WHERE feed_id = ?1)" }
        for row in try database.rows(named.joined(separator: " UNION "), [.integer(feedID)]) {
            if let id = row[0].integer { state.protected.insert(id) }
        }
        return state
    }

    /// Writes what a reconciling merge changed of the state, after its rows are saved, in its transaction: cleared flags
    /// and new or rewritten keys. Any write retires the feed's memo, as a write to what its merge read does.
    func saveReconciliation(feedID: Int64, before: FeedReconciliation, after: FeedReconciliation) throws {
        var wrote = false
        for id in before.flagged.subtracting(after.flagged).sorted() {
            try database.execute("DELETE FROM legacy_parse_episodes WHERE episode_id = ?", [.integer(id)])
            wrote = true
        }
        for (id, key) in after.keys.sorted(by: { $0.key < $1.key }) where before.keys[id] != key {
            try database.execute("INSERT INTO episode_encounter_keys(episode_id, feed_id, content, conservative) VALUES (?, ?, ?, ?) ON CONFLICT(episode_id) DO UPDATE SET content = excluded.content, conservative = excluded.conservative",
                                 [.integer(id), .integer(feedID), .blob(key.content), .integer(key.conservative ? 1 : 0)])
            wrote = true
        }
        if wrote { try retireRefreshMemo(feedID: feedID) }
    }

    /// The reconciliation state the memo's inputs include: the flagged rows and every key, in a fixed order. (Which rows
    /// are protected never changes a fixed point's merge: there every item met its row by its key or its evidence.)
    func reconciliationDigestParts(feedID: Int64) throws -> [String] {
        let state = try reconciliationState(feedID: feedID, protected: false)
        guard state.isActive else { return ["no reconciliation"] }
        var parts = ["flags"] + state.flagged.sorted().map { String($0) }
        parts.append("keys")
        for (id, key) in state.keys.sorted(by: { $0.key < $1.key }) {
            parts.append("\(id):\(key.conservative ? 1 : 0):\(key.content.base64EncodedString())")
        }
        return parts
    }
}
