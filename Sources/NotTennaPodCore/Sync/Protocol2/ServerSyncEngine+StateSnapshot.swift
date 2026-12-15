import Foundation

/// A reconnection's `state` snapshot (PROTOCOL §17.9 step 3, §17.11): asked from the library's cursor, downloaded page by page
/// into `staging/state/` (resumed after any interruption, the `202` while the server builds it waited out as a busy
/// server), verified, then activated within this library. Activation is one live step; nothing changes before it:
/// - **a delta** is what changed after the cursor: its records and removals, the evidence published since and the slots of
///   this installation the server consumed through the snapshot's `install_watermark` become one pending unit over the
///   cursor (`ServerCommit.predecessor`), applied as any pulled commit is: bounded, paced while audio plays, the playing
///   episode's own rows held to the next pause, its nodes joining the known frontier, the consumed outbox entries retired.
/// - **a full snapshot** replaces the base by the base switch a recovery and Force full synchronization use
///   (`publishReprojection`), carrying what the switch changes besides: the known frontier becomes the server's and the
///   consumed outbox entries retire, in the publication's transaction. Its items are read from disk, never held.
/// Once the live cursor is the snapshot's head the activation finishes (`finishStateActivation`, also after an
/// interruption): the archive records the snapshot's seals and keys for a later fork, then its stamp, which ends the
/// reconnection; then its download goes.
extension ServerSyncEngine {
    /// The cursor a pending reconnection takes a `state` snapshot from (nil: it pulls, or nothing is pending).
    func reconnectionSnapshotSince() async throws -> SyncCursor? {
        guard speaksProtocol2, let reconnection = try archive.reconnection() else { return nil }
        let state = try await store.serverExchangeState()
        guard let cursor = state.cursor, try archive.pendingCommitCount(after: cursor.seq) == 0 else { return nil }
        guard case .snapshot(let since) = ServerReconnection(expired: reconnection.expired, unsent: 0).catchUp(from: cursor) else { return nil }
        return since
    }

    var stateSpool: URL { staging.appendingPathComponent("state", isDirectory: true) }

    func stateCatchUp(since: SyncCursor, _ report: inout ServerExchangeReport) async throws -> ServerPullReach {
        let state = try await store.serverExchangeState()
        if let pause = state.pause, !pause.pullsContinue { return .blocked }
        guard state.permits(.snapshot) else { return .blocked }
        let identity = ServerSnapshotIdentity(mode: "state", installID: state.installID, logID: since.logID, epoch: since.epoch,
                                              since: since.encoded)
        var request: ContractObject = ["mode": "state", "install_id": .string(state.installID), "acked_install_seq": .integer(state.acked),
                                       "since": ["epoch": .integer(since.epoch), "seq": .integer(since.seq), "digest": .string(since.digest)],
                                       "keys": []]
        try stampMember(&request)
        let transport = transport, limit = snapshotPageLimit
        if let wait = try await snapshotWait(in: stateSpool, identity: identity, .asItsFirstPageSays) { return try noteStateWait(wait, &report) }
        let spool = await snapshotSpool(stateSpool, identity: identity, .asItsFirstPageSays, crashPoint: "state.page") { [request] page in
            var body = request
            if let page { body["page"] = .string(page) } else if let limit { body["limit"] = .integer(Int64(limit)) }
            return try await ServerRequestRefused.mapping(.snapshot) { try await transport.snapshot(.object(body)) }
        }
        let snapshot: ServerAttachSnapshot
        do { snapshot = try await spool.run() } catch let wait as ServerSnapshotWait { return try noteStateWait(wait, &report) }
        try crash("state.spooled")
        guard try await activateState(snapshot, since: since, &report) else { return .blocked }
        return try await finishStateActivation() ? .head : .blocked
    }

    /// What the reconnection's download waits for, in the report: a network it may use as the transport's refusal of a page
    /// says it.
    private func noteStateWait(_ wait: ServerSnapshotWait, _ report: inout ServerExchangeReport) throws -> ServerPullReach {
        switch wait {
        case .network: throw ServerExchangeError.networkNotPermitted
        case .processingTime: logWait("reconnecting", "the server's library is downloaded in a processing background task or in the app")
        case .pause:
            report.waitingForPause = true
            logWait("reconnecting", "the server's library in full waits for playback to pause")
        }
        return .blocked
    }

    /// Activates a verified `state` snapshot asked from `since`, the live cursor: a delta's unit archived and applied as far
    /// as it may now, a full snapshot's switch published. Returns whether it is active or applies by itself later (a
    /// delta's unit waiting); false: the full switch waits (for a pause), its download kept.
    private func activateState(_ snapshot: ServerAttachSnapshot, since: SyncCursor, _ report: inout ServerExchangeReport) async throws -> Bool {
        let head = try SyncCursor(encoded: snapshot.head)
        guard head.logID == since.logID, head.epoch == since.epoch, head.seq >= since.seq else {
            ServerSnapshotSpool.remove(stateSpool)
            throw ServerExchangeError.server(status: 409, code: "lineage_mismatch", retryAfter: nil)
        }
        let delta = try Self.isDelta(snapshot)
        // The outbox entries the server consumed through the snapshot's head retire with it, as a commit's slots retire them.
        let slots = try await store.serverConsumedSlots(through: snapshot.installWatermark)
        var items = ServerStateItems(changes: delta)
        try snapshot.forEachItem { try items.take($0) }
        if delta {
            guard head.seq > since.seq else { return true }
            let records = items.records.map { $0.removed ? ["entity": .string($0.key.entity), "id": .string($0.key.id),
                                                              "field_group": .string($0.key.fieldGroup), "tombstone": true] : $0.json }
            let body: ContractJSON = ["epoch": .integer(head.epoch), "seq": .integer(head.seq), "accepted": .array(items.accepted),
                                      "decisions": .array(items.decisions), "slots": .array(slots.map(\.json)), "records": .array(records)]
            var commit = try ServerCommit(body)
            commit.predecessor = since.seq
            // The cut answers are kept with the evidence, before the unit applies, as a pull keeps them (PROTOCOL §17.12).
            for answer in items.cutCoverage { try archive.recordCutCoverage(answer) }
            try archive.archiveBounded(commit, body: body, cursor: head, now: now())
            pullWatermark = snapshot.installWatermark
            log("reconnecting", "what changed after \(since.seq) to \(head.seq): \(items.records.count) records")
            try await applyPending(&report, through: head.seq)
            return true
        }
        let switched = ServerStateSwitch(frontier: items.frontier, slots: slots, watermark: snapshot.installWatermark)
        if let kept = keptFull, kept.recoveryID == nil, kept.replacing == since, kept.head == head, try await keptFullIsLive(kept) {
            // Built at an earlier exchange and kept for a pause: published as it was built, never built again.
            guard try await publishFull(kept, &report) else { return false }
        } else {
            guard try await publishReprojection(snapshot, head: head, replacing: since, state: switched, &report) else { return false }
        }
        log("reconnecting", "the server's library at \(head.seq), in full")
        return true
    }

    /// Finishes a `state` snapshot whose activation the live cursor shows (it is the snapshot's head), the reconnection's or
    /// (`folder`) a recovery's: the archive records its seals and the keys a delta carried (`recordDelta`,
    /// `recordFullSnapshot`), then its stamp, which may end the reconnection (`noteStamp`); then its download goes. Run after
    /// an activation and on the next exchange (a pull, a recovery), so an interruption between the activation and its
    /// finish, or a delta's unit that applied later, finishes too. A download of another log, or one the library has moved
    /// past, goes; one not activated yet stays. Returns whether one finished.
    @discardableResult
    func finishStateActivation(in folder: URL? = nil) async throws -> Bool {
        let folder = folder ?? stateSpool
        guard let manifest = ServerSnapshotSpool.manifest(in: folder), manifest.identity.mode == "state",
              let target = manifest.targetHead.flatMap({ try? SyncCursor(encoded: $0) }) else { return false }
        guard let live = try await store.serverExchangeState().cursor, live.logID == target.logID,
              (live.epoch, live.seq) <= (target.epoch, target.seq) else {
            ServerSnapshotSpool.remove(folder)
            return false
        }
        guard manifest.complete, live == target else { return false }
        let snapshot = try await snapshotSpool(folder, identity: manifest.identity, .asItsFirstPageSays, crashPoint: "state.page") { _ in
            throw ServerSnapshotError.verificationFailed
        }.run()
        try await recordState(snapshot, since: manifest.identity.since.flatMap { try? SyncCursor(encoded: $0) }, target: target)
        ServerSnapshotSpool.remove(folder)
        return true
    }

    /// What an activated `state` snapshot leaves, once the live cursor is its head (PROTOCOL §17.11, §17.18): each node
    /// it carried takes the publication position its seal names; a delta's frontier becomes the known frontier (a full
    /// snapshot's became it with its switch); a delta's seals and keys replace what the library held after `since` (after a
    /// restore, the lost timeline's), a full one's replace everything and move the fork floor; then its stamp is kept. Run
    /// again after an interruption, it leaves the same.
    func recordState(_ snapshot: ServerAttachSnapshot, since: SyncCursor?, target: SyncCursor) async throws {
        let delta = try Self.isDelta(snapshot)
        var items = ServerStateItems(changes: false, keys: delta)
        try snapshot.forEachItem { try items.take($0) }
        guard let floor = items.floor else { throw ServerSnapshotError.invalidSnapshot("a snapshot ends with its floor") }
        // Each node the snapshot carried is published where its seal says, which pruning reads (PROTOCOL §17.18 rule 1).
        let positions = FeedLibraryStore.sealPublications(items.seals.map { ($0.seq, $0.seal) })
        let causal = try archive.causalNodes(Array(positions.keys))
        try await store.recordServerPublications(positions.filter { causal.contains($0.key) })
        if delta, let since {
            try await store.takeServerFrontier(items.frontier)
            try archive.recordDelta(since: since.seq, head: target.seq, digest: target.digest, keys: items.keys, seals: items.seals)
        } else {
            try archive.recordFullSnapshot(head: target.seq, digest: target.digest, seals: items.seals)
        }
        try crash("state.activated")
        try await noteStamp(floor["sync_stamp"], horizon: floor["horizon"])
    }

    /// Whether a `state` snapshot is a delta: its first page says so. One that doesn't is refused, nothing applied: applying
    /// a full snapshot as a delta would keep removed records, a delta as a full one would remove what it doesn't carry.
    static func isDelta(_ snapshot: ServerAttachSnapshot) throws -> Bool {
        guard let first = snapshot.pages.first else { throw ServerSnapshotError.invalidSnapshot("a state snapshot without a page") }
        return try isDelta(page: first)
    }

    static func isDelta(page: URL) throws -> Bool {
        guard let delta = try ContractJSON.decode(Data(contentsOf: page))["delta"]?.boolValue else {
            throw ServerSnapshotError.invalidSnapshot("a state snapshot that does not say whether it is a delta")
        }
        return delta
    }
}

/// What a `state` snapshot's base switch changes besides the base (PROTOCOL §17.11), in its publication's transaction: the known
/// frontier becomes the server's, the outbox entries the server consumed through the snapshot's head retire, and the
/// statistics resets it brings cut this library's open playback sessions, as a pulled commit's do. A full snapshot's records
/// replace the base; a recovery's delta from its fork (`delta`) changes the live one (PROTOCOL §17.14).
struct ServerStateSwitch: Sendable {
    var frontier: [String]
    var slots: [ServerSlot]
    var watermark: Int64
    var delta = false
    /// The accepted statistics resets in the snapshot's evidence (read with it by `publishReprojection`): its projection
    /// shows the sessions they cut, as a commit's (`ServerProjectionContext.commitResets`), and its switch cuts them.
    var resets: [ServerAcceptedEntry] = []

    /// The facts that retire: their overlays no longer apply in the switch's projection.
    var retiring: Set<String> { Set(slots.map(\.opID)) }
}

/// What reading a `state` snapshot keeps (PROTOCOL §17.11): a delta's changes, evidence and cut answers when `changes`
/// (bounded by what changed), the record keys when `keys`, and always its frontier, seals and floor (bounded by the authors
/// and the evidence window). A full snapshot's records and evidence are read from disk by its switch, never held here.
struct ServerStateItems {
    let changes: Bool
    let keepsKeys: Bool
    var records: [(key: ServerRecordKey, json: ContractJSON, removed: Bool)] = []
    var keys: [ServerRecordKey] = []
    var frontier: [String] = []
    /// The evidence, each fact once (its receipt; a superseded version the archive keeps beside it comes later).
    var accepted: [ContractJSON] = []
    var decisions: [ContractJSON] = []
    var seals: [(seq: Int64, digest: String, seal: ContractJSON?)] = []
    /// The server's `{cut_coverage}` answers (PROTOCOL §17.12).
    var cutCoverage: [ContractJSON] = []
    var floor: ContractJSON?
    private var facts: Set<String> = []

    init(changes: Bool, keys: Bool = false) { self.changes = changes; keepsKeys = keys }

    mutating func take(_ item: ContractJSON) throws {
        if let record = item["record"] ?? item["record_removed"] {
            guard changes || keepsKeys else { return }
            guard let key = ServerRecordKey(record) else { throw ServerSnapshotError.invalidSnapshot("a record without its key") }
            if keepsKeys { keys.append(key) }
            if changes { records.append((key, record, item["record_removed"] != nil)) }
        } else if let page = item["frontier"]?.arrayValue {
            frontier += page.compactMap(\.stringValue)
        } else if let entry = item["accepted"] {
            guard changes else { return }
            guard let op = entry["fact"]?["op_id"]?.stringValue else { throw ServerSnapshotError.invalidSnapshot("an entry without its fact") }
            if facts.insert(op).inserted { accepted.append(entry) }
        } else if let decision = item["decision"] {
            if changes { decisions.append(decision) }
        } else if let seal = item["seal"], let seq = seal["seq"]?.integerValue, let digest = seal["digest"]?.stringValue {
            seals.append((seq, digest, seal))
        } else if let answer = item["cut_coverage"] {
            if changes { cutCoverage.append(answer) }
        } else if let floor = item["floor"] {
            self.floor = floor
        }
    }
}

extension FeedLibraryStore {
    /// This installation's slots the server consumed through `watermark`, as a commit names them: every outbox entry at or
    /// below it (PROTOCOL §6.6: the watermark is exact at the view's head).
    func serverConsumedSlots(through watermark: Int64) throws -> [ServerSlot] {
        let install = try serverExchangeState().installID
        return try database.rows("SELECT install_seq, op_id, content_hash FROM ntp_outbox WHERE install_seq <= ? ORDER BY install_seq",
                                 [.integer(watermark)]).compactMap { row in
            guard let seq = row[0].integer, let op = row[1].text else { return nil }
            return try ServerSlot(["install_id": .string(install), "install_seq": .integer(seq), "op_id": .string(op),
                                   "content_hash": row[2].text.map(ContractJSON.string) ?? .null])
        }
    }

    /// A `state` snapshot's frontier becomes the known frontier (PROTOCOL §17.11), a full snapshot's inside its switch's
    /// transaction: every known node leaves it, this library's own included, and the server's join it, so what this library
    /// writes next depends on what the server holds. What this library has not sent (its outbox) keeps its place: it is
    /// never covered. Drafts are never in it.
    func replaceServerFrontier(_ nodes: [String]) throws {
        let clock = try database.scalar("SELECT knowledge_clock FROM ntp_library WHERE id = 1") + 1
        try database.execute("UPDATE ntp_library SET knowledge_clock = ? WHERE id = 1", [.integer(clock)])
        try database.execute("UPDATE ntp_nodes SET frontier = 0 WHERE frontier = 1 AND kind != 'draft' AND node_id NOT IN (SELECT op_id FROM ntp_outbox)")
        for chunk in Self.chunks(nodes) {
            try database.execute("INSERT INTO ntp_nodes(node_id, knowledge_clock, frontier, kind) SELECT value, ?, 1, 'pulled' FROM json_each(?) WHERE true ON CONFLICT(node_id) DO UPDATE SET frontier = 1",
                                 [.integer(clock), .text(ContractJSON.array(chunk.map(ContractJSON.string)).canonicalText)])
        }
    }

    /// A delta `state` snapshot's frontier becomes the known frontier once its unit applied (`replaceServerFrontier`).
    func takeServerFrontier(_ nodes: [String]) throws { try database.transaction { try replaceServerFrontier(nodes) } }
}

extension ServerSlot {
    /// The slot as a commit carries it.
    var json: ContractJSON {
        ["install_id": .string(installID), "install_seq": .integer(installSeq), "op_id": .string(opID),
         "content_hash": contentHash.map(ContractJSON.string) ?? .null, "result": .string(result)]
    }
}
