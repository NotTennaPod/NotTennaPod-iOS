import Foundation

/// What a server library's store keeps between its transactions for this opening of the library (PROTOCOL §8, §15.2,
/// §15.5, §6.8). Nothing here is stored: a relaunch starts with a fresh value. Every store has one; a standalone library's
/// reaches it only to release an Undo offer (nothing was kept for it), and every other path that reaches it is a recorded
/// write, a server-only service built after the engine's check of the library's kind, or a seam that has decided.
struct ServerStoreState {
    /// This opening of the library (PROTOCOL §8): a playback session journaled by an earlier one is from an earlier
    /// process, its saves exported passively.
    let playbackIncarnation = ContractIdentity.randomUUID()
    /// The restart export (PROTOCOL §8.2) has not run for this opening yet.
    var playbackRestartPending = true
    /// The capture of the `write(intent:)` transaction in progress.
    var capture: ChangeCapture?
    /// Wake hints for the server sync scheduler: a local action recorded facts (PROTOCOL §6.4, push 2 s later).
    var outboxListeners: [UUID: AsyncStream<Void>.Continuation] = [:]
    /// Why observations since the last exchange differed from their canonical records, by field name (the first-refresh
    /// diagnosis).
    var observationTally = ObservationDifferenceTally()
    /// Feeds whose deferred observations a refresh of this process is recording with its parse (PROTOCOL §9.4).
    var drainingObservationFeeds: Set<Int64> = []
    /// The connection's log of what local writes touch (`ServerTouches`), once created; a new epoch is a new log.
    var touchEpoch: UUID?
    /// Tables the log covers that did not exist when it was created (the recovery holds before their first use): their
    /// triggers are installed when they appear, under a new epoch.
    var touchTablesMissing: Set<String> = []
    /// Whether this library's server tables have the triggers that retire a feed's refresh memo (`ServerExchangeTables`),
    /// checked once per opening.
    var refreshMemoTriggers: Bool?
    /// Sync log lines from the store (PROTOCOL §15.5): writes the recorder refused (an unmapped change, PROTOCOL §15.2) and
    /// owed facts recorded late, each noted once its transaction committed, logged by the next exchange outside the write
    /// lock; the newest 50.
    private var logLines: [(kind: String, detail: String)] = []
    /// What each open Undo offer's recording needs (PROTOCOL §15.2): one entry per offer, kept with its in-memory receipt
    /// and forgotten with it.
    private var undo: [UUID: ServerUndo] = [:]

    mutating func note(_ kind: String, _ detail: String) {
        logLines.append((kind, detail))
        if logLines.count > 50 { logLines.removeFirst(logLines.count - 50) }
    }

    /// The lines noted since the last exchange took them, with one line for the observations' differences (by field name
    /// only, however many feeds).
    mutating func takeLogLines() -> [(kind: String, detail: String)] {
        if !observationTally.isEmpty { note("observe", observationTally.line) }
        observationTally = ObservationDifferenceTally()
        defer { logLines.removeAll() }
        return logLines
    }

    mutating func keepUndo(_ operation: UUID, _ value: ServerUndo) { undo[operation] = value }
    func undo(for operation: UUID) -> ServerUndo? { undo[operation] }
    mutating func forgetUndo(_ operation: UUID) { undo[operation] = nil }
}

/// What an Undo offer's recording needs (PROTOCOL §15.2): the key a queue removal took away, or the cuts a history removal
/// made, with the local cuts of listening kept on this device (each session's earlier cut).
enum ServerUndo {
    case queueKey(StoredQueueKey)
    case historyCuts(facts: [RecordedFact], local: [(session: String, previous: Int64?)])
}
