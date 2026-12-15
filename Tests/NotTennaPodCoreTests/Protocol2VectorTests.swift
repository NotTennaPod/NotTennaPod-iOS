import Foundation
import Testing
@testable import NotTennaPodCore

/// The protocol-2 contract vectors a phone computes (CONTRACT "Protocol 2 vectors", PROTOCOL §17), run through the app's own
/// code: the reconnection after `history_expired`, the `state` snapshot's checks and application, the fork ledger kept in a
/// library's archive and cut coverage on an archive that prunes. What only the server computes (the running record, the
/// absence answer itself, the snapshot's form) is the server's runner; a case that needs it here takes the server's answer
/// from the vector.
struct Protocol2VectorTests {
    private func run(_ suite: String, _ check: (ContractJSON) throws -> String?) throws {
        let cases = try ContractVectorTests.cases(suite)
        var failures: [String] = []
        var ran = 0
        for (index, vector) in cases.enumerated() {
            let problem: String?
            do { problem = try check(vector) } catch { problem = "malformed case or crash: \(error)" }
            if problem != "server" { ran += 1 }
            if let problem, problem != "server" {
                failures.append("case \(index) (\(vector["description"]?.stringValue ?? "")): \(problem)")
            }
        }
        print("protocol-2 vectors: suite=\(suite) cases=\(cases.count) phone=\(ran) failures=\(failures.count)")
        #expect(ran > 0)
        #expect(failures.isEmpty, "\(suite): \(failures.count) of \(ran) cases fail\n\(failures.prefix(6).joined(separator: "\n"))")
    }

    // MARK: - absence.json (PROTOCOL §17.9)

    /// The phone's reaction to the server's answer: `merge` with anything unsent, otherwise silent; a reconnect pull while its
    /// cursor is served, otherwise a `state` snapshot from its cursor (the server decides delta or full); the log line's kind
    /// and day counts. The running record, the answer and a lineage mismatch are the server's.
    @Test func absence() throws {
        try run("absence") { vector in
            let expected = try #require(vector["expected"])
            guard vector["now"] != nil, expected["error"] == nil else { return "server" }
            guard let reason = expected["reason"]?.stringValue.flatMap(ServerHistoryExpired.Reason.init) else {
                return expected["client"]?.stringValue == "proceed" ? nil : "a refusal without a reason"
            }
            let floorSeq = try #require(vector["floor_seq"]?.integerValue), cursorSeq = try #require(vector["cursor_seq"]?.integerValue)
            // The day counts are the server's answer (`days`, `away_days`, `unavailable_days`); the phone only writes them.
            let expired = ServerHistoryExpired(reason: reason, days: expected["days"]?.integerValue.map { Int($0) },
                                               awayDays: expected["away_days"]?.integerValue.map { Int($0) },
                                               unavailableDays: expected["unavailable_days"]?.integerValue.map { Int($0) },
                                               floorSeq: floorSeq, installWatermark: 0)
            let reconnection = ServerReconnection(expired: expired, unsent: Int(try #require(vector["unsent"]?.integerValue)))
            var problems: [String] = []
            if reconnection.merges != (expected["client"]?.stringValue == "merge") { problems.append("merges \(reconnection.merges)") }
            let cursor = try SyncCursor(logID: "00000000-0000-4000-8000-000000000001", epoch: 1, seq: cursorSeq, digest: String(repeating: "0", count: 64))
            let wanted = expected["catch_up"]?.stringValue
            switch reconnection.catchUp(from: cursor) {
            case .pull: if wanted != "pull" { problems.append("pulls, wanted \(wanted ?? "nil")") }
            case .snapshot(let since):
                if wanted != "delta" && wanted != "state" || since != cursor { problems.append("asks for a snapshot, wanted \(wanted ?? "nil")") }
            }
            let line = reconnection.logLine(merged: reconnection.unsent, device: "iPhone")
            let kind = line.hasPrefix("The server was unavailable") ? "outage" : "away"
            if kind != expected["log"]?.stringValue { problems.append("log \(line)") }
            if let away = expired.awayDays, kind == "away", !line.contains("after \(away) day") { problems.append("log \(line)") }
            if let days = expired.days, let down = expired.unavailableDays, kind == "outage", !line.contains("for \(down) of the \(days) days") {
                problems.append("log \(line)")
            }
            return problems.isEmpty ? nil : problems.joined(separator: "; ")
        }
    }

    // MARK: - state_snapshot.json (PROTOCOL §17.11)

    /// Every item list a device must refuse is refused; every other is accepted and, applied over the device, gives `after`.
    @Test func stateSnapshot() throws {
        try run("state_snapshot") { vector in
            if ContractVectorTests.expectsError(vector) {
                do { try ServerStateSnapshot.check(try #require(vector["items"]?.arrayValue), manifest: try #require(vector["manifest"])) }
                catch is ServerSnapshotError { return nil }
                return "accepted a list it must refuse"
            }
            let expected = try #require(vector["expected"])
            let items = try #require(expected["items"]?.arrayValue)
            try ServerStateSnapshot.check(items, manifest: try #require(expected["manifest"]))
            let device = try #require(vector["device"])
            let after = ServerStateSnapshot.apply(items, delta: try #require(expected["delta"]?.boolValue), over: try Self.replica(device))
            return try Self.compare(after, try Self.replica(try #require(expected["after"])))
        }
    }

    static func replica(_ json: ContractJSON) throws -> ServerStateSnapshot.Replica {
        var records: [ServerRecordKey: ContractJSON] = [:]
        for record in json["records"]?.arrayValue ?? [] { records[try #require(ServerRecordKey(record))] = record }
        return .init(records: records, frontier: (json["frontier"]?.arrayValue ?? []).compactMap(\.stringValue),
                     queueKeys: json["queue_keys"]?.arrayValue ?? [])
    }

    static func compare(_ got: ServerStateSnapshot.Replica, _ wanted: ServerStateSnapshot.Replica) throws -> String? {
        let canonical = { (r: ServerStateSnapshot.Replica) throws -> [String] in
            try r.records.keys.sorted().map { try r.records[$0]!.canonicalString() }
        }
        if try canonical(got) != canonical(wanted) { return "records differ (\(got.records.count) against \(wanted.records.count))" }
        if got.frontier != wanted.frontier { return "frontier differs" }
        if try got.queueKeys.map({ try $0.canonicalString() }) != wanted.queueKeys.map({ try $0.canonicalString() }) { return "queue keys differ" }
        return nil
    }

    // MARK: - recovery_fork.json (PROTOCOL §17.11, §17.14, §17.18)

    /// A library's archive built from the steps it applied (its held commits, recorded keys and fork floor, pruned at the
    /// recovery floor): its fork floor and chain, its keys for the server's answer, and its records once the server's
    /// catch-up is applied, which must be the server's.
    @Test func recoveryFork() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("protocol2-fork-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        var index = 0
        try run("recovery_fork") { vector in
            index += 1
            let archive = try ServerArchive(url: folder.appendingPathComponent("\(index)/sync.sqlite"))
            defer { try? archive.close() }
            let device = try #require(vector["device"]), expected = try #require(vector["expected"])
            var cursor: SyncCursor?
            let logID = "00000000-0000-4000-8000-000000000001"
            func seals(_ step: ContractJSON) -> [(seq: Int64, digest: String, seal: ContractJSON?)] {
                (step["seals"]?.arrayValue ?? []).compactMap { s in
                    s["seq"]?.integerValue.flatMap { seq in s["digest"]?.stringValue.map { (seq, $0, nil) } }
                }
            }
            for step in try #require(device["steps"]?.arrayValue) {
                let kind = try #require(step.objectValue?.names.first), body = try #require(step[kind])
                let digest = try #require(body["digest"]?.stringValue)
                switch kind {
                case "protocol2_from":
                    cursor = try SyncCursor(logID: logID, epoch: 1, seq: try #require(body["seq"]?.integerValue), digest: digest)
                    try archive.beginProtocol2(at: try #require(cursor))
                case "pull":
                    let seq = try #require(body["seq"]?.integerValue)
                    try archive.recordPulledCommit(seq: seq, digest: digest, keys: try Self.keys(body), seal: nil)
                    cursor = try SyncCursor(logID: logID, epoch: 1, seq: seq, digest: digest)
                case "delta":
                    let head = try #require(body["head"]?.integerValue)
                    guard body["since"]?.integerValue == cursor?.seq else { return "a delta not from the cursor" }
                    try archive.recordDelta(since: try #require(cursor?.seq), head: head, digest: digest, keys: try Self.keys(body), seals: seals(body))
                    cursor = try SyncCursor(logID: logID, epoch: 1, seq: head, digest: digest)
                case "full":
                    let head = try #require(body["head"]?.integerValue)
                    try archive.recordFullSnapshot(head: head, digest: digest, seals: seals(body))
                    cursor = try SyncCursor(logID: logID, epoch: 1, seq: head, digest: digest)
                default: return "an unknown step \(kind)"
                }
            }
            let at = try #require(cursor)
            let floor = try #require(device["recovery_floor"]?.arrayValue)
            try archive.applyRecoveryFloor(epoch: try #require(floor.first?.integerValue), seq: try #require(floor.last?.integerValue), cursor: at.seq)
            var problems: [String] = []
            if try archive.forkFloor() != expected["fork_floor"]?.integerValue { problems.append("fork floor \(String(describing: try archive.forkFloor()))") }
            let chain = try archive.forkChain(cursor: at)
            let wantedChain = try #require(expected["chain"]?.arrayValue).map { ($0["seq"]?.integerValue ?? -1, $0["digest"]?.stringValue ?? "") }
            if chain.map(\.seq) != wantedChain.map(\.0) || chain.map(\.digest) != wantedChain.map(\.1) {
                problems.append("chain \(chain.map(\.seq)) against \(wantedChain.map(\.0))")
            }
            let server = try #require(vector["server"])
            let answer = try #require(expected["answer"]?.stringValue)
            let fork = expected["fork"]?.objectValue.map(ContractJSON.object)
            let keys = answer == "fork" ? try archive.forkKeys(after: try #require(fork?["seq"]?.integerValue)) : []
            if keys.map(\.json) != (expected["keys"]?.arrayValue ?? []) { problems.append("keys \(keys.count)") }
            // The catch-up as the server serves it: pulls from the cursor (a delta from it), a delta from the fork with the keys,
            // or a full snapshot.
            let since: ContractJSON? = switch answer {
            case "cursor": ["epoch": .integer(at.epoch), "seq": .integer(at.seq), "digest": .string(at.digest)]
            case "fork": fork
            default: nil
            }
            let (delta, items) = try ReferenceSnapshotServer(server).records(since: since, keys: keys)
            let after = ServerStateSnapshot.apply(items, delta: delta, over: try Self.replica(device))
            if let problem = try Self.compare(.init(records: after.records), .init(records: try Self.replica(["records": expected["records_after"] ?? []]).records)) {
                problems.append("after the catch-up: \(problem)")
            }
            return problems.isEmpty ? nil : problems.joined(separator: "; ")
        }
    }

    static func keys(_ body: ContractJSON) throws -> [ServerRecordKey] {
        try (body["keys"]?.arrayValue ?? []).map { try #require(ServerRecordKey($0)) }
    }

    /// The test's stand-in for the server's catch-up (PROTOCOL §17.11, the server's rule, which the server's runner checks):
    /// the record items of a `state` snapshot for `since` and `keys`, and whether it is a delta. Checked against every
    /// `state_snapshot` case below, so it serves what the server serves.
    struct ReferenceSnapshotServer {
        let server: ContractJSON
        init(_ server: ContractJSON) { self.server = server }

        func isDelta(since: ContractJSON?, keys: Int) -> Bool {
            guard let since, keys <= ServerProtocol2.maxSnapshotKeys, let seq = since["seq"]?.integerValue,
                  let header = server["chain"]?.arrayValue?.first(where: { $0["seq"]?.integerValue == seq }),
                  header["digest"] == since["digest"], since["epoch"] == nil || header["epoch"] == since["epoch"],
                  let floor = server["log_floor_seq"]?.integerValue, let f = server["f"]?.arrayValue,
                  let epoch = header["epoch"]?.integerValue, let changesFrom = server["changes_from"]?.integerValue else { return false }
            let inLog = seq >= floor - 1
            let afterF = (epoch, seq) >= (f.first?.integerValue ?? 0, f.last?.integerValue ?? 0)
            return (inLog || afterF) && seq >= changesFrom
        }

        func records(since: ContractJSON?, keys: [ServerRecordKey]) throws -> (Bool, [ContractJSON]) {
            var records: [ServerRecordKey: ContractJSON] = [:]
            for record in server["records"]?.arrayValue ?? [] {
                let object = try #require(record.objectValue)
                records[try #require(ServerRecordKey(record))] = .object(try ContractObject(members: object.members.filter { $0.name != "changed_seq" }.map { ($0.name, $0.value) }))
            }
            guard isDelta(since: since, keys: keys.count), let sinceSeq = since?["seq"]?.integerValue else {
                return (false, records.keys.sorted().map { ["record": records[$0]!] })
            }
            var touched = Set(keys)
            for record in server["records"]?.arrayValue ?? [] where (record["changed_seq"]?.integerValue ?? 0) > sinceSeq {
                touched.insert(try #require(ServerRecordKey(record)))
            }
            for removal in server["removals"]?.arrayValue ?? [] where (removal["seq"]?.integerValue ?? 0) > sinceSeq {
                touched.insert(try #require(ServerRecordKey(removal)))
            }
            return (true, touched.sorted().map { records[$0].map { ["record": $0] } ?? ["record_removed": $0.json] })
        }
    }

    /// The stand-in serves each `state_snapshot` case's record items exactly.
    @Test func referenceSnapshotServerServesTheVectors() throws {
        try run("state_snapshot") { vector in
            guard !ContractVectorTests.expectsError(vector) else { return "server" }
            let request = try #require(vector["request"]), expected = try #require(vector["expected"])
            let keys = try (request["keys"]?.arrayValue ?? []).map { try #require(ServerRecordKey($0)) }
            let since = request["since"].flatMap { $0.isNull ? nil : $0 }
            let (delta, items) = try ReferenceSnapshotServer(try #require(vector["server"])).records(since: since, keys: keys)
            let wanted = try #require(expected["items"]?.arrayValue).filter { $0["record"] != nil || $0["record_removed"] != nil }
            guard delta == expected["delta"]?.boolValue else { return "delta \(delta)" }
            return items == wanted ? nil : "record items differ"
        }
    }

    // MARK: - cut_coverage.json (PROTOCOL §17.12, §17.18)

    /// A library's archive fed the case's pulls and snapshot (nodes, edges, history rows, the server's answers), pruned at each
    /// floor by `ServerArchive.prunable` and `prune`, with the pending facts as overlays: the displayed history comes from the
    /// projector's derivation over the archive's reader, and each accepted reset's cut of the phone's own sessions from the
    /// session's own coverage.
    @Test func cutCoverage() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("protocol2-cuts-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        var index = 0
        try run("cut_coverage") { vector in
            index += 1
            var phone = try CoveragePhone(folder: folder.appendingPathComponent("\(index)"))
            defer { phone.close() }
            for event in try #require(vector["phone"]?.arrayValue) { try phone.apply(event) }
            let expected = try #require(vector["expected"]?["displayed"])
            var problems: [String] = []
            for episode in try #require(vector["episodes"]?.arrayValue).compactMap(\.stringValue) {
                let shown = try phone.displayedHistory(episode)
                let wanted = expected["history"]?[episode]?.integerValue
                if shown != wanted { problems.append("history of \(episode.prefix(10)): \(String(describing: shown)) against \(String(describing: wanted))") }
            }
            let resets = try phone.resets()
            let wantedResets = try #require(expected["resets"]?.arrayValue).map {
                "\($0["reset"]?.stringValue ?? "")/\($0["session"]?.stringValue ?? ""): \(String(describing: $0["ordinal"]?.integerValue))"
            }
            if resets != wantedResets { problems.append("resets \(resets) against \(wantedResets)") }
            return problems.isEmpty ? nil : problems.joined(separator: "; ")
        }
    }

    /// The events of a `cut_coverage` case applied to a real archive (`sync.sqlite`); the library's `ntp_nodes` (knowledge
    /// clock and publication) and its outbox are kept beside it, as the library keeps them.
    struct CoveragePhone {
        struct Node { var publication: Int64; var clock: Int64; var cut: String?; var episode: String? }
        let folder: URL
        var archive: ServerArchive
        var nodes: [String: Node] = [:]
        var clock: Int64 = 0
        var merged: [String: String] = [:]
        var history: [String: Int64] = [:]
        var outbox: [(fact: ContractJSON, clock: Int64)] = []
        /// The phone's own sessions' saves: `session → [(ordinal, node)]`, kept whatever is pruned.
        var exports: [String: [(Int64, String)]] = [:]

        /// The library beside the archive: the phone's own unsent changes (none here).
        let library: LibrarySQLite

        init(folder: URL) throws {
            self.folder = folder
            archive = try ServerArchive(url: folder.appendingPathComponent("0/sync.sqlite"))
            library = try LibrarySQLite(url: folder.appendingPathComponent("library.sqlite"))
        }

        func close() { try? archive.close() }

        mutating func apply(_ event: ContractJSON) throws {
            let kind = try #require(event.objectValue?.names.first), body = try #require(event[kind])
            clock += 1
            switch kind {
            case "pending":
                outbox.append((body, clock))
            case "pull", "snapshot":
                if kind == "snapshot" {
                    // The snapshot replaces what the library held (its own sessions' saves stay in the session store).
                    try archive.close()
                    archive = try ServerArchive(url: folder.appendingPathComponent("\(clock)/sync.sqlite"))
                    nodes = [:]
                }
                for node in body["nodes"]?.arrayValue ?? [] { try insert(node) }
                if let merges = body["merged"]?.objectValue {
                    merged = Dictionary(uniqueKeysWithValues: merges.members.compactMap { m in m.value.stringValue.map { (m.name, $0) } })
                }
                if let records = body["history"]?.objectValue {
                    history = Dictionary(uniqueKeysWithValues: records.members.compactMap { m in m.value.integerValue.map { (m.name, $0) } })
                }
                for answer in body["cut_coverage"]?.arrayValue ?? [] { try archive.recordCutCoverage(answer) }
                outbox.removeAll { nodes[$0.fact["id"]?.stringValue ?? ""] != nil }
                if let floor = body["floor"]?.integerValue { try prune(at: floor) }
            default:
                throw Protocol2VectorTests.Malformed(description: "unknown phone event \(kind)")
            }
        }

        private mutating func insert(_ node: ContractJSON) throws {
            let id = try #require(node["id"]?.stringValue), publication = try #require(node["pub"]?.integerValue)
            let time = try #require(node["time"]?.integerValue), episode = node["episode"]?.stringValue
            let cut = node["cut"]?.stringValue
            let type = switch cut {
            case "removal": "history.remove"
            case "clear": "history.clear"
            case "reset": "statistics.reset"
            default: node["restore"] != nil ? "history.restore" : node["export"] != nil ? "session.checkpoint"
                : node["entry"]?.boolValue == true ? "session.start" : "episode.favorite"
            }
            let db = archive.database
            try db.execute("INSERT OR REPLACE INTO archive_entries(op_id, content_hash, epoch, seq, idx, outcome, reason, type, author_id, normalized_time, fact, receipt) VALUES (?, '', 1, ?, 0, 'applied', NULL, ?, NULL, ?, x'', x'')",
                           [.text(id), .integer(publication), .text(type), .integer(time)])
            for dependency in (node["edges"]?.arrayValue ?? []).compactMap(\.stringValue) {
                try db.execute("INSERT OR IGNORE INTO archive_edges(node_id, dependency_id) VALUES (?, ?)", [.text(id), .text(dependency)])
            }
            let on = episode ?? ""
            let row: (String, String, String?)? = switch cut {
            case "removal": (on, "remove", nil)
            case "clear": ("*", "clear", nil)
            default: node["restore"] != nil ? (on, "restore", node["restore"]?.stringValue)
                : node["entry"]?.boolValue == true ? (on, "activity", nil) : nil
            }
            if let row {
                try db.execute("INSERT OR IGNORE INTO archive_history(episode_id, node_id, kind, time, removal) VALUES (?, ?, ?, ?, ?)",
                               [.text(row.0), .text(id), .text(row.1), .integer(time), row.2.map(LibrarySQLValue.text) ?? .null])
            }
            nodes[id] = Node(publication: publication, clock: clock, cut: cut, episode: episode)
            if let export = node["export"], node["own"]?.boolValue == true, let session = export["session"]?.stringValue,
               let ordinal = export["ordinal"]?.integerValue {
                exports[session, default: []].removeAll { $0.0 == ordinal }
                exports[session, default: []].append((ordinal, id))
                exports[session]?.sort { $0.0 < $1.0 }
            }
        }

        private mutating func prune(at floor: Int64) throws {
            let held = try nodes.filter { try archive.isRetained($0.key) }.map { (id: $0.key, publication: $0.value.publication, clock: $0.value.clock) }
            let named = Set(outbox.compactMap { $0.fact["restore"]?.stringValue })
            try archive.prune(ServerArchive.prunable(held, floor: floor, oldestOutboxClock: outbox.map(\.clock).min(), named: named), floor: floor)
        }

        func root(_ episode: String) -> String {
            var current = episode
            while let next = merged[current] { current = next }
            return current
        }

        /// The projector's derivation, with the pending facts as the overlays the library writes for them.
        func displayedHistory(_ episode: String) throws -> Int64? {
            let reader = try ServerArchiveReader(url: archive.url)
            defer { reader.close() }
            var local: [ServerOverlayRow] = [], accountCuts: [ServerOverlayRow] = []
            for (fact, clock) in outbox {
                let op = fact["id"]?.stringValue ?? ""
                if fact["clear"]?.boolValue == true {
                    accountCuts.append(.init(opID: op, entity: "account", id: "", property: "history", kind: "history_cut", value: nil, clock: clock))
                    continue
                }
                guard let on = fact["episode"]?.stringValue, root(on) == episode else { continue }
                if let removal = fact["restore"]?.stringValue {
                    local.append(.init(opID: op, entity: "episode", id: episode, property: "history", kind: "history_restore", value: .string(removal), clock: clock))
                } else if fact["entry"]?.boolValue == true {
                    local.append(.init(opID: op, entity: "episode", id: episode, property: "history", kind: "activity", value: fact["time"], clock: clock))
                } else if fact["remove"]?.boolValue == true {
                    local.append(.init(opID: op, entity: "episode", id: episode, property: "history", kind: "history_cut", value: nil, clock: clock))
                }
            }
            let base = history[episode]
            guard !(local.isEmpty && accountCuts.isEmpty) else { return base }
            // The episode's archived entries and cuts, with those of the episodes merged into it.
            let episodes = Set(nodes.values.compactMap(\.episode) + [episode]).filter { root($0) == episode }
            let items = try episodes.sorted().flatMap { try reader.items($0) }
            return try ServerProjector.derivedHistory(base: base, items: items, local: local, accountCuts: accountCuts, history: reader,
                                                      clock: { nodes[$0]?.clock })
        }

        /// Each retained accepted reset's cut of each of the phone's own sessions: the session's own coverage.
        func resets() throws -> [String] {
            let reader = try ServerArchiveReader(url: archive.url)
            defer { reader.close() }
            var result: [String] = []
            for (reset, _) in try nodes.filter({ try $0.value.cut == "reset" && archive.isRetained($0.key) }).sorted(by: { $0.key < $1.key }) {
                for session in exports.keys.sorted() {
                    var state = ServerSyncSession(localSession: UUID(), episodeID: 0, incarnation: "", start: 0)
                    state.id = session
                    state.exports = (exports[session] ?? []).map { .init(op: $0.1, ordinal: $0.0, contribution: $0.0) }
                    try state.noteAcceptedCut(by: reset, reader, unsentIn: library)
                    result.append("\(reset)/\(session): \(String(describing: state.cutAccepted?.ordinal))")
                }
            }
            return result
        }
    }

    struct Malformed: Error, CustomStringConvertible { let description: String }
}
