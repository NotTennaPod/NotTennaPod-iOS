import Foundation
import Testing
@testable import NotTennaPodCore

/// Routine pruning's budget (PROTOCOL §17.18): a phone prunes each day the server's floor moves, and that pruning costs what
/// crossed the floor since the last one, never every node the library ever knew. A library of 1,000 known nodes and one of
/// 100,000 (the supported top end), each pruned once on yesterday's floor, prune the same day's 200 nodes on today's floor
/// with the same work, metered over every connection (`SQLWorkMeter`).
@Suite(.serialized) struct ServerPruneBudgetTests {
    typealias Unit = ServerSyncEngineUnitTests

    @Test func aDailyPruningReadsOnlyWhatCrossedTheFloorSince() async throws {
        let small = try await Self.secondPruning(known: 1_000, day: 200)
        let large = try await Self.secondPruning(known: 100_000, day: 200)
        print("BUDGET the day's pruning: 1,000 known nodes \(small) | 100,000 known nodes \(large)")
        #expect(large.rowsRead <= small.rowsRead + small.rowsRead / 10 + 50, "rows read: \(small.rowsRead) → \(large.rowsRead)")
        #expect(large.steps <= small.steps + small.steps / 10 + 20_000, "VM steps: \(small.steps) → \(large.steps)")
        #expect(large.pages <= small.pages + small.pages / 10 + 200, "pages: \(small.pages) → \(large.pages)")
    }

    /// A library that knows `known` nodes, published 100 a commit and pruned on the floor at the last of them, then `day` new
    /// nodes published after it: the work of the pruning on the floor at the last new one, which prunes every new node.
    static func secondPruning(known: Int, day: Int) async throws -> SQLWorkMeter.Totals {
        let fixture = try await ServerLibraryFixture()
        let engine = try await Unit.engine(fixture, Unit.Transport(version: 2) { _, _ in throw CancellationError() })
        let archive = try ServerArchive(url: fixture.directory.appendingPathComponent("sync.sqlite"))
        let logID = ContractIdentity.randomUUID()
        func publish(_ range: ClosedRange<Int>) async throws -> Int64 {
            let bounds: [LibrarySQLValue] = [.integer(Int64(range.lowerBound)), .integer(Int64(range.upperBound))]
            let numbers = "WITH RECURSIVE n(i) AS (SELECT ? UNION ALL SELECT i + 1 FROM n WHERE i < ?) "
            try await fixture.store.executeForTesting(numbers + """
                INSERT INTO ntp_nodes(node_id, knowledge_clock, publication_seq, frontier, kind)
                SELECT printf('node-%07d', i), 1, (i + 99) / 100, 0, 'pulled' FROM n
                """, bounds)
            try archive.database.execute(numbers + """
                INSERT INTO archive_entries(op_id, content_hash, epoch, seq, idx, outcome, type, normalized_time, fact, receipt)
                SELECT printf('node-%07d', i), 'hash', 1, (i + 99) / 100, 0, 'applied', 'favorite.set', i, x'00', x'00' FROM n
                """, bounds)
            // The live cursor at the floor, and the floor a pull brought.
            let floor = Int64((range.upperBound + 99) / 100)
            try await fixture.store.setCursorForTesting(try SyncCursor(logID: logID, epoch: 1, seq: floor, digest: String(repeating: "0", count: 64)))
            try archive.setProtocol2Value(.pulledFloor, [1, .integer(floor)])
            return floor
        }
        _ = try await publish(1...known)
        try await engine.pruneOnAppliedFloor()
        #expect(try archive.database.scalar("SELECT count(*) FROM archive_entries") == 0, "yesterday's pruning")
        _ = try await publish(known + 1...known + day)
        SQLWorkMeter.shared.setEnabled(true)
        SQLWorkMeter.shared.startRecordingStatements()
        let before = SQLWorkMeter.shared.totals
        try await engine.pruneOnAppliedFloor()
        let after = SQLWorkMeter.shared.totals
        let plans = SQLWorkMeter.shared.takePlans()
        SQLWorkMeter.shared.setEnabled(false)
        // No statement reads every known node (the archive holds only what is retained, a window, not the history).
        let scans = plans.filter { $0.failure != nil || $0.scans.contains { $0.table == "ntp_nodes" } }
        #expect(scans.isEmpty, "\(scans.map { "\($0.sql): \($0.scans) \($0.failure ?? "")" })")
        #expect(try archive.database.scalar("SELECT count(*) FROM archive_entries") == 0, "today's pruning")
        #expect(try fixture.rows("SELECT count(*) FROM ntp_nodes") == [[String(known + day)]], "every node stays known")
        try archive.close()
        await engine.close()
        await fixture.close()
        return SQLWorkMeter.Totals(steps: after.steps - before.steps, pages: after.pages - before.pages, statements: after.statements - before.statements,
                                   rowsRead: after.rowsRead - before.rowsRead, bytesRead: after.bytesRead - before.bytesRead,
                                   rowsWritten: after.rowsWritten - before.rowsWritten)
    }
}
