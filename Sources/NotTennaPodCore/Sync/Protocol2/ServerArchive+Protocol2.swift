import Foundation

/// What a protocol-2 library keeps in its archive beyond protocol 1's (PROTOCOL §17.18): the server's cut answers, the
/// commits it holds for a later fork with the record keys each carried, and its stamp and floors. Against a protocol-1
/// server none of it is written and nothing is pruned.
extension ServerArchive {
    static let protocol2Schema: [String] = [
        // The latest `sync_stamp`, the last `horizon`, the fork floor and the last recovery floor applied (PROTOCOL §17.18).
        "CREATE TABLE IF NOT EXISTS protocol2_state (key TEXT PRIMARY KEY, value BLOB NOT NULL)",
        // Commits this library holds for a later fork: its cursor when it first ran protocol 2, and each commit whose seal it
        // received (pulled, or carried by a snapshot), with the seal and its members for recovery (PROTOCOL §17.12, §17.14).
        "CREATE TABLE IF NOT EXISTS commit_seals (seq INTEGER PRIMARY KEY, digest TEXT NOT NULL, seal BLOB)",
        // The record keys each commit after the fork floor carried: a pulled commit's at its seq, a delta's at its head.
        """
        CREATE TABLE IF NOT EXISTS ntp_commit_keys (
            seq INTEGER NOT NULL, entity TEXT NOT NULL, id TEXT NOT NULL, field_group TEXT NOT NULL,
            PRIMARY KEY(seq, entity, id, field_group)) WITHOUT ROWID
        """,
        // The server's cut answers (PROTOCOL §17.12): a removal's covered list (`through` NULL), a clear's or reset's
        // `through` with its uncovered nodes. Kept as long as the cut's own archive entry.
        "CREATE TABLE IF NOT EXISTS ntp_cut_answers (cut TEXT PRIMARY KEY, through INTEGER)",
        "CREATE TABLE IF NOT EXISTS ntp_cut_uncovered (cut TEXT NOT NULL, node TEXT NOT NULL, PRIMARY KEY(cut, node)) WITHOUT ROWID",
        """
        CREATE TABLE IF NOT EXISTS ntp_removal_covered (
            removal TEXT NOT NULL, node TEXT NOT NULL, time INTEGER NOT NULL, PRIMARY KEY(removal, node)) WITHOUT ROWID
        """,
    ]

    // MARK: - State

    enum Protocol2Key: String {
        case syncStamp = "sync_stamp", horizon, forkFloor = "fork_floor", appliedFloor = "applied_floor", staleConsent = "stale_consent"
        case reconnection
        /// Changes merging after a restore couldn't recover, until the person has seen the log (PROTOCOL §17.14).
        case unrecovered
        /// The recovery floor `[epoch, seq]` the last pull that reached the head carried, kept until its commits are applied and
        /// the library prunes on it (PROTOCOL §17.18).
        case pulledFloor = "pulled_floor"
        /// The account's current library a `lineage_unknown` named (PROTOCOL §17.16), while that pause lasts.
        case accountLibrary = "account_library"
    }

    func protocol2Value(_ key: Protocol2Key) throws -> ContractJSON? {
        guard let data = try database.rows("SELECT value FROM protocol2_state WHERE key = ?", [.text(key.rawValue)]).first?.first?.data else {
            return nil
        }
        return try ContractJSON.decode(data)
    }

    func setProtocol2Value(_ key: Protocol2Key, _ value: ContractJSON?) throws {
        guard let value else {
            try database.execute("DELETE FROM protocol2_state WHERE key = ?", [.text(key.rawValue)])
            return
        }
        try database.execute("INSERT OR REPLACE INTO protocol2_state(key, value) VALUES (?, ?)",
                             [.text(key.rawValue), .blob(try value.canonicalData())])
    }

    // MARK: - Cut coverage (PROTOCOL §17.12, §17.18)

    /// Stores a `{cut_coverage}` answer: a removal's whole covered list, or a clear's or reset's `through` and uncovered
    /// nodes, added to what an earlier answer or pruning recorded.
    func recordCutCoverage(_ answer: ContractJSON) throws {
        guard let cut = answer["cut"]?.stringValue else { throw ServerWireError.invalid("a cut_coverage item without its cut") }
        if let covered = answer["covered"]?.arrayValue {
            try database.execute("INSERT OR REPLACE INTO ntp_cut_answers(cut, through) VALUES (?, NULL)", [.text(cut)])
            try database.execute("DELETE FROM ntp_removal_covered WHERE removal = ?", [.text(cut)])
            for item in covered {
                guard let node = item["node"]?.stringValue, let time = item["time"]?.integerValue else {
                    throw ServerWireError.invalid("a covered entry without its node and time")
                }
                try database.execute("INSERT OR REPLACE INTO ntp_removal_covered(removal, node, time) VALUES (?, ?, ?)",
                                     [.text(cut), .text(node), .integer(time)])
            }
            return
        }
        guard let through = answer["through"]?.arrayValue?.last?.integerValue, let uncovered = answer["uncovered"]?.arrayValue else {
            throw ServerWireError.invalid("a cut_coverage item without its list")
        }
        try raiseThrough(cut, to: through)
        for node in uncovered.compactMap(\.stringValue) {
            try database.execute("INSERT OR IGNORE INTO ntp_cut_uncovered(cut, node) VALUES (?, ?)", [.text(cut), .text(node)])
        }
    }

    private func raiseThrough(_ cut: String, to through: Int64) throws {
        try database.execute("""
            INSERT INTO ntp_cut_answers(cut, through) VALUES (?, ?)
            ON CONFLICT(cut) DO UPDATE SET through = max(coalesce(through, 0), excluded.through)
            """, [.text(cut), .integer(through)])
    }

    /// Whether the library still holds the node's archive entry (it has not pruned it, and it ever held it).
    func isRetained(_ node: String) throws -> Bool { try position(of: node) != nil }

    /// Which of `nodes` the archive still holds, as facts or decisions.
    func retained(_ nodes: [String]) throws -> Set<String> { try held(nodes, facts: "true") }

    /// A removal's covered list as the server answered it (nil before its answer, and always against a protocol-1 server).
    func removalCovered(_ removal: String) throws -> [(node: String, time: Int64)]? {
        guard try database.rows("SELECT 1 FROM ntp_cut_answers WHERE cut = ? AND through IS NULL", [.text(removal)]).first != nil else { return nil }
        return try database.rows("SELECT node, time FROM ntp_removal_covered WHERE removal = ? ORDER BY node", [.text(removal)]).compactMap {
            guard let node = $0[0].text, let time = $0[1].integer else { return nil }
            return (node, time)
        }
    }

    /// Whether `cut` covers `node` (PROTOCOL §17.18, "Coverage on the phone"):
    /// - a removal with its answer covers exactly its list, retained and pruned entries alike;
    /// - a clear or reset with its answer covers a retained node by the walk over retained nodes and any other node exactly
    ///   when the answer does not list it as uncovered;
    /// - a cut without an answer (every cut of a protocol-1 server, where nothing is pruned) by the walk.
    func covers(_ cut: String, _ node: String) throws -> Bool {
        if let list = try removalCovered(cut) { return list.contains { $0.node == node } }
        let answered = try database.rows("SELECT 1 FROM ntp_cut_answers WHERE cut = ?", [.text(cut)]).first != nil
        guard let at = try position(of: node) else {
            guard answered else { return false }
            return try database.rows("SELECT 1 FROM ntp_cut_uncovered WHERE cut = ? AND node = ?", [.text(cut), .text(node)]).first == nil
        }
        return try isInPast(node, of: cut, notBefore: at)
    }

    /// The retained causal past of `node`: a walk along dependencies through retained nodes (a pruned node has no edges).
    private func retainedPast(_ node: String) throws -> Set<String> {
        var seen: Set<String> = [], stack = [node]
        while let current = stack.popLast() {
            for row in try database.rows("SELECT dependency_id FROM archive_edges WHERE node_id = ?", [.text(current)]) {
                guard let dependency = row[0].text, !seen.contains(dependency), try isRetained(dependency) else { continue }
                seen.insert(dependency)
                stack.append(dependency)
            }
        }
        return seen
    }

    /// The session saves a statistics reset covers (PROTOCOL §8.8) and the history entries a clear covers.
    static let saveTypes = ["session.checkpoint", "session.end"]

    // MARK: - Pruning (PROTOCOL §17.18)

    /// Which nodes a pruning at `floor` deletes: published at or before the floor of a pull already applied, learned before
    /// the oldest outbox entry was authored, and named by no outbox entry (a pending restore names its removal).
    static func prunable(_ nodes: [(id: String, publication: Int64, clock: Int64)], floor: Int64, oldestOutboxClock: Int64?,
                         named: Set<String>) -> [String] {
        nodes.filter { node in
            node.publication <= floor && (oldestOutboxClock.map { node.clock < $0 } ?? true) && !named.contains(node.id)
        }.map(\.id)
    }

    /// Which of `ids` the archive holds as causal nodes: facts it accepted (not rejected) and decisions.
    func causalNodes(_ ids: [String]) throws -> Set<String> { try held(ids, facts: "outcome != 'rejected'") }

    /// Which of `ids` the archive holds: its facts that meet `facts` (an SQL condition), and its decisions. One query a chunk.
    private func held(_ ids: [String], facts: String) throws -> Set<String> {
        var found: Set<String> = []
        for chunk in FeedLibraryStore.chunks(ids) {
            let list = LibrarySQLValue.text(ContractJSON.array(chunk.map(ContractJSON.string)).canonicalText)
            for row in try database.rows("""
                SELECT op_id FROM archive_entries WHERE \(facts) AND op_id IN (SELECT value FROM json_each(?))
                UNION SELECT decision_id FROM archive_decisions WHERE decision_id IN (SELECT value FROM json_each(?))
                """, [list, list]) {
                if let id = row[0].text { found.insert(id) }
            }
        }
        return found
    }

    /// Prunes `going` (from `prunable`, in publication order; retained nodes only). First, in one transaction while every
    /// node is still retained, each retained accepted clear and reset adds the nodes about to go that it does not cover to
    /// its uncovered list and raises its `through` to the floor (at every pruning, also when `through` already reached it);
    /// then the nodes' archive entries, edges, history rows and cut answers go, `batch` at a time, oldest first, so no path
    /// between the nodes still retained passes through a pruned one, also after an interruption between batches. The
    /// library keeps each node's `ntp_nodes` row, so a dependency's presence is still known. Returns how many it pruned.
    @discardableResult
    func prune(_ going: [String], floor: Int64, batch: Int = 2_000) throws -> Int {
        let held = try retained(going)
        let leaving = going.filter(held.contains)
        guard !leaving.isEmpty else { return 0 }
        try database.transaction {
            let entries = Set(try database.rows("SELECT node_id FROM archive_history WHERE kind IN ('activity', 'mark')").compactMap { $0[0].text })
            let saves = Set(try database.rows("SELECT op_id FROM archive_entries WHERE type IN ('session.checkpoint', 'session.end')").compactMap { $0[0].text })
            let clears = try database.rows("SELECT node_id FROM archive_history WHERE kind = 'clear'").compactMap { $0[0].text }
            let resets = try database.rows("SELECT op_id FROM archive_entries WHERE type = 'statistics.reset' AND outcome IN ('applied', 'superseded')")
                .compactMap { $0[0].text }
            for (cuts, domain) in [(clears, entries), (resets, saves)] {
                for cut in cuts {
                    guard try isRetained(cut) else { continue }
                    let past = try retainedPast(cut)
                    for node in leaving where domain.contains(node) && !past.contains(node) {
                        try database.execute("INSERT OR IGNORE INTO ntp_cut_uncovered(cut, node) VALUES (?, ?)", [.text(cut), .text(node)])
                    }
                    try raiseThrough(cut, to: floor)
                }
            }
        }
        for start in stride(from: 0, to: leaving.count, by: batch) {
            try Task.checkCancellation()
            try database.transaction {
                for node in leaving[start..<min(leaving.count, start + batch)] {
                    for table in ["archive_entries WHERE op_id", "archive_decisions WHERE decision_id", "archive_edges WHERE node_id",
                                  "archive_history WHERE node_id", "ntp_cut_answers WHERE cut", "ntp_cut_uncovered WHERE cut",
                                  "ntp_removal_covered WHERE removal", "superseded_receipts WHERE op_id"] {
                        try database.execute("DELETE FROM \(table) = ?", [.text(node)])
                    }
                }
            }
        }
        return leaving.count
    }

    // MARK: - The fork ledger (PROTOCOL §17.11, §17.14, §17.18)

    /// The fork floor: the library's cursor when it first ran under protocol 2, or the head of the latest full snapshot it
    /// activated, whichever is later. Nil before its first protocol-2 run.
    func forkFloor() throws -> Int64? { try protocol2Value(.forkFloor)?.integerValue }

    /// The library's first protocol-2 run at `cursor`: its fork floor (earlier commits have no recorded keys). Once only.
    func beginProtocol2(at cursor: SyncCursor) throws {
        try database.transaction {
            guard try forkFloor() == nil else { return }
            try setProtocol2Value(.forkFloor, .integer(cursor.seq))
            try holdCommit(seq: cursor.seq, digest: cursor.digest, seal: nil)
        }
    }

    /// A commit this library holds (a pulled commit, or a seal a snapshot carried), with its seal when it has one.
    func holdCommit(seq: Int64, digest: String, seal: ContractJSON?) throws {
        try database.execute("""
            INSERT INTO commit_seals(seq, digest, seal) VALUES (?, ?, ?)
            ON CONFLICT(seq) DO UPDATE SET digest = excluded.digest, seal = coalesce(excluded.seal, commit_seals.seal)
            """, [.integer(seq), .text(digest), seal == nil ? .null : .blob(try seal!.canonicalData())])
    }

    /// The record keys a step carried, at `seq`: a pulled commit's own seq, a delta's head.
    func recordCommitKeys(_ keys: [ServerRecordKey], at seq: Int64) throws {
        for key in keys {
            try database.execute("INSERT OR IGNORE INTO ntp_commit_keys(seq, entity, id, field_group) VALUES (?, ?, ?, ?)",
                                 [.integer(seq), .text(key.entity), .text(key.id), .text(key.fieldGroup)])
        }
    }

    /// A pulled commit: its digest held, the keys it carried recorded at its seq.
    func recordPulledCommit(seq: Int64, digest: String, keys: [ServerRecordKey], seal: ContractJSON?) throws {
        try database.transaction {
            try holdCommit(seq: seq, digest: digest, seal: seal)
            try recordCommitKeys(keys, at: seq)
        }
    }

    /// A delta snapshot from `since` activated at `head`: what the library held after `since` is replaced by the delta's seals
    /// and keys (after a restore, the lost timeline's commits go; PROTOCOL §17.14, "Applying the fork delta"), every key it
    /// carried recorded at its head (they cover every commit in `(since, head]`); the fork floor stays.
    func recordDelta(since: Int64, head: Int64, digest: String, keys: [ServerRecordKey],
                     seals: [(seq: Int64, digest: String, seal: ContractJSON?)]) throws {
        try database.transaction {
            try database.execute("DELETE FROM commit_seals WHERE seq > ?", [.integer(since)])
            try database.execute("DELETE FROM ntp_commit_keys WHERE seq > ?", [.integer(since)])
            for seal in seals { try holdCommit(seq: seal.seq, digest: seal.digest, seal: seal.seal) }
            try holdCommit(seq: head, digest: digest, seal: nil)
            try recordCommitKeys(keys, at: head)
        }
    }

    /// A full snapshot activated at `head`: it replaces what the library held, so the recorded keys and held commits go, the
    /// snapshot's seals take their place (recovery evidence, never fork candidates) and the fork floor becomes the head.
    func recordFullSnapshot(head: Int64, digest: String, seals: [(seq: Int64, digest: String, seal: ContractJSON?)]) throws {
        try database.transaction {
            try database.execute("DELETE FROM ntp_commit_keys")
            try database.execute("DELETE FROM commit_seals")
            for seal in seals { try holdCommit(seq: seal.seq, digest: seal.digest, seal: seal.seal) }
            try holdCommit(seq: head, digest: digest, seal: nil)
            try setProtocol2Value(.forkFloor, .integer(head))
        }
    }

    /// A recovery floor `[epoch, seq]` applied: the seals and recorded keys published at or before it go, except the cursor's.
    /// It is kept whole, as the next pull's `pruned_through` (PROTOCOL §17.10).
    func applyRecoveryFloor(epoch: Int64, seq floor: Int64, cursor: Int64) throws {
        try database.transaction {
            try database.execute("DELETE FROM commit_seals WHERE seq <= ? AND seq != ?", [.integer(floor), .integer(cursor)])
            try database.execute("DELETE FROM ntp_commit_keys WHERE seq <= ?", [.integer(floor)])
            try setProtocol2Value(.appliedFloor, [.integer(epoch), .integer(floor)])
        }
    }

    /// The last recovery floor applied, `[epoch, seq]`: the pull's `pruned_through`. Nil before the first.
    func appliedRecoveryFloor() throws -> (epoch: Int64, seq: Int64)? {
        guard let floor = try protocol2Value(.appliedFloor)?.arrayValue, floor.count == 2,
              let epoch = floor[0].integerValue, let seq = floor[1].integerValue else { return nil }
        return (epoch, seq)
    }

    /// The recovery chain (PROTOCOL §17.14, "The fork"): the cursor, then for k = 0, 1, 2, … the latest commit held at or
    /// below `cursor − 2^k`, and last the earliest commit held at or after the fork floor; at most 64. A commit below the fork
    /// floor is never listed: the library can't name what its copy changed after it. Nor is position 0, which no commit holds
    /// (a library attached to an empty account).
    func forkChain(cursor: SyncCursor) throws -> [(seq: Int64, digest: String)] {
        try heldChain(cursor: cursor).filter { $0.seq > 0 }
    }

    private func heldChain(cursor: SyncCursor) throws -> [(seq: Int64, digest: String)] {
        guard let floor = try forkFloor() else { return [(cursor.seq, cursor.digest)] }
        let held = try database.rows("SELECT seq, digest FROM commit_seals WHERE seq >= ? ORDER BY seq", [.integer(floor)]).compactMap { row in
            row[0].integer.flatMap { seq in row[1].text.map { (seq: seq, digest: $0) } }
        }
        var chain = [(seq: cursor.seq, digest: cursor.digest)]
        guard let earliest = held.first?.seq else { return chain }
        var step: Int64 = 1
        while chain.count < ServerProtocol2.maxChain {
            let target = max(cursor.seq - step, earliest)
            guard let below = held.last(where: { $0.seq <= target && $0.seq < chain[chain.count - 1].seq }) else { break }
            chain.append(below)
            step = step > Int64.max / 2 ? Int64.max : step * 2
        }
        return chain
    }

    /// The seals this library holds with their members, after `seq` when given, in commit order: what a recovery uploads
    /// (PROTOCOL §17.14). A commit held without its seal (the first protocol-2 cursor, a snapshot's head) has none to send.
    func heldSeals(after seq: Int64?) throws -> [ContractJSON] {
        try database.rows("SELECT seal FROM commit_seals WHERE seal IS NOT NULL AND seq > ? ORDER BY seq", [.integer(seq ?? -1)]).compactMap {
            try $0[0].data.map { try ContractJSON.decode($0) }
        }
    }

    /// The keys the library lists for a fork delta: every key a step after the fork carried, by key, without repeats.
    func forkKeys(after fork: Int64) throws -> [ServerRecordKey] {
        try database.rows("SELECT DISTINCT entity, id, field_group FROM ntp_commit_keys WHERE seq > ?", [.integer(fork)]).compactMap {
            guard let entity = $0[0].text, let id = $0[1].text, let group = $0[2].text else { return nil }
            return ServerRecordKey(entity: entity, id: id, fieldGroup: group)
        }.sorted()
    }
}

/// The `stale` consent the push gives each change (PROTOCOL §17.7): `discard` for the changes Use the server's library listed,
/// `merge` for a change answered `late` (and, from a reconnection, for every change until its fresh stamp). Each change has
/// its own decision, by op ID, never by slot (slots are renumbered); a push sends `stale` for its front run of changes with
/// the same decision, and each decision ends when its change is no longer unsent. Kept in the archive, so a relaunch resumes
/// it unchanged (§17.20).
struct ServerStaleConsent: Equatable, Sendable {
    enum Decision: String, Sendable { case merge, discard }
    /// The changes Use the server's library listed.
    var discard: Set<String> = []
    /// Changes answered `late`.
    var merge: Set<String> = []
    /// A reconnection's merge: every change not discarded, until its fresh stamp.
    var mergeAll = false
    /// Late changes merged since the last log line, for "N changes older than 30 days were merged."
    var late = 0

    /// The decision for one change; nil: none (it pushes without `stale`). A discard is the person's choice and stands.
    func decision(for op: String) -> Decision? {
        discard.contains(op) ? .discard : mergeAll || merge.contains(op) ? .merge : nil
    }

    var isEmpty: Bool { discard.isEmpty && merge.isEmpty && !mergeAll }

    var json: ContractJSON {
        ["discard": .array(discard.sorted().map(ContractJSON.string)), "merge": .array(merge.sorted().map(ContractJSON.string)),
         "merge_all": .bool(mergeAll), "late": .integer(Int64(late))]
    }

    init(discard: Set<String> = [], merge: Set<String> = [], mergeAll: Bool = false, late: Int = 0) {
        self.discard = discard; self.merge = merge; self.mergeAll = mergeAll; self.late = late
    }

    init?(_ json: ContractJSON?) {
        guard let json else { return nil }
        func ops(_ name: String) -> Set<String> { Set((json[name]?.arrayValue ?? []).compactMap(\.stringValue)) }
        self.init(discard: ops("discard"), merge: ops("merge"), mergeAll: json["merge_all"]?.boolValue ?? false,
                  late: Int(json["late"]?.integerValue ?? 0))
    }
}

extension ServerArchive {
    func staleConsent() throws -> ServerStaleConsent? { ServerStaleConsent(try protocol2Value(.staleConsent)) }
    func setStaleConsent(_ consent: ServerStaleConsent?) throws { try setProtocol2Value(.staleConsent, consent.flatMap { $0.isEmpty ? nil : $0.json }) }
}
