#if os(macOS)
import Foundation
import Testing
@testable import NotTennaPodCore

/// Comparing two Android database exports of one library whatever their IDs (`TestSupport/BackupChecker/compare_libraries.py`,
/// written from the Android source), with each file's roles taken from the export table it carries (PROTOCOL §11.7): the
/// table is the exporter's own record of which rows are statistics units of which episode and which episodes their feed
/// never dated.
enum ExportComparison {
    static let tools = ContractVectorTests.root.appendingPathComponent("TestSupport/BackupChecker")

    /// A database file's export table as rows of named values, in ID order; nil when the file has none.
    static func exportTable(_ file: URL) throws -> [[String: BackupSQLite.Value]]? {
        let db = try BackupSQLite(url: file, create: false)
        defer { try? db.close() }
        guard try db.integer("SELECT count(*) FROM sqlite_master WHERE type = 'table' AND name = 'ntp_export'") == 1 else { return nil }
        let names = try db.columnNames("SELECT * FROM ntp_export")
        return try db.rows("SELECT * FROM ntp_export ORDER BY id").map { Dictionary(uniqueKeysWithValues: zip(names, $0)) }
    }

    /// Every FeedMedia row has its item's ID (a server library's numbering).
    static func mediaIDsAreItemIDs(_ file: URL) throws -> Bool {
        let db = try BackupSQLite(url: file, create: false)
        defer { try? db.close() }
        return try db.integer("SELECT count(*) FROM FeedMedia WHERE id != feeditem") == 0
    }

    /// The roles sidecar (CONTRACT.md "The roles sidecar") of a file, from its export table.
    static func roles(of file: URL) throws -> ContractJSON {
        guard let table = try exportTable(file) else { throw HarnessError.server("\(file.lastPathComponent) has no export table") }
        var items: [ContractJSON] = []
        for row in table where row["id"]?.integer != 0 {
            guard let id = row["id"]?.integer, case .text(let role?) = row["role"] else { continue }
            var item: ContractObject = ["id": .integer(id), "role": .string(role)]
            if role == "unit", let episode = row["episode"]?.integer { item["episode"] = .integer(episode) }
            if role == "episode", row["never_dated"]?.integer == 1 { item["never_dated"] = true }
            items.append(.object(item))
        }
        return ["items": .array(items)]
    }

    /// Runs the checker; returns the differences it reports (empty when the libraries are equal).
    static func compare(_ left: URL, leftRoles: ContractJSON, _ right: URL, rightRoles: ContractJSON, ignore: [String],
                        work: URL) throws -> [String] {
        let leftSidecar = work.appendingPathComponent("left-roles.json"), rightSidecar = work.appendingPathComponent("right-roles.json")
        let report = work.appendingPathComponent("diff.json")
        try leftRoles.canonicalData().write(to: leftSidecar)
        try rightRoles.canonicalData().write(to: rightSidecar)
        try? FileManager.default.removeItem(at: report)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-B", tools.appendingPathComponent("compare_libraries.py").path, left.path, right.path,
                             "--left-roles", leftSidecar.path, "--right-roles", rightSidecar.path, "--json", report.path]
            + (ignore.isEmpty ? [] : ["--ignore"] + ignore)
        let output = Pipe()
        process.standardOutput = output; process.standardError = output
        try process.run()
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        switch process.terminationStatus {
        case 0: return []
        case 1:
            // The report's own lines: its header (the ignore sets and each file's counts) and its count are not differences.
            let lines = text.split(separator: "\n").map(String.init).filter { line in
                !line.isEmpty && !line.hasPrefix("ignore:") && !line.hasPrefix("left:") && !line.hasPrefix("right:")
                    && line.range(of: #"^\d+ difference\(s\)$"#, options: .regularExpression) == nil
            }
            return lines.isEmpty ? ["compare_libraries.py reported differences: \(text)"] : lines
        default: throw HarnessError.server("compare_libraries.py failed (\(process.terminationStatus)): \(text)")
        }
    }

    /// Whether a reported difference is only the order of rows Android's list leaves tied (PROTOCOL §11.7 numbers them by
    /// the server's catalog order and creation rank, which the phone does not hold: it numbers them in the order its own
    /// lists show). The checker runs each list's Android query on both files and compares every value apart, so where the
    /// values are equal, two orders of a list sorted by its values can differ only in rows those values leave tied, which
    /// Android orders by ID. The queue is not sorted by values (its order is the file's `Queue.id`), so its order is never a tie.
    static func isTieOrder(_ line: String) -> Bool {
        guard let match = line.firstMatch(of: #/^DIFF /lists/(?<list>.+)/order\[\d+\]: /#) else { return false }
        return match.output.list != "queue"
    }

    /// Whether two OPML documents differ only in the order of outlines whose titles are equal as SQLite's `NOCASE` compares
    /// them (ASCII letters folded), which Android's order leaves tied.
    static func isTieOrder(opml mine: String, _ theirs: String) -> Bool {
        let a = mine.split(separator: "\n", omittingEmptySubsequences: false), b = theirs.split(separator: "\n", omittingEmptySubsequences: false)
        guard a.count == b.count, a.sorted() == b.sorted() else { return false }
        func title(_ line: Substring) -> String {
            let text = line.firstMatch(of: #/ text="(?<text>[^"]*)"/#).map { String($0.output.text) } ?? ""
            return String(String.UnicodeScalarView(text.unicodeScalars.map { ("A"..."Z").contains($0) ? Unicode.Scalar($0.value + 32)! : $0 }))
        }
        return zip(a, b).allSatisfy { $0 == $1 || (title($0) == title($1) && !title($0).isEmpty) }
    }

    /// An Android database holding exactly `tables` (a vector's `expected.android_db.tables`): the 3.12.1 DDL, the export
    /// table's, and every row as given.
    static func database(_ tables: ContractJSON, at file: URL) throws {
        try? FileManager.default.removeItem(at: file)
        let db = try BackupSQLite(url: file, create: true)
        defer { try? db.close() }
        try db.execute("BEGIN")
        for statement in AndroidDatabaseBackup.schema + [AndroidDatabaseBackup.exportTableSchema] { try db.execute(statement) }
        for table in tables.objectValue?.members ?? [] {
            for row in table.value.arrayValue ?? [] {
                let members = row.objectValue?.members ?? []
                let names = members.map(\.name)
                let values: [BackupSQLite.Value] = members.map { member in
                    switch member.value {
                    case .integer(let number): .integer(number)
                    case .string(let text): .text(text)
                    case .bool(let flag): .integer(flag ? 1 : 0)
                    default: .null
                    }
                }
                try db.execute("INSERT INTO \(table.name) (\(names.joined(separator: ","))) VALUES (\(names.map { _ in "?" }.joined(separator: ",")))", values)
            }
        }
        try db.execute("PRAGMA user_version = \(AndroidDatabaseBackup.version)")
        try db.execute("COMMIT")
    }
}

extension BackupSQLite.Value {
    var integer: Int64? { if case .integer(let value) = self { value } else { nil } }
    /// The value as text for a difference report.
    var described: String {
        switch self {
        case .integer(let value): String(value)
        case .real(let value): String(value)
        case .text(let value?): "\"\(value)\""
        case .text(nil), .null: "NULL"
        }
    }
    static func same(_ a: BackupSQLite.Value?, _ b: BackupSQLite.Value?) -> Bool { (a?.described ?? "NULL") == (b?.described ?? "NULL") }
}
#endif
