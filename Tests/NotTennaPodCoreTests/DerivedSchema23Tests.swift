import Foundation
import Testing
@testable import NotTennaPodCore

/// Schema 23 through its lifecycle: a failure part-way through the 22 → 23 step leaves schema 22 whole and the next open
/// completes it; a schema-20 library (through 21 → 23), a complete schema-22 one and one whose fill had not finished
/// each keep exact keys through a restart mid-fill and a rolled-back write, and on their old and new rows a feed's
/// deletion (its refresh memo going with it) and automatic download work as on a complete library; a database import
/// at schema 23 keys every row through a reopen, and a failed one leaves nothing.
@Suite(.serialized) struct DerivedSchema23Tests {
    enum Fixture: String, CaseIterable, Sendable { case schema20, complete22, partial22 }

    /// The derived objects of schema 23, by type and name.
    static let objects = ["index episode_list_keys_downloaded", "index episode_list_keys_file_name", "index episode_list_keys_guid", "index episode_list_keys_history_any",
                          "index episode_list_keys_media_url", "index episode_list_keys_new", "table derived_fill", "table episode_list_keys",
                          "trigger derived_details_delete", "trigger derived_details_insert", "trigger derived_details_update", "trigger derived_feed_delete",
                          "trigger derived_hidden_delete", "trigger derived_hidden_insert", "trigger derived_hidden_update", "trigger derived_keys_delete",
                          "trigger derived_keys_insert", "trigger derived_keys_update"]

    static func derivedObjects(_ url: URL) throws -> [String] {
        try RawLibrary.rows(url, "SELECT type, name FROM sqlite_master WHERE name LIKE 'episode_list_keys%' OR name LIKE 'derived_%' OR name = 'feed_list_counts' ORDER BY type, name")
            .map { "\($0[0] ?? "") \($0[1] ?? "")" }
    }

    /// Every object of the schema, its definition included.
    static func schema(_ url: URL) throws -> [[String?]] {
        try RawLibrary.rows(url, "SELECT type, name, tbl_name, sql FROM sqlite_master ORDER BY type, name")
    }

    /// A schema-22 library failing part-way through the 22 → 23 step (its counts table cannot be dropped: another
    /// table's foreign key holds a row of it): the open fails, and the library is exactly as it was, at schema 22 with
    /// every object; once nothing holds it, the next open completes the step.
    @Test func aFailurePartWayThroughTheStepLeavesSchema22WholeAndTheNextOpenCompletesIt() async throws {
        let directory = try EpisodeListKeysTests.directory(); defer { try? FileManager.default.removeItem(at: directory) }
        let url = try await EpisodeListKeysTests.restoredLibrary(in: directory, episodes: 600, feeds: 12)
        try DerivedDataOracle.makeSchema22(url)
        try RawLibrary.execute(url, "CREATE TABLE probe_holds_counts (feed_id INTEGER REFERENCES feed_list_counts(feed_id)); INSERT INTO probe_holds_counts SELECT feed_id FROM feed_list_counts LIMIT 1")
        let schema = try Self.schema(url), hashes = try CanonicalBytes.hashes(url)
        let keys = try RawLibrary.rows(url, "SELECT * FROM episode_list_keys ORDER BY id"), counts = try RawLibrary.rows(url, "SELECT * FROM feed_list_counts ORDER BY feed_id")
        #expect(throws: (any Error).self) { try FeedLibraryStore(url: url) }
        #expect(try RawLibrary.rows(url, "PRAGMA user_version") == [["22"]])
        #expect(try Self.schema(url) == schema, "every object of schema 22, as it was")
        #expect(CanonicalBytes.changed(hashes, try CanonicalBytes.hashes(url)).isEmpty)
        #expect(try RawLibrary.rows(url, "SELECT * FROM episode_list_keys ORDER BY id") == keys && RawLibrary.rows(url, "SELECT * FROM feed_list_counts ORDER BY feed_id") == counts)
        try RawLibrary.execute(url, "DROP TABLE probe_holds_counts")
        let store = try FeedLibraryStore(url: url)
        #expect(store.derivedReady)
        try await store.close()
        #expect(try RawLibrary.rows(url, "PRAGMA user_version") == [["25"]])
        #expect(try Self.derivedObjects(url) == Self.objects)
        try EpisodeListKeysTests.expectExact(url, "migrated")
    }

    /// Each fixture migrated to 23: through a restart mid-fill (when it is filling), a rolled-back write, a new podcast
    /// (its key rows write no retired value), automatic download (the narrowed rows decoded, old and new) and a feed's
    /// deletion (its memo goes, no trigger fails), its keys stay exact and every canonical byte the writes did not change
    /// stays; the same again once the fill completes.
    @Test(arguments: Fixture.allCases)
    func everyStartingSchemaWorksAt23(_ fixture: Fixture) async throws {
        let directory = try EpisodeListKeysTests.directory(); defer { try? FileManager.default.removeItem(at: directory) }
        let url = try await EpisodeListKeysTests.restoredLibrary(in: directory, episodes: 600, feeds: 12)
        // Podcasts downloading automatically, NEW and downloaded episodes everywhere, a refresh memo to go with its feed.
        var store = try FeedLibraryStore(url: url)
        let feeds = try await store.feedHeaders()
        for feed in feeds.prefix(6) { try await store.updatePreferences(feedID: feed.id) { $0.autoDownload = .enabled } }
        try await store.close()
        try RawLibrary.execute(url, "UPDATE episodes SET record = CAST(json_set(CAST(record AS TEXT), '$.userState.playState', -1) AS BLOB) WHERE id % 4 = 0; "
            + "UPDATE episodes SET record = CAST(json_set(CAST(record AS TEXT), '$.userState.isDownloaded', json('true'), '$.userState.localFileURL', '/m/' || id || '.mp3', '$.userState.playState', 1) AS BLOB) WHERE id % 9 = 0")
        let deleted = try #require(feeds.first { $0.subscriptionState == .subscribed })
        switch fixture {
        case .schema20: try DerivedDataOracle.downgradeTo20(url)
        case .complete22: try DerivedDataOracle.makeSchema22(url)
        case .partial22: try DerivedDataOracle.makeSchema22(url, unfilledAfter: 300)
        }
        store = try FeedLibraryStore(url: url)
        #expect(try RawLibrary.rows(url, "PRAGMA user_version") == [["25"]])
        #expect(try Self.derivedObjects(url) == Self.objects, "\(fixture)")
        try DerivedDataOracle.write(url, "INSERT OR REPLACE INTO feed_refresh_memo(feed_id, details_generation) VALUES (?, 1)", [.integer(deleted.id)])
        #expect(store.derivedReady == (fixture == .complete22), "\(fixture)")
        try EpisodeListKeysTests.expectExact(url, "\(fixture) migrated")
        if !store.derivedReady {
            // A restart mid-fill.
            #expect(try await store.fillDerivedBatch(100) == false)
            try await store.close()
            store = try FeedLibraryStore(url: url)
            #expect(!store.derivedReady)
            try EpisodeListKeysTests.expectExact(url, "\(fixture) restarted mid-fill")
        }
        // A write rolled back leaves every byte and key.
        let before = try CanonicalBytes.hashes(url), keys = try RawLibrary.rows(url, "SELECT * FROM episode_list_keys ORDER BY id")
        try DerivedDataOracle.write(url, [("BEGIN", []), ("UPDATE episodes SET record = CAST(json_set(CAST(record AS TEXT), '$.userState.isFavorite', json('true')) AS BLOB) WHERE id % 5 = 1", []),
                                          ("DELETE FROM episodes WHERE id = 7", []), ("INSERT INTO pinned_feed_removals(feed_id) VALUES (?)", [.integer(deleted.id)]), ("ROLLBACK", [])])
        #expect(try CanonicalBytes.changed(before, CanonicalBytes.hashes(url)).isEmpty && RawLibrary.rows(url, "SELECT * FROM episode_list_keys ORDER BY id") == keys, "\(fixture) rollback")
        try await Self.expectSelection(store, "\(fixture) old rows")
        // A new podcast: keyed by its writes, with no retired value.
        let added = try await store.insert(EpisodeListKeysTests.fetched("https://example.test/schema23.xml", title: "New", count: 20), options: .init(now: EpisodeListKeysTests.now))
        for episode in added.episodes { try await store.updateEpisode(id: episode.id) { $0.userState.playState = .new } }
        try EpisodeListKeysTests.expectExact(url, "\(fixture) new podcast")
        let retired = LibrarySchema21.retiredColumns.sorted().map { "\($0) IS NOT NULL" }.joined(separator: " OR ")
        #expect(try RawLibrary.rows(url, "SELECT count(*) FROM episode_list_keys WHERE feed_id = \(added.id) AND (\(retired))") == [["0"]], "\(fixture)")
        try await Self.expectSelection(store, "\(fixture) new rows")
        // A feed's deletion: its memo goes with it, its keys with its episodes.
        try await store.requestFeedDeletion(feedID: deleted.id)
        #expect(try RawLibrary.rows(url, "SELECT count(*) FROM feed_refresh_memo WHERE feed_id = \(deleted.id)") == [["0"]], "\(fixture)")
        #expect(try DerivedDataOracle.storedKeys(url).values.allSatisfy { $0.feedID != deleted.id }, "\(fixture)")
        try EpisodeListKeysTests.expectExact(url, "\(fixture) feed deleted")
        try await store.fillDerivedData()
        try EpisodeListKeysTests.expectExact(url, "\(fixture) filled")
        try await Self.expectSelection(store, "\(fixture) filled")
        try await store.close()
    }

    /// Automatic download's selection from the keys equals the frozen whole-library one, under each preference that
    /// changes it.
    static func expectSelection(_ store: FeedLibraryStore, _ label: String, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let snapshot = try await store.snapshot()
        let library = try await store.automaticDownloadLibrary().library
        var selected = 0
        for global in [false, true] {
            for queue in [false, true] {
                var preferences = AutomaticDownloadPreferences(); preferences.global = global; preferences.queue = queue
                let expected = AutomaticDownloadReference.candidates(feeds: snapshot.feeds, queue: snapshot.queue, preferences: preferences, releases: nil).map(\.id)
                let keyed = AutomaticDownloadPolicy.candidates(library, preferences: preferences, releases: nil).map(\.id)
                #expect(keyed == expected, "\(label): global \(global), queue \(queue)", sourceLocation: sourceLocation)
                selected += expected.count
            }
        }
        #expect(selected > 0, "\(label): something to select", sourceLocation: sourceLocation)
        for policy in [-1, 0, 24] {
            let expected = AutomaticDownloadReference.cleanupCandidates(feeds: snapshot.feeds, queuedIDs: Set(snapshot.queue.map(\.id)), policy: policy, now: EpisodeListKeysTests.now).map(\.id)
            let keyed = AutomaticDownloadPolicy.cleanupCandidates(library, queuedIDs: Set(library.queue), policy: policy, now: EpisodeListKeysTests.now).map(\.id)
            #expect(keyed == expected, "\(label): cleanup \(policy)", sourceLocation: sourceLocation)
        }
    }

    /// A database import at schema 23 keys every row in its own transaction (keys suspended, then rebuilt), with every
    /// trigger back and nothing of schema 21's counts; the same after a reopen. A failed one rolls everything back: the
    /// new library's every canonical row, its triggers and its readiness, and it works after a reopen.
    @Test func aDatabaseImportAt23KeysEveryRowThroughAReopenAndAFailedOneLeavesNothing() async throws {
        let directory = try EpisodeListKeysTests.directory(); defer { try? FileManager.default.removeItem(at: directory) }
        let url = try await EpisodeListKeysTests.restoredLibrary(in: directory, episodes: 600, feeds: 12)
        #expect(try Self.derivedObjects(url) == Self.objects)
        try EpisodeListKeysTests.expectExact(url, "imported")
        var store = try FeedLibraryStore(url: url)
        #expect(try store.derivedReady && Self.derivedObjects(url) == Self.objects)
        try EpisodeListKeysTests.expectExact(url, "reopened")
        try await store.close()
        // An import whose second podcast cannot be written (an episode without a date): nothing of it stays.
        let failing = directory.appendingPathComponent("failing.sqlite")
        store = try FeedLibraryStore(url: failing)
        let before = try CanonicalPreservationTests.Snapshot.take(failing), schema = try Self.schema(failing)
        let first = LibraryFeed(id: 1, source: "https://example.test/one.xml", metadata: ParsedFeed(format: .rss, title: "One"),
                                episodes: [LibraryEpisode(id: 1, details: ParsedEpisode(identifier: "a", publicationDate: EpisodeListKeysTests.now))])
        let second = LibraryFeed(id: 2, source: "https://example.test/two.xml", metadata: ParsedFeed(format: .rss, title: "Two"),
                                 episodes: [LibraryEpisode(id: 2, details: ParsedEpisode(identifier: "b"))])
        let library = AndroidDatabaseRestore.Library(feeds: [first, second], queue: [], credentials: [:], feedSpeeds: [:], feedSilence: [:],
                                                     downloadLog: [], sourceVersion: 3_110_000)
        await #expect(throws: (any Error).self) { try await store.installRestoredLibrary(library, carrying: try await store.restoreCarryOver()) }
        #expect(try CanonicalPreservationTests.Snapshot.take(failing) == before)
        #expect(try Self.schema(failing) == schema, "every trigger back")
        #expect(try RawLibrary.rows(failing, "SELECT count(*) FROM episode_list_keys") == [["0"]] && RawLibrary.rows(failing, "SELECT count(*) FROM derived_fill") == [["0"]] && store.derivedReady)
        try await store.close()
        store = try FeedLibraryStore(url: failing)
        #expect(store.derivedReady)
        _ = try await store.insert(EpisodeListKeysTests.fetched("https://example.test/after.xml", count: 3), options: .init(now: EpisodeListKeysTests.now))
        try EpisodeListKeysTests.expectExact(failing, "after a failed import and a reopen")
        try await store.close()
    }
}
