import Foundation
import Testing
@testable import NotTennaPodCore

/// The reconciliation's conservative rows and slots over several refreshes,
/// from the upgrade fixture's legacy rows, frozen before the switch. Each feed starts in text reconciliation (one flagged
/// legacy text-only row, "Legacy post"); items titled "I <3" (the device's "I ", not eligible) are told apart by their
/// descriptions. Expected values come from the stored fixture and the device's rows.
@Suite(.serialized) @MainActor struct StandaloneParseUpgradeScenarioTests {
    typealias Fixture = ParseUpgradeFixture
    typealias Upgrade = StandaloneParseUpgradeTests

    /// Refreshes `steps` in order with a restart after each, calling `before` ahead of each step and `check` after it
    /// and after its restart. `stored` is the schema-23 data's feed, decoded before the store opened; the migration and
    /// its restart preserve it. After every step and restart the harness checks the step had no effect but the ones
    /// `intended` names (the rows whose effects are a new episode's): nobody else enters the Inbox, the queue gains
    /// nothing and nothing is filed for it, no automatic download is due, no media download is logged, and the
    /// notification counts only the intended rows.
    static func scenario(_ name: String, steps: [String], world existing: ParseUpgradeWorld? = nil,
                         before: (ParseUpgradeWorld, Int) async throws -> Void = { _, _ in },
                         intended: (LibraryFeed, Int) throws -> Set<Int64> = { _, _ in [] },
                         check: (ParseUpgradeWorld, LibraryFeed, LibraryFeed, Int) async throws -> Void) async throws {
        let world: ParseUpgradeWorld
        if let existing { world = existing } else { world = try ParseUpgradeWorld() }
        do {
            let stored = try world.base(name)
            try await world.expectPreserved("\(name) after the first open", only: name)
            try await world.restart()
            try await world.expectPreserved("\(name) after its restart", only: name)
            for (index, document) in steps.enumerated() {
                let step = index + 1
                try await before(world, step)
                let earlier = try await world.effects()
                let result = try await world.refresh(name, document)
                if case .failed(let error) = result.outcome { Issue.record("\(name) \(document): \(error)") }
                for restarted in [false, true] {
                    if restarted { try await world.restart() }
                    let feed = try await world.feed(name)
                    try await check(world, stored, feed, step)
                    let label = "\(name) step \(step)\(restarted ? " after its restart" : "")"
                    let expected = try intended(feed, step)
                    let now = try await world.effects()
                    let ids = Set(feed.episodes.map(\.id))
                    #expect(now.mediaLog == earlier.mediaLog, "\(label): no media download is logged")
                    #expect(now.queue == earlier.queue, "\(label): the queue")
                    let filed = now.filed.filter { ids.contains($0) && !expected.contains($0) && !earlier.filed.contains($0) }
                    #expect(filed.isEmpty, "\(label): nothing else is filed for the queue")
                    let automatic = now.automatic.intersection(ids).subtracting(expected).subtracting(earlier.automatic)
                    #expect(automatic.isEmpty, "\(label): no other automatic download is due")
                    let inbox = now.inbox.intersection(ids).subtracting(expected).subtracting(earlier.inbox)
                    let notified: Int? = restarted ? nil : Upgrade.notifiedCount(result.notified, feed: feed)
                    #expect(inbox.isEmpty, "\(label): nothing else enters the Inbox")
                    if let notified { #expect(notified == expected.count, "\(label): the notification counts the intended rows only") }
                }
            }
            await world.finish()
        } catch {
            await world.finish()
            throw error
        }
    }

    /// The rows titled "I <3" by the device, by description.
    static func same(_ feed: LibraryFeed) -> [String: [LibraryEpisode]] {
        Dictionary(grouping: feed.episodes.filter { $0.details.description?.count == 2 }, by: { $0.details.description ?? "" })
    }

    static func legacy(_ stored: LibraryFeed) throws -> LibraryEpisode {
        try #require(stored.episodes.first { $0.details.title == "Legacy post" })
    }

    // MARK: Reservation order

    /// Keyed conservative X and Y (both "I <3"), the last legacy text flag resolved between fetches, a restart between:
    /// a page of Y′ (edited) then X (unchanged), and its reverse: X keeps X's row by its key, Y′ takes slot Y; with Y
    /// protected, Y′ gets a conservative row and Y keeps its state.
    @Test(arguments: ["order", "order-reverse", "order-protected"])
    func theKeyReservesARowBeforeAnyFallback(name: String) async throws {
        var ids: [String: Int64] = [:]
        try await Self.scenario(name, steps: ["step-1", "step-2", "step-3"], before: { world, step in
            if step == 3, name == "order-protected", let y = ids["y1"] { try await world.store.setFavorite(episodeID: y, favorite: true) }
        }) { world, stored, feed, step in
            let legacy = try Self.legacy(stored)
            let rows = Self.same(feed)
            switch step {
            case 1:
                // Text reconciliation: X and Y are conservative rows, never new; the legacy row is untouched and flagged.
                #expect(Upgrade.untouched(Upgrade.row(feed, legacy.id), legacy))
                #expect(rows["x1"]?.count == 1 && rows["y1"]?.count == 1, "\(rows.keys.sorted())")
                #expect(Upgrade.noneNew(feed.episodes))
                #expect(try world.flagged(feed.id) == [legacy.id])
                let rowIDs = rows.values.flatMap { $0 }.map(\.id)
                #expect(Upgrade.allConservative(try world.keys(feed.id), rowIDs))
                if ids.isEmpty { ids["x1"] = rows["x1"]?.first?.id; ids["y1"] = rows["y1"]?.first?.id }
            case 2:
                // The legacy row is identified by its eligible title; X and Y are found by their keys.
                #expect(rows["x1"]?.first?.id == ids["x1"] && rows["y1"]?.first?.id == ids["y1"])
                #expect(feed.episodes.count == 3)
                #expect(try world.flagged(feed.id).isEmpty && world.keys(feed.id)[legacy.id] == false)
            default:
                #expect(rows["x1"]?.first?.id == ids["x1"] && rows["x1"]?.count == 1, "X keeps X's row by its key")
                if name == "order-protected" {
                    #expect(rows["y1"]?.first?.id == ids["y1"] && rows["y1"]?.first?.userState.isFavorite == true, "protected Y is kept")
                    #expect(rows["y2"]?.count == 1 && rows["y2"]?.first?.id != ids["y1"] && feed.episodes.count == 4, "Y′ gets its own row")
                } else {
                    #expect(rows["y2"]?.first?.id == ids["y1"] && rows["y1"] == nil && feed.episodes.count == 3, "Y′ takes slot Y")
                }
                let ids = rows.values.flatMap { $0 }.map(\.id)
                #expect(Upgrade.allConservative(try world.keys(feed.id), ids))
            }
        }
    }

    // MARK: The edit bound and two reservations plus a new Z

    /// Two slots X and Y, both edited on every refresh for several refreshes with a restart between: the row count
    /// stays two (plus the legacy row).
    @Test func editingTwoSlotsNeverGrowsTheList() async throws {
        try await Self.scenario("edit", steps: (1...6).map { "step-\($0)" }) { world, stored, feed, step in
            let rows = Self.same(feed)
            #expect(feed.episodes.count == 3, "step \(step): \(rows.keys.sorted())")
            if step >= 3 { #expect(Set(rows.keys) == ["x\(step)", "y\(step)"]) }
        }
    }

    /// Favourite X, X leaves the feed, a same-title Y arrives: X keeps its favourite (a protected row is never a slot),
    /// Y gets its own row.
    @Test func aFavouriteIsNeverASlot() async throws {
        var x: Int64?
        try await Self.scenario("favourite-leaves", steps: ["step-1", "step-2", "step-3"], before: { world, step in
            if step == 3, let x { try await world.store.setFavorite(episodeID: x, favorite: true) }
        }) { world, stored, feed, step in
            let rows = Self.same(feed)
            if step == 1 { x = rows["x1"]?.first?.id }
            if step == 3 {
                #expect(rows["x1"]?.first?.id == x && rows["x1"]?.first?.userState.isFavorite == true)
                #expect(rows["y1"]?.count == 1 && rows["y1"]?.first?.id != x && feed.episodes.count == 3)
            }
        }
    }

    /// Two slots X and Y; a later page holds unchanged X and Y and a new same-title Z: both slots are reserved by their
    /// keys, so Z needs a third row (the bound counts simultaneous demand).
    @Test func twoReservationsAndANewItemNeedAThirdRow() async throws {
        // X's and Y's rows from step 1 (their IDs and keys) are the ones every later step and restart finds.
        var x: Int64?, y: Int64?
        var firstKeys: [Int64: ParseUpgradeWorld.Key]?
        try await Self.scenario("d2", steps: ["step-1", "step-2", "step-3"]) { world, stored, feed, step in
            let rows = Self.same(feed)
            if step == 1, x == nil, y == nil {
                x = rows["x1"]?.first?.id
                y = rows["y1"]?.first?.id
                firstKeys = try? world.keyValues(feed.id)
            }
            let xIDs = rows["x1"]?.map(\.id) ?? [], yIDs = rows["y1"]?.map(\.id) ?? []
            let xKept = x != nil && xIDs == [x ?? -1], yKept = y != nil && yIDs == [y ?? -1]
            #expect(x != nil && y != nil && x != y, "step \(step): X and Y have rows of their own")
            #expect(xKept && yKept, "step \(step): X and Y keep their rows")
            let keys = try world.keyValues(feed.id)
            let first = try #require(firstKeys, "step 1's keys")
            let xID = try #require(x), yID = try #require(y)
            let xKey = try #require(keys[xID]), yKey = try #require(keys[yID])
            let xFirst = first[xID], yFirst = first[yID]
            #expect(xKey == xFirst && yKey == yFirst, "step \(step): X's and Y's keys stay as step 1 wrote them")
            #expect(xKey.conservative && yKey.conservative)
            if step == 3 {
                let z = rows["z1"]?.first?.id
                #expect(rows["x1"]?.count == 1 && rows["y1"]?.count == 1 && rows["z1"]?.count == 1 && feed.episodes.count == 4)
                #expect(z != nil && z != x && z != y, "Z is a row of its own, not X's or Y's")
                #expect(rows["z1"]?.first?.userState == EpisodeUserState(), "Z is conservative, never new")
            }
        }
    }

    // MARK: New same-title audio

    /// Keyed conservative, protected and reconciled text rows, and a flagged text row, followed by new audio items with
    /// the same titles: each audio item is a new row; no text row is consumed, and keys, provenance and protected state
    /// stay as they were, through a restart.
    @Test func newSameTitleAudioNeverConsumesATextRow() async throws {
        var before: [Int64: LibraryEpisode] = [:]
        var keysBefore: [Int64: ParseUpgradeWorld.Key]?
        // The new audio items' enclosures, from the device's row for step 2: the only rows whose effects are intended.
        let items = try #require(Fixture.device["d3-audio/step-2.xml"]?["items"]?.arrayValue)
        let newURLs = Set(items.compactMap { $0["media"]?["url"]?.stringValue })
        try await Self.scenario("d3-audio", steps: ["step-1", "step-2"], before: { world, step in
            guard step == 2 else { return }
            let feed = try await world.feed("d3-audio")
            if let p = Self.same(feed)["p1"]?.first { try await world.store.setFavorite(episodeID: p.id, favorite: true) }
            for row in try await world.feed("d3-audio").episodes { before[row.id] = row }
            keysBefore = try? world.keyValues(feed.id)
        }, intended: { feed, step in
            step == 2 ? Set(feed.episodes.filter { newURLs.contains($0.details.media?.url ?? "") }.map(\.id)) : []
        }) { world, stored, feed, step in
            guard step == 2 else { return }
            // The new audio items' own effects: each is a new row of its own, new (in the Inbox).
            let newAudio = feed.episodes.filter { newURLs.contains($0.details.media?.url ?? "") }
            let fresh = newAudio.filter { before[$0.id] == nil }
            let inbox = newAudio.filter { $0.userState.playState == .new }
            #expect(newURLs.count == 3 && fresh.count == 3 && inbox.count == 3, "each new audio item is a new episode")
            // The existing text rows' keys stay exactly as they were.
            let keys = try world.keyValues(feed.id)
            let earlier = try #require(keysBefore, "step 1's keys")
            #expect(!earlier.isEmpty, "the text rows were keyed")
            for (id, key) in earlier where before[id]?.details.media == nil {
                #expect(keys[id] == key, "text row \(id) keeps its key")
            }
            let audio = feed.episodes.filter { $0.details.media != nil }
            let newRows = audio.filter { before[$0.id] == nil && $0.userState.playState == .new }.count
            let consumed = before.values.filter { !Upgrade.untouched(Upgrade.row(feed, $0.id), $0) }.count
            #expect(audio.count == 3 && newRows == 3, "three new rows")
            #expect(consumed == 0, "no text row consumed")
            let oldText = stored.episodes.filter { $0.details.title?.hasPrefix("Old text") == true }
            let flaggedText = try #require(oldText.first)
            #expect(try world.flagged(feed.id) == [flaggedText.id], "the flagged text row stays flagged")
            let provenance = try world.keys(feed.id)
            #expect(provenance[try Self.legacy(stored).id] == false, "the reconciled original keeps its provenance")
            let conservativeIDs = Self.same(feed).values.flatMap { $0 }.map(\.id)
            #expect(Upgrade.allConservative(provenance, conservativeIDs), "the conservative rows keep theirs")
            #expect(Set(audio.map(\.id)).isDisjoint(with: Set(provenance.keys)), "new audio rows are not reconciliation rows")
        }
    }

    // MARK: Protection: fresh-state membership

    /// The membership cases of the protecting tables (`ProtectedRowClassificationTests` checks they are all of them).
    nonisolated static let tableProtections: [String: Protection] = [
        "queue": .queue, "playback_session": .playbackSession, "playback_selection": .playbackSelection,
        "download_jobs": .downloadJob, "episode_swipe_undo": .swipeUndo, "statistics_units": .statisticsUnit,
    ]

    enum Protection: String, CaseIterable, Sendable {
        case unprotected, queue, playbackSession, playbackSelection, downloadJob, swipeUndo, statisticsUnit
        case playState, favourite, autoDownloadOff, position, playedDuration, timeSpent, lastPlayed, history, completion
        case localFile, downloaded, downloadDate, playedHere
    }

    /// A slot S (a conservative row nobody acted on) becomes protected by any one of the protecting tables naming it, or
    /// by any one field of its state differing from a fresh state: an edited same-title item then gets its own
    /// conservative row and S stays as it was. Without protection the edited item reuses slot S.
    @Test(arguments: Protection.allCases)
    func aProtectedRowIsNeverASlot(protection: Protection) async throws {
        var slot: LibraryEpisode?
        try await Self.scenario("protect", steps: ["step-1", "step-2"], before: { world, step in
            guard step == 2, let s = slot else { return }
            try await Self.protect(s, protection, world)
            if let protected = try await world.store.episode(id: s.id) { slot = protected }
        }) { world, stored, feed, step in
            let rows = Self.same(feed)
            if step == 1 {
                slot = rows["s1"]?.first
                #expect(slot?.userState == EpisodeUserState(), "S is a conservative row with a fresh state")
                return
            }
            guard let s = slot else { Issue.record("no slot"); return }
            if protection == .unprotected {
                // Android's title collapse would give the same row count; here it is the slot.
                #expect(rows["s2"]?.first?.id == s.id && feed.episodes.count == 2, "the edited item reuses slot S")
            } else {
                #expect(Upgrade.untouched(Upgrade.row(feed, s.id), s), "\(protection): S stays as it was")
                #expect(rows["s2"]?.count == 1 && rows["s2"]?.first?.id != s.id && feed.episodes.count == 3, "\(protection): its own row")
            }
        }
    }

    /// Makes S protected in exactly one way, its other state fresh: a row in one protecting table (inserted directly,
    /// as the membership test of that table), or one field of its state.
    static func protect(_ s: LibraryEpisode, _ protection: Protection, _ world: ParseUpgradeWorld) async throws {
        let date = Fixture.refreshed
        func field(_ change: @escaping @Sendable (inout EpisodeUserState) -> Void) async throws {
            try await world.store.updateEpisode(id: s.id, scope: .userState) { change(&$0.userState) }
        }
        func insert(_ sql: String) throws {
            let connection = try Fixture.Connection(world.url, readOnly: false)
            try connection.execute(sql)
        }
        switch protection {
        case .unprotected: break
        case .queue: try insert("INSERT INTO queue(position, episode_id) VALUES ((SELECT coalesce(max(position), -1) + 1 FROM queue), \(s.id))")
        case .playbackSession:
            let session = LibraryPlaybackSession(id: UUID(), episodeID: s.id, startPositionMilliseconds: 0, playedDurationWhenStarted: 0,
                                                 itemPlayState: .unplayed, status: .paused)
            let record = try FeedLibraryStore.encodeRecord(session).map { String(format: "%02x", $0) }.joined()
            try insert("INSERT OR REPLACE INTO playback_session(id, episode_id, record) VALUES (1, \(s.id), x'\(record)')")
        case .playbackSelection: try insert("INSERT OR REPLACE INTO playback_selection VALUES (1, \(s.id))")
        case .downloadJob:
            // The job's record carries its row's ID (the store checks they agree); the fixture already has jobs.
            let next = try ServerLibraryFixture.rows(at: world.url, "SELECT coalesce(max(id), 0) + 1 FROM download_jobs")
            let text = next.first?.first ?? nil
            let id = try #require(text.flatMap { Int64($0) })
            let job = LibraryDownloadJob(id: id, episodeID: s.id, source: "https://upgrade.example.invalid/protect/s.mp3",
                                         destination: world.root.appendingPathComponent("s.media"), enqueuedByDownload: false, createdAt: date,
                                         state: .waiting, attempts: 0, updatedAt: date, networkConstraint: .unmetered)
            let record = try FeedLibraryStore.encodeRecord(job).map { String(format: "%02x", $0) }.joined()
            try insert("INSERT INTO download_jobs(id, episode_id, source, active, record) VALUES (\(id), \(s.id), '\(job.source)', \(job.state.isActive ? 1 : 0), x'\(record)')")
        case .swipeUndo: try insert("INSERT INTO episode_swipe_undo(episode_id, operation_id) VALUES (\(s.id), 'op')")
        case .statisticsUnit: try insert("INSERT INTO statistics_units(episode_id, unit_id, played_ms) VALUES (\(s.id), 'unit', 60000)")
        case .playState: try await field { $0.playState = .played }
        case .favourite: try await field { $0.isFavorite = true }
        case .autoDownloadOff: try await field { $0.autoDownloadEnabled = false }
        case .position: try await field { $0.positionMilliseconds = 1_000 }
        case .playedDuration: try await field { $0.playedDurationMilliseconds = 1_000 }
        case .timeSpent: try await field { $0.timeSpentMilliseconds = 1_000 }
        case .lastPlayed: try await field { $0.lastPlayedTimeMilliseconds = 1_000 }
        case .history: try await field { $0.lastPlayedHistoryMilliseconds = 1_000 }
        case .completion: try await field { $0.playbackCompletionDate = date }
        case .localFile: try await field { $0.localFileURL = "/s.media" }
        case .downloaded: try await field { $0.isDownloaded = true }
        case .downloadDate: try await field { $0.downloadDate = date }
        case .playedHere: try await field { $0.playedHereMilliseconds = 1_000 }
        }
    }
}

/// What the reconciliation's state does through a library's lifecycle: both tables are the library
/// database's own and cascade with real row deletes; nothing else creates, copies or clears them. Each case starts from
/// a reconciled feed ("life" after refresh 1 and a restart: its audio row identified and keyed, its text item held in a
/// keyed conservative row, its text original still flagged), asserts that state, then exercises its event and checks
/// exactly which flags and keys remain, through a restart.
@Suite(.serialized) @MainActor struct StandaloneParseUpgradeLifecycleTests {
    typealias Fixture = ParseUpgradeFixture
    typealias Upgrade = StandaloneParseUpgradeTests
    typealias Key = ParseUpgradeWorld.Key

    /// The reconciled "life" feed: its stored rows (the schema-23 data's), the audio and text originals, the held row
    /// (nil if none was added), and the flags and keys as they stand (nil if the tables cannot be read).
    struct Reconciled {
        let stored: LibraryFeed
        let audio: LibraryEpisode
        let text: LibraryEpisode
        let held: LibraryEpisode?
        let flags: Set<Int64>?
        let keys: [Int64: Key]?
    }

    static func reconciled(_ world: ParseUpgradeWorld) async throws -> Reconciled {
        let stored = try world.base("life")
        let audioRows = stored.episodes.filter { $0.details.media != nil && $0.details.identifier == nil }
        let textRows = stored.episodes.filter { $0.details.media == nil }
        let audio = try #require(audioRows.first), text = try #require(textRows.first)
        try await world.restart()
        try await world.refresh("life", "refresh-1")
        try await world.restart()
        let feed = try await world.feed("life")
        let held = Upgrade.added(feed, stored).first { $0.details.media == nil }
        let state = Reconciled(stored: stored, audio: audio, text: text, held: held,
                               flags: try? world.flagged(stored.id), keys: try? world.keyValues(stored.id))
        // The precondition: the text original flagged; the audio row keyed as identified, the held row as conservative.
        let flags = try world.flagged(stored.id), keys = try world.keyValues(stored.id)
        let heldID = try #require(held?.id, "the held row")
        let audioKey = try #require(keys[audio.id]), heldKey = try #require(keys[heldID])
        #expect(flags == [text.id], "precondition: the text original is flagged")
        #expect(!audioKey.content.isEmpty && !audioKey.conservative, "precondition: the audio row is identified and keyed")
        #expect(!heldKey.content.isEmpty && heldKey.conservative, "precondition: the held row is keyed conservative")
        #expect(keys.count == 2, "precondition: two keyed rows")
        return state
    }

    /// The flags and keys are exactly the reconciled ones (minus `removed` rows).
    static func expectState(_ world: ParseUpgradeWorld, _ state: Reconciled, removed: Set<Int64> = [], _ label: String) throws {
        let flags = try #require(state.flags, "the reconciled flags")
        let keys = try #require(state.keys, "the reconciled keys")
        let expectedFlags = flags.subtracting(removed)
        let expectedKeys = keys.filter { !removed.contains($0.key) }
        let nowFlags = try world.flagged(state.stored.id), nowKeys = try world.keyValues(state.stored.id)
        #expect(nowFlags == expectedFlags, "\(label): the flags")
        #expect(nowKeys == expectedKeys, "\(label): the keys")
    }

    /// Switching to another library and back keeps the flags and keys; the reconciliation still runs (refresh 1 again:
    /// the audio row keeps its audio, the held item finds its row by its key, no second copy).
    @Test func switchingLibrariesKeepsTheFlagsAndTheReconciliationStillRuns() async throws {
        let world = try ParseUpgradeWorld()
        let state = try await Self.reconciled(world)
        try await world.store.close()
        let other = FileManager.default.temporaryDirectory.appendingPathComponent("ParseUpgradeOther-\(UUID())")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: other) }
        try await FeedLibraryStore(url: other.appendingPathComponent("library.sqlite")).close()
        try await world.restart()
        try Self.expectState(world, state, "switched back")
        try await world.refresh("life", "refresh-1")
        try await world.restart()
        let feed = try await world.feed("life")
        #expect(Upgrade.keepsAudioAndState(Upgrade.row(feed, state.audio.id), state.audio))
        #expect(Upgrade.untouched(Upgrade.row(feed, state.text.id), state.text), "the text original stays as stored")
        let added = Upgrade.added(feed, state.stored)
        #expect(added.count == 1, "the held item once, found by its key")
        try Self.expectState(world, state, "refreshed after switching back")
        await world.finish()
    }

    /// A state change or a deleted download file keeps every flag and key, through a restart.
    @Test func aStateOrFileChangeKeepsTheFlagsAndKeys() async throws {
        let world = try ParseUpgradeWorld()
        let state = try await Self.reconciled(world)
        try await world.store.markEpisodePlayed(episodeID: state.text.id, played: true)
        if let held = state.held { try await world.store.setFavorite(episodeID: held.id, favorite: true) }
        if let path = state.audio.userState.localFileURL { try FileManager.default.removeItem(atPath: path) }
        try await world.store.updateEpisode(id: state.audio.id, scope: .userState) { $0.userState.isDownloaded = false; $0.userState.localFileURL = nil }
        try Self.expectState(world, state, "after the changes")
        try await world.restart()
        try Self.expectState(world, state, "after the changes and a restart")
        await world.finish()
    }

    /// An Android backup of the reconciled library, restored into a new database: no flags and no keys, none inherited by
    /// reused episode IDs; the library it came from keeps its own, through a restart.
    @Test func aRestoredBackupHasNoReconciliationState() async throws {
        let world = try ParseUpgradeWorld()
        let state = try await Self.reconciled(world)
        let backup = world.root.appendingPathComponent("backup.db")
        let source = LibraryExportSource(contents: try await world.store.exportContents(), speeds: PlaybackSpeedPreferences(), credentials: [:])
        try source.databaseData().write(to: backup)
        let target = FileManager.default.temporaryDirectory.appendingPathComponent("ParseUpgradeRestore-\(UUID())")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: target) }
        let library = try AndroidDatabaseRestore.read(backup, staging: target.appendingPathComponent("staging"))
        let restored = try FeedLibraryStore(url: target.appendingPathComponent("library.sqlite"))
        try await restored.installRestoredLibrary(library, carrying: try await restored.restoreCarryOver())
        try await restored.close()
        let counts = try ServerLibraryFixture.rows(at: target.appendingPathComponent("library.sqlite"),
            "SELECT (SELECT count(*) FROM legacy_parse_episodes), (SELECT count(*) FROM episode_encounter_keys)")
        #expect(counts == [["0", "0"]], "the restored library has no flags and no keys")
        try await world.restart()
        try Self.expectState(world, state, "the library the backup came from")
        await world.finish()
    }

    /// Deleting the held row (keyed) and the text original (flagged) for real takes exactly their key and flag; the
    /// audio row's key stays; no dependent row is left, through a restart.
    @Test func deletingEpisodesTakesExactlyTheirFlagsAndKeys() async throws {
        let world = try ParseUpgradeWorld()
        let state = try await Self.reconciled(world)
        let deleted = [state.text.id] + (state.held.map { [$0.id] } ?? [])
        try await world.store.close()
        do {
            let connection = try Fixture.Connection(world.url, readOnly: false)
            try connection.execute("PRAGMA foreign_keys = ON")
            try connection.execute("DELETE FROM episodes WHERE id IN (\(deleted.map(String.init).joined(separator: ",")))")
        }
        try await world.restart()
        let feed = try await world.feed("life")
        let gone = feed.episodes.filter { deleted.contains($0.id) }
        #expect(gone.isEmpty, "the deleted rows are gone")
        #expect(Upgrade.keepsAudioAndState(Upgrade.row(feed, state.audio.id), state.audio))
        try Self.expectState(world, state, removed: Set(deleted), "after the deletes")
        let flags = try world.dependentRows("legacy_parse_episodes", deleted), keys = try world.dependentRows("episode_encounter_keys", deleted)
        #expect(state.held != nil && flags == 0 && keys == 0, "no dependent row is left")
        await world.finish()
    }

    /// Deleting the reconciled feed takes all its flags and keys, through a restart; subscribing again gives unflagged,
    /// unkeyed rows.
    @Test func deletingAFeedTakesItsReconciliationState() async throws {
        let world = try ParseUpgradeWorld()
        let state = try await Self.reconciled(world)
        let ids = state.stored.episodes.map(\.id) + (state.held.map { [$0.id] } ?? [])
        let deletion = FeedDeletionCoordinator(store: world.store, retirePlayback: { _ in }, retireDownloads: { _ in })
        try await deletion.delete(feedID: state.stored.id).value
        try await world.restart()
        let feeds = try await world.store.feeds()
        let left = feeds.filter { $0.id == state.stored.id }
        #expect(left.isEmpty, "the feed is gone")
        #expect(try world.flagged(state.stored.id).isEmpty && world.keyValues(state.stored.id).isEmpty)
        let flags = try world.dependentRows("legacy_parse_episodes", ids), keys = try world.dependentRows("episode_encounter_keys", ids)
        #expect(state.keys?.isEmpty == false && flags == 0 && keys == 0, "no dependent row is left")
        let fetched = try await FeedFetcher(transport: StaticBody(body: try Fixture.document("life", "record")))
            .fetch(FeedFetchRequest(source: Fixture.source("life")))
        guard case .updated(let feed) = fetched else { Issue.record("not fetched"); await world.finish(); return }
        let again = try await world.store.insert(feed)
        #expect(try world.flagged(again.id).isEmpty && world.keyValues(again.id).isEmpty, "new rows are neither flagged nor keyed")
        await world.finish()
    }

    private struct StaticBody: FeedHTTPTransport {
        let body: Data
        func send(_ request: URLRequest) async throws -> FeedHTTPResponse { FeedHTTPResponse(url: request.url!, status: 200, body: body) }
    }
}

/// A server library never has reconciliation state, against the real server.
@Suite(.serialized) struct StandaloneParseUpgradeServerLibraryTests {
    typealias Upgrade = StandaloneParseUpgradeTests

    /// A server library never has reconciliation state: both tables empty after its migration and after Force full
    /// synchronization's reprojection, against the real server (nothing seeded, nothing copied).
    @Test func aServerLibraryNeverHasReconciliationState() async throws {
        try await ExchangeWorld.run { world in
            let (a, _, _, _) = try await ServerExchangeFullSyncTests.world(world)
            func counts() throws -> [[String?]] {
                try ServerLibraryFixture.rows(at: a.location.database,
                    "SELECT (SELECT count(*) FROM legacy_parse_episodes), (SELECT count(*) FROM episode_encounter_keys)")
            }
            #expect(try counts() == [["0", "0"]], "after the migration")
            let report = await a.engine.forceFullSynchronization()
            #expect(report.reprojected && report.error == nil, "\(String(describing: report.error))")
            #expect(try counts() == [["0", "0"]], "after Force full synchronization")
        }
    }
}
