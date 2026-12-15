import Foundation

/// The day-to-day protocol-2 exchange (PROTOCOL §17.1, §17.8, §17.9, §17.11): the version both sides speak, the stamp each
/// pull or snapshot brings, and the reconnection after `history_expired`. Against a protocol-1 server none of it runs:
/// nothing here is written and no request carries a protocol-2 member.
extension ServerSyncEngine {
    /// At each exchange: the version the transport speaks with the server. A library's first protocol-2 exchange sets its
    /// fork floor at its cursor (PROTOCOL §17.18); from then on it records each pulled commit's keys and seal.
    func negotiateProtocol() async throws {
        protocolVersion = try await transport.protocolVersion()
        guard speaksProtocol2, let cursor = try await store.serverExchangeState().cursor else { return }
        try archive.beginProtocol2(at: cursor)
    }

    /// The library's latest `sync_stamp`, presented on every protocol-2 sync request (PROTOCOL §17.9: the server checks it on
    /// the checked ones).
    func stampMember(_ body: inout ContractObject) throws {
        guard speaksProtocol2, let stamp = try archive.protocol2Value(.syncStamp) else { return }
        body["sync_stamp"] = stamp
    }

    /// Stores the stamp a pull or snapshot brought, once what it carried is committed locally (PROTOCOL §17.8), with the
    /// horizon. A pending reconnection ends with the first one after its changes were merged (PROTOCOL §17.9 step 4): its
    /// consent ends and the log says what it did. (A push still on its way when the stamp arrives keeps it open, so its
    /// changes are merged under it and the log never says nothing was waiting.)
    func noteStamp(_ stamp: ContractJSON?, horizon: ContractJSON?) async throws {
        guard speaksProtocol2, let stamp, stamp.objectValue != nil else { return }
        try archive.setProtocol2Value(.syncStamp, stamp)
        if let horizon, horizon != .null { try archive.setProtocol2Value(.horizon, horizon) }
        guard let reconnection = try archive.reconnection(), try await store.serverUnsentChanges() == 0 else { return }
        if var consent = try archive.staleConsent(), consent.mergeAll {
            consent.mergeAll = false
            try archive.setStaleConsent(consent)
        }
        try archive.setReconnection(nil)
        log("reconnected", ServerReconnection(expired: reconnection.expired, unsent: reconnection.merged)
            .logLine(merged: reconnection.merged, device: installations?.device.model ?? "iPhone"))
    }

    /// The recovery floor a pull that reached the head carried (a compacted account's): pruned on once its commits are applied.
    func notePulledFloor(_ floor: ContractJSON?) throws {
        guard speaksProtocol2, let value = floor?["recovery_floor"], value.arrayValue?.count == 2 else { return }
        try archive.setProtocol2Value(.pulledFloor, value)
    }

    /// Pruning (PROTOCOL §17.18), once the live cursor has reached the recovery floor a pull carried (apply first, then prune):
    /// the archive entries, edges and history rows of the nodes `ServerArchive.prunable` allows go (the clears and resets still
    /// held extend their uncovered lists first), in bounded batches; then those nodes' publications are cleared, so no later
    /// pruning reads them again (what it reads is what crossed the floor since, and what the outbox held back); then the floor
    /// counts as applied (the next pull's `pruned_through`). An interruption between the steps only has a node checked again.
    /// Never during this library's recovery, and never against a protocol-1 server (no floor is kept from one,
    /// `notePulledFloor`); a library that is not open runs no exchange, so it never prunes.
    func pruneOnAppliedFloor() async throws {
        guard let pulled = try archive.protocol2Value(.pulledFloor)?.arrayValue,
              let epoch = pulled.first?.integerValue, let floor = pulled.last?.integerValue,
              let live = try await store.serverExchangeState().cursor, (live.epoch, live.seq) >= (epoch, floor) else { return }
        if let recovery = try await store.serverRecovery(), !recovery.finished { return }
        if let applied = try archive.appliedRecoveryFloor(), (applied.epoch, applied.seq) >= (epoch, floor) {
            try archive.setProtocol2Value(.pulledFloor, nil)
            return
        }
        let bounds = try await store.serverPruneBounds(through: floor)
        let going = ServerArchive.prunable(bounds.nodes, floor: floor, oldestOutboxClock: bounds.oldestOutboxClock, named: bounds.named)
        let pruned = try archive.prune(going, floor: floor)
        try await store.notePrunedServerNodes(going)
        try archive.applyRecoveryFloor(epoch: epoch, seq: floor, cursor: live.seq)
        try archive.setProtocol2Value(.pulledFloor, nil)
        if pruned > 0 { log("prune", "\(pruned) entries published at or before \(floor) pruned") }
    }

    /// `410 history_expired` (PROTOCOL §17.9): the library reconnects by itself. Until a fresh stamp every push carries `merge`
    /// consent for what it carries (it is not checked), and the catch-up is a reconnect pull while the cursor is served or a
    /// `state` snapshot from it otherwise. Kept in the archive, so the reconnection resumes after any interruption. Nothing is
    /// asked; outbox entries the server consumed are answered from their slots when pushed again.
    func beginReconnection(_ expired: ServerHistoryExpired) throws {
        var consent = try archive.staleConsent() ?? ServerStaleConsent()
        consent.mergeAll = true
        try archive.setStaleConsent(consent)
        // A later answer during a reconnection (its reconnect pull met a log floor compaction raised, PROTOCOL §17.10): the
        // reconnection goes on, with what it merged and its words, from the newer floor, so the catch-up reads where the
        // server serves from now.
        var reconnection = try archive.reconnection() ?? ServerPendingReconnection(expired: expired, merged: 0)
        reconnection.expired.floorSeq = max(reconnection.expired.floorSeq, expired.floorSeq)
        try archive.setReconnection(reconnection)
        log("reconnecting", "HTTP 410 history_expired \(expired.reason.rawValue)")
    }

    /// Changes a reconnection's push had accepted: the log line counts them.
    func noteReconnectionMerged(_ count: Int) throws {
        guard count > 0, var reconnection = try archive.reconnection() else { return }
        reconnection.merged += count
        try archive.setReconnection(reconnection)
    }
}

/// A reconnection in progress (`protocol2_state.reconnection`): the server's answer and the changes merged so far.
struct ServerPendingReconnection: Equatable, Sendable {
    var expired: ServerHistoryExpired
    var merged: Int
}

extension ServerArchive {
    func reconnection() throws -> ServerPendingReconnection? {
        guard let json = try protocol2Value(.reconnection), let expired = ServerHistoryExpired(body: json) else { return nil }
        return ServerPendingReconnection(expired: expired, merged: Int(json["merged"]?.integerValue ?? 0))
    }

    func setReconnection(_ reconnection: ServerPendingReconnection?) throws {
        try setProtocol2Value(.reconnection, reconnection.map { pending in
            var body: ContractObject = ["error": "history_expired", "reason": .string(pending.expired.reason.rawValue),
                                        "floor_seq": .integer(pending.expired.floorSeq), "window_days": .integer(Int64(pending.expired.windowDays)),
                                        "install_watermark": .integer(pending.expired.installWatermark), "merged": .integer(Int64(pending.merged))]
            body["days"] = pending.expired.days.map { .integer(Int64($0)) }
            body["away_days"] = pending.expired.awayDays.map { .integer(Int64($0)) }
            body["unavailable_days"] = pending.expired.unavailableDays.map { .integer(Int64($0)) }
            return .object(body)
        })
    }
}

extension ServerDevice {
    /// The device's kind as the Synchronization log names it ("iPhone", "iPad"): its name without the app's.
    var model: String { name.hasPrefix("NotTennaPod on ") ? String(name.dropFirst("NotTennaPod on ".count)) : name }
}

extension FeedLibraryStore {
    /// What pruning on a floor reads of the live library (PROTOCOL §17.18): each known node published at or before `floor` that
    /// no pruning passed yet (its publication position, wherever its evidence arrived: a pulled commit, a snapshot's seals, a
    /// later re-publication; this library's own facts once pulled back), oldest first, with its knowledge clock; the clock at
    /// which the oldest outbox entry was authored; and every node an outbox entry names (a pending restore names its removal).
    func serverPruneBounds(through floor: Int64) throws -> (nodes: [(id: String, publication: Int64, clock: Int64)], oldestOutboxClock: Int64?,
                                                            named: Set<String>) {
        let nodes = try database.rows("SELECT node_id, publication_seq, knowledge_clock FROM ntp_nodes WHERE publication_seq <= ? ORDER BY publication_seq, knowledge_clock, node_id",
                                      [.integer(floor)]).compactMap { row -> (id: String, publication: Int64, clock: Int64)? in
            guard let id = row[0].text, let publication = row[1].integer, let clock = row[2].integer else { return nil }
            return (id, publication, clock)
        }
        // The outbox drives the join (a lookup a node), never a read of every node.
        let oldest = try database.rows("SELECT min(n.knowledge_clock) FROM ntp_outbox o CROSS JOIN ntp_nodes n ON n.node_id = o.op_id").first?.first?.integer
        return (nodes, oldest, try serverOutboxNames().names)
    }

    /// Nodes a pruning passed (PROTOCOL §17.18): their publications are cleared, so pruning never reads them again (a later
    /// publication of one sets it anew). Their rows stay: a dependency's presence is still known.
    func notePrunedServerNodes(_ nodes: [String]) throws {
        guard !nodes.isEmpty else { return }
        try database.transaction {
            for chunk in Self.chunks(nodes) {
                try database.execute("UPDATE ntp_nodes SET publication_seq = NULL WHERE node_id IN (SELECT value FROM json_each(?))",
                                     [.text(ContractJSON.array(chunk.map(ContractJSON.string)).canonicalText)])
            }
        }
    }

    /// The nodes published after `seq` this library knows of (PROTOCOL §17.14: what a recovery from a fork at `seq` inventories),
    /// wherever their evidence arrived: a fact recovered after a restore is published on the restored timeline later than its
    /// receipt.
    func serverNodes(publishedAfter seq: Int64) throws -> Set<String> {
        Set(try database.rows("SELECT node_id FROM ntp_nodes WHERE publication_seq > ?", [.integer(seq)]).compactMap { $0[0].text })
    }

    /// The publication positions a snapshot's seals give (PROTOCOL §17.10: each seal names its commit's members): each member
    /// at its seal's `seq`, the latest when a member is in more than one.
    static func sealPublications(_ seals: [(seq: Int64, seal: ContractJSON?)]) -> [String: Int64] {
        var positions: [String: Int64] = [:]
        for (seq, seal) in seals {
            for member in seal?["members"]?.arrayValue ?? [] {
                guard let id = member["id"]?.stringValue else { continue }
                positions[id] = max(positions[id] ?? seq, seq)
            }
        }
        return positions
    }

    /// Records the publication positions of `nodes` (causal nodes a snapshot carried, by `sealPublications`): a known node
    /// takes its position; one this library didn't know (a full snapshot's evidence) joins the known nodes at the current
    /// knowledge clock, off the frontier (the snapshot's frontier is set apart). One transaction.
    func recordServerPublications(_ nodes: [String: Int64]) throws {
        try database.transaction { try Self.recordServerPublications(nodes, in: database) }
    }

    static func recordServerPublications(_ nodes: [String: Int64], in database: LibrarySQLite) throws {
        let clock = try database.scalar("SELECT knowledge_clock FROM ntp_library WHERE id = 1")
        for (id, seq) in nodes {
            try database.execute("INSERT INTO ntp_nodes(node_id, knowledge_clock, publication_seq, frontier, kind) VALUES (?, ?, ?, 0, 'pulled') ON CONFLICT(node_id) DO UPDATE SET publication_seq = excluded.publication_seq",
                                 [.text(id), .integer(clock), .integer(seq)])
        }
    }
}
