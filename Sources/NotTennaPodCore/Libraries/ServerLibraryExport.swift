import Foundation

/// What a server library's records say that its export writes as the server's export does (PROTOCOL §11.7), read in the
/// export's own read transaction. The phone's rows show its records; these are the values the rows do not hold as
/// the mapping writes them: an episode's exported date (its feed's date, else its registered occurrence's, else 0, never
/// the time the row was projected at), whether it has media and that media's address, size, type and duration, its
/// measured duration (zero included), its transcript as recorded, its registered occurrence (the export table), and a
/// podcast's feed type, funding and paging as recorded. Everything a person changes on the phone (listening, play
/// state, favourites, the queue, settings) is the rows', pending changes included.
///
/// A value comes from a record only once that record exists. Until then the phone's own value stands: an episode the
/// phone parsed or acted on before the server answered with its `identity` record exports as the phone shows it, and a
/// podcast before its `metadata` record with the type, funding and paging the phone parsed.
public struct ServerLibraryExportFacts: Sendable, Equatable {
    /// By local episode ID: every episode of the library whose server episode's `identity` record has arrived, except an
    /// episode merged into another (its row, while the player holds it, is the phone's own).
    public var episodes: [Int64: Episode]
    /// By local feed ID: every feed mapped to a server podcast.
    public var podcasts: [Int64: Podcast]

    public init(episodes: [Int64: Episode] = [:], podcasts: [Int64: Podcast] = [:]) {
        self.episodes = episodes; self.podcasts = podcasts
    }

    public struct Episode: Sendable, Equatable {
        /// The server's episode ID; an `e0:` ID is persisted, not derived from the occurrence (PROTOCOL §3.3).
        public var episodeID: String
        /// `identity.occurrence`'s members, NULL when absent.
        public var kind: String?, value: String?, guid: String?, enclosureURL: String?, title: String?
        public var publicationTime: Int64?
        /// Whether a `metadata` record exists: an episode its feed listed, which the server's catalog holds.
        public var hasMetadata: Bool
        /// `metadata.pub_date` when it is an integer.
        public var metadataDate: Int64?
        /// The episode's media: `metadata.media` when it is an object with a non-empty address; without a metadata record,
        /// the registered occurrence's non-empty enclosure. A metadata record without media is no media.
        public var media: Media?
        /// `measured_duration.duration_ms` whenever that record exists (a value that is not an integer counts as 0).
        public var measuredDuration: Int64?
        /// `metadata.transcript_type` and `transcript_url`.
        public var transcriptType: String?, transcriptURL: String?

        public struct Media: Sendable, Equatable {
            public var url: String
            /// `size`, a decimal string; another value counts as 0.
            public var size: Int64
            public var mimeType: String?
            /// `duration` when it is an integer.
            public var duration: Int64?
            public init(url: String, size: Int64, mimeType: String?, duration: Int64?) {
                self.url = url; self.size = size; self.mimeType = mimeType; self.duration = duration
            }
        }

        public init(episodeID: String, kind: String? = nil, value: String? = nil, guid: String? = nil, enclosureURL: String? = nil,
                    title: String? = nil, publicationTime: Int64? = nil, hasMetadata: Bool = false, metadataDate: Int64? = nil,
                    media: Media? = nil, measuredDuration: Int64? = nil, transcriptType: String? = nil, transcriptURL: String? = nil) {
            self.episodeID = episodeID; self.kind = kind; self.value = value; self.guid = guid; self.enclosureURL = enclosureURL
            self.title = title; self.publicationTime = publicationTime; self.hasMetadata = hasMetadata; self.metadataDate = metadataDate
            self.media = media; self.measuredDuration = measuredDuration
            self.transcriptType = transcriptType; self.transcriptURL = transcriptURL
        }

        /// The feed never dated it: the server's catalog dates it by its first observation, which the phone does not
        /// hold, so the phone writes the date it showed (PROTOCOL §11.7, "Known limitations").
        public var neverDated: Bool { hasMetadata && metadataDate == nil }

        /// The exported date: the feed's; for an episode the feed never dated, the date `shown`; for an episode no feed
        /// listed (a listening placeholder), its registered occurrence's, else 0.
        public func exportedDate(shown: Int64?) -> Int64 {
            if let metadataDate { return metadataDate }
            if hasMetadata { return shown ?? 0 }
            return publicationTime ?? 0
        }

        /// R-duration: the measured duration whenever recorded, else the media's, else 0.
        public var effectiveDuration: Int64 { measuredDuration ?? media?.duration ?? 0 }
    }

    public struct Podcast: Sendable, Equatable {
        /// `metadata.type`, `funding`, `paged` and `next_page_url`; nil until the `metadata` record arrives.
        public var metadata: FeedValues?
        public init(metadata: FeedValues? = nil) { self.metadata = metadata }
    }

    /// A feed's type, funding (as Android's payment links) and paging, as an export writes them.
    public struct FeedValues: Sendable, Equatable {
        public var type: String?
        public var paymentLinks: String?
        public var paged: Bool
        public var nextPageURL: String?
        public init(type: String?, paymentLinks: String?, paged: Bool, nextPageURL: String?) {
            self.type = type; self.paymentLinks = paymentLinks; self.paged = paged; self.nextPageURL = nextPageURL
        }

        /// As the phone parsed the feed.
        init(_ feed: LibraryFeed) {
            self.init(type: feed.sourceFeedType, paymentLinks: AndroidDatabaseBackup.paymentLinks(feed.metadata.funding.map { ($0.url, $0.content) }),
                      paged: feed.metadata.isPaged, nextPageURL: feed.metadata.nextPageURL)
        }
    }

    /// `feed`'s type, funding and paging in an export: as its podcast's `metadata` record holds them once that exists,
    /// else as the phone parsed them (a standalone library's always).
    static func feedValues(_ feed: LibraryFeed, _ facts: ServerLibraryExportFacts?) -> FeedValues {
        facts?.podcasts[feed.id]?.metadata ?? FeedValues(feed)
    }
}

extension FeedLibraryStore {
    /// The export facts of a server library (PROTOCOL §11.7), inside the caller's read transaction: one pass over the
    /// mapped episodes and podcasts, each record's few members read by SQLite (`json_extract` over all of them at once),
    /// never its show notes or chapters.
    func serverExportFacts() throws -> ServerLibraryExportFacts {
        var facts = ServerLibraryExportFacts()
        let episodePaths = "'$.pub_date', '$.media', '$.transcript_type', '$.transcript_url'"
        let rows = try database.rows("""
            SELECT n.local_id, n.episode_id, CAST(json_extract(CAST(i.value AS TEXT), '$.occurrence') AS TEXT),
                   m.value IS NOT NULL, json_extract(CAST(m.value AS TEXT), \(episodePaths)),
                   d.value IS NOT NULL, json_extract(CAST(d.value AS TEXT), '$.duration_ms')
            FROM ntp_episodes n
            JOIN ntp_records i ON i.entity = 'episode' AND i.id = n.episode_id AND i.field_group = 'identity' AND i.value IS NOT NULL
            LEFT JOIN ntp_records m ON m.entity = 'episode' AND m.id = n.episode_id AND m.field_group = 'metadata' AND m.value IS NOT NULL
            LEFT JOIN ntp_records d ON d.entity = 'episode' AND d.id = n.episode_id AND d.field_group = 'measured_duration' AND d.value IS NOT NULL
            WHERE n.local_id IS NOT NULL AND n.merged_into IS NULL
            """)
        for row in rows {
            guard let local = row[0].integer, let episodeID = row[1].text else { continue }
            let occurrence = try row[2].text.map { try ContractJSON.decode(Data($0.utf8)) }
            var episode = ServerLibraryExportFacts.Episode(
                episodeID: episodeID, kind: occurrence?["k"]?.stringValue, value: occurrence?["v"]?.stringValue,
                guid: occurrence?["guid"]?.stringValue, enclosureURL: occurrence?["enclosure_url"]?.stringValue,
                title: occurrence?["title"]?.stringValue, publicationTime: occurrence?["publication_time"]?.integerValue)
            if row[3].integer == 1 {
                episode.hasMetadata = true
                let members = try row[4].text.map { try ContractJSON.decode(Data($0.utf8)) }?.arrayValue ?? []
                func member(_ index: Int) -> ContractJSON? { index < members.count ? members[index] : nil }
                episode.metadataDate = member(0)?.integerValue
                if let media = member(1), media.objectValue != nil, let url = media["url"]?.stringValue, !url.isEmpty {
                    episode.media = .init(url: url, size: media["size"]?.stringValue.flatMap(Self.decimalSize) ?? 0,
                                          mimeType: media["mime_type"]?.stringValue, duration: media["duration"]?.integerValue)
                }
                episode.transcriptType = member(2)?.stringValue
                episode.transcriptURL = member(3)?.stringValue
            }
            // Without a metadata record the registered enclosure is the media: that address, size 0, no type or duration.
            if !episode.hasMetadata, let enclosure = episode.enclosureURL, !enclosure.isEmpty {
                episode.media = .init(url: enclosure, size: 0, mimeType: nil, duration: nil)
            }
            if row[5].integer == 1 { episode.measuredDuration = row[6].integer ?? 0 }
            facts.episodes[local] = episode
        }
        let podcasts = try database.rows("""
            SELECT p.feed_id, r.value IS NOT NULL, json_extract(CAST(r.value AS TEXT), '$.type', '$.funding', '$.paged', '$.next_page_url')
            FROM ntp_podcasts p
            LEFT JOIN ntp_records r ON r.entity = 'podcast' AND r.id = p.podcast_id AND r.field_group = 'metadata' AND r.value IS NOT NULL
            WHERE p.feed_id IS NOT NULL
            """)
        for row in podcasts {
            guard let feed = row[0].integer else { continue }
            var podcast = ServerLibraryExportFacts.Podcast()
            if row[1].integer == 1 {
                let members = try row[2].text.map { try ContractJSON.decode(Data($0.utf8)) }?.arrayValue ?? []
                func member(_ index: Int) -> ContractJSON? { index < members.count ? members[index] : nil }
                podcast.metadata = .init(type: member(0)?.stringValue,
                                         paymentLinks: AndroidDatabaseBackup.paymentLinks((member(1)?.arrayValue ?? []).map { ($0["url"]?.stringValue, $0["content"]?.stringValue) }),
                                         paged: member(2)?.boolValue == true, nextPageURL: member(3)?.stringValue)
            }
            facts.podcasts[feed] = podcast
        }
        return facts
    }

    /// A media size as PROTOCOL §9.4 records it: a decimal string of an integer; anything else is no size.
    static func decimalSize(_ text: String) -> Int64? {
        guard !text.isEmpty, text.utf8.allSatisfy({ (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) }) else { return nil }
        return Int64(text)
    }
}
