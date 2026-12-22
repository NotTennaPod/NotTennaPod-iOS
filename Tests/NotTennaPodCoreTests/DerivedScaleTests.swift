import Foundation
import Testing
@testable import NotTennaPodCore

/// The work of each step of the derived-key fill after an update (schema 20 and later): bounded per step whatever the library, a
/// podcast or an episode holds, so the app stays responsive while it runs. Counted in episodes, record bytes and VM steps.
@Suite(.serialized) struct DerivedScaleTests {
    static func shape(episodes: Int, feeds: Int) -> LargeAndroidLibrary.Shape {
        var shape = LargeAndroidLibrary.Shape()
        shape.episodes = episodes; shape.feeds = feeds
        shape.heavyFeeds = min(10, feeds / 7); shape.heavyEpisodes = episodes / 4 / shape.heavyFeeds
        shape.mediumFeeds = feeds / 2; shape.mediumEpisodes = episodes / 3 / shape.mediumFeeds
        return shape
    }

    static func restored(in directory: URL, episodes: Int, feeds: Int) async throws -> URL {
        let backup = directory.appendingPathComponent("backup.db")
        try LargeAndroidLibrary.write(to: backup, shape: shape(episodes: episodes, feeds: feeds))
        let url = directory.appendingPathComponent("library.sqlite")
        let store = try FeedLibraryStore(url: url)
        try await store.installRestoredLibrary(try AndroidDatabaseRestore.read(backup, staging: directory.appendingPathComponent("staging")),
                                               carrying: try await store.restoreCarryOver())
        try await store.close()
        return url
    }

    static func bytes(_ url: URL) throws -> Int64 {
        try RawLibrary.execute(url, "PRAGMA wal_checkpoint(TRUNCATE)")
        let rows = try RawLibrary.rows(url, "SELECT (SELECT page_count FROM pragma_page_count) * (SELECT page_size FROM pragma_page_size)")
        return Int64(rows[0][0] ?? "0") ?? 0
    }

    /// The disk budget per episode: a fixed part (numbers, row and index overhead) and the kept text (`textBytes`: what
    /// the episode's title, GUID, media address and file name take in its row and their indexes).
    static func sizeBudget(textBytes: Double) -> Double { 300 + 1.3 * textBytes }

    /// Most of the library in one podcast: every step within its budget, each episode keyed once.
    @Test func everyFillStepIsBoundedWhateverAPodcastHolds() async throws {
        let directory = try EpisodeListKeysTests.directory(); defer { try? FileManager.default.removeItem(at: directory) }
        let url = try await Self.restored(in: directory, episodes: 4_000, feeds: 40)
        try DerivedDataOracle.downgradeTo20(url)
        try RawLibrary.execute(url, "UPDATE episodes SET feed_id = (SELECT min(id) FROM feeds) WHERE id <= 3500")
        let store = try FeedLibraryStore(url: url)
        #expect(try RawLibrary.rows(url, "SELECT count(*) FROM episode_list_keys") == [["0"]], "no fill work at open")
        let steps = try await Self.fillSteps(store, url: url)
        try await store.close()
        #expect(steps.allSatisfy { Self.withinWork($0, feeds: 40) }, "\(steps.filter { !Self.withinWork($0, feeds: 40) }.prefix(3))")
        #expect(steps.map(\.rows).reduce(0, +) == 4_000, "every episode keyed once")
        try EpisodeListKeysTests.expectExact(url, "filled")
    }

    /// One fill step's work: the episodes it keyed (those its cursor passed), their record bytes, the VM steps it ran
    /// on the store's connection.
    struct FillStep: CustomStringConvertible {
        var rows = 0, bytes = 0, vmSteps: Int64 = 0
        var description: String { "\(rows) episodes, \(bytes) B, \(vmSteps) VM steps" }
    }

    /// Fill steps measured one by one.
    static func fillSteps(_ store: FeedLibraryStore, url: URL, batch: Int = 1_000) async throws -> [FillStep] {
        var steps: [FillStep] = []
        func cursor() throws -> String? { try RawLibrary.rows(url, "SELECT next_id FROM derived_fill WHERE id = 1").first?.first ?? nil }
        while true {
            var step = FillStep()
            let from = try cursor(), vm = try await store.withDatabaseForTesting { $0.statementSteps }
            let complete = try await store.fillDerivedBatch(batch)
            step.vmSteps = try await store.withDatabaseForTesting { $0.statementSteps } - vm
            if let from, let to = try cursor(), from != to {
                let work = try RawLibrary.rows(url, "SELECT count(*), coalesce(sum(length(record)), 0) FROM episodes WHERE id > \(from) AND id <= \(to)")[0]
                step.rows = Int(work[0] ?? "0") ?? 0; step.bytes = Int(work[1] ?? "0") ?? 0
            }
            steps.append(step)
            if complete { return steps }
        }
    }

    /// A fill step's work allowance in VM steps: per episode keyed (its record read, its key row and index entries), per
    /// feed and per step. Measured at schema 22, whose steps also counted and computed every feed's eligibility: at most
    /// 243,358 for 606 episodes of a 70-feed library, 270,003 for 607 of a 500-feed one, 245,537 for 607 of 99,000 in one
    /// feed, 86,003 for 186 with 17 KB of notes; the allowance leaves room (12 to 30%). A step doing work that grows with
    /// the library or a feed (a scan of the keys or the records) breaks it.
    static let vmStepsPerEpisode: Int64 = 500, vmStepsPerFeed: Int64 = 100, vmStepsPerStep: Int64 = 5_000

    /// The primary gate of a fill step: at most `batch` episodes, whose modeled cost (per episode and per record byte)
    /// fits the step budget unless one episode is a step of its own, in VM steps within the allowance.
    static func withinWork(_ step: FillStep, feeds: Int, batch: Int = 1_000) -> Bool {
        let modeled = step.rows * LibrarySchema21.fillRowNanoseconds + step.bytes * LibrarySchema21.fillByteNanoseconds
        return step.rows <= batch && (step.rows <= 1 || modeled <= LibrarySchema21.fillStepBudgetNanoseconds)
            && step.vmSteps <= vmStepsPerEpisode * Int64(step.rows) + vmStepsPerFeed * Int64(feeds) + vmStepsPerStep
    }

    /// Records with 17 KB of show notes: the fill's steps adapt to the bytes they read.
    @Test func longShowNotesKeepEveryFillStepShort() async throws {
        let directory = try EpisodeListKeysTests.directory(); defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("library.sqlite")
        let store = try FeedLibraryStore(url: url)
        let feed = try await store.insert(EpisodeListKeysTests.fetched("https://example.test/notes.xml", count: 1), options: .init(now: EpisodeListKeysTests.now))
        try await store.close()
        var template = feed.episodes[0]
        template.details.description = "<p>" + String(repeating: "A long paragraph of show notes. ", count: 530) + "</p>"
        var statements: [(String, [LibrarySQLValue])] = [("BEGIN", [])]
        for number in 0..<600 {
            template.id = 10_000 + Int64(number); template.details.identifier = "notes-\(number)"
            statements.append(("INSERT INTO episodes(id, feed_id, pubdate, record) VALUES (?, ?, 0, ?)", [.integer(template.id), .integer(feed.id), .blob(try DerivedDataOracle.record(template))]))
        }
        statements.append(("COMMIT", []))
        try DerivedDataOracle.write(url, statements)
        try DerivedDataOracle.downgradeTo20(url)
        let migrated = try FeedLibraryStore(url: url)
        let steps = try await Self.fillSteps(migrated, url: url)
        try await migrated.close()
        #expect(steps.allSatisfy { Self.withinWork($0, feeds: 1) }, "\(steps.filter { !Self.withinWork($0, feeds: 1) }.prefix(3))")
        #expect(steps.filter { $0.rows > 0 }.count >= 600 * 17_000 * LibrarySchema21.fillByteNanoseconds / LibrarySchema21.fillStepBudgetNanoseconds, "the steps adapt to the bytes")
        try EpisodeListKeysTests.expectExact(url, "long notes")
    }

    /// A populated release ledger (half pending, half unnotified): each index is built in a
    /// step of its own, once per library, proportional to the ledger (the documented exception to the step budget).
    @Test func aPopulatedLedgersIndexesAreBuiltOneStepEach() async throws {
        let entries = 3_000
        let directory = try EpisodeListKeysTests.directory(); defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("library.sqlite")
        try await FeedLibraryStore(url: url).close()
        var statements: [(String, [LibrarySQLValue])] = [("BEGIN", [])]
        for number in 0..<entries {
            let generation = "g1:" + String(format: "%064x", number % 100), occurrence = "e1:" + String(format: "%064x", number)
            statements.append(("INSERT INTO ntp_ledger(generation_id, occurrence, entry_id, state, notified) VALUES (?, ?, ?, ?, ?)",
                               [.text(generation), .text(occurrence), .text(UUID().uuidString), .text(number.isMultiple(of: 2) ? "pending" : "done"), .integer(number % 4 < 2 ? 0 : 1)]))
        }
        statements.append(("COMMIT", []))
        try DerivedDataOracle.write(url, statements)
        try DerivedDataOracle.downgradeTo20(url)
        let store = try FeedLibraryStore(url: url)
        let steps = try await Self.fillSteps(store, url: url)
        try await store.close()
        let index = steps.dropLast()
        #expect(index.count == 3, "one step per index")
        // The work: VM steps proportional to the ledger (a scan and a sort of its entries, about 7.5 per entry measured).
        #expect(index.allSatisfy { $0.vmSteps <= 15 * Int64(entries) + 2_000 }, "\(index)")
    }
}
