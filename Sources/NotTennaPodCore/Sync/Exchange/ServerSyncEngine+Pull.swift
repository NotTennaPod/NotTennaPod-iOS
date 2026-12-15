import Foundation

/// Why a pull view was discarded (PROTOCOL §6.6).
enum ServerPullError: Error, Equatable, Sendable {
    /// A commit does not chain from the cursor to the head (PROTOCOL §6.4), or a part is malformed.
    case verificationFailed(String)
}

/// How far a pull got. What a recovery does after its catch-up needs a view of the server's head.
enum ServerPullReach: Equatable, Sendable {
    /// The server answered a verified view up to its head, and every commit of it is archived.
    case head
    /// Commits archived earlier are applied first; the server was not asked.
    case pendingFirst
    /// The server was not asked, or nothing verified: a pause, a pull the server refused, a view discarded twice.
    case blocked
}

/// Pulling (PROTOCOL §6.6): `POST /v1/pull` pages spooled to `staging/pull/` until `has_more` is false, every
/// commit verified against the digest chain from the cursor to the head, then archived in `sync.sqlite` in one
/// transaction. Nothing live changes here; the applier then applies the archived commits one unit at a time.
extension ServerSyncEngine {
    @discardableResult
    func pull(_ report: inout ServerExchangeReport) async throws -> ServerPullReach {
        // A `state` snapshot activated before an interruption, or whose unit applied since, finishes first.
        try await finishStateActivation()
        // A reconnection whose cursor the server no longer serves takes what changed by a `state` snapshot (PROTOCOL §17.9).
        if let since = try await reconnectionSnapshotSince() { return try await stateCatchUp(since: since, &report) }
        for attempt in 0..<2 {
            do {
                let (count, reach) = try await pullView()
                report.pulledCommits += count
                return reach
            } catch let error as ServerPullError {
                // A view that fails verification is discarded and pulled again (PROTOCOL §6.6). Its reason is this app's own words,
                // with the server's numbers only.
                log("pull", "discarded: \(error)")
                if attempt == 1 { backoff(&report) }
            }
        }
        return .blocked
    }

    /// Pulls one view and archives it. Returns the number of commits archived, and how far it got. The view's pages stay
    /// in `staging/pull/` until its commits are archived: a pull cut off (the background time ending, the connection lost,
    /// the app ended) continues from its last page at the next exchange, as PROTOCOL §6.6's position-based, retry-safe
    /// paging allows, instead of downloading the view again. Nothing is archived before the whole view verifies.
    private func pullView() async throws -> (Int, ServerPullReach) {
        let state = try await store.serverExchangeState()
        if let pause = state.pause, !pause.pullsContinue { return (0, .blocked) }
        // A pull the server refused waits for an explicit retry or an update.
        guard state.permits(.pull), let cursor = state.cursor else { return (0, .blocked) }
        // Commits archived but not applied apply first, from the archive (PROTOCOL §6.6).
        guard try archive.pendingCommitCount(after: cursor.seq) == 0 else { return (0, .pendingFirst) }
        let folder = staging.appendingPathComponent("pull", isDirectory: true)
        var spool: ServerPullSpool
        if let kept = ServerPullSpool.resumable(folder, cursor: cursor, installID: state.installID) {
            spool = kept
            if kept.state.pages > 0 { log("pull", "continued after \(kept.state.pages) pages") }
        } else {
            spool = try ServerPullSpool.start(folder, cursor: cursor, installID: state.installID)
        }
        do {
            let result = try await pullView(&spool, cursor: cursor, state: state)
            ServerPullSpool.remove(folder)
            return result
        } catch {
            // An answer that says the view is no use (it does not verify, a kept page is damaged, the server refused the
            // view) starts again from the cursor; an interruption (cancelled, no connection, no answer in time, a server
            // busy or restarting, not enough space, ended) keeps it.
            if ServerPullSpool.discards(after: error) { ServerPullSpool.remove(folder) }
            throw error
        }
    }

    private func pullView(_ spool: inout ServerPullSpool, cursor: SyncCursor, state: ServerExchangeState) async throws -> (Int, ServerPullReach) {
        while !spool.state.complete {
            try Task.checkCancellation()
            // A view of more than one page is bulk work: no further page is asked for unless it, and archiving what is
            // kept, leave the space the app keeps for its own writes (an ordinary one-page pull is never held back).
            if spool.state.pages > 0 { try spool.checkSpace(spool.state.last, disk) }
            var body: ContractObject = ["cursor": .string(spool.state.from), "install_id": .string(state.installID),
                                        "acked_install_seq": .integer(state.acked)]
            if let page = spool.state.next { body["page"] = .string(page) }
            try stampMember(&body)
            // The recovery floor this library last pruned on (PROTOCOL §17.10): the server's cut answers are exact through it.
            if speaksProtocol2, let floor = try archive.appliedRecoveryFloor() { body["pruned_through"] = [.integer(floor.epoch), .integer(floor.seq)] }
            // A reconnection's pull is not checked for absence (PROTOCOL §17.10).
            if speaksProtocol2, try archive.reconnection() != nil { body["reconnect"] = true }
            let answer = try await ServerRequestRefused.mapping(.pull) { try await transport.pull(.object(body)) }
            guard let encoded = answer["head"]?.stringValue, (try? SyncCursor(encoded: encoded)) != nil else {
                throw ServerPullError.verificationFailed("a page without a head")
            }
            if let head = spool.state.head, head != encoded { throw ServerPullError.verificationFailed("pages of different heads") }
            var next: String?
            if answer["has_more"]?.boolValue == true {
                guard let token = answer["next"]?.stringValue, !token.isEmpty else { throw ServerPullError.verificationFailed("no next page") }
                next = token
            }
            try spool.add(answer, head: encoded, next: next, watermark: answer["install_watermark"]?.integerValue, disk: disk)
            try crash("pull.page")
        }
        try crash("pull.spooled")
        guard let encoded = spool.state.head, let head = try? SyncCursor(encoded: encoded), let from = try? SyncCursor(encoded: spool.state.from) else {
            return (0, .blocked)
        }
        guard head.logID == cursor.logID else { throw ServerExchangeError.server(status: 409, code: "lineage_mismatch", retryAfter: nil) }
        // Pass 1: the digest chain from the view's cursor to the head, over the strictly decoded commits. A view kept from
        // an earlier exchange whose first commits were archived and applied since must hold the library's cursor on its chain.
        var digest = ContractHex.decode(from.digest) ?? []
        var seq = from.seq
        var onChain = cursor.seq == from.seq
        try forEachCommit(spool) { json in
            guard let commitSeq = json["seq"]?.integerValue, commitSeq == seq + 1 else {
                throw ServerPullError.verificationFailed("commit \(json["seq"]?.integerValue ?? -1) after \(seq)")
            }
            digest = try Self.nextDigest(digest, json)
            seq = commitSeq
            if seq == cursor.seq { onChain = ContractHex.encode(digest) == cursor.digest }
        }
        guard seq == head.seq, ContractHex.encode(digest) == head.digest else {
            throw ServerPullError.verificationFailed("the chain ends at \(seq), not the head \(head.seq)")
        }
        guard onChain else { throw ServerPullError.verificationFailed("the kept view does not hold the cursor \(cursor.seq)") }
        // The stamp of the head the view reached, stored once its commits are archived (PROTOCOL §17.8).
        let last = try spool.pageJSON(spool.state.pages - 1)
        guard seq > cursor.seq else {
            try await noteStamp(last["sync_stamp"], horizon: last["floor"]?["horizon"])
            try notePulledFloor(last["floor"])
            return (0, .head)
        }
        // Pass 2: archive every commit of the verified view after the cursor, in order, in bounded transactions (a
        // playback save never waits behind a long archive write). Cut off here, what was archived applies first next time.
        var count = 0
        let now = now()
        digest = ContractHex.decode(from.digest) ?? []
        // A protocol-2 library keeps each pulled commit's record keys and seal for a later fork (PROTOCOL §17.18), and the
        // server's cut answers (§17.12); the keys are recorded before the commit is archived, so none is ever missing.
        let ledger = try archive.forkFloor() != nil
        try forEachCommit(spool, evidence: { kind, body in
            guard ledger else { return }
            if kind == "seal", let seq = body["seq"]?.integerValue, let sealed = body["digest"]?.stringValue {
                try archive.holdCommit(seq: seq, digest: sealed, seal: body)
            } else if kind == "cut_coverage" {
                try archive.recordCutCoverage(body)
            }
        }) { json in
            try Task.checkCancellation()
            digest = try Self.nextDigest(digest, json)
            guard let commit = try? ServerCommit(json) else { throw ServerPullError.verificationFailed("a malformed commit \(json["seq"]?.integerValue ?? -1)") }
            guard commit.seq > cursor.seq else { return }
            if ledger { try archive.recordPulledCommit(seq: commit.seq, digest: ContractHex.encode(digest), keys: commit.records.map(\.key), seal: nil) }
            // The cursor names the server's epoch (its head's), not the epoch the commit was made in: after a restore the
            // commits before it keep their own, and a cursor naming one would be refused (PROTOCOL §6.3).
            try archive.archiveBounded(commit, body: json, cursor: try SyncCursor(logID: head.logID, epoch: head.epoch, seq: commit.seq,
                                                                                  digest: ContractHex.encode(digest)), now: now)
            count += 1
        }
        pullWatermark = spool.state.watermark
        try crash("pull.archived")
        try await noteStamp(last["sync_stamp"], horizon: last["floor"]?["horizon"])
        try notePulledFloor(last["floor"])
        log("pull", "\(count) commits to \(head.seq)")
        return (count, .head)
    }

    /// The digest chain's next link; a commit it cannot be computed for does not verify.
    private static func nextDigest(_ previous: [UInt8], _ commit: ContractJSON) throws -> [UInt8] {
        guard let next = try? ContractHash.nextDigest(previous: previous, commit) else {
            throw ServerPullError.verificationFailed("commit \(commit["seq"]?.integerValue ?? -1) cannot be hashed")
        }
        return next
    }

    /// The commits of spooled pages in order, a commit larger than a page reassembled from its parts; a protocol-2 page's
    /// `{seal}` and `{cut_coverage}` items to `evidence`, by kind, after the commit they follow. A kept page that is missing,
    /// damaged or does not decode makes the view useless (`ServerPullError`): it is discarded and pulled again.
    private func forEachCommit(_ spool: ServerPullSpool, evidence: (String, ContractJSON) throws -> Void = { _, _ in },
                               _ body: (ContractJSON) throws -> Void) throws {
        var parts: (seq: Int64, count: Int64, next: Int64, bytes: [UInt8])?
        for page in 0..<spool.state.pages {
            let decoded = try spool.pageJSON(page)
            for item in decoded["items"]?.arrayValue ?? [] {
                if let commit = item["commit"] {
                    guard parts == nil else { throw ServerPullError.verificationFailed("an unfinished framed commit") }
                    try body(commit)
                    continue
                }
                if let kind = ["seal", "cut_coverage"].first(where: { item[$0] != nil }), let value = item[kind] {
                    guard parts == nil else { throw ServerPullError.verificationFailed("an unfinished framed commit") }
                    try evidence(kind, value)
                    continue
                }
                guard let part = item["commit_part"], let seq = part["seq"]?.integerValue, let index = part["part_index"]?.integerValue,
                      let count = part["part_count"]?.integerValue, count >= 1, let data = part["data"]?.stringValue else {
                    throw ServerPullError.verificationFailed("a malformed item")
                }
                guard let bytes = try? ContractBase64URL.decode(data) else { throw ServerPullError.verificationFailed("a malformed commit part") }
                if index == 0, parts == nil { parts = (seq, count, 1, bytes) }
                else if var current = parts, current.seq == seq, current.count == count, current.next == index {
                    current.bytes += bytes; current.next += 1
                    parts = current
                } else { throw ServerPullError.verificationFailed("a commit part out of order") }
                if let current = parts, current.next == current.count {
                    parts = nil
                    guard let commit = try? ContractJSON.decode(current.bytes) else { throw ServerPullError.verificationFailed("a malformed framed commit") }
                    try body(commit)
                }
            }
        }
        guard parts == nil else { throw ServerPullError.verificationFailed("an unfinished framed commit") }
    }
}

/// The pages of one pull view in `staging/pull/`, with `pull.json`: the cursor the view starts from, the installation, the
/// head the first page fixed, the next page's token, the SHA-256 of every kept page, their bytes and the last
/// `install_watermark`. Each page is written (and synced) before the record that counts it, so a page cut off while
/// written is never counted.
struct ServerPullSpool {
    struct State: Codable, Equatable {
        var from: String
        var install: String
        var head: String?
        var next: String?
        var pages = 0
        /// The SHA-256 of each kept page, in order.
        var hashes: [String] = []
        /// The bytes of every kept page, and of the last one.
        var bytes: Int64 = 0
        var last: Int64 = 0
        var watermark: Int64?
        var complete = false
    }

    let folder: URL
    private(set) var state: State

    static func record(_ folder: URL) -> URL { folder.appendingPathComponent("pull.json") }

    func page(_ index: Int) -> URL { folder.appendingPathComponent(String(format: "page-%06d.json", index)) }

    /// Kept page `index` (from 0), checked against its recorded SHA-256: missing, damaged or not JSON, the view is useless.
    func pageJSON(_ index: Int) throws -> ContractJSON {
        guard index < state.hashes.count, let data = try? Data(contentsOf: page(index + 1)),
              ContractIdentity.sha256Hex(Array(data)) == state.hashes[index], let decoded = try? ContractJSON.decode(data) else {
            throw ServerPullError.verificationFailed("kept page \(index + 1) is missing or damaged")
        }
        return decoded
    }

    /// Whether every kept page is there as it was written.
    private var intact: Bool {
        guard state.hashes.count == state.pages else { return false }
        return (0..<state.pages).allSatisfy { index in
            (try? Data(contentsOf: page(index + 1))).map { ContractIdentity.sha256Hex(Array($0)) == state.hashes[index] } ?? false
        }
    }

    /// Throws `ServerInsufficientSpace` unless a page of `page` bytes, and archiving it with what is kept, leave the
    /// reserve free (`ServerBulkDiskPolicy`).
    func checkSpace(_ page: Int64, _ disk: ServerBulkDiskPolicy) throws {
        try disk.check(page + Int64(disk.expansion * Double(state.bytes + page)), at: folder)
    }

    static func read(_ folder: URL) -> State? {
        guard let data = try? Data(contentsOf: record(folder)) else { return nil }
        return try? JSONDecoder().decode(State.self, from: data)
    }

    /// A kept view this pull continues: the same installation and lineage, from the library's cursor; or, once every page
    /// arrived, from an earlier cursor on the same log the library has moved past (its first commits were archived and
    /// applied before the rest could be). Anything else is removed.
    static func resumable(_ folder: URL, cursor: SyncCursor, installID: String) -> ServerPullSpool? {
        guard let state = read(folder), state.install == installID, let from = try? SyncCursor(encoded: state.from),
              from.logID == cursor.logID, from.epoch == cursor.epoch else {
            remove(folder)
            return nil
        }
        let kept = ServerPullSpool(folder: folder, state: state)
        // A page missing or damaged since (the record is written after its page): the view starts again.
        guard kept.intact else {
            remove(folder)
            return nil
        }
        if state.from == cursor.encoded { return kept }
        if state.complete, cursor.seq > from.seq, let head = state.head.flatMap({ try? SyncCursor(encoded: $0) }), cursor.seq <= head.seq {
            return kept
        }
        remove(folder)
        return nil
    }

    static func start(_ folder: URL, cursor: SyncCursor, installID: String) throws -> ServerPullSpool {
        remove(folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let spool = ServerPullSpool(folder: folder, state: State(from: cursor.encoded, install: installID))
        try spool.save()
        return spool
    }

    /// Keeps one more page. Beyond the first, it leaves the reserve free (`checkSpace`); a disk that filled up meanwhile
    /// stops it as `ServerInsufficientSpace`, the pages kept before it intact.
    mutating func add(_ answer: ContractJSON, head: String, next: String?, watermark: Int64?, disk: ServerBulkDiskPolicy) throws {
        let data = try answer.canonicalData()
        if state.pages > 0 { try checkSpace(Int64(data.count), disk) }
        try ServerSnapshotSpool.durableWrite(data, to: page(state.pages + 1))
        state.pages += 1
        state.hashes.append(ContractIdentity.sha256Hex(Array(data)))
        state.bytes += Int64(data.count)
        state.last = Int64(data.count)
        state.head = head
        state.next = next
        state.watermark = watermark
        state.complete = next == nil
        try save()
    }

    private func save() throws { try ServerSnapshotSpool.durableWrite(try JSONEncoder().encode(state), to: Self.record(folder)) }

    static func remove(_ folder: URL) { try? FileManager.default.removeItem(at: folder) }

    /// A pull view begun and cut off before its last page: the next exchange continues it (processing time finishes a
    /// long one).
    static func unfinished(in staging: URL) -> Bool {
        guard let state = read(staging.appendingPathComponent("pull", isDirectory: true)) else { return false }
        return !state.complete && state.pages > 0
    }

    /// Whether `error` makes the kept pages useless: a view that does not verify or a kept page that is damaged, or the
    /// server's refusal of the view (an error body other than a busy or failing server's: a lineage the library does not
    /// share, a page token it does not take, a refused pull). An interruption keeps them: a cancellation, no connection,
    /// no answer in time, a server busy, restarting or failing for now (`server_busy`, 429, 5xx), an answer that is not
    /// the server's (a proxy's error page while it restarts), a network sync may not use, not enough space, the app ending.
    static func discards(after error: any Error) -> Bool {
        switch error {
        case is ServerPullError, is ServerRequestRefused: return true
        case let error as ServerExchangeError:
            switch error {
            case .server(let status, let code, _): return !(code == "server_busy" || status == 429 || (500...599).contains(status))
            case .historyExpired, .lineageUnknown: return true
            case .notAServer, .unreachable, .timedOut, .noToken, .networkNotPermitted: return false
            }
        default: return false
        }
    }
}
