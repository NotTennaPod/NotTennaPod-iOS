import Foundation
@testable import NotTennaPodCore

/// The record-level parse (PROTOCOL §9.4) of a fetch a test builds by hand, which a server library needs of every fetch
/// (its own fetches make it with the parity parse). Compiled into the host tests and the view tests.
enum HandBuiltFetch {
    /// A hand-built feed's record-level parse (PROTOCOL §9.4): the test's `ParsedFeed` mapped onto the record values, where
    /// a server library's own fetch makes them with the parity parse (`FetchedFeed.catalog`). GUIDs and enclosures, which
    /// identify episodes, are the feed's own.
    static func catalog(for feed: ParsedFeed) -> ServerCatalogParse {
        func text(_ value: String?) -> ContractJSON { value.map { .string(ContractURL.stripUserinfo($0)) } ?? .null }
        let feedFields: ContractJSON = [
            "title": text(feed.title), "description": text(feed.description), "author": text(feed.author),
            "language": text(feed.language), "link": text(feed.link), "image_url": text(feed.imageURL),
            "type": .string(feed.format.rawValue),
            "funding": .array(feed.funding.map { ["url": text($0.url), "content": text($0.content)] }),
            "paged": .bool(feed.isPaged), "next_page_url": text(feed.nextPageURL),
        ]
        let items = feed.episodes.map { episode in
            catalogItem(episode, publicationTime: episode.publicationDate.map { Int64(($0.timeIntervalSince1970 * 1_000).rounded(.down)) },
                        atom: feed.format == .atom)
        }
        return ServerCatalogParse(feedFields: feedFields, items: items)
    }

    /// One item of a parse as the record values map it: `publicationTime` is the item's own date (nil: none), which a
    /// stored row cannot tell apart from the refresh time it was given.
    static func catalogItem(_ episode: ParsedEpisode, publicationTime date: Int64?, atom: Bool) -> ServerCatalogParse.Item {
        func text(_ value: String?) -> ContractJSON { value.map { .string(ContractURL.stripUserinfo($0)) } ?? .null }
        var media: ContractJSON = .null
        if let parsed = episode.media, let url = parsed.url, !url.isEmpty {
            media = ["url": .string(ContractURL.stripUserinfo(url)), "size": .string(String(parsed.size)),
                     "mime_type": text(parsed.mimeType), "duration": .integer(Int64(max(0, parsed.durationMilliseconds)))]
        }
        let chapters: ContractJSON = episode.chapters.map { list in
            .array(list.map { ["start": .string(String($0.startMilliseconds)), "title": text($0.title), "link": text($0.link),
                               "image_url": text($0.imageURL)] })
        } ?? .null
        let fields: ContractJSON = [
            "title": text(episode.title), "description": text(episode.description), "link": text(episode.link),
            "pub_date": date.map(ContractJSON.integer) ?? .null, "image_url": text(episode.imageURL),
            "payment_link": text(episode.paymentLink), "media": media, "chapters": chapters,
            "chapter_url": text(episode.chapterURL), "transcript_url": text(episode.transcript?.url),
            "transcript_type": text(episode.transcript?.format.rawValue), "social_interact_url": text(episode.socialInteractionURL),
        ]
        return .init(evidence: ServerItemEvidence(guid: episode.identifier, enclosureURL: episode.media?.url, publicationTime: date,
                                                  title: episode.title, atom: atom),
                     fields: fields)
    }
}

extension FetchedFeed {
    /// This hand-built fetch with its record-level parse made from `feed` as it is now (`HandBuiltFetch.catalog(for:)`),
    /// unless it has one: what a server library needs of a fetch. Taken where the fetch reaches the store, after any change
    /// to `feed`.
    var cataloged: FetchedFeed {
        var copy = self
        if copy.catalog == nil { copy.catalog = HandBuiltFetch.catalog(for: feed) }
        return copy
    }

    /// The record-level parse made again from `feed`, after a test changed it.
    mutating func recatalog() { catalog = HandBuiltFetch.catalog(for: feed) }

    /// This hand-built fetch as `store`'s own fetch makes it: with its record-level parse (made from `feed` as it is now) in
    /// a server library, without one in a standalone library.
    func asFetched(by store: FeedLibraryStore) async -> FetchedFeed {
        var copy = self
        copy.catalog = store.isServerLibrary ? HandBuiltFetch.catalog(for: feed) : nil
        return copy
    }
}
