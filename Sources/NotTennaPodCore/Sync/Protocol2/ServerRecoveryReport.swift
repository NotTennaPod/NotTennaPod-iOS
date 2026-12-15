import Foundation

/// The report a protocol-2 `finish` answers after a restore (PROTOCOL §17.14, "The report"), in the Synchronization log's
/// words, as the web words them: "The server was restored from a backup of 27 Nov 2026. Everything up to 27 Nov 2026 at 09:12
/// was recovered. …". Times are Unix milliseconds; dates and times are the device's.
struct ServerRecoveryReport: Equatable, Sendable {
    var json: ContractJSON

    init?(_ answer: ContractJSON) {
        guard let report = answer["report"], report.objectValue != nil else { return nil }
        json = report
    }

    /// The report's sentences, the restore's own first.
    var lines: [String] {
        func time(_ value: ContractJSON?) -> String? { value?.integerValue.flatMap { $0 > 0 ? Self.when($0) : nil } }
        var out = [json["backup_time"]?.integerValue.flatMap { $0 > 0 ? "The server was restored from a backup of \(Self.date($0))." : nil }
            ?? "The server was restored from a backup."]
        if let proved = time(json["proved"]?["time"]) { out.append("Everything up to \(proved) was recovered.") }
        if let missing = json["missing_after"], let at = time(missing["time"]), let count = missing["count"]?.integerValue {
            out.append("\(ServerReconnection.changes(Int(count))) made after \(at) could not be recovered.")
        }
        if let unseen = time(json["unseen_after"]) {
            out.append("Changes made after \(unseen) on devices that have not yet reconnected may still be recovered when they do.")
        }
        if let start = time(json["start_unproved"]) {
            out.append("Changes from the server's last period (from \(start)) were recovered, but where that period began can't be proved, so this report can't say they are all here.")
        }
        if json["ambiguous"]?.boolValue == true {
            out.append("Two earlier periods of the server share a position, so nothing after the point where they part is proved.")
        }
        for branch in json["older_branches"]?.arrayValue ?? [] {
            guard let from = branch["from"]?.integerValue, let to = branch["to"]?.integerValue else { continue }
            out.append("An earlier period, \(Self.date(from))–\(Self.date(to)), that the server later went back on: "
                       + "\(ServerReconnection.changes(Int(branch["recovered"]?.integerValue ?? 0))) recovered.")
        }
        if let rolled = json["rolled_back_in_backup"], let from = time(rolled["from"]), let to = time(rolled["to"]) {
            out.append("This backup also contains changes from \(from) to \(to) that the server later went back on.")
        }
        if let lost = json["lost_other_devices"]?.integerValue, lost > 0 {
            out.append("\(ServerReconnection.changes(Int(lost))) made on other devices could not be recovered.")
        }
        return out
    }

    static func date(_ milliseconds: Int64) -> String {
        Date(timeIntervalSince1970: Double(milliseconds) / 1_000).formatted(date: .abbreviated, time: .omitted)
    }

    static func when(_ milliseconds: Int64) -> String {
        Date(timeIntervalSince1970: Double(milliseconds) / 1_000).formatted(date: .abbreviated, time: .shortened)
    }
}
