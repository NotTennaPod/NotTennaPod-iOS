import Foundation
import Testing
@testable import NotTennaPodCore

/// Each derived-data mutation (trigger SQL replaced in the test's own library; production has no hooks) is caught by a
/// named witness: the whole-table oracle, the write budget, the byte-preservation oracle, or a write that fails. The
/// detection is printed (`MUTATION <id>: …`) as the recorded failing assertion.
@Suite(.serialized) struct DerivedDataMutationTests {
    static func trigger(_ name: String) -> String {
        (LibrarySchema21.keyTriggers + LibrarySchema21.visibilityTriggers).first { $0.name == name }!.sql
    }

    /// Replaces trigger `name` in the library at `url` by its production SQL with `replacements` applied (each must match).
    static func mutate(_ url: URL, _ name: String, _ replacements: [(String, String)]) throws {
        var sql = trigger(name)
        for (from, to) in replacements {
            precondition(sql.contains(from), "\(name) has no \(from)")
            sql = sql.replacingOccurrences(of: from, with: to)
        }
        try RawLibrary.execute(url, "DROP TRIGGER \(name); \(sql);")
    }

    static func drop(_ url: URL, _ name: String) throws { try RawLibrary.execute(url, "DROP TRIGGER \(name);") }

    static func library() async throws -> (URL, FeedLibraryStore, LibraryFeed) {
        let directory = try EpisodeListKeysTests.directory()
        let url = directory.appendingPathComponent("library.sqlite")
        let store = try FeedLibraryStore(url: url)
        let feed = try await store.insert(EpisodeListKeysTests.fetched("https://example.test/m.xml", count: 12), options: .init(now: EpisodeListKeysTests.now))
        return (url, store, feed)
    }

    /// The oracle's verdict: its mismatches, or the error it could not read the derived data past.
    static func detected(_ id: String, _ url: URL) -> Bool {
        do {
            let found = try DerivedDataOracle.mismatches(url, limit: 1)
            if !found.isEmpty { print("MUTATION \(id): oracle: \(found[0].prefix(400))") }
            return !found.isEmpty
        } catch {
            print("MUTATION \(id): oracle could not read the derived data: \(error)")
            return true
        }
    }

    static func finish(_ url: URL, _ store: FeedLibraryStore) async {
        try? await store.close()
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }

    @Test func k1RecordMissingFromTheUpdateTriggerLeavesAKeyStale() async throws {
        let (url, store, feed) = try await Self.library()
        try Self.mutate(url, "derived_keys_update", [("AFTER UPDATE OF id, feed_id, record ON episodes", "AFTER UPDATE OF id, feed_id ON episodes")])
        try await store.updateEpisode(id: feed.episodes[0].id) { $0.userState.isFavorite = true }
        #expect(Self.detected("K1", url))
        await Self.finish(url, store)
    }

    @Test func k2WithoutTheDeleteTriggerARemovedEpisodeKeepsItsRow() async throws {
        let (url, store, feed) = try await Self.library()
        try Self.drop(url, "derived_keys_delete")
        var removing = FeedRefreshOptions(now: EpisodeListKeysTests.now)
        removing.removeUnlistedItems = true
        _ = try await store.applyRefresh(EpisodeListKeysTests.fetched("https://example.test/m.xml", count: 12, removing: [3]), feedID: feed.id, options: removing)
        #expect(Self.detected("K2", url))
        await Self.finish(url, store)
    }

    @Test func k6WithoutTheJSONGuardAMalformedRecordBlocksTheWrite() async throws {
        let (url, store, feed) = try await Self.library()
        try Self.mutate(url, "derived_keys_update", [(LibrarySchema21.recordText("NEW.record"), "CAST(NEW.record AS TEXT)")])
        do {
            try DerivedDataOracle.write(url, "UPDATE episodes SET record = CAST('{broken' AS BLOB) WHERE id = ?", [.integer(feed.episodes[0].id)])
            Issue.record("K6 survived: the malformed write committed")
        } catch {
            print("MUTATION K6: the write failed: \(error)")
        }
        await Self.finish(url, store)
    }

    @Test func k7DownloadedReadFromAnotherPath() async throws {
        let (url, store, feed) = try await Self.library()
        for name in ["derived_keys_insert", "derived_keys_update"] { try Self.mutate(url, name, [("'$.userState.isDownloaded'", "'$.userState.downloaded'")]) }
        try await store.updateEpisode(id: feed.episodes[0].id) { $0.userState.isDownloaded = true; $0.userState.downloadDate = EpisodeListKeysTests.now }
        #expect(Self.detected("K7", url))
        await Self.finish(url, store)
    }

    static func insertStaged(_ url: URL, feed: LibraryFeed, id: Int64 = 650_001) throws {
        var staged = feed.episodes[0]
        staged.id = id; staged.details.identifier = "staged"; staged.userState.playState = .new
        try DerivedDataOracle.write(url, [("BEGIN", []), ("INSERT INTO ntp_hidden_episodes(episode_id, feed_id) VALUES (?, ?)", [.integer(id), .integer(feed.id)]),
                                          ("INSERT INTO episodes(id, feed_id, pubdate, record) VALUES (?, ?, 0, ?)", [.integer(id), .integer(feed.id), .blob(try DerivedDataOracle.record(staged))]),
                                          ("COMMIT", [])])
    }

    // MARK: - Visibility, media, history and guards

    @Test func hiddenMarkerAfterItsRowWithoutTheMarkerTrigger() async throws {
        let (url, store, feed) = try await Self.library()
        try Self.drop(url, "derived_hidden_insert")
        try DerivedDataOracle.write(url, "INSERT INTO ntp_hidden_episodes(episode_id, feed_id) VALUES (?, ?)", [.integer(feed.episodes[0].id), .integer(feed.id)])
        #expect(Self.detected("H1 marker trigger dropped", url))
        await Self.finish(url, store)
    }

    @Test func hiddenMarkerBeforeItsRowIgnoredByTheInsert() async throws {
        let (url, store, feed) = try await Self.library()
        try Self.mutate(url, "derived_keys_insert", [(LibrarySchema21.hiddenSQL("NEW.id"), "0")])
        try Self.insertStaged(url, feed: feed)
        #expect(Self.detected("H2 insert ignores markers", url))
        await Self.finish(url, store)
    }

    @Test func hasMediaNotCoalesced() async throws {
        let (url, store, feed) = try await Self.library()
        for name in ["derived_keys_insert", "derived_keys_update"] {
            try Self.mutate(url, name, [("coalesce(json_type(r, '$.details.media') = 'object', 0)", "json_type(r, '$.details.media') = 'object'")])
        }
        let medialess = try #require(feed.episodes.first { $0.details.media == nil })
        try await store.updateEpisode(id: medialess.id) { $0.userState.isDownloaded = true; $0.details.title = "Changed" }
        try DerivedDataOracle.write(url, "DELETE FROM episodes WHERE id = ?", [.integer(medialess.id)])
        try DerivedDataOracle.write(url, "INSERT INTO episodes(id, feed_id, pubdate, record) VALUES (?, ?, 0, ?)",
                                    [.integer(medialess.id), .integer(feed.id), .blob(try DerivedDataOracle.record(medialess))])
        #expect(Self.detected("has_media NULL", url))
        await Self.finish(url, store)
    }

    @Test func historyPresenceLost() async throws {
        let (url, store, feed) = try await Self.library()
        for name in ["derived_keys_insert", "derived_keys_update"] {
            try Self.mutate(url, name, [("json_extract(r, '$.userState.lastPlayedHistoryMilliseconds')", "coalesce(json_extract(r, '$.userState.lastPlayedHistoryMilliseconds'), 0)")])
        }
        try await store.updateEpisode(id: feed.episodes[0].id) { $0.userState.positionMilliseconds = 1 }
        #expect(Self.detected("history presence coalesced to 0", url))
        await Self.finish(url, store)
    }

    /// One statement setting state, favorite, download and history (the earlier group (b)): a real listening
    /// checkpoint then maintains the state and download indexes too, over the honest budget.
    @Test func stateAndHistoryInOneGroupBreaksTheCheckpointBudget() async throws {
        let (url, store, feed) = try await Self.library()
        let state = LibrarySchema21.updateGroup(["state", "favorite", "downloaded"]), history = LibrarySchema21.updateGroup(["history_ms"])
        try Self.mutate(url, "derived_keys_update", [(state, ""), (history, LibrarySchema21.updateGroup(["state", "favorite", "downloaded", "history_ms"]))])
        let id = try #require(feed.episodes.first { $0.details.media != nil }?.id)
        let session = try await store.beginPlayback(episodeID: id)
        _ = try await store.recordPlayback(sessionID: session.id, sample: .init(positionMilliseconds: 1_000, durationMilliseconds: 90_000, status: .playing), now: EpisodeListKeysTests.now)
        try await DerivedWriteBudgetTests.install(store)
        _ = try await store.recordPlayback(sessionID: session.id, sample: .init(positionMilliseconds: 6_000, durationMilliseconds: 90_000, status: .playing),
                                           now: EpisodeListKeysTests.now.addingTimeInterval(5))
        let log = try await DerivedWriteBudgetTests.take(store)
        #expect(log.indexOperations > 2, "\(log)")
        print("MUTATION merged state and history group: checkpoint index operations \(log.indexOperations) > 2")
        await Self.finish(url, store)
    }

    /// A column group without its guard (written whether or not one of its values changed): a favorite then rewrites the
    /// lookups too, maintaining their indexes.
    @Test func aGroupWithoutItsGuardWritesOnEveryChange() async throws {
        let (url, store, feed) = try await Self.library()
        let lookup = LibrarySchema21.updateGroup(["media_url", "guid", "local_file_name"])
        let guarded = try #require(lookup.range(of: " AND (episode_list_keys.media_url"))
        try Self.mutate(url, "derived_keys_update", [(lookup, String(lookup[..<guarded.lowerBound]) + ";")])
        try await DerivedWriteBudgetTests.install(store)
        try await store.setFavorite(episodeID: feed.episodes[0].id, favorite: true)
        let log = try await DerivedWriteBudgetTests.take(store)
        #expect(log.keyUpdates.contains("lookup") && log.indexOperations > 4, "\(log)")
        print("MUTATION lookup guard removed: a favorite wrote \(log.keyUpdates) with \(log.indexOperations) index operations")
        await Self.finish(url, store)
    }

    @Test func detailsGenerationOnEveryWrite() async throws {
        let (url, store, feed) = try await Self.library()
        let sql = Self.trigger("derived_details_update")
        let start = try #require(sql.range(of: " WHEN ")), end = try #require(sql.range(of: " BEGIN "))
        try Self.mutate(url, "derived_details_update", [(String(sql[start.lowerBound..<end.lowerBound]), " WHEN 1")])
        let before = try RawLibrary.rows(url, "SELECT details_generation FROM feed_changes WHERE feed_id = \(feed.id)")
        try await store.setFavorite(episodeID: feed.episodes[0].id, favorite: true)
        let after = try RawLibrary.rows(url, "SELECT details_generation FROM feed_changes WHERE feed_id = \(feed.id)")
        #expect(before != after)
        print("MUTATION details guard removed: a favorite moved details_generation \(before) → \(after)")
        await Self.finish(url, store)
    }

    /// A derived trigger that writes canonical data (notes taken out of records) during the fill: the byte-preservation
    /// oracle catches it.
    @Test func aTriggerWritingCanonicalDataIsCaughtByTheByteOracle() async throws {
        let directory = try EpisodeListKeysTests.directory(); defer { try? FileManager.default.removeItem(at: directory) }
        let url = try await EpisodeListKeysTests.restoredLibrary(in: directory)
        try DerivedDataOracle.downgradeTo20(url)
        let before = try DerivedDataOracle.canonicalHashes(url)
        let store = try FeedLibraryStore(url: url)
        try RawLibrary.execute(url, "CREATE TRIGGER rogue AFTER INSERT ON episode_list_keys BEGIN UPDATE episodes SET record = CAST(json_remove(CAST(record AS TEXT), '$.details.description') AS BLOB) WHERE id = NEW.id; END")
        try await store.fillDerivedData()
        let changes = DerivedDataOracle.byteChanges(before: before, after: try DerivedDataOracle.canonicalHashes(url))
        #expect(changes.contains("episodes changed"), "\(changes)")
        print("MUTATION canonical write: byte oracle: \(changes)")
        try await store.close()
    }
    /// A change to SQLite's AUTOINCREMENT high-water marks alone (canonical allocation state) is caught by the byte oracle.
    @Test func theByteOracleCatchesAnAllocationStateChange() async throws {
        let (url, store, _) = try await Self.library()
        try await store.close()
        try RawLibrary.execute(url, "INSERT INTO pending_effects(kind, record) VALUES ('x', X'00'); DELETE FROM pending_effects WHERE kind = 'x'")
        let before = try DerivedDataOracle.canonicalHashes(url)
        try RawLibrary.execute(url, "UPDATE sqlite_sequence SET seq = 9000 WHERE name = 'pending_effects'")
        let changes = DerivedDataOracle.byteChanges(before: before, after: try DerivedDataOracle.canonicalHashes(url))
        #expect(changes == ["sqlite_sequence changed"], "\(changes)")
        print("MUTATION AUTOINCREMENT high-water mark: byte oracle: \(changes)")
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }
}
