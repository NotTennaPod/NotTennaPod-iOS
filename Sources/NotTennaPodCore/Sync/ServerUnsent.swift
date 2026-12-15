import Foundation

/// What this library holds that the server has not accepted (PROTOCOL §15.5 "changes not yet synchronized", §17.9 "unsent
/// changes"): outbox entries without a receipt (a receipt means the server has it), drafts waiting for their registration's
/// resolution, and facts parked behind changes another device may restore. The Synchronization page's count (also of a
/// library not open, `ServerLibraryProvisioning`), Use the server's library's list and discard, the push's consent, and
/// what a cut the server accepted can never cover all read this one set.
enum ServerUnsent {
    /// Each source of unsent changes: its table, and its `(op_id, source)` rows.
    private static let sources: [(table: String, sql: String)] = [
        ("ntp_outbox", "SELECT op_id, 'outbox' AS source FROM ntp_outbox WHERE receipt IS NULL"),
        ("ntp_drafts", "SELECT op_id, 'draft' AS source FROM ntp_drafts"),
        ("ntp_retained", "SELECT op_id, 'parked' AS source FROM ntp_retained WHERE CAST(lineage AS TEXT) LIKE '%\"parked\"%'"),
    ]

    /// `(op_id, source)`, `source` being `outbox`, `draft` or `parked`.
    static let rows = sources.map(\.sql).joined(separator: " UNION ALL ")

    static func count(_ db: LibrarySQLite) throws -> Int { Int(try db.scalar("SELECT count(*) FROM (\(rows))")) }

    /// The count in a library file that may predate some of these tables (`exists` tells which it has); nil without any.
    static func count(_ db: LibrarySQLite, tables exists: (String) throws -> Bool) throws -> Int? {
        let present = try sources.filter { try exists($0.table) }.map(\.sql)
        guard !present.isEmpty else { return nil }
        return Int(try db.scalar("SELECT count(*) FROM (\(present.joined(separator: " UNION ALL ")))"))
    }

    static func ops(_ db: LibrarySQLite) throws -> Set<String> {
        Set(try db.rows("SELECT op_id FROM (\(rows))").compactMap { $0[0].text })
    }

    /// Whether the server has not accepted `op`: no cut it accepted can have seen it.
    static func contains(_ op: String, _ db: LibrarySQLite) throws -> Bool {
        try db.scalar("SELECT EXISTS(SELECT 1 FROM (\(rows)) WHERE op_id = ?)", [.text(op)]) == 1
    }

    /// Whether `op`'s effect is not yet in the server's records this library holds: unsent, or accepted but not yet retired by
    /// the commit that consumed it (its outbox entry stays until then). A session's accepted contribution stops before it.
    static func isPendingLocal(_ op: String, _ db: LibrarySQLite) throws -> Bool {
        try db.scalar("SELECT EXISTS(SELECT 1 FROM (\(rows)) WHERE op_id = ?) OR EXISTS(SELECT 1 FROM ntp_outbox WHERE op_id = ?)",
                      [.text(op), .text(op)]) == 1
    }
}
