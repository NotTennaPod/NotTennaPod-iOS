import Foundation

/// A server library's record-level parse: its record values are what the library observes and identifies items by; the
/// same parse (`ParsedFeed(parity:)`) is what its rows show until the canonical metadata arrives.
extension ServerCatalogParse {
    public init(parity feed: ParityFeed) {
        let atom = feed.type.map { $0 == "atom" } ?? false
        self.init(feedFields: .object(feed.podcastFields), items: feed.items.map { item in
            Item(evidence: ServerItemEvidence(guid: item.guid, enclosureURL: item.media?.url, publicationTime: item.pubDate,
                                              title: item.title, atom: atom),
                 fields: .object(item.episodeFields))
        })
    }
}
