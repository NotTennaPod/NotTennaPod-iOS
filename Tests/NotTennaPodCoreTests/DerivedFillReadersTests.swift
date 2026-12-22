import Foundation
import Synchronization
import Testing
@testable import NotTennaPodCore

/// The routine readers of derived keys while the keys are not complete: automatic download, Remove all from Inbox, Clear
/// history, the removed episodes' file cleanup, gpodder action matching, the release notification count and a server
/// download's deletion. Each cell is a library kind and a state the published app's libraries pass through after the
/// update (a schema-20 library at fill cursors 0, middle and last; relaunched mid-fill; while a fill step keeps failing;
/// converted by Keep mid-fill; empty with a release ledger). Every reader runs on that library and, after the same writes
/// (updates, deletions, ID and parent changes ahead of and behind the cursor, visibility changes, a rolled-back write), on
/// a copy whose fill is complete, at the same path. The visible result and every canonical table, after the reader and
/// again after a restart, must be the same; the bulk clears' and the release count's results must also equal what the
/// decoded records give.
@Suite(.serialized) struct DerivedFillReadersTests {
    enum Kind: String, Sendable { case standalone, server }
    enum State: String, Sendable { case cursorStart, cursorMiddle, cursorLast, relaunchedMidFill, failingFill, keepConverted, emptyWithLedger }
    enum Reader: String, CaseIterable, Sendable {
        case automaticDownload, removeAllFromInbox, clearHistory, removedFileCleanup, gpodderActions, releaseCount, serverDownloadDeletion
    }

    struct Cell: Sendable, CustomTestStringConvertible {
        var kind: Kind
        var state: State
        var testDescription: String { "\(kind.rawValue) \(state.rawValue)" }

        /// The readers a library of this kind in this state has: gpodder is a standalone library's sync, the release
        /// ledger and the server deletion a server library's; Keep leaves a standalone library.
        var readers: [Reader] {
            if state == .keepConverted { return [.automaticDownload, .removeAllFromInbox, .clearHistory, .removedFileCleanup] }
            switch kind {
            case .standalone: return [.automaticDownload, .removeAllFromInbox, .clearHistory, .removedFileCleanup, .gpodderActions]
            case .server: return [.automaticDownload, .removeAllFromInbox, .clearHistory, .removedFileCleanup, .releaseCount, .serverDownloadDeletion]
            }
        }
    }

    /// Every state, over both kinds: what a reader gives for a kind does not depend on where the cursor stands in the other's.
    static let cells: [Cell] = [Cell(kind: .standalone, state: .cursorMiddle), Cell(kind: .standalone, state: .failingFill), Cell(kind: .standalone, state: .cursorLast),
                                Cell(kind: .server, state: .cursorStart), Cell(kind: .server, state: .relaunchedMidFill),
                                Cell(kind: .server, state: .keepConverted), Cell(kind: .server, state: .emptyWithLedger)]

    static let now = EpisodeListKeysTests.now
    /// Stored paths outside any library folder, so a library opened at another path keeps them as written.
    static let media = "/ntp-fill-readers/media"

    @Test(arguments: cells)
    func everyReaderGivesWhatTheCompletedLibraryGives(_ cell: Cell) async throws {
        let directory = try EpisodeListKeysTests.directory(); defer { try? FileManager.default.removeItem(at: directory) }
        let prepared = try await Self.prepare(cell, in: directory)
        for reader in cell.readers {
            let partial = try await Self.run(reader, cell: cell, from: prepared.partial, complete: false, split: nil, in: directory)
            #expect(partial.partialAtRead, "\(cell.testDescription) \(reader): the keys were not complete when it read")
            let complete = try await Self.run(reader, cell: cell, from: prepared.complete, complete: true, split: partial.split, in: directory)
            #expect(partial.result == complete.result, "\(cell.testDescription) \(reader): result \(partial.result) vs \(complete.result)")
            #expect(partial.independent.isEmpty && complete.independent.isEmpty,
                    "\(cell.testDescription) \(reader): \(partial.independent) / \(complete.independent)")
            #expect(Self.firstDifference(partial.afterRead, complete.afterRead) == nil,
                    "\(cell.testDescription) \(reader) after the read: \(Self.firstDifference(partial.afterRead, complete.afterRead) ?? "")")
            #expect(Self.firstDifference(partial.afterRestart, complete.afterRestart) == nil,
                    "\(cell.testDescription) \(reader) after a restart: \(Self.firstDifference(partial.afterRestart, complete.afterRestart) ?? "")")
            #expect(partial.afterFill == partial.afterRestart, "\(cell.testDescription) \(reader): the fill changed a canonical table")
            #expect(partial.derivedExact.isEmpty, "\(cell.testDescription) \(reader): \(partial.derivedExact)")
        }
    }

    // MARK: - The libraries

    /// A library before the update, its fill complete, closed; built once per kind.
    actor Bases {
        static let shared = Bases()
        private var built: [Kind: URL] = [:]
        private let root: URL = {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("FillReaders-\(UUID())", isDirectory: true)
            try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            return url
        }()

        func library(_ kind: Kind) async throws -> URL {
            if let url = built[kind] { return url }
            let folder = root.appendingPathComponent(kind.rawValue, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let url = switch kind {
            case .standalone: try await DerivedFillReadersTests.standaloneBase(in: folder)
            case .server: try await DerivedFillReadersTests.serverBase(in: folder)
            }
            built[kind] = url
            return url
        }
    }

    /// A restored Android library with NEW episodes (an archived podcast's too), history entries (zero and negative
    /// ones), downloads, a local folder podcast, podcasts downloading automatically, a gpodder account, duplicate GUIDs
    /// across podcasts, and a pending cleanup of removed episodes' files.
    static func standaloneBase(in folder: URL) async throws -> URL {
        let url = try await EpisodeListKeysTests.restoredLibrary(in: folder, episodes: 160, feeds: 12)
        let store = try FeedLibraryStore(url: url)
        let feeds = try await store.feedHeaders()
        for (index, feed) in feeds.enumerated() where index % 3 == 0 {
            try await store.updatePreferences(feedID: feed.id) { $0.autoDownload = .enabled }
        }
        try await store.selectSynchronizationAccount(UUID(uuidString: "00000000-0000-4000-8000-00000000f111"))
        try await store.close()
        try enrich(url)
        // A local folder podcast: its episodes own their files whether downloaded or not.
        let local = try #require(feeds.last?.id)
        try RawLibrary.execute(url, "UPDATE feeds SET record = CAST(json_set(CAST(record AS TEXT), '$.source', '\(LibraryFeed.localSourcePrefix)folder') AS BLOB) WHERE id = \(local)")
        // Two podcasts share GUIDs and media addresses: the lowest ID matches.
        let ids = try episodeIDs(url)
        for (low, high) in [(ids[3], ids[ids.count - 4]), (ids[ids.count / 2 + 1], ids[ids.count - 2])] {
            try RawLibrary.execute(url, "UPDATE episodes SET record = CAST(json_set(CAST(record AS TEXT), '$.details.identifier', 'shared-\(low)', '$.details.media.url', 'https://media.example.test/shared-\(low).mp3') AS BLOB) WHERE id IN (\(low), \(high))")
        }
        try pendingCleanup(url, local: local)
        return url
    }

    /// A server library of four registered podcasts with the same kinds of state, release ledger entries (pending and
    /// unnotified) in podcasts that notify, and a pending cleanup of removed episodes' files.
    static func serverBase(in folder: URL) async throws -> URL {
        let fixture = try await ServerLibraryFixture()
        var feeds: [LibraryFeed] = []
        for index in 0..<4 {
            let fetched = ServerLibraryFixture.fetched("https://example.test/fill-\(index).xml", title: "Fill \(index)", count: 60,
                                                       guidPrefix: "fill-\(index)-", medialess: [7, 30])
            feeds.append(try await fixture.subscribeRegistered(fetched).feed)
        }
        for (index, feed) in feeds.enumerated() {
            try await fixture.store.updatePreferences(feedID: feed.id) {
                $0.autoDownload = index == 1 ? .disabled : .enabled; $0.keepUpdated = true; $0.showEpisodeNotification = index != 3
            }
        }
        try await fixture.store.close()
        let url = folder.appendingPathComponent("library.sqlite")
        for suffix in ["", "-wal", "-shm"] where FileManager.default.fileExists(atPath: fixture.url.path + suffix) {
            try FileManager.default.copyItem(atPath: fixture.url.path + suffix, toPath: url.path + suffix)
        }
        try? FileManager.default.removeItem(at: fixture.directory)
        try enrich(url)
        // Releases: every third episode pending; every eleventh unnotified, fewer than the NEW episodes, so a
        // notification counts the podcast's NEW episodes.
        let rows = try RawLibrary.rows(url, "SELECT id FROM episodes ORDER BY id").compactMap { $0[0].flatMap { Int64($0) } }
        var values: [String] = []
        for id in rows where id % 3 == 0 || id % 11 == 0 {
            values.append("('g-fill', 'local-episode:\(id)', NULL, '\(id % 3 == 0 ? "pending" : "done")', \(id % 11 == 0 ? 0 : 1), X'7B7D')")
        }
        try RawLibrary.execute(url, "INSERT INTO ntp_ledger(generation_id, occurrence, entry_id, state, notified, record) VALUES " + values.joined(separator: ", "))
        try pendingCleanup(url, local: nil)
        return url
    }

    /// Spread over the whole ID range: NEW, history (dates, zero, negative), downloads with files; all raw edits (the
    /// library's own triggers keep its derived keys).
    static func enrich(_ url: URL) throws {
        let state = "CAST(record AS TEXT)"
        try RawLibrary.execute(url, """
            UPDATE episodes SET record = CAST(json_set(\(state), '$.userState.playState', -1) AS BLOB) WHERE id % 5 = 0;
            UPDATE episodes SET record = CAST(json_set(\(state), '$.userState.lastPlayedHistoryMilliseconds', CASE id % 7 WHEN 0 THEN 1700000000000 + id WHEN 3 THEN 0 ELSE -7 END) AS BLOB) WHERE id % 7 IN (0, 3, 5);
            UPDATE episodes SET record = CAST(json_set(\(state), '$.userState.isDownloaded', json('true'), '$.userState.localFileURL', '\(media)/' || id || '.mp3', '$.userState.playState', CASE WHEN id % 2 = 0 THEN 1 ELSE json_extract(\(state), '$.userState.playState') END) AS BLOB) WHERE id % 9 = 0;
            """)
    }

    static func episodeIDs(_ url: URL, _ condition: String = "1") throws -> [Int64] {
        try RawLibrary.rows(url, "SELECT id FROM episodes WHERE \(condition) ORDER BY id").compactMap { $0[0].flatMap { Int64($0) } }
    }

    /// The files of `cleanup`, in order: each named by a removed episode; only the first and the last owned by nobody
    /// else. Survivors behind and ahead of any cursor own the others (one by another spelling of its path, one as a
    /// local folder's episode that is not downloaded, one only while staged hidden in a server library).
    static let cleanupFiles = ["only-removed", "shared-early", "shared-late", "spelled", "local", "not-downloaded", "staged", "transcript"].map { "\(media)/cleanup-\($0).mp3" }

    /// Three removed episodes of a podcast that is not a local folder (deleted, as a refresh's removal leaves them) and
    /// their pending cleanup.
    static func pendingCleanup(_ url: URL, local: Int64?) throws {
        let ids = try episodeIDs(url, "id % 5 <> 0 AND id % 9 <> 0 AND id NOT IN (SELECT episode_id FROM queue)" + (local.map { " AND feed_id <> \($0)" } ?? ""))
        let removed = [ids[1], ids[2], ids[ids.count / 2]]
        let early = ids[4], late = ids[ids.count - 6], spelled = ids[ids.count - 8], notDownloaded = ids[ids.count - 10], staged = ids[ids.count - 12]
        let transcript = ids[ids.count / 2 + 3]
        func own(_ id: Int64, _ path: String, downloaded: Bool = true) throws {
            try RawLibrary.execute(url, "UPDATE episodes SET record = CAST(json_set(CAST(record AS TEXT), '$.userState.isDownloaded', json('\(downloaded)'), '$.userState.localFileURL', '\(path)') AS BLOB) WHERE id = \(id)")
        }
        try own(early, cleanupFiles[1]); try own(late, cleanupFiles[2])
        try own(spelled, cleanupFiles[3].replacingOccurrences(of: "/media/", with: "/media//"))
        if let local, let localEpisode = try episodeIDs(url, "feed_id = \(local) AND id % 5 <> 0 AND id % 9 <> 0").dropFirst(2).first {
            try own(localEpisode, cleanupFiles[4], downloaded: false)
        }
        try own(notDownloaded, cleanupFiles[5], downloaded: false)
        try own(staged, cleanupFiles[6])
        try own(transcript, cleanupFiles[7] + ".transcript")
        let records = try RawLibrary.rows(url, "SELECT record FROM episodes WHERE id IN (\(removed.map(String.init).joined(separator: ", "))) ORDER BY id")
        let episodes = try records.map { try JSONDecoder().decode(LibraryEpisode.self, from: Data(try #require($0[0]).utf8)) }
        let feed = try #require(try RawLibrary.rows(url, "SELECT feed_id FROM episodes WHERE id = \(removed[0])").first?.first ?? nil)
        let source = try #require(try RawLibrary.rows(url, "SELECT json_extract(CAST(record AS TEXT), '$.source') FROM feeds WHERE id = \(feed)").first?.first ?? nil)
        var effect = FeedLibraryEffect(feedID: Int64(feed)!, date: now, kind: .removeEpisodes(episodes))
        effect.removedEpisodeCleanup = FeedDeletion(feedID: Int64(feed)!, episodeIDs: Set(removed), downloadJobIDs: [],
                                                    files: cleanupFiles.map(URL.init(fileURLWithPath:)), source: source, synchronize: false,
                                                    downloadedEpisodes: episodes, synchronizationAccount: .init(id: nil))
        let record = String(decoding: try JSONEncoder().encode(effect), as: UTF8.self).replacingOccurrences(of: "'", with: "''")
        try RawLibrary.execute(url, "DELETE FROM episodes WHERE id IN (\(removed.map(String.init).joined(separator: ", "))); INSERT INTO pending_effects(kind, record) VALUES ('removeEpisodes', CAST('\(record)' AS BLOB))")
        stagedOwner.withLock { $0[url.deletingLastPathComponent().lastPathComponent] = staged }
    }

    /// The episode that owns the "staged" cleanup file, by base folder: hidden in a server library before each read.
    static let stagedOwner = Mutex<[String: Int64]>([:])

    struct Prepared { var partial: URL; var complete: URL }

    /// The cell's two starting libraries, closed: the base taken back to schema 20 (emptied first, for an empty library
    /// with a ledger), and the same library completed (opened, filled, and for Keep converted). The partial one is
    /// prepared up to what happens before the reader's own opening (a relaunch mid-fill, Keep's conversion mid-fill).
    static func prepare(_ cell: Cell, in directory: URL) async throws -> Prepared {
        let base = try await Bases.shared.library(cell.kind)
        let downgraded = directory.appendingPathComponent("downgraded/library.sqlite")
        try copyLibrary(base, to: downgraded)
        if cell.state == .emptyWithLedger { try RawLibrary.execute(downgraded, "DELETE FROM episodes") }
        try DerivedDataOracle.downgradeTo20(downgraded, server: cell.kind == .server)
        let complete = directory.appendingPathComponent("complete/library.sqlite"), partial = directory.appendingPathComponent("partial/library.sqlite")
        try copyLibrary(downgraded, to: complete)
        try copyLibrary(downgraded, to: partial)
        var store = try FeedLibraryStore(url: complete)
        try await store.fillDerivedData()
        try await store.close()
        switch cell.state {
        case .relaunchedMidFill, .keepConverted:
            store = try FeedLibraryStore(url: partial)
            try await fillMiddle(store, cell)
            try await store.close()
        default: break
        }
        if cell.state == .keepConverted {
            for url in [partial, complete] {
                let database = try LibrarySQLite(url: url)
                try database.transaction { try LibraryKeep.convert(database, operation: "fill-readers") }
                try database.close()
            }
        }
        return Prepared(partial: partial, complete: complete)
    }

    static func batch(_ cell: Cell) -> Int { cell.kind == .standalone ? 50 : 60 }

    static func fillMiddle(_ store: FeedLibraryStore, _ cell: Cell) async throws {
        for _ in 0..<2 { #expect(try await store.fillDerivedBatch(batch(cell)) == false) }
    }

    static func copyLibrary(_ source: URL, to destination: URL) throws {
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        for suffix in ["", "-wal", "-shm"] {
            try? FileManager.default.removeItem(atPath: destination.path + suffix)
            if FileManager.default.fileExists(atPath: source.path + suffix) {
                try FileManager.default.copyItem(atPath: source.path + suffix, toPath: destination.path + suffix)
            }
        }
    }

    // MARK: - One reader's run

    struct Outcome {
        var partialAtRead: Bool
        var split: Int64
        var result: String
        /// What the result differs in from the decoded records (empty when it agrees).
        var independent: [String]
        var afterRead: [String]
        var afterRestart: [String]
        var afterFill: [String]
        var derivedExact: [String]
    }

    /// Opens the library at the cell's working path, brings it to its state (fill steps in this opening, a failing fill),
    /// makes the interleaved writes around `split` (the partial library's cursor; the completed one takes the partial
    /// one's), runs the reader, and reads the canonical tables after it, after a restart and (partial) after the fill
    /// completes.
    static func run(_ reader: Reader, cell: Cell, from source: URL, complete: Bool, split: Int64?, in directory: URL) async throws -> Outcome {
        let url = directory.appendingPathComponent("working/library.sqlite")
        try copyLibrary(source, to: url)
        var store = try FeedLibraryStore(url: url)
        var failingFill: Task<Void, any Error>?
        if !complete {
            switch cell.state {
            case .cursorMiddle: try await fillMiddle(store, cell)
            case .cursorLast:
                while try episodeIDs(url, "id NOT IN (SELECT id FROM episode_list_keys)").count > 0 { _ = try await store.fillDerivedBatch(batch(cell)) }
            case .failingFill:
                // One step succeeds, then every step fails (a step that cannot commit), retried meanwhile.
                #expect(try await store.fillDerivedBatch(batch(cell)) == false)
                try await store.withDatabaseForTesting { database in
                    try database.execute("CREATE TEMP TRIGGER fail_fill BEFORE UPDATE ON main.derived_fill BEGIN SELECT RAISE(ABORT, 'injected fill failure'); END")
                }
                final class Failures: @unchecked Sendable { let count = Mutex(0) }
                let failures = Failures()
                failingFill = Task { [store] in
                    try await store.fillDerivedData(batch: batch(cell), retryDelay: .milliseconds(1), onFailure: { _ in failures.count.withLock { $0 += 1 } })
                }
                while failures.count.withLock({ $0 }) < 2 { await Task.yield() }
            default: break
            }
        }
        let cursor = try RawLibrary.rows(url, "SELECT next_id FROM derived_fill WHERE id = 1").first?.first.flatMap { $0.flatMap { Int64($0) } }
        let at = split ?? cursor ?? Int64.max
        if cell.state == .emptyWithLedger { try reinsert(url, from: try await Bases.shared.library(cell.kind)) }
        try interleave(url, cell: cell, split: at)
        let partialAtRead = await !store.derivedReady
        var independent: [String] = []
        let result = try await read(reader, store: store, url: url, cell: cell, independent: &independent)
        failingFill?.cancel()
        _ = try? await failingFill?.value
        let afterRead = try dump(url)
        try await store.close()
        store = try FeedLibraryStore(url: url)
        let afterRestart = try dump(url)
        try await store.fillDerivedData()
        let afterFill = try dump(url)
        let derivedExact = try DerivedDataOracle.mismatches(url)
        try await store.close()
        return Outcome(partialAtRead: partialAtRead, split: at, result: result, independent: independent, afterRead: afterRead,
                       afterRestart: afterRestart, afterFill: afterFill, derivedExact: derivedExact)
    }

    /// The empty library's episodes come back after its opening (each keyed by its insert's trigger).
    static func reinsert(_ url: URL, from base: URL) throws {
        let rows = try RawLibrary.rows(base, "SELECT id, feed_id, pubdate, hex(record) FROM episodes ORDER BY id")
        var statements: [(String, [LibrarySQLValue])] = [("BEGIN", [])]
        for row in rows {
            guard let id = row[0].flatMap({ Int64($0) }), let feed = row[1].flatMap({ Int64($0) }), let date = row[2].flatMap({ Int64($0) }),
                  let hex = row[3] else { continue }
            statements.append(("INSERT INTO episodes(id, feed_id, pubdate, record) VALUES (?, ?, ?, ?)", [.integer(id), .integer(feed), .integer(date), .blob(Data(hex: hex))]))
        }
        statements.append(("COMMIT", []))
        try DerivedDataOracle.write(url, statements)
    }

    /// The same writes in both libraries, as another writer would make them, around `split`: episodes behind it (keyed by
    /// the fill) and ahead of it (keyed only by their own writes) each updated, deleted, given another ID and moved to
    /// another podcast; two new episodes; podcasts and episodes hidden (a pinned removal; in a server library staged
    /// episodes, a staging podcast and the server's pinned removal); and a write rolled back.
    static func interleave(_ url: URL, cell: Cell, split: Int64) throws {
        // Episodes no other row refers to by ID (they can take another ID), in the tables this library has.
        let tables = Set(try RawLibrary.rows(url, "SELECT name FROM sqlite_master WHERE type = 'table'").compactMap { $0[0] ?? nil })
        // The cleanup's owners stay as they are (their files are its subject).
        let free = [("queue", "episode_id"), ("download_jobs", "episode_id"), ("playback_session", "episode_id"), ("playback_selection", "episode_id"),
                    ("statistics_units", "episode_id"), ("ntp_queue_keys", "episode_id"), ("ntp_local_items", "local_id")]
            .filter { tables.contains($0.0) }.map { "id NOT IN (SELECT \($0.1) FROM \($0.0))" }.joined(separator: " AND ")
            + " AND instr(CAST(record AS TEXT), '/cleanup-') = 0"
        let all = try episodeIDs(url)
        guard let last = all.last else { return }
        let behind = try episodeIDs(url, "id <= \(split) AND \(free)"), ahead = try episodeIDs(url, "id > \(split) AND \(free)")
        func pick(_ ids: [Int64], _ fraction: Double) -> Int64? { ids.isEmpty ? nil : ids[min(ids.count - 1, Int(Double(ids.count) * fraction))] }
        let feeds = try RawLibrary.rows(url, "SELECT id FROM feeds ORDER BY id").compactMap { $0[0].flatMap { Int64($0) } }
        let record = "CAST(record AS TEXT)"
        var writes: [(String, [LibrarySQLValue])] = []
        // New episodes beyond every cursor: copies of a NEW and a downloaded one.
        for (offset, template) in [pick(all, 0.3), pick(all, 0.6)].compactMap({ $0 }).enumerated() {
            let id = last + 100 + Int64(offset)
            writes.append(("INSERT INTO episodes(id, feed_id, pubdate, record) SELECT ?, feed_id, pubdate, CAST(json_set(\(record), '$.id', ?, '$.details.identifier', 'new-' || ?, '$.details.media.url', 'https://media.example.test/new-' || ? || '.mp3', '$.userState.playState', -1, '$.userState.lastPlayedHistoryMilliseconds', 5, '$.userState.isDownloaded', json('true'), '$.userState.localFileURL', '\(media)/new-' || ? || '.mp3') AS BLOB) FROM episodes WHERE id = ?",
                           [.integer(id), .integer(id), .integer(id), .integer(id), .integer(id), .integer(template)]))
        }
        for side in [behind, ahead] {
            // Updated: made NEW with history and a download (the file of an earlier cleanup survivor's spelling).
            if let id = pick(side, 0.1) {
                writes.append(("UPDATE episodes SET record = CAST(json_set(\(record), '$.userState.playState', -1, '$.userState.lastPlayedHistoryMilliseconds', -1, '$.userState.isDownloaded', json('true'), '$.userState.localFileURL', '\(media)/updated-' || id || '.mp3') AS BLOB) WHERE id = ?", [.integer(id)]))
            }
            if let id = pick(side, 0.2) { writes.append(("DELETE FROM episodes WHERE id = ?", [.integer(id)])) }
            // Another ID: behind takes the deleted one's (behind), ahead a new one beyond the end.
            if let id = pick(side, 0.3), let target = side == behind ? pick(side, 0.2) : last + 200 {
                writes.append(("UPDATE episodes SET id = ?, record = CAST(json_set(\(record), '$.id', ?, '$.userState.playState', -1) AS BLOB) WHERE id = ?", [.integer(target), .integer(target), .integer(id)]))
            }
            // Another podcast.
            if let id = pick(side, 0.4), let feed = feeds.first {
                writes.append(("UPDATE episodes SET feed_id = ?, record = CAST(json_set(\(record), '$.userState.playState', -1) AS BLOB) WHERE id = ?", [.integer(feed), .integer(id)]))
            }
        }
        // Visibility: one podcast pinned as removed; in a server library also staged episodes on both sides (NEW, with
        // history and files), a podcast staging and the server's pinned removal of another.
        if feeds.count > 2 { writes.append(("INSERT OR IGNORE INTO pinned_feed_removals(feed_id) VALUES (?)", [.integer(feeds[feeds.count - 1])])) }
        if cell.kind == .server && cell.state != .keepConverted {
            for id in [pick(behind, 0.5), pick(ahead, 0.5)].compactMap({ $0 }) {
                writes.append(("UPDATE episodes SET record = CAST(json_set(\(record), '$.userState.playState', -1, '$.userState.lastPlayedHistoryMilliseconds', 9, '$.userState.isDownloaded', json('true'), '$.userState.localFileURL', '\(media)/hidden-' || id || '.mp3') AS BLOB) WHERE id = ?", [.integer(id)]))
                writes.append(("INSERT OR IGNORE INTO ntp_hidden_episodes(episode_id, feed_id) SELECT id, feed_id FROM episodes WHERE id = ?", [.integer(id)]))
            }
            if let owner = stagedOwner.withLock({ $0[cell.kind.rawValue] }) {
                writes.append(("INSERT OR IGNORE INTO ntp_hidden_episodes(episode_id, feed_id) SELECT id, feed_id FROM episodes WHERE id = ?", [.integer(owner)]))
            }
            if feeds.count > 2 {
                writes.append(("INSERT OR IGNORE INTO ntp_hidden_feeds(feed_id, state) VALUES (?, 'staging')", [.integer(feeds[feeds.count - 2])]))
                writes.append(("UPDATE ntp_podcasts SET pinned_removal = 1 WHERE feed_id = ?", [.integer(feeds[1])]))
            }
        }
        try DerivedDataOracle.write(url, writes)
        // Rolled back: none of it stays.
        if let id = pick(behind, 0.6), let other = pick(ahead, 0.6) {
            try DerivedDataOracle.write(url, [("BEGIN", []),
                                              ("UPDATE episodes SET record = CAST(json_set(\(record), '$.userState.playState', -1, '$.userState.lastPlayedHistoryMilliseconds', 3) AS BLOB) WHERE id IN (?, ?)", [.integer(id), .integer(other)]),
                                              ("DELETE FROM episodes WHERE id = ?", [.integer(pick(ahead, 0.7) ?? other)]),
                                              ("INSERT OR IGNORE INTO pinned_feed_removals(feed_id) SELECT feed_id FROM episodes WHERE id = ?", [.integer(id)]),
                                              ("ROLLBACK", [])])
        }
    }

    // MARK: - The readers

    final class Removed: @unchecked Sendable { let paths = Mutex<[String]>([]) }

    static func read(_ reader: Reader, store: FeedLibraryStore, url: URL, cell: Cell, independent: inout [String]) async throws -> String {
        switch reader {
        case .automaticDownload:
            let releases = try await store.serverReleaseCandidates()
            let library = try await store.automaticDownloadLibrary(releases: releases)
            var lines: [String] = []
            for global in [false, true] {
                for queue in [false, true] {
                    var preferences = AutomaticDownloadPreferences(); preferences.global = global; preferences.queue = queue
                    lines.append("candidates \(global) \(queue) \(AutomaticDownloadPolicy.candidates(library, preferences: preferences, releases: releases).map(\.id))")
                }
            }
            lines.append("downloaded \(AutomaticDownloadPolicy.downloadedCount(library))")
            for policy in [-2, -1, 0, 24] {
                lines.append("cleanup \(policy) \(AutomaticDownloadPolicy.cleanupCandidates(library, queuedIDs: Set(library.queue), policy: policy, now: now).map(\.id))")
            }
            if let releases { lines.append("settled \(AutomaticDownloadPolicy.settledReleases(library, releases: releases).sorted())") }
            return lines.joined(separator: "; ")
        case .removeAllFromInbox, .clearHistory:
            // Independently: what the decoded records give, feed by feed in ID order, each in its stored order.
            let before = try await store.snapshot()
            let order = before.feeds.sorted { $0.id < $1.id }.flatMap(\.episodes)
            let expected = reader == .removeAllFromInbox ? order.filter { $0.userState.playState == .new }.map(\.id)
                : order.filter { $0.userState.lastPlayedHistoryMilliseconds != nil }.map(\.id)
            let changed = reader == .removeAllFromInbox ? try await store.removeAllFromInbox() : try await store.clearPlaybackHistory()
            if changed != expected { independent.append("changed \(changed), records give \(expected)") }
            if changed.isEmpty { independent.append("nothing to change") }
            return "\(changed)"
        case .removedFileCleanup:
            let effect = try #require(try await store.pendingEffects().first { if case .removeEpisodes = $0.effect.kind { true } else { false } })
            let removed = Removed()
            try await store.removeFilesForRemovedEpisodes(effectID: effect.id) { file in removed.paths.withLock { $0.append(file.path) } }
            let paths = removed.paths.withLock { $0 }
            // Independently: the file only the removed episodes own goes; a file a downloaded survivor owns stays.
            if !paths.contains(cleanupFiles[0]) || paths.contains(cleanupFiles[1]) || paths.contains(cleanupFiles[2]) {
                independent.append("removed \(paths)")
            }
            return "removed \(paths)"
        case .gpodderActions:
            let epoch = try await store.synchronizationState().epoch
            let snapshot = try await store.snapshot()
            let episodes = snapshot.feeds.flatMap(\.episodes).sorted { $0.id < $1.id }
            var actions: [SynchronizationEpisodeAction] = []
            for (offset, episode) in episodes.enumerated() where offset % 17 == 0 || episode.details.identifier?.hasPrefix("shared-") == true || episode.details.identifier?.hasPrefix("new-") == true {
                guard let media = episode.details.media, let address = media.url else { continue }
                let total = Int32(media.durationMilliseconds / 1_000)
                actions.append(.init(podcast: "https://example.test/feed", episode: address, guid: offset % 3 == 0 ? nil : episode.details.identifier,
                                     action: .play, timestamp: now.addingTimeInterval(86_400 * 400), started: 0,
                                     position: offset % 2 == 0 ? max(1, total) : 40, total: max(1, total)))
            }
            actions.append(.init(podcast: "https://example.test/feed", episode: "https://media.example.test/none.mp3", guid: "none",
                                 action: .play, timestamp: now.addingTimeInterval(86_400 * 400), started: 0, position: 10, total: 100))
            let changed = try await store.applySynchronizationEpisodes(actions, epoch: epoch)
            if changed.count < 4 { independent.append("only \(changed.count) actions matched") }
            return "\(changed)"
        case .releaseCount:
            let notifications = try await store.serverReleaseNotifications()
            // Independently: each notifying podcast's NEW episodes no list hides, from the decoded records.
            let snapshot = try await store.snapshot()
            for notification in notifications where notification.count > 0 {
                let feed = try #require(snapshot.feeds.first { $0.id == notification.feedID })
                let new = feed.episodes.count { $0.userState.playState == .new }
                if notification.count != max(new, notification.keys.count) {
                    independent.append("feed \(feed.id): count \(notification.count), records give max(\(new), \(notification.keys.count))")
                }
            }
            if !notifications.contains(where: { $0.count > $0.keys.count }) { independent.append("no podcast counted beyond its releases") }
            return notifications.map { "\($0.feedID) \($0.title ?? "-") \($0.count) \($0.keys.count)" }.joined(separator: "; ")
        case .serverDownloadDeletion:
            var outcomes: [String] = []
            let files = try RawLibrary.rows(url, "SELECT DISTINCT json_extract(CAST(record AS TEXT), '$.userState.localFileURL') FROM episodes WHERE json_extract(CAST(record AS TEXT), '$.userState.localFileURL') IS NOT NULL ORDER BY 1")
                .compactMap { $0[0] ?? nil }.filter { !$0.contains("//") }
            let sample = files.enumerated().filter { $0.offset % 4 == 0 || $0.element.contains("hidden-") || $0.element.contains("new-") || $0.element.contains("updated-") }.map(\.element)
            for path in sample + ["\(media)/nobody.mp3"] {
                let removed = Removed()
                let deleted = try await store.deleteServerDownloadIfUnreferenced(URL(fileURLWithPath: path)) { file in removed.paths.withLock { $0.append(file.path) } }
                outcomes.append("\(path.split(separator: "/").last ?? "") \(deleted) \(removed.paths.withLock { $0.count })")
            }
            return outcomes.joined(separator: "; ")
        }
    }

    // MARK: - Comparing libraries

    /// Every canonical table's rows by rowid, as text. User data (feeds, episodes, the queue and the like) exactly; in
    /// the other tables the random IDs, the digests of what holds them and the times a write records (a server library's
    /// facts) by their order of appearance, since they differ between any two runs.
    static func dump(_ url: URL) throws -> [String] {
        let exact: Set<String> = ["episodes", "feeds", "queue", "pinned_feed_removals", "statistics_units", "download_jobs", "library_ids", "playback_session", "playback_selection"]
        let snapshot = try CanonicalPreservationTests.Snapshot.take(url)
        var lines: [String] = []
        var uuids: [String: Int] = [:]
        let uuid = try Regex("[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}|\\b[0-9a-f]{64}\\b")
        let time = try Regex("\\b1[78][0-9]{11}\\b")
        for table in snapshot.tables.keys.sorted() {
            for (rowid, values) in snapshot.tables[table]!.sorted(by: { $0.key < $1.key }) {
                var line = "\(table) \(rowid): " + values.map { value -> String in
                    switch value {
                    case .blob(let data): String(data: data, encoding: .utf8) ?? data.base64EncodedString()
                    default: value.description
                    }
                }.joined(separator: " | ")
                if !exact.contains(table) {
                    line = line.replacing(uuid) { match in
                        let key = String(match.output[0].substring ?? "").lowercased()
                        if uuids[key] == nil { uuids[key] = uuids.count }
                        return "uuid-\(uuids[key]!)"
                    }
                    line = line.replacing(time) { _ in "<time>" }
                }
                lines.append(line)
            }
        }
        return lines
    }

    static func firstDifference(_ a: [String], _ b: [String]) -> String? {
        for (x, y) in zip(a, b) where x != y { return "\(x.prefix(400)) ≠ \(y.prefix(400))" }
        return a.count == b.count ? nil : "\(a.count) rows vs \(b.count)"
    }
}

private extension Data {
    init(hex: String) {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(hex.utf8.count / 2)
        var high: UInt8?
        for character in hex.utf8 {
            let value: UInt8 = character <= 57 ? character - 48 : (character | 0x20) - 87
            if let first = high { bytes.append(first << 4 | value); high = nil } else { high = value }
        }
        self.init(bytes)
    }
}
