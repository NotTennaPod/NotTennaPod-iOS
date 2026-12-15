#if os(macOS)
import Foundation
import Testing
@testable import NotTennaPodCore

/// A server library's export before the server's records arrive (PROTOCOL §11.7): a value comes from the server's record
/// only once that record exists; until then the phone's own value stands, so an episode or podcast the phone parsed exports
/// as the phone shows it, and the file carries no export table while any of its episodes is unknown to the server.
@Suite(.serialized) struct ServerExportBeforeRecordsTests {
    typealias Fixture = ServerLibraryFixture

    /// A subscription parsed on the phone: an Atom feed with funding and paging, typed media and a transcript.
    static func parsed(count: Int = 3) -> FetchedFeed {
        var fetched = Fixture.fetched(count: count, atom: true)
        fetched.feed.funding = [FeedFunding(url: "https://example.test/donate", content: "Donate")]
        fetched.feed.isPaged = true
        fetched.feed.nextPageURL = "https://example.test/feed.xml?page=2"
        for index in fetched.feed.episodes.indices {
            fetched.feed.episodes[index].media?.mimeType = "audio/mpeg"
            fetched.feed.episodes[index].transcript = FeedTranscript(format: .vtt, url: "https://example.test/\(index).vtt")
        }
        fetched.recatalog()
        return fetched
    }

    static func source(_ fixture: Fixture) async throws -> LibraryExportSource {
        let identity = try await fixture.store.libraryIdentity().identity
        return try await LibraryExport.collect(identity: identity, root: fixture.directory,
                                               open: .init(store: fixture.store, identity: identity, speeds: .init()),
                                               vault: fixture.vault, gate: LibraryGate())
    }

    /// Each episode's item and media row as the file holds them, and as the phone shows the episode.
    static func episodeRows(_ source: LibraryExportSource, file: URL) throws -> (file: [String], shown: [String]) {
        let ids = AndroidDatabaseBackup.ItemIDs(feeds: source.feeds, units: source.contents.statisticsUnits, blocks: true)
        let db = try BackupSQLite(url: file, create: false)
        defer { try? db.close() }
        var written: [String] = [], shown: [String] = []
        for episode in source.feeds.flatMap(\.episodes) {
            let item = try #require(ids.item[episode.id])
            let row = try db.rows("""
                SELECT i.pubDate, i.item_identifier, i.podcastindex_transcript_type, i.podcastindex_transcript_url,
                       m.download_url, m.filesize, m.mime_type, m.duration, m.position
                FROM FeedItems i LEFT JOIN FeedMedia m ON m.feeditem = i.id WHERE i.id = ?
                """, [.integer(item)])
            written.append(row.map { $0.map(\.described).joined(separator: " ") }.joined(separator: " | "))
            let details = episode.details, media = details.media
            let values: [BackupSQLite.Value] = [
                .integer(details.publicationDate.map(AndroidDatabaseBackup.milliseconds) ?? 0), .text(details.identifier),
                .text(details.transcript?.format.rawValue), .text(details.transcript?.url),
                .text(media?.url), media.map { .integer($0.size) } ?? .null, .text(media?.mimeType),
                media.map { .integer(Int64($0.durationMilliseconds)) } ?? .null,
                media.map { _ in .integer(Int64(episode.userState.positionMilliseconds)) } ?? .null,
            ]
            shown.append(values.map(\.described).joined(separator: " "))
        }
        return (written, shown)
    }

    /// Episodes the phone parsed (a subscription's, and one a later refresh found), one of them listened to, before the
    /// server answers with their identity records: each exports with its own date, GUID, transcript and media, and the
    /// file has no export table (a row it could not describe would make every import ignore the table).
    @Test func episodesTheServerHasNotAnsweredExportAsThePhoneShowsThem() async throws {
        let fixture = try await Fixture()
        defer { Task { await fixture.close() } }
        let store = fixture.store
        let registered = try await fixture.subscribeRegistered(Self.parsed())
        _ = try await store.applyRefresh(Self.parsed(count: 4), feedID: registered.feed.id)
        let episodes = try #require(try await store.feeds().first { $0.id == registered.feed.id }).episodes
        #expect(episodes.count == 4)
        let listened = try #require(episodes.first { $0.details.identifier == "guid-2" }).id
        let found = try #require(episodes.first { $0.details.identifier == "guid-4" }).id
        let session = try await store.beginPlayback(episodeID: listened)
        _ = try await store.recordPlaybackIntent(sessionID: session.id, positionMilliseconds: 10_000, durationMilliseconds: 600_000,
                                                 baseline: UUID(), intentional: true, now: Date())
        _ = try await store.recordPlayback(sessionID: session.id, sample: PlaybackSample(positionMilliseconds: 45_000,
                                                                                          durationMilliseconds: 600_000, status: .paused))
        // The refresh's find and the listened episode are mapped to server episodes whose identity has not arrived.
        for local in [found, listened] { #expect(try fixture.wireID(local) != nil) }
        #expect(try fixture.rows("SELECT count(*) FROM ntp_records WHERE entity = 'episode'") == [["0"]])

        let source = try await Self.source(fixture)
        let file = fixture.directory.appendingPathComponent("export.db")
        try source.databaseData().write(to: file)
        #expect(try ExportComparison.exportTable(file) == nil)
        let rows = try Self.episodeRows(source, file: file)
        #expect(rows.file == rows.shown)
        #expect(rows.shown.contains { $0.contains("45000") }, "the listened episode keeps its position")
    }

    /// A podcast the phone subscribed to and parsed, its registration answered but its `metadata` record not yet arrived,
    /// exports its own feed type, funding and paging, in the database and in OPML.
    @Test func aPodcastBeforeItsMetadataRecordExportsAsThePhoneParsedIt() async throws {
        let fixture = try await Fixture()
        defer { Task { await fixture.close() } }
        let registered = try await fixture.subscribeRegistered(Self.parsed())
        #expect(try fixture.rows("SELECT count(*) FROM ntp_podcasts WHERE feed_id = \(registered.feed.id)") == [["1"]])
        #expect(try fixture.rows("SELECT count(*) FROM ntp_records WHERE entity = 'podcast' AND field_group = 'metadata'") == [["0"]])

        let source = try await Self.source(fixture)
        let file = fixture.directory.appendingPathComponent("export.db")
        try source.databaseData().write(to: file)
        let db = try BackupSQLite(url: file, create: false)
        let feed = try db.rows("SELECT type, payment_link, is_paged, next_page_link FROM Feeds").map { $0.map(\.described) }
        try db.close()
        #expect(feed == [["\"atom\"", "\"https://example.test/donate\u{1F}Donate\"", "1", "\"https://example.test/feed.xml?page=2\""]])
        let opml = String(decoding: try source.opmlData(createdAt: Fixture.now, timeZone: TimeZone(secondsFromGMT: 0)!), as: UTF8.self)
        #expect(opml.contains("type=\"atom\""), "\(opml)")
    }

    /// An episode the phone parsed and then queued: the server registers it and answers with its `identity` record alone
    /// (an episode action publishes no `metadata` record). The phone still shows the transcript and media (size, type and
    /// duration) it parsed, and the export writes them, never the registered enclosure alone.
    @Test func anEpisodeWhoseIdentityArrivedBeforeItsMetadataExportsAsThePhoneShowsIt() async throws {
        let fixture = try await Fixture()
        defer { Task { await fixture.close() } }
        let store = fixture.store
        let registered = try await fixture.subscribeRegistered(Self.parsed())
        let queued = try #require(registered.feed.episodes.first { $0.details.identifier == "guid-1" })
        let before = try fixture.outboxCount()
        _ = try await store.enqueue([queued.id])
        // The server registers the episode with the occurrence its fact carries, and publishes that as its identity.
        let add = try #require(try fixture.newFacts(after: before).first { $0.type == "queue.add" })
        let ref = try #require(add.payload["members"]?.arrayValue?.first?["episode"])
        let episode = try #require(ref["episode_id"]?.stringValue), occurrence = try #require(ref["occurrence"])
        let enclosure = try #require(queued.details.media?.url)
        #expect(occurrence["enclosure_url"]?.stringValue == enclosure)
        let applier = try await ServerProjectionUnitTests.Applier(fixture)
        _ = try await applier.apply([ServerRecord(entity: "episode", id: episode, fieldGroup: "identity",
                                                  value: .object(["podcast_id": .string(registered.podcast), "occurrence": occurrence]))])
        #expect(try fixture.wireID(queued.id) == episode)
        #expect(try fixture.rows("SELECT count(*) FROM ntp_records WHERE entity = 'episode' AND field_group = 'metadata'") == [["0"]])

        // The phone shows what it parsed, on the same row.
        let shown = try #require(try await store.episode(id: queued.id))
        #expect(shown.details.transcript == FeedTranscript(format: .vtt, url: "https://example.test/0.vtt"))
        #expect(shown.details.media.map { [$0.url, "\($0.size)", $0.mimeType ?? "", "\($0.durationMilliseconds)"] }
                == [enclosure, "1000", "audio/mpeg", "600000"])
        #expect(try await store.feeds().flatMap(\.episodes).count == 3, "no row of its own for the identity")

        let source = try await Self.source(fixture)
        let file = fixture.directory.appendingPathComponent("export.db")
        try source.databaseData().write(to: file)
        let rows = try Self.episodeRows(source, file: file)
        #expect(rows.file == rows.shown)
        let index = try #require(source.feeds.flatMap(\.episodes).firstIndex { $0.id == queued.id })
        #expect(rows.file[index].contains("\"https://example.test/0.vtt\" \"\(enclosure)\" 1000 \"audio/mpeg\" 600000"), "\(rows.file[index])")
    }

    /// An episode merged into another, its row held for the player, is never described as an episode of its own: the
    /// file carries no export table while that row is in it, and the row exports as the phone shows it.
    @Test func aMergedEpisodeHeldForThePlayerIsNotAnEpisodeOfItsOwn() async throws {
        let fixture = try await Fixture()
        defer { Task { await fixture.close() } }
        let store = fixture.store
        let (_, podcast, _, wire) = try await ServerMergeTests.registered(fixture)
        let merged = try #require(try await store.feeds().flatMap(\.episodes).first { $0.details.identifier == "guid-2" })
        _ = try await store.beginPlayback(episodeID: merged.id)
        try await store.retireEverythingForTesting()
        // Every other episode the server knows, so only the merged one decides whether the file has the table.
        let applier = try await ServerProjectionUnitTests.Applier(fixture)
        _ = try await applier.apply(["guid-1", "guid-3", "guid-4"].map { ServerMergeTests.identity(wire[$0]!, podcast: podcast, guid: $0) }
                                + [ServerMergeTests.identity(wire["guid-2"]!, podcast: podcast, guid: "guid-2", mergedInto: wire["guid-1"]!)])
        #expect(try await store.episode(id: merged.id) != nil, "held for the player")

        let source = try await Self.source(fixture)
        let file = fixture.directory.appendingPathComponent("export.db")
        try source.databaseData().write(to: file)
        #expect(try ExportComparison.exportTable(file) == nil)
        let rows = try Self.episodeRows(source, file: file)
        let index = try #require(source.feeds.flatMap(\.episodes).firstIndex { $0.id == merged.id })
        #expect(rows.file[index] == rows.shown[index])
    }
}
#endif
