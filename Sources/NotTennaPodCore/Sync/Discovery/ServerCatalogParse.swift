import Foundation

/// A refresh's parse at record level (PROTOCOL §9.4), what a server library observes and identifies items by: the
/// podcast `metadata` record's fields and, per item in feed order, its identity evidence and the episode `metadata`
/// record's fields (without `revision` and `fetch_time`; every string without URL userinfo). Its items are the items
/// of the `ParsedFeed` the refresh stores, index for index.
///
/// Every fetch for a server library, its subscription's too, parses with the parity parse, which produces these values
/// directly (`init(parity:)`); a fetch without them is refused there (`FetchedFeed.serverCatalog`). A first population is
/// observed once its podcast's first canonical metadata arrives or its wait ends, never filed (PROTOCOL §9.4).
public struct ServerCatalogParse: Equatable, Sendable {
    public struct Item: Equatable, Sendable {
        public var evidence: ServerItemEvidence
        /// The episode `metadata` record fields.
        public var fields: ContractJSON
        /// The fields' hash (`ntp_observed.parse_hash`) and canonical bytes, made with the parse, before the store
        /// compares, keeps (a deferred observation) or sends it; an unserializable record has
        /// none and is never sent.
        public let hash: String
        let canonical: [UInt8]
        public init(evidence: ServerItemEvidence, fields: ContractJSON) {
            self.evidence = evidence; self.fields = fields
            if let bytes = try? fields.canonicalBytes() {
                hash = ContractIdentity.sha256Hex(bytes); canonical = bytes
            } else {
                hash = ""; canonical = []
            }
        }

        /// Whether the item has an enclosure: a playable discovery (PROTOCOL §9.4); without one it is catalog-only.
        var isPlayable: Bool { (fields["media"]?["url"]?.stringValue).map { !$0.isEmpty } ?? false }
    }

    /// The podcast `metadata` record fields.
    public var feedFields: ContractJSON
    public var items: [Item]
    public let feedHash: String
    let feedCanonical: [UInt8]

    public init(feedFields: ContractJSON, items: [Item]) {
        self.feedFields = feedFields; self.items = items
        feedCanonical = (try? feedFields.canonicalBytes()) ?? []
        feedHash = feedCanonical.isEmpty ? "" : ContractIdentity.sha256Hex(feedCanonical)
    }

    /// The parser version a server library's observations declare (PROTOCOL §9.4): the parity parse's.
    static let parserVersion = ParityFeedParser.version
}

/// The canonical `metadata` records of PROTOCOL §9.4 as a parse is compared with them (their fields are the parity
/// parse's, `ParityFeed.podcastFields` and `ParityItem.episodeFields`).
enum ServerCatalogRecords {
    /// The fields of a canonical `metadata` record (its value without `revision` and `fetch_time`), to compare with a
    /// parse.
    static func fields(ofCanonical record: ContractJSON?) -> ContractJSON? {
        guard case .object(var object)? = record else { return nil }
        object["revision"] = nil
        object["fetch_time"] = nil
        return .object(object)
    }
}
