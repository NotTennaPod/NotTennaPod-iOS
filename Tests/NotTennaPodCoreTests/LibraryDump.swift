import Foundation
import SQLite3
import Testing
@testable import NotTennaPodCore

/// A library file as rows of text, to compare two copies table by table: every value as stored, except what is random in
/// each run.
enum LibraryDump {
    /// Every table's rows in rowid order (key order for tables without rowid), blobs as text when they are text. A
    /// fact's content hash covers its random op ID, so it is checked against its own fact here and then compared as that
    /// verdict; every other value, stable hashes included, is compared as stored (`normalized`).
    static func dump(_ url: URL) throws -> [Row] {
        var db: OpaquePointer?
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else { throw FeedLibraryError.invalidLocation }
        defer { sqlite3_close(db) }
        func query(_ sql: String) throws -> [[String]] { try columnsAndRows(sql).rows }
        func columnsAndRows(_ sql: String) throws -> (columns: [String], rows: [[String]]) {
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
                throw FeedLibraryError.sqlite(code: sqlite3_errcode(db), message: String(cString: sqlite3_errmsg(db)))
            }
            defer { sqlite3_finalize(statement) }
            var rows: [[String]] = []
            while sqlite3_step(statement) == SQLITE_ROW {
                rows.append((0..<sqlite3_column_count(statement)).map { index in
                    switch sqlite3_column_type(statement, index) {
                    case SQLITE_NULL: return "NULL"
                    case SQLITE_BLOB:
                        let count = Int(sqlite3_column_bytes(statement, index))
                        guard count > 0, let bytes = sqlite3_column_blob(statement, index) else { return "x''" }
                        let data = Data(bytes: bytes, count: count)
                        return String(data: data, encoding: .utf8) ?? data.map { String(format: "%02x", $0) }.joined()
                    default: return sqlite3_column_text(statement, index).map { String(cString: $0) } ?? ""
                    }
                })
            }
            return ((0..<sqlite3_column_count(statement)).map { String(cString: sqlite3_column_name(statement, $0)) }, rows)
        }
        var dumped: [Row] = []
        for table in try query("SELECT name, sql FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%' ORDER BY name") {
            let order = table[1].contains("WITHOUT ROWID") ? "1, 2, 3" : "rowid"
            let (columns, rows) = try columnsAndRows("SELECT * FROM \(table[0]) ORDER BY \(order)")
            for var row in rows {
                if table[0] == "ntp_outbox", let hash = columns.firstIndex(of: "content_hash"), let fact = columns.firstIndex(of: "fact") {
                    let computed = try ContractHash.contentHash(try ContractJSON.decode(Data(row[fact].utf8)))
                    row[hash] = computed == row[hash] ? "<content hash of its fact>" : "<content hash \(row[hash]) != \(computed)>"
                }
                dumped.append(Row(table: table[0], cells: Array(zip(columns, row))))
            }
        }
        return dumped
    }

    /// One row of a dump: its table and its columns' values.
    struct Row {
        let table: String
        let cells: [(column: String, value: String)]
        var text: String { "\(table): \(cells.map(\.value).joined(separator: " | "))" }
    }

    /// The columns whose values are random in each run: IDs the recorder draws (op, node, ledger entry and observation
    /// IDs), and the outbox's wall-clock creation time. The library's own folder differs between copies.
    static let randomIDColumns: Set<String> = [
        "ntp_authors.last_op_id", "ntp_ledger.entry_id", "ntp_nodes.node_id", "ntp_observed.catalog_node",
        "ntp_observed.observation_op", "ntp_outbox.op_id", "ntp_overlays.op_id",
    ]
    static let wallClockColumns: Set<String> = ["ntp_outbox.created_at"]
    static let folderColumns: Set<String> = ["library_identity.paths_root"]
    /// The JSON members (in any record or fact) whose values are random IDs, and the one that may hold the wall clock.
    static let randomIDMember = try! NSRegularExpression(pattern: "\"(op_id|previous_op_id|batch_id|proposal_id|catalog_only_observation)\":\"([^\"]*)\"")
    static let dependenciesMember = try! NSRegularExpression(pattern: "\"dependencies\":\\[([^\\]]*)\\]")
    static let clientTimeMember = try! NSRegularExpression(pattern: "\"client_time\":([0-9]+)")

    /// Normalizes only what is random in each run (above): those columns' values and those members' values, by order
    /// of appearance (a fact's dependencies, sorted by their random values, as sorted names); a wall-clock value as T.
    /// Everything else (stable identities, GUIDs, addresses, parsed content and hashes) is compared as stored.
    static func normalized(_ rows: [Row]) -> [String] {
        var names: [String: String] = [:]
        func name(_ value: String) -> String {
            if let known = names[value] { return known }
            names[value] = "#\(names.count)"
            return names[value]!
        }
        let now = Date().timeIntervalSince1970 * 1_000
        func wallClock(_ text: String) -> Bool { Double(text).map { abs($0 - now) < 2 * 86_400_000 } ?? false }
        return rows.map { row in
            let cells = row.cells.map { cell -> String in
                let key = "\(row.table).\(cell.column)"
                if randomIDColumns.contains(key) { return cell.value == "NULL" ? "NULL" : name(cell.value) }
                if wallClockColumns.contains(key) { return wallClock(cell.value) ? "T" : cell.value }
                if folderColumns.contains(key) { return "<folder>" }
                var text = cell.value
                for match in randomIDMember.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
                    let value = Range(match.range(at: 2), in: text)!
                    text.replaceSubrange(value, with: name(String(text[value])))
                }
                for match in dependenciesMember.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
                    let list = Range(match.range(at: 1), in: text)!
                    let items = text[list].split(separator: ",").map { "\"\(name(String($0.trimmingCharacters(in: ["\""]))))\"" }.sorted()
                    text.replaceSubrange(list, with: items.joined(separator: ","))
                }
                for match in clientTimeMember.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
                    let value = Range(match.range(at: 1), in: text)!
                    if wallClock(String(text[value])) { text.replaceSubrange(value, with: "T") }
                }
                return text
            }
            return "\(row.table): \(cells.joined(separator: " | "))"
        }
    }
}
