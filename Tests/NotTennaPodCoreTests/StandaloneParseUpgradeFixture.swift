import Foundation
import SQLite3
import Synchronization
import Testing
@testable import NotTennaPodCore

/// The stored library of `StandaloneParseUpgradeTests`: a standalone library at schema 23, recorded by the version
/// before every library parsed with one parse (its own feed parser, removed since), kept as data in
/// `Fixtures/ParseUpgrade/`: every table's rows (records as their JSON text), the downloaded placeholder files' bytes,
/// and the documents each refresh serves. Loading writes that database and those files into a fresh folder without the
/// app's code, so the version that opens it migrates real old rows. It cannot be recorded again: the parser that made
/// it is gone.
enum ParseUpgradeFixture {
    static let directory = Bundle.module.url(forResource: "ParseUpgrade", withExtension: nil, subdirectory: "Fixtures")!
    static let base = "https://upgrade.example.invalid"
    /// Where the recorded library's folder was: paths in rows say `$ROOT` instead.
    static let rootToken = "$ROOT"
    /// When the old version subscribed, and when the test's refreshes run.
    static let recorded = Date(timeIntervalSince1970: 1_750_852_800)  // 2025-06-25 12:00 UTC
    static let refreshed = Date(timeIntervalSince1970: 1_751_371_200) // 2025-07-01 12:00 UTC

    static func source(_ feed: String) -> String { "\(base)/\(feed)/feed.xml" }

    /// The fixture's feeds: each documents folder with the `record.xml` the old version subscribed to.
    static var feeds: [String] {
        let documents = directory.appendingPathComponent("documents")
        return ((try? FileManager.default.contentsOfDirectory(atPath: documents.path)) ?? [])
            .filter { FileManager.default.fileExists(atPath: documents.appendingPathComponent("\($0)/record.xml").path) }.sorted()
    }
    static func page1(_ feed: String) -> String { "\(base)/\(feed)/page1.xml" }

    static func document(_ feed: String, _ name: String) throws -> Data {
        try Data(contentsOf: directory.appendingPathComponent("documents/\(feed)/\(name).xml"))
    }

    // MARK: The database as data

    enum Value: Codable, Equatable {
        case null, integer(Int64), real(Double), text(String), json(String), base64(String)

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if container.decodeNil() { self = .null; return }
            if let integer = try? container.decode(Int64.self) { self = .integer(integer); return }
            if let text = try? container.decode(String.self) { self = .text(text); return }
            let object = try container.decode([String: String].self)
            if let json = object["json"] { self = .json(json) }
            else if let data = object["base64"] { self = .base64(data) }
            else if let real = object["real"], let value = Double(real) { self = .real(value) }
            else { throw DecodingError.dataCorruptedError(in: container, debugDescription: "unknown value") }
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.singleValueContainer()
            switch self {
            case .null: try container.encodeNil()
            case .integer(let value): try container.encode(value)
            case .text(let value): try container.encode(value)
            case .real(let value): try container.encode(["real": "\(value)"])
            case .json(let value): try container.encode(["json": value])
            case .base64(let value): try container.encode(["base64": value])
            }
        }
    }

    struct Table: Codable, Equatable {
        var columns: [String]
        var rows: [[Value]]
    }

    struct Schema: Codable, Equatable {
        var type: String
        var name: String
        var sql: String
    }

    struct Database: Codable, Equatable {
        var userVersion: Int64
        var applicationID: Int64
        var schema: [Schema]
        var tables: [String: Table]
    }

    // MARK: Raw SQLite (never the app's code, which would migrate)

    final class Connection {
        let handle: OpaquePointer

        init(_ url: URL, readOnly: Bool) throws {
            var db: OpaquePointer?
            let flags = readOnly ? SQLITE_OPEN_READONLY : (SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
            guard sqlite3_open_v2(url.path, &db, flags, nil) == SQLITE_OK, let db else { throw FeedLibraryError.invalidLocation }
            handle = db
        }

        deinit { sqlite3_close_v2(handle) }

        func execute(_ sql: String) throws {
            guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else {
                throw FeedLibraryError.sqlite(code: sqlite3_errcode(handle), message: String(cString: sqlite3_errmsg(handle)))
            }
        }

        func insert(_ table: String, columns: [String], row: [Value]) throws {
            let names = columns.map { "\"\($0)\"" }.joined(separator: ", ")
            let marks = Array(repeating: "?", count: columns.count).joined(separator: ", ")
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(handle, "INSERT INTO \"\(table)\" (\(names)) VALUES (\(marks))", -1, &statement, nil) == SQLITE_OK,
                  let statement else {
                throw FeedLibraryError.sqlite(code: sqlite3_errcode(handle), message: String(cString: sqlite3_errmsg(handle)))
            }
            defer { sqlite3_finalize(statement) }
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            for (offset, value) in row.enumerated() {
                let index = Int32(offset + 1)
                switch value {
                case .null: sqlite3_bind_null(statement, index)
                case .integer(let integer): sqlite3_bind_int64(statement, index, integer)
                case .real(let real): sqlite3_bind_double(statement, index, real)
                case .text(let text): sqlite3_bind_text(statement, index, text, -1, transient)
                case .json(let text):
                    let data = Data(text.utf8)
                    _ = data.withUnsafeBytes { sqlite3_bind_blob(statement, index, $0.baseAddress, Int32(data.count), transient) }
                case .base64(let text):
                    let data = Data(base64Encoded: text) ?? Data()
                    _ = data.withUnsafeBytes { sqlite3_bind_blob(statement, index, $0.baseAddress, Int32(data.count), transient) }
                }
            }
            guard sqlite3_step(statement) == SQLITE_DONE else {
                throw FeedLibraryError.sqlite(code: sqlite3_errcode(handle), message: String(cString: sqlite3_errmsg(handle)))
            }
        }
    }

    /// Writes the recorded database and files into `root` (`library.sqlite` and the files at their recorded places).
    static func load(into root: URL) throws {
        let database = try JSONDecoder().decode(Database.self, from: Data(contentsOf: directory.appendingPathComponent("library.json")))
        let url = root.appendingPathComponent("library.sqlite")
        let connection = try Connection(url, readOnly: false)
        try connection.execute("PRAGMA foreign_keys = OFF")
        try connection.execute("BEGIN")
        for entry in database.schema where entry.type == "table" { try connection.execute(entry.sql) }
        func place(_ value: Value) -> Value {
            switch value {
            case .text(let text): .text(text.replacingOccurrences(of: rootToken, with: root.path))
            case .json(let text): .json(text.replacingOccurrences(of: rootToken, with: root.path))
            default: value
            }
        }
        for entry in database.schema where entry.type == "table" {
            guard let table = database.tables[entry.name] else { continue }
            for row in table.rows { try connection.insert(entry.name, columns: table.columns, row: row.map(place)) }
        }
        if let sequence = database.tables["sqlite_sequence"] {
            for row in sequence.rows { try connection.insert("sqlite_sequence", columns: sequence.columns, row: row) }
        }
        for entry in database.schema where entry.type != "table" { try connection.execute(entry.sql) }
        try connection.execute("PRAGMA user_version = \(database.userVersion)")
        try connection.execute("PRAGMA application_id = \(database.applicationID)")
        try connection.execute("COMMIT")
        let files = directory.appendingPathComponent("files")
        if let walker = FileManager.default.enumerator(at: files, includingPropertiesForKeys: [.isRegularFileKey]) {
            for case let file as URL in walker where (try? file.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true {
                let relative = String(file.standardizedFileURL.path.dropFirst(files.standardizedFileURL.path.count + 1))
                let target = root.appendingPathComponent(relative)
                try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                try FileManager.default.copyItem(at: file, to: target)
            }
        }
    }

    // MARK: The stored rows, read from the data (never through the app's store)

    /// The library as the schema-23 data holds it, its paths placed under `root`: every feed's header record with its
    /// episode records, in the store's order (newest date first, then ID). Decoded from `library.json` before any store
    /// opens, so a migration under test cannot change what is expected of it.
    static func baseline(root: URL) throws -> (feeds: [LibraryFeed], queue: [Int64]) {
        let database = try JSONDecoder().decode(Database.self, from: Data(contentsOf: directory.appendingPathComponent("library.json")))
        func record(_ value: Value) throws -> Data {
            guard case .json(let text) = value else { throw FeedLibraryError.corruptRecord }
            return Data(text.replacingOccurrences(of: rootToken, with: root.path).utf8)
        }
        func integer(_ value: Value) throws -> Int64 {
            guard case .integer(let number) = value else { throw FeedLibraryError.corruptRecord }
            return number
        }
        let feedsTable = try #require(database.tables["feeds"])
        let episodesTable = try #require(database.tables["episodes"])
        let queueTable = try #require(database.tables["queue"])
        let episodeID = try #require(episodesTable.columns.firstIndex(of: "id"))
        let episodeFeed = try #require(episodesTable.columns.firstIndex(of: "feed_id"))
        let episodeDate = try #require(episodesTable.columns.firstIndex(of: "pubdate"))
        let episodeRecord = try #require(episodesTable.columns.firstIndex(of: "record"))
        let feedRecord = try #require(feedsTable.columns.firstIndex(of: "record"))
        var episodes: [Int64: [(date: Int64, episode: LibraryEpisode)]] = [:]
        for row in episodesTable.rows {
            let feedID = try integer(row[episodeFeed])
            var date = Int64.min
            if case .integer(let value) = row[episodeDate] { date = value }
            let id = try integer(row[episodeID])
            let episode = try JSONDecoder().decode(LibraryEpisode.self, from: try record(row[episodeRecord]))
            guard episode.id == id else { throw FeedLibraryError.corruptRecord }
            episodes[feedID, default: []].append((date, episode))
        }
        var feeds: [LibraryFeed] = []
        for row in feedsTable.rows {
            var feed = try JSONDecoder().decode(LibraryFeed.self, from: try record(row[feedRecord]))
            let rows = (episodes[feed.id] ?? []).sorted { $0.date != $1.date ? $0.date > $1.date : $0.episode.id < $1.episode.id }
            feed.episodes = rows.map(\.episode)
            feeds.append(feed)
        }
        let position = try #require(queueTable.columns.firstIndex(of: "position"))
        let queued = try #require(queueTable.columns.firstIndex(of: "episode_id"))
        var queue: [(Int64, Int64)] = []
        for row in queueTable.rows { queue.append((try integer(row[position]), try integer(row[queued]))) }
        return (feeds, queue.sorted { $0.0 < $1.0 }.map(\.1))
    }

    /// The downloaded placeholder files the fixture holds (`files/`), by their path under the library's folder: the
    /// bytes every downloaded row must keep, never read from the library being tested.
    static let recordedFiles: [String: Data] = {
        let files = directory.appendingPathComponent("files")
        var result: [String: Data] = [:]
        guard let walker = FileManager.default.enumerator(at: files, includingPropertiesForKeys: [.isRegularFileKey]) else { return result }
        while let file = walker.nextObject() as? URL {
            guard (try? file.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true, let data = try? Data(contentsOf: file) else { continue }
            result[String(file.standardizedFileURL.path.dropFirst(files.standardizedFileURL.path.count + 1))] = data
        }
        return result
    }()

    /// The fixture's bytes for a download at `path` (nil: not one of the fixture's downloads).
    static func recordedBytes(atPath path: String) -> Data? {
        recordedFiles.first { path.hasSuffix("/" + $0.key) }?.value
    }

    // MARK: Android's verdicts on the documents

    /// The device's row for each document (`device.jsonl`, from the emulator's GoldenDeviceExportTest), by its name
    /// here (`<feed>/<name>.xml`).
    static let device: [String: ContractJSON] = {
        guard let text = try? String(contentsOf: directory.appendingPathComponent("device.jsonl"), encoding: .utf8) else { return [:] }
        var rows: [String: ContractJSON] = [:]
        for line in text.split(separator: "\n") {
            guard let row = try? ContractJSON.decode(String(line)), let file = row["file"]?.stringValue, let result = row["result"] else { continue }
            rows[file] = result
        }
        return rows
    }()

    /// The device's item `index` of a document.
    static func deviceItem(_ feed: String, _ name: String, _ index: Int) throws -> ContractJSON {
        let result = try #require(device["\(feed)/\(name).xml"], "no device row for \(feed)/\(name)")
        let items = try #require(result["items"]?.arrayValue, "the device refused \(feed)/\(name): \(result)")
        return try #require(items.indices.contains(index) ? items[index] : nil)
    }

    static func deviceTitle(_ feed: String, _ name: String, _ index: Int) throws -> String? {
        try deviceItem(feed, name, index)["title"]?.stringValue
    }
}

/// A library loaded from the fixture: its store, reopened at will, and refreshes that serve the fixture's documents.
@MainActor final class ParseUpgradeWorld {
    let root: URL
    let url: URL
    private(set) var store: FeedLibraryStore
    private let served = Served()
    let publisher = EpisodeNotificationDeliveryTests.Publisher()

    final class Served: Sendable {
        let bodies = Mutex<[String: Data]>([:])
    }

    struct Transport: FeedHTTPTransport {
        let served: Served
        func send(_ request: URLRequest) async throws -> FeedHTTPResponse {
            let address = request.url!.absoluteString
            guard let body = served.bodies.withLock({ $0[address] }) else { return FeedHTTPResponse(url: request.url!, status: 404) }
            return FeedHTTPResponse(url: request.url!, status: 200, body: body)
        }
    }

    /// The schema-23 data's feeds, episodes and queue, decoded before the store first opened (`ParseUpgradeFixture.baseline`).
    let baseline: [LibraryFeed]
    let baselineQueue: [Int64]

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("ParseUpgrade-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try ParseUpgradeFixture.load(into: root)
        url = root.appendingPathComponent("library.sqlite")
        (baseline, baselineQueue) = try ParseUpgradeFixture.baseline(root: root)
        store = try FeedLibraryStore(url: url)
    }

    /// A feed as the schema-23 data holds it.
    func base(_ name: String) throws -> LibraryFeed {
        let found = baseline.first { $0.source == ParseUpgradeFixture.source(name) }
        return try #require(found, "no stored feed \(name)")
    }

    /// Every stored feed (or `name`'s) is exactly as the schema-23 data holds it, header and episodes, and the queue is
    /// the stored queue: what the migration and a restart must preserve.
    func expectPreserved(_ label: String, only name: String? = nil) async throws {
        let current = try await store.feeds()
        for expected in baseline where name.map({ ParseUpgradeFixture.source($0) == expected.source }) ?? true {
            let found = current.first { $0.id == expected.id }
            let equal = found == expected
            #expect(equal, "\(label): \(expected.source) is as the schema-23 data holds it")
            for row in expected.episodes {
                let now = found?.episodes.first { $0.id == row.id }
                let kept = StandaloneParseUpgradeTests.untouched(now, row)
                #expect(kept, "\(label): episode \(row.id) of \(expected.source)")
            }
        }
        if name == nil {
            let queue = try await store.queue().map(\.id)
            #expect(queue == baselineQueue, "\(label): the queue")
        }
    }

    /// Every download the schema-23 data holds is still at its place with the fixture's own bytes (`files/`).
    func expectDownloads(_ label: String) async throws {
        for stored in baseline.flatMap(\.episodes) {
            guard let path = stored.userState.localFileURL else { continue }
            let row = try await store.episode(id: stored.id)
            let place = row?.userState.localFileURL
            #expect(place == path && row?.userState.isDownloaded == stored.userState.isDownloaded, "\(label): episode \(stored.id) keeps its download")
            let bytes = FileManager.default.contents(atPath: path)
            let expected = ParseUpgradeFixture.recordedBytes(atPath: path)
            #expect(expected != nil && bytes == expected, "\(label): episode \(stored.id)'s file has the fixture's bytes")
        }
    }

    /// The effects a refresh can have, at one moment: the Inbox, the queue and its filed additions, the automatic
    /// downloads a pass would start, the Download log's media entries.
    struct Effects: Equatable {
        var inbox: Set<Int64>
        var queue: [Int64]
        var filed: [Int64]
        var automatic: Set<Int64>
        var mediaLog: Int
    }

    func effects() async throws -> Effects {
        let feeds = try await store.feeds()
        let inbox = Set(feeds.flatMap(\.episodes).filter { $0.userState.playState == .new }.map(\.id))
        let queue = try await store.queue().map(\.id)
        let filed = try await store.pendingEffects().flatMap { pending -> [Int64] in
            if case .queueEpisodes(let ids) = pending.effect.kind { return ids }
            return []
        }
        let automatic = Set(try await automaticDownloads())
        let mediaLog = try await store.downloadLog().filter(\.isMedia).count
        return Effects(inbox: inbox, queue: queue, filed: filed, automatic: automatic, mediaLog: mediaLog)
    }

    func restart() async throws {
        try await store.close()
        store = try FeedLibraryStore(url: url)
    }

    func finish() async {
        try? await store.close()
        try? FileManager.default.removeItem(at: root)
    }

    func feed(_ name: String) async throws -> LibraryFeed {
        let feeds = try await store.feeds()
        return try #require(feeds.first { $0.source == ParseUpgradeFixture.source(name) }, "no feed \(name)")
    }

    /// One refresh of a feed through the real fetch path, serving `document` at its address (the next page's when
    /// `nextPage`), as a manual refresh with new-episode notifications; the notifications it delivered come back.
    @discardableResult
    func refresh(_ name: String, _ document: String, nextPage: Bool = false) async throws -> (outcome: FeedRefreshService.Outcome, notified: [EpisodeNotificationPublication]) {
        let feed = try await self.feed(name)
        // "Load more" fetches the address the feed holds for its next page (today: the feed's own address, which the
        // "Refresh complete feed" reset left there); the step's document is served there.
        var address = ParseUpgradeFixture.source(name)
        if nextPage { address = try #require(feed.metadata.nextPageURL, "\(name): Load more is offered") }
        let body = try ParseUpgradeFixture.document(name, document)
        served.bodies.withLock { $0 = [address: body] }
        let request = FeedRefreshRequest(feedID: feed.id, nextPage: nextPage, enqueuedAt: ParseUpgradeFixture.refreshed)
        try await store.enqueueManualRefresh(request)
        let delivery = EpisodeNotificationDelivery(store: store, publisher: publisher,
            text: .init(title: { "New \($0)" }, message: { "\($1): \($0)" }, summary: "Inbox"), artwork: { _ in nil })
        try await delivery.prepare(requestID: request.id)
        let before = publisher.posts.count
        let service = FeedRefreshService(store: store, fetcher: FeedFetcher(transport: Transport(served: served), clock: { ParseUpgradeFixture.refreshed }),
                                         clock: { ParseUpgradeFixture.refreshed })
        let outcome = try await service.refresh(feedID: feed.id, force: true, nextPage: nextPage,
                                                options: FeedRefreshOptions(now: ParseUpgradeFixture.refreshed, timeZone: .gmt),
                                                manualRequestID: request.id)
        if let refreshed = try await store.feed(id: feed.id) { try await delivery.refreshed(refreshed, requestID: request.id) }
        return (outcome, Array(publisher.posts[before...]))
    }

    /// A refresh interrupted after its merge has run in memory and before its commit: the store's own cancellation inside
    /// the refresh's transaction (`stageCommittedEpisodeNotification` refuses a notification attempt of another request,
    /// after the merge), reached by giving the request's attempt another request's baseline. It throws CancellationError;
    /// nothing of the merge is committed.
    func interruptedRefresh(_ name: String, _ document: String) async throws {
        let feed = try await self.feed(name)
        served.bodies.withLock { $0 = [ParseUpgradeFixture.source(name): try! ParseUpgradeFixture.document(name, document)] }
        let request = FeedRefreshRequest(feedID: feed.id, enqueuedAt: ParseUpgradeFixture.refreshed)
        try await store.enqueueManualRefresh(request)
        let other = try JSONEncoder().encode(NewEpisodeNotificationBaseline(requestID: UUID(), counts: [:], notifyingFeedIDs: []))
        let connection = try ParseUpgradeFixture.Connection(url, readOnly: false)
        try connection.execute("INSERT OR REPLACE INTO episode_notification_attempt(id, record) VALUES (1, x'\(other.map { String(format: "%02x", $0) }.joined())')")
        let service = FeedRefreshService(store: store, fetcher: FeedFetcher(transport: Transport(served: served), clock: { ParseUpgradeFixture.refreshed }),
                                         clock: { ParseUpgradeFixture.refreshed })
        do {
            _ = try await service.refresh(feedID: feed.id, force: true, options: FeedRefreshOptions(now: ParseUpgradeFixture.refreshed, timeZone: .gmt),
                                          manualRequestID: request.id)
            Issue.record("\(name): the refresh was not interrupted")
        } catch is CancellationError {}
    }

    /// The automatic downloads a pass would start now (`AutomaticDownloadPolicy`, automatic download on).
    func automaticDownloads() async throws -> [Int64] {
        var preferences = AutomaticDownloadPreferences()
        preferences.global = true
        let (library, releases) = try await store.automaticDownloadLibrary()
        return AutomaticDownloadPolicy.candidates(library, preferences: preferences, releases: releases).map(\.id)
    }

    // MARK: Schema 24's tables

    func flagged(_ feedID: Int64) throws -> Set<Int64> {
        Set(try ServerLibraryFixture.rows(at: url, "SELECT episode_id FROM legacy_parse_episodes WHERE feed_id = \(feedID)").compactMap { $0[0].flatMap(Int64.init) })
    }

    /// Each keyed row's `conservative` bit.
    func keys(_ feedID: Int64) throws -> [Int64: Bool] { try keyValues(feedID).mapValues(\.conservative) }

    /// A row's encounter key: the SHA-256 of the item last merged into it (hex), and whether it was inserted conservatively.
    struct Key: Equatable, Sendable {
        let content: String
        let conservative: Bool
    }

    /// Each keyed row's key, as stored.
    func keyValues(_ feedID: Int64) throws -> [Int64: Key] {
        var result: [Int64: Key] = [:]
        for row in try ServerLibraryFixture.rows(at: url, "SELECT episode_id, hex(content), conservative FROM episode_encounter_keys WHERE feed_id = \(feedID)") {
            if let id = row[0].flatMap(Int64.init) { result[id] = Key(content: row[1] ?? "", conservative: row[2] == "1") }
        }
        return result
    }

    /// The library database's rows of a table naming these episodes (a cascade's dependent rows).
    func dependentRows(_ table: String, _ ids: [Int64]) throws -> Int {
        let list = ids.map(String.init).joined(separator: ",")
        let rows = try ServerLibraryFixture.rows(at: url, "SELECT count(*) FROM \(table) WHERE episode_id IN (\(list))")
        let value = rows.first?.first ?? nil
        return value.flatMap { Int($0) } ?? -1
    }
}
