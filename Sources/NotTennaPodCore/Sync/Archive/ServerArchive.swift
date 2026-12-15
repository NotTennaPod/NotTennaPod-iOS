import Foundation

/// A server library's `sync.sqlite` (PROTOCOL §15.2): the fact archive (every accepted entry and
/// decision, deflate-compressed, with its dependency edges), the history entries the overlays need (PROTOCOL §6.8), the
/// verified commits not yet applied to the live library, the sync log, the queue safeguards and the recovery seam.
/// It has its own connection, outside the live library's write lock, and may run ahead of the live library: the
/// live cursor is authoritative for what has been applied.
final class ServerArchive {
    let database: SyncSQLite
    let url: URL

    static let schema: [String] = [
        """
        CREATE TABLE IF NOT EXISTS archive_entries (
            op_id TEXT PRIMARY KEY, content_hash TEXT NOT NULL, epoch INTEGER NOT NULL, seq INTEGER NOT NULL,
            idx INTEGER NOT NULL, outcome TEXT NOT NULL, reason TEXT, type TEXT NOT NULL, author_id TEXT,
            normalized_time INTEGER NOT NULL, fact BLOB NOT NULL, receipt BLOB NOT NULL)
        """,
        "CREATE INDEX IF NOT EXISTS archive_entries_by_position ON archive_entries(epoch, seq, idx, op_id)",
        """
        CREATE TABLE IF NOT EXISTS archive_decisions (
            decision_id TEXT PRIMARY KEY, decision_type TEXT NOT NULL, subject TEXT NOT NULL, epoch INTEGER NOT NULL,
            seq INTEGER NOT NULL, idx INTEGER NOT NULL, normalized_time INTEGER NOT NULL, decision BLOB NOT NULL)
        """,
        "CREATE INDEX IF NOT EXISTS archive_decisions_by_subject ON archive_decisions(decision_type, subject)",
        "CREATE TABLE IF NOT EXISTS archive_edges (node_id TEXT NOT NULL, dependency_id TEXT NOT NULL, PRIMARY KEY(node_id, dependency_id)) WITHOUT ROWID",
        "CREATE INDEX IF NOT EXISTS archive_edges_by_dependency ON archive_edges(dependency_id)",
        // History entries and cuts per episode (PROTOCOL §6.8 per-entry history): `kind` is `activity`, `mark`, `remove`,
        // `restore` (with the removal it cancels) or `clear` (episode `*`).
        """
        CREATE TABLE IF NOT EXISTS archive_history (
            episode_id TEXT NOT NULL, node_id TEXT NOT NULL, kind TEXT NOT NULL, time INTEGER, removal TEXT,
            PRIMARY KEY(episode_id, node_id, kind)) WITHOUT ROWID
        """,
        // Receipts of an archived fact besides its own (PROTOCOL §6.11: the provisional ones an original replaced, and later ones).
        "CREATE TABLE IF NOT EXISTS superseded_receipts (op_id TEXT NOT NULL, receipt BLOB NOT NULL, replaced_at INTEGER NOT NULL)",
        "CREATE INDEX IF NOT EXISTS superseded_receipts_by_op ON superseded_receipts(op_id)",
        // Verified commits, kept until the live cursor has passed them (PROTOCOL §6.6: applied from the archive after a crash).
        """
        CREATE TABLE IF NOT EXISTS pending_commits (
            seq INTEGER PRIMARY KEY, epoch INTEGER NOT NULL, log_id TEXT NOT NULL, digest TEXT NOT NULL, body BLOB NOT NULL,
            parts INTEGER NOT NULL DEFAULT 0)
        """,
        // A large commit's compressed body in parts, each written in its own transaction (`parts` above counts them).
        "CREATE TABLE IF NOT EXISTS pending_commit_parts (seq INTEGER NOT NULL, idx INTEGER NOT NULL, data BLOB NOT NULL, PRIMARY KEY(seq, idx)) WITHOUT ROWID",
        "CREATE TABLE IF NOT EXISTS sync_log (id INTEGER PRIMARY KEY AUTOINCREMENT, time INTEGER NOT NULL, kind TEXT NOT NULL, detail TEXT)",
        // `safeguard_id` is the copy's own `id` (a UUID in its record), by which a copy saved again is found.
        "CREATE TABLE IF NOT EXISTS queue_safeguards (id INTEGER PRIMARY KEY AUTOINCREMENT, time INTEGER NOT NULL, record BLOB NOT NULL, safeguard_id TEXT)",
        "CREATE TABLE IF NOT EXISTS recovery_progress (key TEXT PRIMARY KEY, value BLOB)",
    ]

    init(url: URL) throws {
        self.url = url
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        database = try SyncSQLite(url: url)
        try database.transaction {
            for statement in Self.schema + Self.protocol2Schema { try database.execute(statement) }
            // An archive made before commit bodies came in parts.
            let pendingColumns = try database.rows("PRAGMA table_info(pending_commits)").compactMap { $0[1].text }
            if !pendingColumns.contains("parts") {
                try database.execute("ALTER TABLE pending_commits ADD COLUMN parts INTEGER NOT NULL DEFAULT 0")
            }
            // The commit a pending unit applies over, when it is not the one before it: a delta snapshot's `since`.
            if !pendingColumns.contains("predecessor") {
                try database.execute("ALTER TABLE pending_commits ADD COLUMN predecessor INTEGER")
            }
            // An archive made before safeguards were found by their own id: each copy's id from its record.
            if try !database.rows("PRAGMA table_info(queue_safeguards)").contains(where: { $0[1].text == "safeguard_id" }) {
                try database.execute("ALTER TABLE queue_safeguards ADD COLUMN safeguard_id TEXT")
                try database.execute("UPDATE queue_safeguards SET safeguard_id = json_extract(CAST(record AS TEXT), '$.id') WHERE json_valid(CAST(record AS TEXT))")
            }
            try database.execute("CREATE INDEX IF NOT EXISTS queue_safeguards_by_id ON queue_safeguards(safeguard_id)")
            // An archive in which a later receipt replaced an earlier one kept the earlier in `superseded_receipts`: each
            // fact's earliest receipt is its own again, once.
            if try database.scalar("PRAGMA user_version") < 1 {
                try restoreEarliestReceipts(now: Int64((Date().timeIntervalSince1970 * 1_000).rounded(.down)))
                try database.execute("PRAGMA user_version = 1")
            }
        }
    }

    /// Archives each kept receipt again over its fact's own: the earliest stands (`insert(entries:)`). Each fact touched
    /// then holds what an archive receiving its receipts now would: every other receipt kept once, its history entries
    /// those of the receipt that stands, and its dependency edges when any receipt admitted it. A recovery that already
    /// answered for a fact whose receipt became the earlier one sends that one again.
    private func restoreEarliestReceipts(now: Int64) throws {
        var touched: [String: [UInt8]?] = [:]
        for row in try database.rows("SELECT op_id, receipt FROM superseded_receipts ORDER BY rowid") {
            guard let op = row[0].text else { continue }
            if touched[op] == nil { touched[op] = .some(try storedReceipt(op)) }
            guard let data = row[1].data, let fact = try? fact(opID: op),
                  let receipt = try? ContractJSON.decode(try Self.decompress(data)),
                  let entry = try? ServerAcceptedEntry(["fact": fact, "receipt": receipt]) else { continue }
            try insert(entries: [entry], now: now)
        }
        var replaced: Set<String> = []
        for (op, before) in touched {
            guard let fact = try? fact(opID: op), let stored = try storedReceipt(op),
                  let entry = try? ServerAcceptedEntry(["fact": fact, "receipt": try ContractJSON.decode(stored)]) else { continue }
            var kept: [[UInt8]] = []
            for row in try database.rows("SELECT rowid, receipt FROM superseded_receipts WHERE op_id = ? ORDER BY rowid", [.text(op)]) {
                guard let id = row[0].integer, let data = row[1].data else { continue }
                let receipt = try Self.decompress(data)
                if receipt == stored || kept.contains(receipt) {
                    try database.execute("DELETE FROM superseded_receipts WHERE rowid = ?", [.integer(id)])
                } else {
                    kept.append(receipt)
                }
            }
            try removeHistory(entry)
            try indexHistory(entry)
            let admitted = entry.isCausalNode || kept.contains {
                (try? ServerAcceptedEntry(["fact": fact, "receipt": try ContractJSON.decode($0)]))?.isCausalNode == true
            }
            if admitted { try addEdges(entry) }
            if before != stored { replaced.insert(op) }
        }
        try uploadAgain(replaced)
    }

    /// A fact's archived receipt, as stored.
    private func storedReceipt(_ op: String) throws -> [UInt8]? {
        try database.rows("SELECT receipt FROM archive_entries WHERE op_id = ?", [.text(op)]).first?[0].data.map(Self.decompress)
    }

    /// The facts whose archived receipt became an earlier one: an answer a recovery recorded for the later receipt (the
    /// server held it, took it or knew it) no longer stands for the original, which the recovery uploads.
    private func uploadAgain(_ ops: Set<String>) throws {
        guard !ops.isEmpty else { return }
        for row in try database.rows("SELECT key, value FROM recovery_progress WHERE key LIKE '%/fact/%'") {
            guard let key = row[0].text, let data = row[1].data, let slash = key.range(of: "/fact/", options: .backwards),
                  ops.contains(String(key[slash.upperBound...])),
                  let value = try? JSONDecoder().decode(RecoveryProgress.self, from: data), value.isRecovered else { continue }
            try database.execute("UPDATE recovery_progress SET value = ? WHERE key = ?",
                                 [.blob(try JSONEncoder().encode(RecoveryProgress(status: "need"))), .text(key)])
        }
    }

    func close() throws { try database.close() }

    // MARK: - Compression (PROTOCOL §15.2: deflate, the content hash checked on read)

    static func compress(_ bytes: [UInt8]) throws -> Data {
        try (Data(bytes) as NSData).compressed(using: .zlib) as Data
    }

    static func decompress(_ data: Data) throws -> [UInt8] {
        [UInt8](try (data as NSData).decompressed(using: .zlib) as Data)
    }

    // MARK: - Archiving

    /// What one archive transaction of a pull writes at most: a playback save, and a tap queued behind it, never
    /// waits behind a long archive write. Compressed bytes of a commit body, and accepted entries or decisions.
    static let transactionBytes = 256 * 1024
    static let transactionEntries = 250

    /// Archives verified commits in bounded transactions (a pull, PROTOCOL §6.6): each commit's entries and decisions in
    /// batches, a large body in parts, and last the small transaction that makes the commit pending. Every step is
    /// idempotent, so a pull stopped in between archives again what it had not finished; commits are made pending in
    /// order, so the pending ones are always a run from the live cursor. A delta snapshot's changes are archived the same way,
    /// as one commit at the snapshot's head over its `since` (`ServerCommit.predecessor`).
    func archiveBounded(_ commit: ServerCommit, body: ContractJSON, cursor: SyncCursor, now: Int64) throws {
        for start in stride(from: 0, to: commit.accepted.count, by: Self.transactionEntries) {
            let batch = Array(commit.accepted[start..<min(commit.accepted.count, start + Self.transactionEntries)])
            try database.transaction { try insert(entries: batch, now: now) }
        }
        for start in stride(from: 0, to: commit.decisions.count, by: Self.transactionEntries) {
            let batch = Array(commit.decisions[start..<min(commit.decisions.count, start + Self.transactionEntries)])
            try database.transaction { try insert(decisions: batch) }
        }
        let compressed = try Self.compress(try body.canonicalBytes())
        var parts = 0
        if compressed.count > Self.transactionBytes {
            try database.transaction { try database.execute("DELETE FROM pending_commit_parts WHERE seq = ?", [.integer(commit.seq)]) }
            for start in stride(from: 0, to: compressed.count, by: Self.transactionBytes) {
                let part = compressed.subdata(in: start..<min(compressed.count, start + Self.transactionBytes))
                try database.transaction {
                    try database.execute("INSERT OR REPLACE INTO pending_commit_parts(seq, idx, data) VALUES (?, ?, ?)",
                                         [.integer(commit.seq), .integer(Int64(parts)), .blob(part)])
                }
                parts += 1
            }
        }
        try database.transaction {
            if parts == 0 { try database.execute("DELETE FROM pending_commit_parts WHERE seq = ?", [.integer(commit.seq)]) }
            try database.execute("INSERT OR REPLACE INTO pending_commits(seq, epoch, log_id, digest, body, parts, predecessor) VALUES (?, ?, ?, ?, ?, ?, ?)",
                                 [.integer(commit.seq), .integer(cursor.epoch), .text(cursor.logID), .text(cursor.digest),
                                  .blob(parts == 0 ? compressed : Data()), .integer(Int64(parts)),
                                  commit.predecessor == commit.seq - 1 ? .null : .integer(commit.predecessor)])
        }
    }

    /// A pending commit's compressed body: in the row, or its parts in order (all of them, or the archive is damaged).
    private func pendingBody(seq: Int64, row: Data?, parts: Int64) throws -> Data {
        guard parts > 0 else {
            guard let row else { throw FeedLibraryError.corruptRecord }
            return row
        }
        var body = Data()
        let stored = try database.rows("SELECT idx, data FROM pending_commit_parts WHERE seq = ? ORDER BY idx", [.integer(seq)])
        guard stored.count == Int(parts) else { throw FeedLibraryError.corruptRecord }
        for (index, part) in stored.enumerated() {
            guard part[0].integer == Int64(index), let data = part[1].data else { throw FeedLibraryError.corruptRecord }
            body.append(data)
        }
        return body
    }

    /// The first verified commit after `seq`, if the archive holds it.
    func nextPendingCommit(after seq: Int64) throws -> (commit: ServerCommit, cursor: SyncCursor)? {
        guard let row = try database.rows("SELECT seq, epoch, log_id, digest, body, parts, predecessor FROM pending_commits WHERE seq > ? ORDER BY seq LIMIT 1", [.integer(seq)]).first,
              let seq = row[0].integer, let epoch = row[1].integer, let log = row[2].text, let digest = row[3].text else { return nil }
        let body = try pendingBody(seq: seq, row: row[4].data, parts: row[5].integer ?? 0)
        let json = try ContractJSON.decode(try Self.decompress(body))
        var commit = try ServerCommit(json)
        if let predecessor = row[6].integer { commit.predecessor = predecessor }
        return (commit, try SyncCursor(logID: log, epoch: epoch, seq: seq, digest: digest))
    }

    /// The archived entries and decisions (a snapshot's items besides its records, for a download's estimate).
    func entryAndDecisionCount() throws -> Int {
        Int(try database.scalar("SELECT (SELECT count(*) FROM archive_entries) + (SELECT count(*) FROM archive_decisions)"))
    }

    /// Archives a snapshot's entries and decisions (first attachment, PROTOCOL §15.4), in batches of one transaction.
    /// `budget`: the bytes the batch may add (`SQLiteWriteBudget`; nil: no limit).
    func archive(entries: [ServerAcceptedEntry], decisions: [ServerDecision], now: Int64, budget: Int64? = nil) throws {
        try database.withWriteBudget(budget) {
            try database.transaction {
                try insert(entries: entries, now: now)
                try insert(decisions: decisions)
            }
        }
    }

    /// Whether receipt position `a` `(epoch, seq, index)` comes before `b`.
    static func precedes(_ a: (Int64, Int64, Int64), _ b: (Int64, Int64, Int64)) -> Bool { a < b }

    private func insert(entries: [ServerAcceptedEntry], now: Int64) throws {
        for entry in entries {
            let receipt = try entry.receipt.canonicalBytes()
            if let existing = try database.rows("SELECT receipt, epoch, seq, idx FROM archive_entries WHERE op_id = ?",
                                                [.text(entry.opID)]).first {
                guard let stored = existing[0].data, let epoch = existing[1].integer, let seq = existing[2].integer,
                      try Self.decompress(stored) != receipt else { continue }
                // A fact's receipt is its earliest (PROTOCOL §6.11): a recovered original replaces a provisional receipt,
                // and a later receipt (a provisional one a snapshot or a commit carries beside the original) is only kept.
                // The other is kept in `superseded_receipts`, so no receipt this library held is lost.
                if Self.precedes((entry.epoch, entry.seq, entry.index), (epoch, seq, existing[3].integer ?? 0)) {
                    try keepSuperseded(entry.opID, try Self.decompress(stored), now: now)
                    try dropSuperseded(entry.opID, receipt)
                    try database.execute("UPDATE archive_entries SET epoch = ?, seq = ?, idx = ?, outcome = ?, reason = ?, normalized_time = ?, receipt = ? WHERE op_id = ?",
                                         [.integer(entry.epoch), .integer(entry.seq), .integer(entry.index), .text(entry.outcome),
                                          entry.reason.map(LibrarySQLValue.text) ?? .null, .integer(entry.normalizedTime),
                                          .blob(try Self.compress(receipt)), .text(entry.opID)])
                    // The history entries follow the receipt that stands: its time, and none for a rejected original.
                    try removeHistory(entry)
                    try indexHistory(entry)
                } else {
                    try keepSuperseded(entry.opID, receipt, now: now)
                }
                // A fact any receipt admitted is a causal node (PROTOCOL §6.11), with its dependency edges.
                if entry.isCausalNode { try addEdges(entry) }
                continue
            }
            let fact = try entry.fact.canonicalBytes()
            guard ContractIdentity.sha256Hex(fact) == entry.contentHash else {
                throw ServerWireError.invalid("an accepted fact whose content hash does not match its receipt")
            }
            try database.execute("INSERT INTO archive_entries(op_id, content_hash, epoch, seq, idx, outcome, reason, type, author_id, normalized_time, fact, receipt) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
                                 [.text(entry.opID), .text(entry.contentHash), .integer(entry.epoch), .integer(entry.seq),
                                  .integer(entry.index), .text(entry.outcome), entry.reason.map(LibrarySQLValue.text) ?? .null,
                                  .text(entry.type), entry.authorID.map(LibrarySQLValue.text) ?? .null, .integer(entry.normalizedTime),
                                  .blob(try Self.compress(fact)), .blob(try Self.compress(receipt))])
            if entry.isCausalNode { try addEdges(entry) }
            try indexHistory(entry)
        }
    }

    private func addEdges(_ entry: ServerAcceptedEntry) throws {
        for dependency in entry.dependencies {
            try database.execute("INSERT OR IGNORE INTO archive_edges(node_id, dependency_id) VALUES (?, ?)",
                                 [.text(entry.opID), .text(dependency)])
        }
    }

    /// The receipts of a fact kept beside its archived one, as received.
    func supersededReceipts(opID: String) throws -> [[UInt8]] {
        try database.rows("SELECT receipt FROM superseded_receipts WHERE op_id = ? ORDER BY rowid", [.text(opID)]).compactMap {
            try $0[0].data.map(Self.decompress)
        }
    }

    /// Keeps a receipt beside the fact's archived one, once.
    private func keepSuperseded(_ opID: String, _ receipt: [UInt8], now: Int64) throws {
        guard try !supersededReceipts(opID: opID).contains(receipt) else { return }
        try database.execute("INSERT INTO superseded_receipts(op_id, receipt, replaced_at) VALUES (?, ?, ?)",
                             [.text(opID), .blob(try Self.compress(receipt)), .integer(now)])
    }

    /// Forgets a kept receipt that is now the fact's archived one.
    private func dropSuperseded(_ opID: String, _ receipt: [UInt8]) throws {
        for row in try database.rows("SELECT rowid, receipt FROM superseded_receipts WHERE op_id = ?", [.text(opID)]) {
            guard let id = row[0].integer, let data = row[1].data, try Self.decompress(data) == receipt else { continue }
            try database.execute("DELETE FROM superseded_receipts WHERE rowid = ?", [.integer(id)])
        }
    }

    private func insert(decisions: [ServerDecision]) throws {
        for decision in decisions {
            guard try database.scalar("SELECT count(*) FROM archive_decisions WHERE decision_id = ?", [.text(decision.decisionID)]) == 0 else { continue }
            try database.execute("INSERT INTO archive_decisions(decision_id, decision_type, subject, epoch, seq, idx, normalized_time, decision) VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
                                 [.text(decision.decisionID), .text(decision.type), .text(decision.subject), .integer(decision.epoch),
                                  .integer(decision.seq), .integer(decision.index), .integer(decision.normalizedTime),
                                  .blob(try Self.compress(try decision.json.canonicalBytes()))])
            for dependency in decision.dependencies {
                try database.execute("INSERT OR IGNORE INTO archive_edges(node_id, dependency_id) VALUES (?, ?)",
                                     [.text(decision.decisionID), .text(dependency)])
            }
            // An imported episode's history time is a history entry of its import decision (PROTOCOL §11.5).
            if decision.type == "import.episode", let episode = decision.result["episode_id"]?.stringValue,
               let time = decision.result["imported"]?["history"]?.integerValue {
                try addHistory(episode, decision.decisionID, "mark", time: time)
            }
        }
    }

    /// The history entries and cuts an accepted fact makes (PROTOCOL §8): activity of starts,
    /// checkpoints and ends; history marks of ends, finalizations and leaves; removals, restores and clears.
    private func indexHistory(_ entry: ServerAcceptedEntry) throws {
        guard entry.outcome == "applied" || entry.outcome == "superseded" else { return }
        for item in Self.historyKeys(entry) {
            try addHistory(item.episode, entry.opID, item.kind, time: entry.normalizedTime, removal: item.removal)
        }
    }

    /// Removes the history entries and cuts an accepted fact made under another receipt.
    private func removeHistory(_ entry: ServerAcceptedEntry) throws {
        for item in Self.historyKeys(entry) {
            try database.execute("DELETE FROM archive_history WHERE episode_id = ? AND node_id = ? AND kind = ?",
                                 [.text(item.episode), .text(entry.opID), .text(item.kind)])
        }
    }

    /// The history entries and cuts a fact makes when admitted: `(episode, kind, removal)`.
    private static func historyKeys(_ entry: ServerAcceptedEntry) -> [(episode: String, kind: String, removal: String?)] {
        let payload = entry.payload
        let episode = payload["episode"]?["episode_id"]?.stringValue
        switch entry.type {
        case "session.start", "session.checkpoint":
            if let episode, payload["activity"]?.boolValue == true { return [(episode, "activity", nil)] }
        case "session.end":
            guard let episode else { return [] }
            return (payload["activity"]?.boolValue == true ? [(episode, "activity", nil)] : [])
                + (payload["history"]?.boolValue == true ? [(episode, "mark", nil)] : [])
        case "session.finalize", "episode.leave":
            if let episode, payload["history"]?.boolValue == true { return [(episode, "mark", nil)] }
        case "history.remove":
            if let episode { return [(episode, "remove", nil)] }
        case "history.restore":
            if let episode { return [(episode, "restore", payload["removal"]?.stringValue)] }
        case "history.clear":
            return [("*", "clear", nil)]
        default:
            break
        }
        return []
    }

    private func addHistory(_ episode: String, _ node: String, _ kind: String, time: Int64, removal: String? = nil) throws {
        try database.execute("INSERT OR IGNORE INTO archive_history(episode_id, node_id, kind, time, removal) VALUES (?, ?, ?, ?, ?)",
                             [.text(episode), .text(node), .text(kind), .integer(time), removal.map(LibrarySQLValue.text) ?? .null])
    }

    // MARK: - Pending commits

    /// Verified commits after `seq`, in order: archived but not yet applied (PROTOCOL §6.6, after a crash).
    func pendingCommits(after seq: Int64) throws -> [(commit: ServerCommit, cursor: SyncCursor)] {
        try database.rows("SELECT seq, epoch, log_id, digest, body, parts FROM pending_commits WHERE seq > ? ORDER BY seq", [.integer(seq)]).map { row in
            guard let seq = row[0].integer, let epoch = row[1].integer, let log = row[2].text, let digest = row[3].text else { throw FeedLibraryError.corruptRecord }
            let body = try pendingBody(seq: seq, row: row[4].data, parts: row[5].integer ?? 0)
            let json = try ContractJSON.decode(try Self.decompress(body))
            return (try ServerCommit(json), try SyncCursor(logID: log, epoch: epoch, seq: seq, digest: digest))
        }
    }

    func pendingCommitCount(after seq: Int64) throws -> Int {
        Int(try database.scalar("SELECT count(*) FROM pending_commits WHERE seq > ?", [.integer(seq)]))
    }

    /// Forgets applied commits (the live cursor names `seq`), and any commit of another lineage.
    func dropPendingCommits(through seq: Int64, logID: String) throws {
        try database.transaction {
            try database.execute("DELETE FROM pending_commit_parts WHERE seq <= ? OR seq IN (SELECT seq FROM pending_commits WHERE log_id != ?)",
                                 [.integer(seq), .text(logID)])
            try database.execute("DELETE FROM pending_commits WHERE seq <= ? OR log_id != ?", [.integer(seq), .text(logID)])
        }
    }

    // MARK: - Reading the archive

    func contains(node: String) throws -> Bool {
        try database.scalar("SELECT (SELECT count(*) FROM archive_entries WHERE op_id = ?) + (SELECT count(*) FROM archive_decisions WHERE decision_id = ?)",
                            [.text(node), .text(node)]) > 0
    }

    /// The archived receipt of a fact.
    func receipt(opID: String) throws -> ContractJSON? {
        guard let row = try database.rows("SELECT receipt FROM archive_entries WHERE op_id = ?", [.text(opID)]).first,
              let data = row[0].data else { return nil }
        return try ContractJSON.decode(try Self.decompress(data))
    }

    /// The archived fact, its content hash checked (PROTOCOL §15.2).
    func fact(opID: String) throws -> ContractJSON? {
        guard let row = try database.rows("SELECT fact, content_hash FROM archive_entries WHERE op_id = ?", [.text(opID)]).first,
              let data = row[0].data, let hash = row[1].text else { return nil }
        let bytes = try Self.decompress(data)
        guard ContractIdentity.sha256Hex(bytes) == hash else { throw ServerWireError.invalid("an archived fact whose content hash does not match") }
        return try ContractJSON.decode(bytes)
    }

    /// An archived history entry or cut of one episode.
    struct HistoryItem: Equatable, Sendable {
        var node: String
        var kind: String
        var time: Int64
        var removal: String?
    }

    /// The history entries and cuts of the episodes, with the account's clears and the restores of them.
    func historyItems(episodes: [String]) throws -> [String: [HistoryItem]] {
        var result: [String: [HistoryItem]] = [:]
        for episode in Set(episodes + ["*"]) {
            result[episode] = try database.rows("SELECT node_id, kind, time, removal FROM archive_history WHERE episode_id = ?", [.text(episode)]).map {
                HistoryItem(node: $0[0].text ?? "", kind: $0[1].text ?? "", time: $0[2].integer ?? 0, removal: $0[3].text)
            }
        }
        return result
    }

    /// Whether `node` is in the causal past of `cut` (the coverage walk, PROTOCOL §8): a walk from `cut` along its
    /// dependencies, through nodes not older than `node` (an older node can have no later node in its past).
    func isInPast(_ node: String, of cut: String, notBefore bound: (Int64, Int64)) throws -> Bool {
        var frontier = [cut], seen: Set<String> = [cut]
        while let current = frontier.popLast() {
            for row in try database.rows("SELECT dependency_id FROM archive_edges WHERE node_id = ?", [.text(current)]) {
                guard let dependency = row[0].text, seen.insert(dependency).inserted else { continue }
                if dependency == node { return true }
                if let at = try position(of: dependency), at < bound { continue }
                frontier.append(dependency)
            }
        }
        return false
    }

    /// A node's commit `(epoch, seq)`.
    func position(of node: String) throws -> (Int64, Int64)? {
        if let row = try database.rows("SELECT epoch, seq FROM archive_entries WHERE op_id = ?", [.text(node)]).first,
           let epoch = row[0].integer, let seq = row[1].integer { return (epoch, seq) }
        if let row = try database.rows("SELECT epoch, seq FROM archive_decisions WHERE decision_id = ?", [.text(node)]).first,
           let epoch = row[0].integer, let seq = row[1].integer { return (epoch, seq) }
        return nil
    }

    // MARK: - Sync log (PROTOCOL §15.5: the last 30 days or 5,000 entries; never payloads)
    //
    // The queue safeguards share its retention: kept 30 days (PROTOCOL §15), then pruned with the log's own old entries.

    static let logLimit = 5_000
    static let logAge: Int64 = 30 * 86_400_000

    /// The one place the sync log is written: every line is redacted here (`ServerSyncLog.redacted`), whoever wrote it.
    func log(_ kind: String, _ detail: String, now: Int64) throws {
        try database.execute("INSERT INTO sync_log(time, kind, detail) VALUES (?, ?, ?)",
                             [.integer(now), .text(ServerSyncLog.redacted(kind)), .text(ServerSyncLog.redacted(detail))])
        try database.execute("DELETE FROM sync_log WHERE time < ? OR id <= (SELECT max(id) FROM sync_log) - ?",
                             [.integer(now - Self.logAge), .integer(Int64(Self.logLimit))])
        try database.execute("DELETE FROM queue_safeguards WHERE time < ?", [.integer(now - Self.logAge)])
    }

    /// One entry from outside the sync engine (a refused export, PROTOCOL §11.5) into a server library's existing
    /// `sync.sqlite`; best effort, and never creates the file of a library that has none.
    static func append(to url: URL, kind: String, now: Date, detail: String) {
        guard FileManager.default.fileExists(atPath: url.path), let archive = try? ServerArchive(url: url) else { return }
        try? archive.log(kind, detail, now: Int64((now.timeIntervalSince1970 * 1_000).rounded(.down)))
        try? archive.database.close()
    }

    struct LogEntry: Equatable, Sendable {
        var time: Int64
        var kind: String
        var detail: String
    }

    /// Newest first.
    func logEntries() throws -> [LogEntry] {
        try database.rows("SELECT time, kind, detail FROM sync_log ORDER BY id DESC").map {
            LogEntry(time: $0[0].integer ?? 0, kind: $0[1].text ?? "", detail: $0[2].text ?? "")
        }
    }

    // MARK: - Queue safeguards (PROTOCOL §15: copies kept before a commit removes more than 75% of the queue)

    /// Saves safeguard copies in one durable transaction; one the archive already holds (by its own `id`) is skipped.
    func saveQueueSafeguards(_ records: [ContractJSON], now: Int64) throws {
        try database.transaction {
            for record in records {
                let id: LibrarySQLValue = record["id"]?.stringValue.map(LibrarySQLValue.text) ?? .null
                guard try database.scalar("SELECT count(*) FROM queue_safeguards WHERE safeguard_id = ?", [id]) == 0 else { continue }
                try database.execute("INSERT INTO queue_safeguards(time, record, safeguard_id) VALUES (?, ?, ?)",
                                     [.integer(now), .blob(try record.canonicalData()), id])
            }
        }
    }

    func queueSafeguards() throws -> [ContractJSON] {
        try database.rows("SELECT record FROM queue_safeguards ORDER BY id").compactMap { try $0[0].data.map { try ContractJSON.decode($0) } }
    }
}
