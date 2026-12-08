import Foundation
import Testing
@testable import NotTennaPodCore

/// A fact's receipt in the archive is its earliest (PROTOCOL §6.11): an original that arrives after a provisional
/// receipt replaces it, and a later receipt (a provisional one a recovery snapshot carries after the original, or a
/// commit publishing one the server keeps beside it) never replaces the original. Every other receipt is kept, the
/// fact is a causal node when any receipt admitted it, and its history entries follow the receipt that stands. A
/// recovery reads the archive's receipt, so it uploads the original the server may lack.
@Suite struct ServerArchiveReceiptTests {
    static let episode = "e1:" + String(repeating: "a", count: 64)

    /// A listening end with a history mark, depending on one earlier node.
    static func fact(_ op: String = ContractIdentity.randomUUID()) -> ContractJSON {
        ["op_id": .string(op), "author_id": .string(ContractIdentity.randomUUID()), "author_seq": 2,
         "dependencies": ["00000000-0000-4000-8000-000000000001"], "type": "session.end", "type_version": 1,
         "client_time": 1_000, "targets": [],
         "payload": ["episode": ["episode_id": .string(episode)], "activity": true, "history": true]]
    }

    static func entry(_ fact: ContractJSON, epoch: Int64, seq: Int64, index: Int64 = 0, outcome: String = "applied",
                      time: Int64 = 1_000) throws -> ServerAcceptedEntry {
        var receipt: ContractObject = ["op_id": fact["op_id"]!, "content_hash": .string(ContractIdentity.sha256Hex(try fact.canonicalBytes())),
                                       "outcome": .string(outcome), "normalized_time": .integer(time), "epoch": .integer(epoch),
                                       "seq": .integer(seq), "index": .integer(index), "key_id": "k1",
                                       "mac": .string(ContractIdentity.randomUUID())]
        if outcome == "rejected" { receipt["reason"] = "capability_not_declared"; receipt["frontier"] = [] }
        return try ServerAcceptedEntry(["fact": fact, "receipt": .object(receipt)])
    }

    static func archive() throws -> (ServerArchive, URL) { try ServerArchiveBoundedTests.archive() }

    static func commit(seq: Int64, epoch: Int64, _ entries: [ServerAcceptedEntry]) throws -> (ServerCommit, ContractJSON, SyncCursor) {
        let body: ContractJSON = ["epoch": .integer(epoch), "seq": .integer(seq),
                                  "accepted": .array(entries.map { ["fact": $0.fact, "receipt": $0.receipt] }),
                                  "decisions": [], "slots": [], "records": []]
        return (try ServerCommit(body), body, try SyncCursor(logID: ServerArchiveBoundedTests.log, epoch: epoch, seq: seq,
                                                             digest: String(repeating: "a", count: 64)))
    }

    static func superseded(_ archive: ServerArchive, _ op: String) throws -> [ContractJSON] {
        try archive.supersededReceipts(opID: op).map { try ContractJSON.decode($0) }
    }

    static func history(_ archive: ServerArchive) throws -> [ServerArchive.HistoryItem] {
        try archive.historyItems(episodes: [episode])[episode] ?? []
    }

    /// The phone holds the original (admitting) receipt; a recovery snapshot, then a pull, deliver the server's later
    /// (rejecting) one, as the server's snapshot carries a replaced fact's kept receipts after its own. The original
    /// stays, with its position, outcome, edges and history; the later receipt is kept once.
    @Test func aLaterReceiptNeverReplacesTheOriginal() throws {
        let (archive, folder) = try Self.archive()
        defer { try? archive.close(); try? FileManager.default.removeItem(at: folder) }
        let fact = Self.fact(), op = fact["op_id"]!.stringValue!
        let original = try Self.entry(fact, epoch: 1, seq: 7, index: 2, time: 1_000)
        let later = try Self.entry(fact, epoch: 2, seq: 3, outcome: "rejected", time: 5_000)
        try archive.archive(entries: [original], decisions: [], now: 0)
        // A snapshot: the fact's own receipt, then the kept one.
        try archive.archive(entries: [original, later], decisions: [], now: 1)
        // A pull carrying the later receipt again.
        let pulled = try Self.commit(seq: 4, epoch: 2, [later])
        try archive.archiveBounded(pulled.0, body: pulled.1, cursor: pulled.2, now: 2)

        #expect(try archive.receipt(opID: op) == original.receipt, "the original stands")
        #expect(try archive.factEntry(op)?.receipt == original.receipt, "a recovery uploads the original")
        let items = try archive.recoveryItems(after: nil).filter { $0.id == op }
        #expect(items.map { [$0.epoch, $0.seq, $0.index] } == [[1, 7, 2]], "the inventory names the original's position")
        #expect(try archive.position(of: op).map { [$0.0, $0.1] } == [1, 7])
        #expect(try Self.superseded(archive, op) == [later.receipt], "the later receipt is kept, once")
        #expect(try archive.dependencies(of: op).contains("00000000-0000-4000-8000-000000000001"))
        #expect(try Self.history(archive).filter { $0.node == op }.map(\.time) == [1_000, 1_000], "the original's history entries")
    }

    /// The server's only replacement (PROTOCOL §6.11): the phone holds a provisional (rejecting) receipt, and the commit
    /// carrying the recovered original replaces it. The fact becomes a causal node with its history at the original's
    /// time; the provisional receipt is kept.
    @Test func anOriginalReplacesALaterReceipt() throws {
        let (archive, folder) = try Self.archive()
        defer { try? archive.close(); try? FileManager.default.removeItem(at: folder) }
        let fact = Self.fact(), op = fact["op_id"]!.stringValue!
        let provisional = try Self.entry(fact, epoch: 2, seq: 3, outcome: "rejected", time: 5_000)
        let original = try Self.entry(fact, epoch: 1, seq: 7, index: 2, time: 1_000)
        try archive.archive(entries: [provisional], decisions: [], now: 0)
        #expect(try archive.dependencies(of: op).count == 1, "a rejected fact has no edges, only what it names")
        #expect(try Self.history(archive).isEmpty)
        let replaced = try Self.commit(seq: 5, epoch: 2, [original])
        try archive.archiveBounded(replaced.0, body: replaced.1, cursor: replaced.2, now: 1)

        #expect(try archive.receipt(opID: op) == original.receipt)
        #expect(try Self.superseded(archive, op) == [provisional.receipt])
        #expect(try archive.database.scalar("SELECT count(*) FROM archive_edges WHERE node_id = ?", [.text(op)]) == 1, "a causal node")
        #expect(try Self.history(archive).filter { $0.node == op }.map(\.time) == [1_000, 1_000])
        // The provisional receipt delivered again changes nothing.
        try archive.archive(entries: [provisional], decisions: [], now: 2)
        #expect(try archive.receipt(opID: op) == original.receipt && Self.superseded(archive, op) == [provisional.receipt])
    }

    /// A rejecting original replaces an admitting provisional receipt: the fact keeps its edges (a node by the kept
    /// receipt, PROTOCOL §6.11) and contributes no history.
    @Test func aRejectingOriginalLeavesANodeWithoutHistory() throws {
        let (archive, folder) = try Self.archive()
        defer { try? archive.close(); try? FileManager.default.removeItem(at: folder) }
        let fact = Self.fact(), op = fact["op_id"]!.stringValue!
        let provisional = try Self.entry(fact, epoch: 2, seq: 3, time: 5_000)
        let original = try Self.entry(fact, epoch: 1, seq: 7, outcome: "rejected", time: 1_000)
        try archive.archive(entries: [provisional, original], decisions: [], now: 0)
        #expect(try archive.receipt(opID: op) == original.receipt)
        #expect(try archive.database.scalar("SELECT count(*) FROM archive_edges WHERE node_id = ?", [.text(op)]) == 1)
        #expect(try Self.history(archive).filter { $0.node == op }.isEmpty)
    }

    /// An archive written while a later receipt replaced an earlier one (the earlier kept in `superseded_receipts`)
    /// holds the earlier again once it is opened.
    @Test func anArchiveHoldingALaterReceiptTakesTheOriginalBackWhenOpened() throws {
        let (archive, folder) = try Self.archive()
        defer { try? FileManager.default.removeItem(at: folder) }
        let fact = Self.fact(), op = fact["op_id"]!.stringValue!
        let original = try Self.entry(fact, epoch: 1, seq: 7, time: 1_000)
        let later = try Self.entry(fact, epoch: 2, seq: 3, outcome: "rejected", time: 5_000)
        try archive.archive(entries: [later], decisions: [], now: 0)
        try archive.database.transaction {
            try archive.database.execute("INSERT INTO superseded_receipts(op_id, receipt, replaced_at) VALUES (?, ?, 0)",
                                         [.text(op), .blob(try ServerArchive.compress(try original.receipt.canonicalBytes()))])
            try archive.database.execute("PRAGMA user_version = 0")
        }
        let url = archive.url
        try archive.close()
        let reopened = try ServerArchive(url: url)
        defer { try? reopened.close() }
        #expect(try reopened.receipt(opID: op) == original.receipt)
        #expect(try Self.superseded(reopened, op) == [later.receipt])
        #expect(try Self.history(reopened).filter { $0.node == op }.count == 2)
    }

    /// A retained entry's own receipt stands over the archive's when it is the same fact at an earlier position: the
    /// recovery inventories and uploads it.
    @Test func aRetainedOriginalStandsOverTheArchivesLaterReceipt() throws {
        let fact = Self.fact(), op = fact["op_id"]!.stringValue!
        let original = try Self.entry(fact, epoch: 1, seq: 7)
        let later = try Self.entry(fact, epoch: 2, seq: 3, outcome: "rejected")
        func item(_ entry: ServerAcceptedEntry) -> ServerArchive.RecoveryItem {
            .init(kind: .fact, id: op, contentHash: entry.contentHash, epoch: entry.epoch, seq: entry.seq, index: entry.index)
        }
        func retained(_ entry: ServerAcceptedEntry) -> FeedLibraryStore.ServerRetainedEntry {
            .init(opID: op, transport: ContractIdentity.randomUUID(), slot: 1, fact: fact, receipt: entry.receipt, secretIDs: [])
        }
        #expect(ServerSyncEngine.retainedReceiptStands(retained(original), over: item(later)))
        #expect(!ServerSyncEngine.retainedReceiptStands(retained(later), over: item(original)))
        #expect(!ServerSyncEngine.retainedReceiptStands(retained(original), over: item(original)))
        var other = item(later)
        other.contentHash = String(repeating: "0", count: 64)
        #expect(!ServerSyncEngine.retainedReceiptStands(retained(original), over: other), "another fact under the same ID")
    }

    // MARK: - An archive in which the last receipt to arrive stood

    /// Writes `entries` (receipts of one fact) as an archive did in which each receipt that arrived replaced the stored
    /// one, keeping it in `superseded_receipts` but leaving the fact's edges and history entries as the first made them;
    /// marked as not yet repaired.
    static func writeLastWins(_ archive: ServerArchive, _ entries: [ServerAcceptedEntry]) throws {
        try archive.archive(entries: [entries[0]], decisions: [], now: 0)
        try archive.database.transaction {
            for entry in entries.dropFirst() {
                guard let stored = try archive.database.rows("SELECT receipt FROM archive_entries WHERE op_id = ?", [.text(entry.opID)]).first?[0].data
                else { throw FeedLibraryError.corruptRecord }
                let receipt = try entry.receipt.canonicalBytes()
                guard try ServerArchive.decompress(stored) != receipt else { continue }
                try archive.database.execute("INSERT INTO superseded_receipts(op_id, receipt, replaced_at) VALUES (?, ?, 0)", [.text(entry.opID), .blob(stored)])
                try archive.database.execute("UPDATE archive_entries SET epoch = ?, seq = ?, idx = ?, outcome = ?, reason = ?, normalized_time = ?, receipt = ? WHERE op_id = ?",
                                             [.integer(entry.epoch), .integer(entry.seq), .integer(entry.index), .text(entry.outcome),
                                              entry.reason.map(LibrarySQLValue.text) ?? .null, .integer(entry.normalizedTime),
                                              .blob(try ServerArchive.compress(receipt)), .text(entry.opID)])
            }
            try archive.database.execute("PRAGMA user_version = 0")
        }
    }

    /// Everything the archive holds of one fact: its row, its receipt, every kept receipt, its edges and history entries.
    static func held(_ archive: ServerArchive, _ op: String) throws -> [String] {
        var lines = try archive.database.rows("SELECT epoch, seq, idx, outcome, coalesce(reason, ''), normalized_time, content_hash FROM archive_entries WHERE op_id = ?",
                                              [.text(op)]).map { row in "entry " + row.map { $0.integer.map(String.init) ?? $0.text ?? "" }.joined(separator: " ") }
        lines.append("receipt " + String(decoding: try archive.receipt(opID: op)?.canonicalBytes() ?? [], as: UTF8.self))
        lines += try archive.supersededReceipts(opID: op).map { "kept " + String(decoding: $0, as: UTF8.self) }.sorted()
        lines += try archive.database.rows("SELECT dependency_id FROM archive_edges WHERE node_id = ? ORDER BY dependency_id", [.text(op)])
            .map { "edge " + ($0[0].text ?? "") }
        lines += try archive.database.rows("SELECT episode_id, kind, time, coalesce(removal, '') FROM archive_history WHERE node_id = ? ORDER BY episode_id, kind",
                                           [.text(op)]).map { "history \($0[0].text ?? "") \($0[1].text ?? "") \($0[2].integer ?? -1) \($0[3].text ?? "")" }
        return lines
    }

    /// The receipts of one fact in the order they arrived: R1 is the original (earlier), R2 a later one.
    static func arrivals(_ name: String, _ fact: ContractJSON) throws -> [ServerAcceptedEntry] {
        let r1 = try entry(fact, epoch: 1, seq: 7, index: 2, time: 1_000), r1Rejected = try entry(fact, epoch: 1, seq: 7, index: 2, outcome: "rejected", time: 1_000)
        let r2 = try entry(fact, epoch: 2, seq: 3, time: 5_000), r2Rejected = try entry(fact, epoch: 2, seq: 3, outcome: "rejected", time: 5_000)
        switch name {
        case "rejected later, then admitting original": return [r2Rejected, r1]
        case "admitting later, then rejecting original": return [r2, r1Rejected]
        case "admitting later, then admitting original": return [r2, r1]
        case "rejecting original, then admitting later": return [r1Rejected, r2]
        default: return [r2Rejected, r1, r2Rejected, r1]
        }
    }

    /// An archive in which the last receipt to arrive stood is repaired once, when opened: each fact it touches holds
    /// exactly what an archive receiving the same receipts holds (the original standing, every other receipt kept once,
    /// edges when any receipt admitted the fact, and the history entries of the receipt that stands).
    @Test(arguments: ["rejected later, then admitting original", "admitting later, then rejecting original",
                      "admitting later, then admitting original", "rejecting original, then admitting later",
                      "later and original arriving twice each"])
    func anArchiveRepairedOnOpeningHoldsWhatAFreshOneWould(_ name: String) throws {
        let fact = Self.fact(), op = fact["op_id"]!.stringValue!
        let arrivals = try Self.arrivals(name, fact)
        let (fresh, freshFolder) = try Self.archive()
        defer { try? fresh.close(); try? FileManager.default.removeItem(at: freshFolder) }
        for entry in arrivals { try fresh.archive(entries: [entry], decisions: [], now: 0) }
        #expect(try fresh.receipt(opID: op)?["epoch"]?.integerValue == 1, "the original stands")

        let (old, folder) = try Self.archive()
        defer { try? FileManager.default.removeItem(at: folder) }
        try Self.writeLastWins(old, arrivals)
        let url = old.url
        try old.close()
        let repaired = try ServerArchive(url: url)
        defer { try? repaired.close() }
        #expect(try Self.held(repaired, op) == Self.held(fresh, op))
        #expect(try repaired.database.scalar("PRAGMA user_version") == 1)
    }

    /// A recovery that answered for a later receipt (the server held it, took it or knew it) sends the original again
    /// once the repair puts it back: those answers go back to `need`. Other answers, and those for a fact whose
    /// original already stood, stay.
    @Test func aRecoveryAnswerForTheLaterReceiptGoesBackToNeed() throws {
        let moved = Self.fact(), stood = Self.fact(), other = Self.fact()
        let ops = [moved, stood, other].map { $0["op_id"]!.stringValue! }
        let (old, folder) = try Self.archive()
        defer { try? FileManager.default.removeItem(at: folder) }
        try Self.writeLastWins(old, [try Self.entry(moved, epoch: 1, seq: 7), try Self.entry(moved, epoch: 2, seq: 3, outcome: "rejected")])
        try Self.writeLastWins(old, [try Self.entry(stood, epoch: 2, seq: 3, outcome: "rejected"), try Self.entry(stood, epoch: 1, seq: 8)])
        try old.archive(entries: [try Self.entry(other, epoch: 2, seq: 4)], decisions: [], now: 0)
        try old.setRecoveryProgress(recovery: "r", epoch: 2, [(.fact, ops[0], .init(status: "joined")), (.fact, ops[1], .init(status: "have")),
                                                              (.fact, ops[2], .init(status: "known"))])
        try old.setRecoveryProgress(recovery: "r", epoch: 1, [(.fact, ops[0], .init(status: "conflict"))])
        try old.database.transaction { try old.database.execute("PRAGMA user_version = 0") }
        let url = old.url
        try old.close()
        let repaired = try ServerArchive(url: url)
        defer { try? repaired.close() }
        #expect(try repaired.recoveryProgress(recovery: "r", epoch: 2).mapValues(\.status)
                    == ["fact/\(ops[0])": "need", "fact/\(ops[1])": "have", "fact/\(ops[2])": "known"])
        #expect(try repaired.recoveryProgress(recovery: "r", epoch: 1).mapValues(\.status) == ["fact/\(ops[0])": "conflict"])
    }
}
