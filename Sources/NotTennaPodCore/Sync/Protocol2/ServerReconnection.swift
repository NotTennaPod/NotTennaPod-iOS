import Foundation

/// Protocol 2's bounds a client keeps (PROTOCOL §17.19, §17.20).
public enum ServerProtocol2 {
    /// The detailed history window: a stamp older than this is `history_expired` (PROTOCOL §17.9).
    public static let historyWindowDays = 30
    public static let maxFrontierPage = 4_096
    public static let maxSnapshotKeys = 20_000
    /// The recovery chain's length (PROTOCOL §17.14, "The fork").
    public static let maxChain = 64
    /// The first push after a launch or a pause, and a recovery's first request (PROTOCOL §17.20, "A small first request").
    public static let smallRequestBytes = 64 << 10
    public static let smallRequestOperations = 10
}

/// `410 history_expired` (PROTOCOL §17.9): a checked request whose library has been away longer than the server's
/// window. It tells the client how to reconnect and what to write in its log; it never asks the person anything.
public struct ServerHistoryExpired: Equatable, Sendable {
    public enum Reason: String, Sendable { case away, outage, floor }

    public var reason: Reason
    /// Whole days since the presented stamp (nil without a counted stamp).
    public var days: Int?
    /// Whole days the server ran during the absence (nil without a counted stamp).
    public var awayDays: Int?
    /// Whole days the server was down during the absence (nil without a counted stamp).
    public var unavailableDays: Int?
    /// The log floor: a cursor at or after `floorSeq − 1` is still served by pulls.
    public var floorSeq: Int64
    public var windowDays: Int
    /// The installation's consumed watermark: outbox entries at or below it are retired first.
    public var installWatermark: Int64

    public init(reason: Reason, days: Int?, awayDays: Int?, unavailableDays: Int?, floorSeq: Int64,
                windowDays: Int = ServerProtocol2.historyWindowDays, installWatermark: Int64) {
        self.days = days
        self.reason = reason; self.awayDays = awayDays; self.unavailableDays = unavailableDays
        self.floorSeq = floorSeq; self.windowDays = windowDays; self.installWatermark = installWatermark
    }

    /// The error body `{error: "history_expired", reason, days, away_days, unavailable_days, floor_seq, window_days,
    /// install_watermark, …}`; nil for any other body.
    public init?(body: ContractJSON) {
        guard body["error"]?.stringValue == "history_expired", let reason = body["reason"]?.stringValue.flatMap(Reason.init),
              let floor = body["floor_seq"]?.integerValue, let watermark = body["install_watermark"]?.integerValue else { return nil }
        self.init(reason: reason, days: body["days"]?.integerValue.map { Int(clamping: $0) },
                  awayDays: body["away_days"]?.integerValue.map { Int(clamping: $0) },
                  unavailableDays: body["unavailable_days"]?.integerValue.map { Int(clamping: $0) }, floorSeq: floor,
                  windowDays: body["window_days"]?.integerValue.map { Int(clamping: $0) } ?? ServerProtocol2.historyWindowDays,
                  installWatermark: watermark)
    }
}

/// How a library reconnects after `history_expired` (PROTOCOL §17.9, "Reconnecting"): always by itself, the same steps on
/// every client. It pushes whatever it has not sent with `merge` consent (nothing is asked; with nothing to send it
/// reconnects silently), then takes what changed: a reconnect pull while its cursor is still served, otherwise a `state`
/// snapshot from its cursor, which the server serves as a delta when it can verify the cursor and in full otherwise.
public struct ServerReconnection: Equatable, Sendable {
    public enum CatchUp: Equatable, Sendable {
        /// `POST /v1/pull {cursor, reconnect: true}`; a cursor at the head pulls nothing but the stamp and floor.
        case pull
        /// `POST /v1/snapshot {mode: "state", since: cursor}`.
        case snapshot(since: SyncCursor)
    }

    public var expired: ServerHistoryExpired
    /// The unsent changes once entries at or below the watermark are retired: the outbox and pending registrations.
    public var unsent: Int

    public init(expired: ServerHistoryExpired, unsent: Int) { self.expired = expired; self.unsent = unsent }

    /// Whether the reconnection pushes with `merge` consent; with nothing to send it reconnects silently.
    public var merges: Bool { unsent > 0 }

    /// What the library pulls or asks for to take what changed.
    public func catchUp(from cursor: SyncCursor) -> CatchUp {
        cursor.seq >= expired.floorSeq - 1 ? .pull : .snapshot(since: cursor)
    }

    /// The Synchronization log's line (PROTOCOL §17.9), from the server's answers: `merged` is the number of changes the
    /// reconnection's pushes had accepted. `device` names the phone ("iPhone", "iPad").
    public func logLine(merged: Int, device: String) -> String {
        let nothing = "nothing was waiting to be sent."
        switch expired.reason {
        case .outage:
            let span = "The server was unavailable for \(expired.unavailableDays ?? 0) of the \(expired.days ?? 0) days since this \(device) last synchronized; "
            return span + (merged == 0 ? nothing : "its \(Self.changes(merged)) \(merged == 1 ? "was" : "were") merged.")
        case .away, .floor:
            // Without a counted stamp the server gives no days; a cursor below the log floor missed a commit older than the
            // window, so the library last synchronized before it.
            let away = expired.awayDays.map { "Reconnected after \($0) \($0 == 1 ? "day" : "days") away; " }
                ?? "Reconnected after more than \(expired.windowDays) days away; "
            guard merged > 0 else { return away + nothing }
            return away + "\(Self.changes(merged)) made on this \(device) \(merged == 1 ? "was" : "were") merged. "
                + "Where the same thing changed on both, the later change won."
        }
    }

    /// The log line of a `late` push answer merged by itself (PROTOCOL §17.9).
    public static func lateLogLine(merged: Int) -> String {
        "\(changes(merged)) older than \(ServerProtocol2.historyWindowDays) days \(merged == 1 ? "was" : "were") merged."
    }

    static func changes(_ count: Int) -> String { count == 1 ? "1 change" : "\(count) changes" }
}
