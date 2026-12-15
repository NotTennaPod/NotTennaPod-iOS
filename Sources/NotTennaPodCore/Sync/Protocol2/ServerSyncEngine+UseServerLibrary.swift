import Foundation

extension FeedLibraryStore {
    /// The unsent changes (`ServerUnsent`) as Use the server's library lists them (PROTOCOL §17.9): each with its fact's type
    /// and payload, and the podcast's name when it names one (`serverPodcastName`; a subscription's registration has its own
    /// feed, else its address).
    func serverDiscardChanges() throws -> [ServerDiscardSummary.Change] {
        var changes: [ServerDiscardSummary.Change] = []
        for row in try database.rows("SELECT op_id, source FROM (\(ServerUnsent.rows))") {
            guard let op = row[0].text, let source = row[1].text else { continue }
            let fact: ContractJSON?, registration: String?
            switch source {
            case "draft":
                let draft = try database.rows("SELECT template, registration_op FROM ntp_drafts WHERE op_id = ?", [.text(op)]).first
                fact = try draft?[0].data.map { try ContractJSON.decode($0) }
                registration = draft?[1].text
            case "parked":
                fact = try database.rows("SELECT fact FROM ntp_retained WHERE op_id = ?", [.text(op)]).first?[0].data.map { try ContractJSON.decode($0) }
                registration = op
            default:
                fact = try database.rows("SELECT fact FROM ntp_outbox WHERE op_id = ?", [.text(op)]).first?[0].data.map { try ContractJSON.decode($0) }
                registration = op
            }
            guard let fact, let type = fact["type"]?.stringValue else { throw ServerRecordingError.corruptState("unsent \(op)") }
            let podcast = fact["targets"]?.arrayValue?.first(where: { $0["entity"]?.stringValue == "podcast" })?["id"]?.stringValue
            let registered = try registration.flatMap {
                try database.rows("SELECT feed_id, feed_url, podcast_id FROM ntp_registrations WHERE op_id = ?", [.text($0)]).first
            }
            let name = try serverPodcastName(podcast: podcast ?? registered?[2].text, feed: registered?[0].integer)
                ?? registered?[1].text.map(ContractURL.stripUserinfo)
            changes.append(.init(op: op, type: type, payload: fact["payload"] ?? .null, podcastTitle: name, targets: fact["targets"]?.arrayValue ?? []))
        }
        return changes
    }
}

extension ServerSyncEngine {
    /// Use the server's library's confirmation (PROTOCOL §17.9): what it would discard now. Nil when nothing is unsent.
    public func discardSummary() async -> ServerDiscardSummary? {
        guard let changes = try? await store.serverDiscardChanges(), !changes.isEmpty else { return nil }
        return ServerDiscardSummary(changes)
    }
}
