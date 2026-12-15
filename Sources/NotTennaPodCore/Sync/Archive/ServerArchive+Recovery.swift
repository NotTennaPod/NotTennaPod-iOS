import Foundation

/// What the archive gives a recovery after a server restore (PROTOCOL §6.11–6, PROTOCOL §6.11): every
/// archived fact and decision with its receipt position, in receipt order, for the inventory; the entries themselves
/// for the upload; and each entry's progress, kept in `recovery_progress` under the recovery and the server epoch it
/// was answered in, so a crash resumes where it stopped and a second restore starts the inventory again.
extension ServerArchive {
    /// One inventory entry: a fact `{kind: fact, op_id, content_hash, position}` or a decision `{kind: decision,
    /// decision_id, rank}`.
    struct RecoveryItem: Sendable, Equatable {
        enum Kind: String, Sendable { case fact, decision }
        var kind: Kind
        var id: String
        var contentHash: String?
        var epoch: Int64
        var seq: Int64
        var index: Int64

        /// Receipt order `(epoch, seq, index, id)`, which is causal order for accepted facts (PROTOCOL §6.11); a decision's
        /// index follows the fact whose acceptance made it (PROTOCOL §6.10.8).
        static func receiptOrder(_ a: RecoveryItem, _ b: RecoveryItem) -> Bool {
            if a.epoch != b.epoch { return a.epoch < b.epoch }
            if a.seq != b.seq { return a.seq < b.seq }
            if a.index != b.index { return a.index < b.index }
            return a.id.utf8.lexicographicallyPrecedes(b.id.utf8)
        }

        var inventory: ContractJSON {
            switch kind {
            case .fact:
                ["kind": "fact", "op_id": .string(id), "content_hash": .string(contentHash ?? ""),
                 "position": [.integer(epoch), .integer(seq), .integer(index)]]
            case .decision:
                ["kind": "decision", "decision_id": .string(id), "rank": [.integer(epoch), .integer(seq)]]
            }
        }
    }

    /// The archived facts and decisions, all of them, or those published after `after` (`(epoch, seq)`, exclusive): received
    /// after it, or named in `published`, the nodes the library knows were published after it (a receipt is never later than
    /// its publication, which a fact recovered after a restore has later than its receipt).
    func recoveryItems(after: (epoch: Int64, seq: Int64)?, published: Set<String> = []) throws -> [RecoveryItem] {
        let list = LibrarySQLValue.text(ContractJSON.array(published.sorted().map(ContractJSON.string)).canonicalText)
        let bound = after.map { [LibrarySQLValue.integer($0.epoch), .integer($0.epoch), .integer($0.seq), list] } ?? []
        func condition(_ id: String) -> String {
            after == nil ? "" : " WHERE epoch > ? OR (epoch = ? AND seq > ?) OR \(id) IN (SELECT value FROM json_each(?))"
        }
        var items = try database.rows("SELECT op_id, content_hash, epoch, seq, idx FROM archive_entries" + condition("op_id"), bound).compactMap { row -> RecoveryItem? in
            guard let id = row[0].text, let hash = row[1].text, let epoch = row[2].integer, let seq = row[3].integer else { return nil }
            return RecoveryItem(kind: .fact, id: id, contentHash: hash, epoch: epoch, seq: seq, index: row[4].integer ?? 0)
        }
        items += try database.rows("SELECT decision_id, epoch, seq, idx FROM archive_decisions" + condition("decision_id"), bound).compactMap { row -> RecoveryItem? in
            guard let id = row[0].text, let epoch = row[1].integer, let seq = row[2].integer else { return nil }
            return RecoveryItem(kind: .decision, id: id, epoch: epoch, seq: seq, index: row[3].integer ?? 0)
        }
        return items
    }

    /// The archived facts these authors wrote.
    func facts(authoredBy authors: Set<String>) throws -> Set<String> {
        guard !authors.isEmpty else { return [] }
        return Set(try database.rows("SELECT op_id FROM archive_entries WHERE author_id IN (SELECT value FROM json_each(?))",
                                     [.text(ContractJSON.array(authors.sorted().map(ContractJSON.string)).canonicalText)]).compactMap { $0[0].text })
    }

    /// An archived fact and its receipt, the content hash checked (PROTOCOL §15.2).
    func factEntry(_ opID: String) throws -> (fact: ContractJSON, receipt: ContractJSON)? {
        guard let fact = try fact(opID: opID), let receipt = try receipt(opID: opID) else { return nil }
        return (fact, receipt)
    }

    /// What an archived fact or decision names: its dependency edges, and a fact's `previous_op_id` and dependencies
    /// (a rejected fact has no edges).
    func dependencies(of id: String) throws -> Set<String> {
        var names = Set(try database.rows("SELECT dependency_id FROM archive_edges WHERE node_id = ?", [.text(id)]).compactMap { $0[0].text })
        if let fact = try fact(opID: id) { names.formUnion(FeedLibraryStore.named(fact)) }
        return names
    }

    /// An archived decision as recorded, with its `key_id` and `mac`.
    func decision(_ id: String) throws -> ContractJSON? {
        guard let data = try database.rows("SELECT decision FROM archive_decisions WHERE decision_id = ?", [.text(id)]).first?.first?.data else { return nil }
        return try ContractJSON.decode(try Self.decompress(data))
    }

    // MARK: - Progress (`recovery_progress`)

    /// What a recovery knows of one entry: its inventory answer or upload result (`have`, `need`, `conflict`,
    /// `joined`, `known`, `replaced`, `part_stored`, `dependency_missing`, `invalid_receipt`, `invalid`), what it was
    /// missing, and a framed fact's upload framing.
    struct RecoveryProgress: Codable, Equatable, Sendable {
        var status: String
        var missing: [String]?
        var framing: ServerFraming?

        static let recovered: Set<String> = ["have", "joined", "known", "replaced"]
        /// Quarantined because it depends on an entry that can never be restored.
        static let blocked = "blocked"
        /// Protocol 2: the server can't join it at its place (PROTOCOL §17.14). This library's own change is sent again as a late
        /// change; another device's can't be recovered.
        static let beforeFloor = "before_floor"
        /// Protocol 2: this library's own `before_floor` change, back in the outbox as a late change: done for the recovery.
        static let sentAgain = "sent_again"
        static let problems: Set<String> = ["conflict", "invalid_receipt", "invalid", "too_large", blocked, beforeFloor]
        var isRecovered: Bool { Self.recovered.contains(status) }
        var isProblem: Bool { Self.problems.contains(status) }
        /// Neither restored, nor sent again, nor a problem: it waits.
        var isWaiting: Bool { !isRecovered && !isProblem && status != Self.sentAgain }
    }

    static func progressKey(recovery: String, epoch: Int64, _ kind: RecoveryItem.Kind, _ id: String) -> String {
        "\(recovery)/\(epoch)/\(kind.rawValue)/\(id)"
    }

    /// Every entry's progress in one recovery and epoch, by `kind/id`.
    func recoveryProgress(recovery: String, epoch: Int64) throws -> [String: RecoveryProgress] {
        let prefix = "\(recovery)/\(epoch)/"
        var result: [String: RecoveryProgress] = [:]
        for row in try database.rows("SELECT key, value FROM recovery_progress WHERE key >= ? AND key < ?", [.text(prefix), .text(prefix + "\u{FFFF}")]) {
            guard let key = row[0].text, let data = row[1].data,
                  let value = try? JSONDecoder().decode(RecoveryProgress.self, from: data) else { continue }
            result[String(key.dropFirst(prefix.count))] = value
        }
        return result
    }

    /// Records progress durably, in one transaction.
    func setRecoveryProgress(recovery: String, epoch: Int64, _ values: [(kind: RecoveryItem.Kind, id: String, progress: RecoveryProgress)]) throws {
        guard !values.isEmpty else { return }
        try database.transaction {
            for value in values {
                try database.execute("INSERT OR REPLACE INTO recovery_progress(key, value) VALUES (?, ?)",
                                     [.text(Self.progressKey(recovery: recovery, epoch: epoch, value.kind, value.id)),
                                      .blob(try JSONEncoder().encode(value.progress))])
            }
        }
    }

    /// Forgets a finished recovery's progress (its entries' outcomes stay with the retained entries they concern).
    func clearRecoveryProgress(except recovery: String?) throws {
        try database.transaction {
            if let recovery {
                try database.execute("DELETE FROM recovery_progress WHERE key NOT LIKE ?", [.text(recovery + "/%")])
            } else {
                try database.execute("DELETE FROM recovery_progress")
            }
        }
    }
}
