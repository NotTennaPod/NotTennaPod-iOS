import Foundation
import Testing
@testable import NotTennaPodCore

/// Every table that names an episode, classified for the upgrade reconciliation: a row
/// another table names in a *protecting* table is one a person acted on, which the reconciliation never treats as a
/// slot; *reconciliation* and *derived* tables describe rows without protecting them; *server-only* tables are empty in
/// a standalone library, the only kind the reconciliation runs in. The test reads the migrated schema itself (every
/// table, `PRAGMA foreign_key_list`) of a fresh standalone library and of a fresh server library, and fails on a
/// relationship nobody classified. Episode references kept inside records rather than as foreign keys are classified
/// explicitly below; a new record kind that carries one must be added there. That the protecting classification is what
/// the reconciliation uses is proven with fresh-state membership tests in `StandaloneParseUpgradeTests`.
@Suite struct ProtectedRowClassificationTests {
    enum Role: Equatable {
        /// A person's action: the row is protected (`queue`, `playback_session`, …, and `statistics_units`, real
        /// listening state imported from Android).
        case protecting
        /// The reconciliation's own state (schema 24): it describes a row and never protects it, or every keyed row
        /// would protect itself.
        case reconciliation
        /// Data derived from the row itself (list keys).
        case derived
        /// A server library's own table: empty in a standalone library.
        case serverOnly
    }

    static let classification: [String: Role] = [
        "queue": .protecting,
        "playback_session": .protecting,
        "playback_selection": .protecting,
        "download_jobs": .protecting,
        "episode_swipe_undo": .protecting,
        "statistics_units": .protecting,
        "legacy_parse_episodes": .reconciliation,
        "episode_encounter_keys": .reconciliation,
    ]

    /// The tables schema 24 adds.
    static let schema24: Set = ["legacy_parse_episodes", "episode_encounter_keys"]

    /// Tables whose records carry episode references instead of a foreign key, classified explicitly: pending effects
    /// carry captured targets and snapshots (destructive effects never look a local row's state up later), and the
    /// synchronization outbox carries captured external identities. Neither makes a row protected.
    static let recordCarried: Set = ["pending_effects", "synchronization_outbox"]

    static func role(_ table: String) -> Role? {
        if let role = classification[table] { return role }
        if table.hasPrefix("ntp_") { return .serverOnly }
        if table.hasPrefix("episode_list_keys") { return .derived }
        return nil
    }

    /// The tables of a library database with a foreign key to `episodes`.
    static func episodeReferences(at url: URL) throws -> Set<String> {
        let tables = try ServerLibraryFixture.rows(at: url, "SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name").compactMap { $0[0] }
        var result = Set<String>()
        for table in tables {
            let keys = try ServerLibraryFixture.rows(at: url, "SELECT \"table\" FROM pragma_foreign_key_list('\(table)')")
            if keys.contains(where: { $0[0] == "episodes" }) { result.insert(table) }
        }
        return result
    }

    static func tables(at url: URL) throws -> Set<String> {
        Set(try ServerLibraryFixture.rows(at: url, "SELECT name FROM sqlite_master WHERE type = 'table'").compactMap { $0[0] })
    }

    @Test(arguments: [false, true])
    func everyEpisodeReferenceIsClassified(serverLibrary: Bool) async throws {
        let fixture = try await ServerLibraryFixture(server: serverLibrary)
        let references = try Self.episodeReferences(at: fixture.url)
        let unclassified = references.filter { Self.role($0) == nil }.sorted()
        #expect(unclassified.isEmpty, "unclassified episode references: \(unclassified)")
        // The protecting tables, as the schema has them today.
        let protecting = Set(Self.classification.filter { $0.value == .protecting }.keys)
        #expect(protecting.isSubset(of: references), "missing protecting tables: \(protecting.subtracting(references).sorted())")
        // The record-carried references are tables without an episode foreign key, classified above.
        let tables = try Self.tables(at: fixture.url)
        #expect(Self.recordCarried.isSubset(of: tables) && Self.recordCarried.isDisjoint(with: references))
        // A standalone library has the server tables too, empty (the upgrade fixture's are checked to be empty as well).
        for table in references.sorted() where table.hasPrefix("ntp_") && !serverLibrary {
            let rows = try ServerLibraryFixture.rows(at: fixture.url, "SELECT count(*) FROM \(table)")
            #expect(rows == [["0"]], "\(table)")
        }
        await fixture.close()
    }

    /// Every protecting table has its fresh-state membership case in `StandaloneParseUpgradeScenarioTests`.
    @Test func everyProtectingTableHasAMembershipCase() {
        let protecting = Set(Self.classification.filter { $0.value == .protecting }.keys)
        #expect(Set(StandaloneParseUpgradeScenarioTests.tableProtections.keys) == protecting)
    }

    /// The two reconciliation tables exist after the migration, each naming its episode (cascading with it), and are
    /// classified as reconciliation state, not as protection.
    @Test func theReconciliationTablesAreClassifiedAsMetadata() async throws {
        let fixture = try await ServerLibraryFixture(server: false)
        let references = try Self.episodeReferences(at: fixture.url)
        #expect(Self.schema24.isSubset(of: references), "\(references.sorted())")
        // Each cascades with its episode and its feed (a real delete takes the dependent row).
        for table in Self.schema24.sorted() {
            let keys = try ServerLibraryFixture.rows(at: fixture.url, "SELECT \"table\", on_delete FROM pragma_foreign_key_list('\(table)') ORDER BY \"table\"")
            #expect(keys == [["episodes", "CASCADE"], ["feeds", "CASCADE"]], "\(table): \(keys)")
        }
        for table in Self.schema24 { #expect(Self.role(table) == .reconciliation) }
        await fixture.close()
    }
}
