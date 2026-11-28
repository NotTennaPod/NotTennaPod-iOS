import CryptoKit
import Foundation
import Testing
@testable import NotTennaPodCore

/// A standalone library stored by the version with its own feed parser, opened and refreshed by the one-parse version.
/// The stored library is data recorded with that version
/// (`ParseUpgradeFixture`); every expected value comes from Android's verdicts on the documents (`device.jsonl`, from
/// the emulator) or from the stored fixture itself, never from either parser.
///
/// The run of each group: open (the schema-24 migration), restart, refresh 1, restart, refresh 2, restart, read;
/// asserted after each step: the migration's flags and encounter keys, the reconciliation's conservative rows and
/// never-new rule, the device's values in a standalone library. No expectation pins Android's equal-title collapse
/// (two GUID-less episodes with the same title and different audio stay two).
@Suite(.serialized) @MainActor struct StandaloneParseUpgradeTests {
    typealias Fixture = ParseUpgradeFixture

    /// One step's result: which refresh, what the refresh returned and notified (nil and empty after the restart).
    struct Step {
        let number: Int
        let outcome: FeedRefreshService.Outcome?
        let notified: [EpisodeNotificationPublication]
        var duplicates: [FeedRefreshResult.Duplicate] {
            if case .updated(let result) = outcome { return result.duplicates } else { return [] }
        }
    }

    /// The open, refreshes and read of one feed, with a restart after the open and after every refresh, asserting
    /// `check` after each refresh and again after its restart. `steps` names each refresh's document.
    static func run(_ name: String, steps: [(String, Bool)] = [("refresh-1", false), ("refresh-2", false)],
                    world existing: ParseUpgradeWorld? = nil,
                    check: (ParseUpgradeWorld, LibraryFeed, Step) async throws -> Void) async throws {
        let world: ParseUpgradeWorld
        if let existing { world = existing } else { world = try ParseUpgradeWorld() }
        do {
            // The expected rows are the schema-23 data's, decoded before the store opened; the migration (the
            // world's first open) and its restart preserve them exactly.
            let stored = try world.base(name)
            try await world.expectPreserved("\(name) after the first open", only: name)
            try await world.restart()
            try await world.expectPreserved("\(name) after its restart", only: name)
            try await world.expectDownloads("\(name) after its restart")
            // Every step, for every group: no download happens (the Download log gains no media entry; each refresh
            // adds its own feed entry), every stored download keeps the fixture's bytes, and the stored rows keep their
            // queue places.
            func mediaEntries() async throws -> Int { try await world.store.downloadLog().filter(\.isMedia).count }
            let log = try await mediaEntries()
            let queue = try await world.store.queue().map(\.id)
            func common(_ step: Int) async throws {
                let entries = try await mediaEntries()
                #expect(entries == log, "\(name) step \(step): the Download log's media entries")
                let now = try await world.store.queue().map(\.id).filter { queue.contains($0) }
                #expect(now == queue, "\(name) step \(step): queue places")
                try await world.expectDownloads("\(name) step \(step)")
            }
            for (index, step) in steps.enumerated() {
                let result = try await world.refresh(name, step.0, nextPage: step.1)
                if case .failed(let error) = result.outcome { Issue.record("\(name) step \(index + 1): \(error)") }
                try await check(world, stored, Step(number: index + 1, outcome: result.outcome, notified: result.notified))
                try await common(index + 1)
                try await world.restart()
                try await check(world, stored, Step(number: index + 1, outcome: nil, notified: []))
                try await common(index + 1)
            }
            if existing == nil { await world.finish() }
        } catch {
            if existing == nil { await world.finish() }
            throw error
        }
    }

    /// Whether a row is exactly as it was stored: metadata, chapters, every part of its state, and its download's bytes.
    nonisolated static func untouched(_ row: LibraryEpisode?, _ stored: LibraryEpisode) -> Bool {
        guard let row else { return false }
        return row.id == stored.id && row.details == stored.details && row.userState == stored.userState && row.hasStoredChapters == stored.hasStoredChapters
            && keepsBytes(row, stored)
    }

    /// Whether a row keeps its own audio and the state a person gave it: enclosure, file and its bytes, position, played
    /// state, favourite.
    nonisolated static func keepsAudioAndState(_ row: LibraryEpisode?, _ stored: LibraryEpisode) -> Bool {
        guard let row else { return false }
        return row.id == stored.id && row.details.media?.url == stored.details.media?.url && row.userState == stored.userState
            && keepsBytes(row, stored)
    }

    /// Whether a stored download's file still holds the fixture's own bytes (`Fixtures/ParseUpgrade/files/`, never the
    /// live file compared with itself). A path that is not one of the fixture's downloads (a state a test set) has no
    /// bytes to keep; the state comparison covers it.
    nonisolated static func keepsBytes(_ row: LibraryEpisode, _ stored: LibraryEpisode) -> Bool {
        guard let path = stored.userState.localFileURL, let expected = Fixture.recordedBytes(atPath: path) else { return true }
        guard row.userState.localFileURL == path else { return false }
        return FileManager.default.contents(atPath: path) == expected
    }

    /// A feed's row with this ID.
    nonisolated static func row(_ feed: LibraryFeed, _ id: Int64) -> LibraryEpisode? { feed.episodes.first { $0.id == id } }
    /// Whether none of these rows is new (in the Inbox).
    nonisolated static func noneNew(_ episodes: [LibraryEpisode]) -> Bool { episodes.allSatisfy { $0.userState.playState != .new } }
    /// Whether every one of these rows has a fresh state (a conservative row nobody acted on).
    nonisolated static func allFresh(_ episodes: [LibraryEpisode]) -> Bool { episodes.allSatisfy { $0.userState == EpisodeUserState() } }
    /// The GUID-less rows of a feed.
    nonisolated static func guidless(_ feed: LibraryFeed) -> Set<Int64> { Set(feed.episodes.filter { ($0.details.identifier ?? "").isEmpty }.map(\.id)) }
    /// Whether every one of these rows is keyed conservative.
    nonisolated static func allConservative(_ keys: [Int64: Bool], _ ids: [Int64]) -> Bool { ids.allSatisfy { keys[$0] == true } }

    nonisolated static func notifiedCount(_ notified: [EpisodeNotificationPublication], feed: LibraryFeed) -> Int {
        notified.filter { $0.destination == .feed(feed.id) }.compactMap { Int($0.title.dropFirst("New ".count)) }.reduce(0, +)
    }

    /// The rows a refresh added (not stored before).
    nonisolated static func added(_ feed: LibraryFeed, _ stored: LibraryFeed) -> [LibraryEpisode] {
        feed.episodes.filter { row in !stored.episodes.contains { $0.id == row.id } }
    }

    /// The common checks of a held item: one conservative row with the device's title, never new, keyed conservative;
    /// the legacy original exactly as stored and still flagged.
    static func expectHeld(_ world: ParseUpgradeWorld, _ feed: LibraryFeed, _ stored: LibraryFeed, original: LibraryEpisode,
                           title: String?, _ label: String) throws {
        #expect(untouched(Self.row(feed, original.id), original), "\(label): the original stays as it was")
        let held = added(feed, stored).filter { $0.details.title == title && $0.details.media == nil }
        #expect(held.count == 1, "\(label): one conservative row")
        #expect(held.first?.userState == EpisodeUserState(), "\(label): never new")
        #expect(try world.flagged(feed.id).contains(original.id), "\(label): the original stays flagged")
        let keys = try world.keys(feed.id)
        let heldKey = held.first.flatMap { keys[$0.id] }
        #expect(heldKey == true, "\(label): keyed, conservative")
    }

    // MARK: The stored library and the migration

    /// The fixture is a schema-23 standalone library, with the downloaded placeholder files at their places.
    @Test func theFixtureIsTodaysStandaloneLibrary() async throws {
        let database = try JSONDecoder().decode(Fixture.Database.self, from: Data(contentsOf: Fixture.directory.appendingPathComponent("library.json")))
        #expect(database.userVersion == 23)
        #expect(database.tables["ntp_library"]?.rows.isEmpty != false, "a standalone library")
        let serverRows = database.tables.filter { $0.key.hasPrefix("ntp_") }.values.map(\.rows.count).reduce(0, +)
        #expect(serverRows == 0, "its server tables are empty")
        let world = try ParseUpgradeWorld()
        #expect(world.baseline.count == ParseUpgradeFixture.feeds.count)
        let downloaded = world.baseline.flatMap(\.episodes).filter(\.userState.isDownloaded)
        #expect(downloaded.count == Fixture.recordedFiles.count && !downloaded.isEmpty, "each fixture file is one row's download")
        for episode in downloaded {
            let path = try #require(episode.userState.localFileURL)
            let expected = Fixture.recordedBytes(atPath: path)
            #expect(path.hasPrefix(world.root.path) && expected?.isEmpty == false)
        }
        await world.finish()
    }

    /// The migration (the first open of the schema-23 data) and its restart preserve every stored feed, episode, queue
    /// place and download exactly as the data holds them, decoded before the store opened.
    @Test func theMigrationPreservesEveryStoredRow() async throws {
        let world = try ParseUpgradeWorld()
        try await world.expectPreserved("after the first open")
        try await world.expectDownloads("after the first open")
        try await world.restart()
        try await world.expectPreserved("after its restart")
        try await world.expectDownloads("after its restart")
        await world.finish()
    }

    /// The byte check is no comparison of a file with itself: a stored download overwritten, or missing, fails it.
    @Test func theDownloadCheckRejectsAnOverwrittenOrMissingFile() async throws {
        let world = try ParseUpgradeWorld()
        let downloaded = world.baseline.flatMap(\.episodes).filter(\.userState.isDownloaded)
        let stored = try #require(downloaded.first)
        let path = try #require(stored.userState.localFileURL)
        let intact = try await world.store.episode(id: stored.id)
        #expect(Self.keepsAudioAndState(intact, stored) && Self.untouched(intact, stored), "the intact download passes")
        try Data("other bytes".utf8).write(to: URL(fileURLWithPath: path))
        let overwritten = try await world.store.episode(id: stored.id)
        #expect(!Self.keepsAudioAndState(overwritten, stored) && !Self.untouched(overwritten, stored), "an overwritten download fails")
        try FileManager.default.removeItem(atPath: path)
        let missing = try await world.store.episode(id: stored.id)
        #expect(!Self.keepsAudioAndState(missing, stored) && !Self.untouched(missing, stored), "a missing download fails")
        await world.finish()
    }

    /// The device's rows are bound to the committed documents: every document has the hash `SHA256SUMS` gives it and one
    /// device row, in the manifest's order, whose generated cover names that document as the device run named it.
    @Test func theDeviceRowsAreTheCommittedDocuments() throws {
        let documents = Fixture.directory.appendingPathComponent("documents")
        let manifest = try String(contentsOf: documents.appendingPathComponent("SHA256SUMS"), encoding: .ascii)
            .split(separator: "\n").map { $0.split(separator: " ", omittingEmptySubsequences: true).map(String.init) }
        let rows = try String(contentsOf: Fixture.directory.appendingPathComponent("device.jsonl"), encoding: .utf8)
            .split(separator: "\n").map { try? ContractJSON.decode(String($0)) }
        #expect(manifest.count == rows.count && !rows.isEmpty)
        for (entry, decoded) in zip(manifest, rows) {
            let name = entry[1]
            let row = try #require(decoded, "\(name): its device row reads")
            let digest = SHA256.hash(data: try Data(contentsOf: documents.appendingPathComponent(name))).map { String(format: "%02x", $0) }.joined()
            #expect(digest == entry[0], "\(name): its bytes are the manifest's")
            let file = row["file"]?.stringValue
            #expect(file == name, "\(name): the device row in the manifest's order")
            if let cover = row["result"]?["image_url"]?.stringValue, cover.hasPrefix(ParityFeedParser.generativeCoverPrefix) {
                let flattened = name.replacingOccurrences(of: "/", with: "__")
                #expect(cover.hasSuffix("/" + flattened), "\(name): the device read this document")
            }
        }
    }

    /// The migration flags every GUID-less episode of a remote feed (a standalone library's), and nothing else.
    @Test func theMigrationFlagsEveryGuidlessEpisodeOfARemoteFeed() async throws {
        // Membership comes from the schema-23 data, decoded before the store opened: a row the migration dropped is
        // still expected flagged.
        let world = try ParseUpgradeWorld()
        for restarted in [false, true] {
            if restarted { try await world.restart() }
            for feed in world.baseline where !feed.source.isLocalFeedSource {
                let expected = Self.guidless(feed)
                #expect(try world.flagged(feed.id) == expected, "\(feed.source)")
                #expect(try world.keys(feed.id).isEmpty, "\(feed.source): no row is keyed before a refresh meets it")
            }
        }
        await world.finish()
    }

    // MARK: GUID'd episodes

    /// GUID'd episodes take the device's title, description and date (where the device has one); legacy chapter lists
    /// stay; nothing is new, flagged or keyed.
    @Test func guidEpisodesTakeTheDevicesValuesAndKeepTheirChapters() async throws {
        try await Self.run("guid") { world, stored, step in
            let feed = try await world.feed("guid")
            #expect(feed.episodes.count == stored.episodes.count)
            #expect(Self.notifiedCount(step.notified, feed: feed) == 0 && step.duplicates.isEmpty)
            for (index, guid) in ["g-lt", "g-cr", "g-amp", "g-date", "g-ch-empty", "g-ch-partial"].enumerated() {
                let before = try #require(stored.episodes.first { $0.details.identifier == guid })
                let row = try #require(feed.episodes.first { $0.details.identifier == guid })
                let device = try Fixture.deviceItem("guid", "refresh-1", index)
                #expect(row.id == before.id && row.details.media?.url == before.details.media?.url && row.userState == before.userState)
                let title = device["title"]?.stringValue
                if title == before.details.title { #expect(row.details.title == title) }
                else { #expect(row.details.title == title, "\(guid)") }
                let description = device["description"]?.stringValue
                if description == before.details.description { #expect(row.details.description == description) }
                else { #expect(row.details.description == description, "\(guid)") }
                // The date: the device's where it has one, the stored one where it has none.
                let date = device["pub_date"]?.integerValue.map { Date(timeIntervalSince1970: Double($0) / 1_000) } ?? before.details.publicationDate
                if date == before.details.publicationDate { #expect(row.details.publicationDate == date) }
                else { #expect(row.details.publicationDate == date, "\(guid)") }
                // Legacy chapter lists stay.
                #expect(row.details.chapters == before.details.chapters && row.hasStoredChapters == before.hasStoredChapters, "\(guid)")
                #expect(try !world.flagged(feed.id).contains(row.id) && world.keys(feed.id)[row.id] == nil)
            }
        }
    }

    // MARK: GUID-less episodes with enclosures

    /// Each stored audio row is identified by its enclosure (pass 1) and keeps its own audio and state, the collisions
    /// included ("Tom & Jerry " and "Tom & Jerry <3", "X <1" and "X <2", which the device titles alike); two stored rows
    /// sharing one enclosure that the incoming title tells neither of get one conservative row, the originals untouched;
    /// the genuinely new episode is new, as the feed's settings say (Inbox, the queue, an automatic download).
    @Test(arguments: ["audio", "audio-queue", "audio-auto"])
    func audioRowsAreIdentifiedByTheirEnclosure(name: String) async throws {
        try await Self.run(name) { world, stored, step in
            let feed = try await world.feed(name)
            func storedRow(_ suffix: String) throws -> LibraryEpisode { try #require(stored.episodes.first { $0.details.media?.url?.hasSuffix(suffix) == true }) }
            func rows(_ suffix: String) -> [LibraryEpisode] { feed.episodes.filter { $0.details.media?.url?.hasSuffix(suffix) == true } }
            // refresh-1's items, in document order: new, amb3, x2, x1, tjb, tja, b1.
            for (suffix, index) in [("/b1.mp3", 6), ("/a.mp3", 5), ("/b.mp3", 4), ("/x1.mp3", 3), ("/x2.mp3", 2)] {
                let before = try storedRow(suffix)
                let row = rows(suffix).first
                #expect(rows(suffix).count == 1 && Self.keepsAudioAndState(row, before), "\(name) \(suffix) step \(step.number)")
                let title = try Fixture.deviceTitle(name, "refresh-1", index)
                if title == before.details.title { #expect(row?.details.title == title) }
                else { #expect(row?.details.title == title, "\(name) \(suffix)") }
                #expect(try !world.flagged(feed.id).contains(before.id), "identified: its flag clears")
                #expect(try world.keys(feed.id)[before.id] == false, "identified: keyed, not conservative")
            }
            let a = try storedRow("/a.mp3")
            #expect(try await world.store.queue().map(\.id).contains(a.id), "row a keeps its queue place")
            // The two rows sharing an enclosure: untouched, one conservative row beside them, never new.
            let originals = stored.episodes.filter { $0.details.media?.url?.hasSuffix("/amb.mp3") == true }
            #expect(originals.count == 2)
            for original in originals {
                #expect(Self.untouched(Self.row(feed, original.id), original), "\(name) \(original.details.title ?? "")")
            }
            let held = rows("/amb.mp3").filter { row in !originals.contains { $0.id == row.id } }
            let heldTitle = try Fixture.deviceTitle(name, "refresh-1", 1)
            #expect(held.count == 1, "\(name) step \(step.number): one conservative row")
            #expect(held.first?.details.title == heldTitle)
            #expect(held.first?.userState == EpisodeUserState(), "never new: a fresh state")
            let flagged = try world.flagged(feed.id), keys = try world.keys(feed.id)
            #expect(Set(originals.map(\.id)).isSubset(of: flagged), "the originals stay flagged")
            let heldKey = held.first.flatMap { keys[$0.id] }
            #expect(heldKey == true, "keyed, conservative")
            // No "changed the ID" entry from the reconciliation (today the URL guess logs one on refresh 1).
            if step.outcome != nil {
                if step.number == 1 { #expect(step.duplicates.isEmpty, "no changed-ID entry") }
                else { #expect(step.duplicates.isEmpty, "no changed-ID entry") }
            }
            // The genuinely new episode.
            let new = rows("/new.mp3")
            #expect(new.count == 1)
            let queue = try await world.store.queue().map(\.id)
            // A refresh files its queue additions as a pending effect the app's effect runner applies.
            let filed = try await world.store.pendingEffects().flatMap { pending -> [Int64] in
                if case .queueEpisodes(let ids) = pending.effect.kind { ids } else { [] }
            }
            switch name {
            case "audio-queue":
                let queued = filed.contains(new.first?.id ?? -1) || queue.contains(new.first?.id ?? -1)
                #expect(new.first?.userState.playState != .new && queued, "queued, as the feed's action says")
            case "audio-auto":
                let automatic = try await world.automaticDownloads()
                #expect(new.first?.userState.playState == .new && automatic.contains(new.first?.id ?? -1))
            default:
                #expect(new.first?.userState.playState == .new)
            }
            // Nothing else is new, queued or downloaded automatically.
            let others = feed.episodes.filter { $0.id != new.first?.id }
            #expect(Self.noneNew(others), "\(name) step \(step.number)")
            let otherIDs = Set(others.map(\.id))
            let othersQueued = queue.filter(otherIDs.contains)
            #expect(othersQueued == [a.id])
            let othersFiled = filed.filter(otherIDs.contains)
            #expect(othersFiled.isEmpty, "\(name) step \(step.number): nothing else filed for the queue")
            let automatic = try await world.automaticDownloads()
            #expect(otherIDs.isDisjoint(with: automatic))
            #expect(feed.episodes.count == stored.episodes.count + 2, "\(name) step \(step.number)")
            if step.outcome != nil {
                #expect(Self.notifiedCount(step.notified, feed: feed) == (step.number == 1 && name != "audio-queue" ? 1 : 0), "\(name) step \(step.number)")
            }
        }
    }

    // MARK: Text-only items

    /// In text reconciliation: an unchanged eligible title is identified; a changed title (with the newest date, or
    /// none), a markup title and a title with only a unique link are held in conservative rows, never new; two stored rows
    /// with one eligible title are told apart by the link; a genuinely new episode with an enclosure is a row of its own,
    /// new by Android's date rule.
    @Test func textOnlyItemsAreIdentifiedOnlyByPositiveEvidence() async throws {
        try await Self.run("text") { world, stored, step in
            let feed = try await world.feed("text")
            func storedRow(_ test: (LibraryEpisode) -> Bool) throws -> LibraryEpisode {
                let found = stored.episodes.first(where: test)
                return try #require(found)
            }
            // refresh-1's items, in document order: fresh, newest, linked, twin2, cdata, plain, nil. The stored rows are
            // found by their stored dates (2025-06-n 10:00 UTC; the insertion time for the item without one).
            func day(_ n: Int) -> Date { Date(timeIntervalSince1970: 1_748_772_000 + Double(n - 1) * 86_400) }
            for (index, date, label) in [(1, day(9), "changed, newest date"), (2, day(7), "unique link, changed title"),
                                         (4, day(4), "markup"), (6, Fixture.recorded, "changed, no date")] {
                let original = try storedRow { $0.details.media == nil && $0.details.publicationDate == date }
                try Self.expectHeld(world, feed, stored, original: original, title: try Fixture.deviceTitle("text", "refresh-1", index), label)
            }
            // The unchanged eligible title is identified.
            let plain = try storedRow { $0.details.title == "Plain post" }
            let plainRow = Self.row(feed, plain.id)
            #expect(plainRow?.details.title == "Plain post")
            #expect(try !world.flagged(feed.id).contains(plain.id) && world.keys(feed.id)[plain.id] == false, "identified")
            // The link tells the two "Twin" rows apart: twin-2 is identified, twin-1 stays flagged and untouched.
            let twin1 = try storedRow { $0.details.link?.hasSuffix("twin-1") == true }
            let twin2 = try storedRow { $0.details.link?.hasSuffix("twin-2") == true }
            #expect(Self.untouched(Self.row(feed, twin1.id), twin1), "twin-1 untouched")
            let twin2Row = Self.row(feed, twin2.id)
            #expect(twin2Row?.details.link == twin2.details.link)
            #expect(try world.flagged(feed.id).contains(twin1.id) && !world.flagged(feed.id).contains(twin2.id))
            #expect(try world.keys(feed.id)[twin2.id] == false)
            // The genuinely new episode is a row of its own, new as Android's rule says (FeedDatabaseWriter: new when
            // dated no earlier than the feed's newest stored episode). The stored newest is "Nil <3"'s insertion date,
            // 2025-06-25, after fresh's 2025-06-10, so fresh is not new here, on either platform; nothing else is new.
            let fresh = feed.episodes.filter { $0.details.media?.url?.hasSuffix("/fresh.mp3") == true }
            let freshIsStored = stored.episodes.contains { $0.id == fresh.first?.id }
            #expect(fresh.count == 1 && !freshIsStored, "fresh is a row of its own")
            let newest = stored.episodes.compactMap(\.details.publicationDate).max() ?? .distantPast
            let freshNew = fresh.first?.userState.playState == .new
            #expect(freshNew == (day(10) >= newest), "fresh is new only when no stored episode is newer")
            let others = feed.episodes.filter { $0.id != fresh.first?.id }
            #expect(Self.noneNew(others), "step \(step.number)")
            #expect(feed.episodes.count == stored.episodes.count + 4 + 1, "four held, one new")
        }
    }

    /// Two stored rows with one eligible title, both linking the feed's home page: the link chooses nothing, so the
    /// returning item is held in a conservative row and neither original takes it.
    @Test func aLinkToTheFeedsHomePageChoosesNothing() async throws {
        try await Self.run("text-home") { world, stored, step in
            let feed = try await world.feed("text-home")
            for original in stored.episodes {
                #expect(Self.untouched(Self.row(feed, original.id), original), "neither original takes the item")
            }
            #expect(feed.episodes.count == 3 && Self.added(feed, stored).first?.userState == EpisodeUserState())
            #expect(Self.noneNew(feed.episodes))
        }
    }

    // MARK: Paging and returns

    /// A paged feed's older page holds a played text-only "I <3 old" and an audio item whose title changed. Its rows
    /// stay flagged and untouched while their page is not met, on any order of page 0 refreshes and "Load more"; when
    /// met, the audio row is identified by its enclosure and the text item is held, never new.
    @Test(arguments: [("paged-a", [("page0", false), ("page1", true)]),
                      ("paged-b", [("page0", false), ("page0", false), ("page1", true)]),
                      ("paged-c", [("page1", true), ("page0", false)])])
    func olderPageRowsAreReconciledWhenTheirPageIsMet(name: String, steps: [(String, Bool)]) async throws {
        let met = steps.firstIndex { $0.1 }! + 1
        try await Self.run(name, steps: steps) { world, stored, step in
            let feed = try await world.feed(name)
            let audio = try #require(stored.episodes.first { $0.details.identifier == nil && $0.details.media != nil })
            let text = try #require(stored.episodes.first { $0.details.identifier == nil && $0.details.media == nil })
            #expect(text.userState.playState == .played)
            if step.number < met {
                #expect(Self.untouched(Self.row(feed, audio.id), audio) && Self.untouched(Self.row(feed, text.id), text))
                #expect(feed.episodes.count == stored.episodes.count)
                #expect(try world.flagged(feed.id) == [audio.id, text.id], "not met: both stay flagged")
            } else {
                let row = Self.row(feed, audio.id)
                #expect(Self.keepsAudioAndState(row, audio))
                let title = try Fixture.deviceTitle(name, "page1", 0)
                if title == audio.details.title { #expect(row?.details.title == title) }
                else { #expect(row?.details.title == title) }
                #expect(try !world.flagged(feed.id).contains(audio.id) && world.keys(feed.id)[audio.id] == false)
                try Self.expectHeld(world, feed, stored, original: text, title: try Fixture.deviceTitle(name, "page1", 1), "\(name) I <3 old")
            }
            #expect(Self.noneNew(feed.episodes), "\(name) step \(step.number)")
            if step.outcome != nil { #expect(Self.notifiedCount(step.notified, feed: feed) == 0) }
        }
    }

    /// A host omits a legacy text-only item on refresh 1 and returns it on refresh 2: untouched and flagged while
    /// omitted, held when it returns.
    @Test func anOmittedItemIsHeldWhenItReturns() async throws {
        try await Self.run("omit") { world, stored, step in
            let feed = try await world.feed("omit")
            let text = try #require(stored.episodes.first { $0.details.media == nil })
            if step.number == 1 {
                #expect(Self.untouched(Self.row(feed, text.id), text) && feed.episodes.count == stored.episodes.count)
                #expect(try world.flagged(feed.id).contains(text.id))
            } else {
                try Self.expectHeld(world, feed, stored, original: text, title: try Fixture.deviceTitle("omit", "refresh-2", 1), "omitted then returned")
            }
            #expect(Self.noneNew(feed.episodes))
        }
    }

    // MARK: Collisions with an existing title

    /// The returning "I<3 old" (the device's "I", not eligible) meets an unflagged row A titled the same (A's GUID'd item
    /// is no longer listed), with its date nil, equal to A's, or different: A keeps its metadata and state, the original
    /// stays flagged, one conservative row.
    @Test(arguments: ["collide-nil", "collide-equal", "collide-diff"])
    func aReturningItemNeverTakesAnExistingRowWithItsTitle(name: String) async throws {
        try await Self.run(name) { world, stored, step in
            let feed = try await world.feed(name)
            let a = try #require(stored.episodes.first { $0.details.identifier == "a" })
            let legacy = try #require(stored.episodes.first { $0.details.identifier == nil })
            let title = try Fixture.deviceTitle(name, "refresh-1", 0)
            #expect(a.details.title == title, "A has the returning item's device title")
            #expect(Self.untouched(Self.row(feed, a.id), a), "\(name): A keeps its metadata and state")
            try Self.expectHeld(world, feed, stored, original: legacy, title: title, name)
            #expect(Self.noneNew(feed.episodes))
        }
    }

    /// A flagged text-only row is omitted and a different post is published at its date: the row is untouched; the
    /// post is new when its title is eligible (no row has it), held otherwise.
    @Test(arguments: ["date-post-plain", "date-post-markup"])
    func aDateIsNoIdentity(name: String) async throws {
        try await Self.run(name) { world, stored, step in
            let feed = try await world.feed(name)
            let legacy = try #require(stored.episodes.first)
            #expect(Self.untouched(Self.row(feed, legacy.id), legacy))
            let post = Self.added(feed, stored)
            #expect(post.count == 1)
            if name == "date-post-plain" {
                #expect(post.first?.userState.playState == .new, "proof of newness: an eligible title no row has")
            } else {
                #expect(post.first?.userState == EpisodeUserState(), "not eligible: held, never new")
            }
        }
    }

    /// A flagged text-only "Trailer" and a genuinely new audio "Trailer": the audio is a new row, the text row untouched.
    @Test func aNewEnclosureNeverConsumesAFlaggedTextOnlyRow() async throws {
        try await Self.run("trailer") { world, stored, step in
            let feed = try await world.feed("trailer")
            let legacy = try #require(stored.episodes.first)
            #expect(Self.untouched(Self.row(feed, legacy.id), legacy))
            #expect(Self.added(feed, stored).count == 1 && Self.added(feed, stored).first?.details.media != nil)
            #expect(Self.added(feed, stored).first?.userState.playState == .new)
        }
    }

    /// Same-title text-only posts never grow the list: the row count after refresh 2 and after the restart is the count
    /// after refresh 1, with or without links, in text reconciliation (an unrelated flagged text-only row) or not (only
    /// an unrelated flagged audio row).
    @Test(arguments: ["same-links-text", "same-plain-text", "same-links-audio", "same-plain-audio"])
    func sameTitlePostsNeverGrowTheList(name: String) async throws {
        var counts: [Int] = []
        try await Self.run(name) { world, stored, step in
            let feed = try await world.feed(name)
            counts.append(feed.episodes.count)
            #expect(Set(counts).count == 1, "\(name): \(counts)")
            if name.hasSuffix("-text") {
                // Text reconciliation: the two posts (not eligible) are two conservative rows, never new.
                #expect(feed.episodes.count == stored.episodes.count + 2)
                #expect(Self.allFresh(Self.added(feed, stored)))
            } else {
                // No text reconciliation: Android's rule (the second post collapses into the first, which is new).
                #expect(feed.episodes.count == stored.episodes.count + 1)
                #expect(Self.added(feed, stored).first?.userState.playState == .new)
            }
            let unrelated = try #require(stored.episodes.first)
            #expect(Self.untouched(Self.row(feed, unrelated.id), unrelated))
        }
    }

    // MARK: Decoding invariance

    /// The literal-byte titles. Stored A carries the device's decoding of the bytes (played, favourite, its
    /// notes), stored B today's app's; B returns alone in the encoded document: not decoding-invariant, so its title
    /// supplies no identity and no proof of newness: A and B stay as they were, one conservative row, nothing new. With a
    /// genuinely new post in the same document, that post is held too. A clean UTF-8 control is identified.
    @Test(arguments: ["enc-sjis", "enc-big5", "enc-iso2022jp", "enc-sjis-new", "enc-big5-new", "enc-iso2022jp-new"])
    func aTitleOutsideUTF8IsNoIdentity(name: String) async throws {
        try await Self.run(name) { world, stored, step in
            let feed = try await world.feed(name)
            let a = try #require(stored.episodes.first { $0.details.description?.contains("notes") == true })
            let b = try #require(stored.episodes.first { $0.details.description == nil })
            let title = try Fixture.deviceTitle(name, "refresh-1", 0)
            #expect(a.details.title == title, "A holds the device's decoding")
            #expect(Self.untouched(Self.row(feed, a.id), a), "A keeps its notes and state")
            try Self.expectHeld(world, feed, stored, original: b, title: title, "\(name) B")
            #expect(Self.noneNew(feed.episodes), "nothing is new outside UTF-8")
            #expect(feed.episodes.count == stored.episodes.count + (name.hasSuffix("-new") ? 2 : 1))
        }
    }

    @Test func aCleanUTF8TitleIdentifiesItsRow() async throws {
        try await Self.run("enc-utf8") { world, stored, step in
            let feed = try await world.feed("enc-utf8")
            let a = try #require(stored.episodes.first)
            #expect(feed.episodes.count == 1 && Self.untouched(feed.episodes.first, a))
            #expect(try world.flagged(feed.id).isEmpty && world.keys(feed.id)[a.id] == false, "identified by its eligible title")
        }
    }

    // MARK: Links

    /// A rolling feed whose items all link `/current`, and a blog that reuses a slug: the flagged A ("I <3 A", played,
    /// favourite) has left and a different B arrives with A's link (its date nil, equal to A's, different): no eligible
    /// title, so the link is never consulted; A is untouched and B is held once, found by its key on refresh 2.
    @Test(arguments: ["roll-nil", "roll-equal", "roll-diff", "slug"])
    func aLinkAloneIdentifiesNothing(name: String) async throws {
        try await Self.run(name) { world, stored, step in
            let feed = try await world.feed(name)
            let a = try #require(stored.episodes.first)
            try Self.expectHeld(world, feed, stored, original: a, title: try Fixture.deviceTitle(name, "refresh-1", 0), name)
            #expect(Self.noneNew(feed.episodes))
            #expect(feed.episodes.count == 2, "B once, never a second copy")
        }
    }

    // MARK: An interrupted refresh

    /// Refresh 1 interrupted after its merge has run in memory and before its commit: every row and every flag is as it
    /// was stored; the next refresh reconciles (an audio row identified by its enclosure, a text item held).
    @Test(arguments: ["audio", "text"])
    func anInterruptedRefreshChangesNothingAndTheNextOneReconciles(name: String) async throws {
        let world = try ParseUpgradeWorld()
        let stored = try world.base(name)
        try await world.restart()
        try await world.expectPreserved("\(name) before the refresh", only: name)
        try await world.interruptedRefresh(name, "refresh-1")
        try await world.restart()
        let after = try await world.feed(name)
        #expect(after.episodes.count == stored.episodes.count)
        for row in stored.episodes { #expect(Self.untouched(Self.row(after, row.id), row), "\(name): \(row.details.title ?? "")") }
        try await world.expectDownloads("\(name) after the interrupted refresh")
        #expect(try world.flagged(stored.id) == Self.guidless(stored))
        #expect(try world.keys(stored.id).isEmpty)
        try await world.refresh(name, "refresh-1")
        let feed = try await world.feed(name)
        if name == "audio" {
            let b1 = try #require(stored.episodes.first { $0.details.media?.url?.hasSuffix("/b1.mp3") == true })
            #expect(Self.keepsAudioAndState(Self.row(feed, b1.id), b1))
            #expect(try !world.flagged(feed.id).contains(b1.id) && world.keys(feed.id)[b1.id] == false)
        } else {
            let plain = try #require(stored.episodes.first { $0.details.title == "Plain post" })
            #expect(try !world.flagged(feed.id).contains(plain.id) && world.keys(feed.id)[plain.id] == false)
            #expect(feed.episodes.count == stored.episodes.count + 5)
        }
        await world.finish()
    }
}
