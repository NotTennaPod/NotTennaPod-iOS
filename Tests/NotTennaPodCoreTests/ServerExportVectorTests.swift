#if os(macOS)
import Foundation
import Testing
@testable import NotTennaPodCore

/// A difference line of a vector case: `<file>/<case>: <difference>`.
enum ExportVectorFailure {
    static func isTie(_ failure: String) -> Bool {
        guard let range = failure.range(of: ": ") else { return false }
        let difference = String(failure[range.upperBound...])
        return difference.hasPrefix("TIE ") || ExportComparison.isTieOrder(difference)
    }
}

/// The library export's vectors on the phone (PROTOCOL §11.7, CONTRACT.md "Export vectors"): each case's records applied
/// to an empty server library, exported by the phone's own exporter at the case's time and offset, and compared with the
/// file the server writes: through `compare_libraries.py` with no ignore set but `never-dated` (IDs by content, roles,
/// every Android list's order), the export table row by row, and the OPML document and both file names byte for byte.
/// The one field allowed to differ is the date of an episode its feed never dated that the server's catalog holds: the
/// phone writes the date it showed (§11.7, "Known limitations").
@Suite(.serialized) struct ServerExportVectorTests {
    static let directory = ContractVectorTests.root.appendingPathComponent("TestSupport/Contract/vectors/export")
    static let files = ["feeds", "episodes", "media", "units", "lists", "opml"]

    static func cases() throws -> [(file: String, vector: ContractJSON)] {
        try files.flatMap { file in
            let suite = try ContractJSON.decode(try Data(contentsOf: directory.appendingPathComponent("\(file).json")))
            return (suite["cases"]?.arrayValue ?? []).map { (file, $0) }
        }
    }

    /// The vectors come from the server the host agreement tests run against.
    @Test func theVectorsAreThePinnedServers() throws {
        let pinned = try String(contentsOf: ContractVectorTests.root.appendingPathComponent("TestSupport/Server/server-version.txt"), encoding: .utf8)
            .split(separator: "\n").first { !$0.hasPrefix("#") }.map(String.init)
        let copied = try String(contentsOf: ContractVectorTests.root.appendingPathComponent("TestSupport/Contract/server-commit.txt"), encoding: .utf8)
        #expect(copied.trimmingCharacters(in: .whitespacesAndNewlines) == pinned)
        #expect(try Self.cases().count >= 20)
    }

    /// One case's records in a fresh server library, projected at `now` (the time the phone applies them).
    struct Phone {
        let fixture: ServerLibraryFixture
        let identity: String

        init(_ input: ContractJSON, now: Int64) async throws {
            fixture = try await ServerLibraryFixture()
            let store = fixture.store
            let applier = try await ServerProjectionUnitTests.Applier(fixture)
            let records = (input["records"]?.arrayValue ?? []).map { record in
                ServerRecord(entity: record["entity"]?.stringValue ?? "", id: record["id"]?.stringValue ?? "",
                             fieldGroup: record["field_group"]?.stringValue ?? "", value: record["value"])
            }
            // The secrets the credentials records name, as the engine fetches them before a unit. A secret the server cannot
            // open is one this phone holds no readable credential for.
            let secrets = input["secrets"]?.objectValue
            for record in records where record.fieldGroup == "credentials" {
                guard let id = record.value?["secret_id"]?.stringValue else { continue }
                let credential = UUID()
                if let secret = secrets?[id] {
                    let value = FeedCredentials(username: secret["username"]?.stringValue, password: secret["password"]?.stringValue)
                    try fixture.vault.insert(String(decoding: try JSONEncoder().encode(value), as: UTF8.self), id: credential)
                }
                try await store.storeFetchedServerSecret(secretID: id, credentialID: credential, approvedOrigins: [])
            }
            try await applier.apply(records, now: now)
            identity = try await store.libraryIdentity().identity
        }

        func source() async throws -> LibraryExportSource {
            try await LibraryExport.collect(identity: identity, root: fixture.directory,
                                            open: .init(store: fixture.store, identity: identity, speeds: .init()),
                                            vault: fixture.vault, gate: LibraryGate())
        }
    }

    /// The reason PROTOCOL §11.7 gives for a refused export, from the phone's error.
    static func reason(_ error: any Error, _ source: LibraryExportSource) -> String {
        switch error {
        case AndroidDatabaseBackup.Failure.unitAfterEpisode: "unit_after_episode"
        case OPMLExportWriter.Failure.invalidXMLCharacter: "invalid_xml_character"
        case OPMLExportWriter.Failure.missingSource: "missing_source"
        default: source.credentialFailure != nil ? "credentials_unavailable" : "\(error)"
        }
    }

    @Test func everyCaseExportsAsTheServerDoes() async throws {
        var failures: [String] = []
        var compared = 0
        for (file, vector) in try Self.cases() {
            let name = "\(file)/\(vector["name"]?.stringValue ?? "?")"
            do {
                let problems = try await Self.check(vector)
                failures += problems.map { "\(name): \($0)" }
                compared += 1
            } catch {
                failures.append("\(name): \(error)")
            }
        }
        let ties = failures.filter { ExportVectorFailure.isTie($0) }, others = failures.filter { !ExportVectorFailure.isTie($0) }
        print("export vectors on the phone: cases=\(compared) differences=\(others.count) tie orders=\(ties.count)")
        for failure in failures { print("export vector difference: \(failure)") }
        #expect(others.isEmpty, "\(others.prefix(40).joined(separator: "\n"))")
        // Equal-date episodes, equal-title podcasts and equal queue keys: the phone writes the order its lists show.
        if !ties.isEmpty {
            withKnownIssue("the order of rows Android leaves tied: the server numbers them by its catalog order and creation rank, which the phone does not hold") {
                Issue.record("\(ties.joined(separator: "\n"))")
            }
        }
    }

    /// The differences between the phone's export of one case and the server's.
    static func check(_ vector: ContractJSON) async throws -> [String] {
        let input = try #require(vector["input"]), expected = try #require(vector["expected"])
        let exportTime = try #require(input["export_time"]?.integerValue)
        let offset = input["utc_offset_minutes"]?.integerValue ?? 0
        let zone = try #require(TimeZone(secondsFromGMT: Int(offset) * 60))
        let at = Date(timeIntervalSince1970: Double(exportTime) / 1_000)
        // Projected a day before the export, so a date the projection took from its own clock would show.
        let phone = try await Phone(input, now: exportTime - 86_400_000)
        defer { Task { await phone.fixture.close() } }
        let source = try await phone.source()
        var problems: [String] = []

        // OPML, byte for byte, and its file name.
        let opml = try #require(expected["opml"])
        do {
            let document = String(decoding: try source.opmlData(createdAt: at, timeZone: zone), as: UTF8.self)
            if let error = opml["error"]?.stringValue { problems.append("OPML written, the server refuses it: \(error)") }
            else if document != opml["document"]?.stringValue {
                let theirs = opml["document"]?.stringValue ?? ""
                problems.append("\(ExportComparison.isTieOrder(opml: document, theirs) ? "TIE " : "")OPML differs:\n\(document)\n--- the server's:\n\(theirs)")
            }
            if opml["error"] == nil, ExportFileName.opml(at: at, timeZone: zone) != opml["file_name"]?.stringValue {
                problems.append("OPML file name \(ExportFileName.opml(at: at, timeZone: zone))")
            }
        } catch {
            if opml["error"]?.stringValue != reason(error, source) { problems.append("OPML refused (\(reason(error, source))), the server's: \(opml)") }
        }

        // The database.
        let database = try #require(expected["android_db"])
        let work = phone.fixture.directory.appendingPathComponent("compare", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let mine = work.appendingPathComponent("phone.db"), theirs = work.appendingPathComponent("server.db")
        do {
            try source.databaseData(now: at).write(to: mine)
        } catch {
            if database["error"]?.stringValue != reason(error, source) { problems.append("database refused (\(reason(error, source))), the server's: \(database)") }
            return problems
        }
        if let error = database["error"]?.stringValue { return problems + ["database written, the server refuses it: \(error)"] }
        if ExportFileName.database(at: at, timeZone: zone) != database["file_name"]?.stringValue {
            problems.append("database file name \(ExportFileName.database(at: at, timeZone: zone))")
        }
        try ExportComparison.database(try #require(database["tables"]), at: theirs)
        let theirRoles: ContractJSON = ["items": try #require(database["roles"])]
        // A feed's last refresh attempt and whether it failed are the phone's own refreshes' (device-only, §11.7 and
        // `compare_libraries.py`'s `device-only` set): the server writes its own refresh status there. Exactly those two
        // columns are left out here; every other device-only column holds Android's defaults in a fresh library and is compared.
        problems += try ExportComparison.compare(mine, leftRoles: try ExportComparison.roles(of: mine), theirs, rightRoles: theirRoles,
                                                 ignore: ["never-dated"], work: work).filter { line in
            line.range(of: #"^DIFF /feeds\[[^\]]*\]#\d+/(last_refresh_attempt|last_update_failed): "#, options: .regularExpression) == nil
        }
        problems += try await exportTableDifferences(phone: phone, source: source, mine: mine, theirs: theirs, ids: database["ids"])
        return problems
    }

    /// The export tables row by row, each phone ID translated to the server's: feeds by address, episodes by the server's
    /// episode ID, a unit by its place among its episode's units, a media row by its item. Every column is compared, the
    /// date too except where both mark the episode never dated.
    static func exportTableDifferences(phone: Phone, source: LibraryExportSource, mine: URL, theirs: URL, ids: ContractJSON?) async throws -> [String] {
        guard let phoneRows = try ExportComparison.exportTable(mine) else { return ["the phone's file has no export table"] }
        let serverRows = try #require(try ExportComparison.exportTable(theirs))
        let feedOf = Dictionary(source.feeds.map { ($0.id, $0.source) }, uniquingKeysWith: { a, _ in a })
        var serverFeed: [String: Int64] = [:]
        for row in serverRows {
            if case .text(let url?) = row["feed_url"], let feed = row["feed"]?.integer { serverFeed[url] = feed }
        }
        // The phone's item IDs, as its writer numbers them.
        let numbering = AndroidDatabaseBackup.ItemIDs(feeds: source.feeds, units: source.contents.statisticsUnits, blocks: true)
        var item: [Int64: Int64] = [0: 0]
        let serverUnits = Dictionary(grouping: serverRows.filter { BackupSQLite.Value.same($0["role"], .text("unit")) }) { $0["episode"]?.integer ?? -1 }
        for member in ids?["items"]?.objectValue?.members ?? [] {
            guard let server = member.value.integerValue, let local = try await phone.fixture.store.localEpisodeForTesting(wire: member.name),
                  let mine = numbering.item[local] else { continue }
            item[mine] = server
            let units = (serverUnits[server] ?? []).compactMap { $0["id"]?.integer }.sorted()
            for (index, unit) in (numbering.units[local] ?? []).enumerated() where index < units.count { item[unit.id] = units[index] }
        }
        var problems: [String] = []
        let byID = Dictionary(serverRows.compactMap { row in row["id"]?.integer.map { ($0, row) } }, uniquingKeysWith: { a, _ in a })
        let phoneByID = Dictionary(phoneRows.compactMap { row in row["id"]?.integer.map { ($0, row) } }, uniquingKeysWith: { a, _ in a })
        /// Whether a row's episode (the row itself, or a unit's episode) is marked never dated in its table.
        func neverDated(_ row: [String: BackupSQLite.Value], in table: [Int64: [String: BackupSQLite.Value]]) -> Bool {
            let episode = row["episode"]?.integer.flatMap { table[$0] } ?? row
            return episode["never_dated"]?.integer == 1
        }
        var seen = Set<Int64>()
        for row in phoneRows {
            guard let id = row["id"]?.integer, let mapped = item[id], let other = byID[mapped] else {
                problems.append("export table: the phone's row \(row["id"]?.described ?? "?") has no counterpart"); continue
            }
            seen.insert(mapped)
            let undated = neverDated(row, in: phoneByID) && neverDated(other, in: byID)
            for (column, value) in row.sorted(by: { $0.key < $1.key }) {
                var translated = value
                switch column {
                case "id", "episode", "media_id": if let number = value.integer { translated = .integer(item[number] ?? -number) }
                case "feed": if let number = value.integer, let url = feedOf[number] { translated = serverFeed[url].map { .integer($0) } ?? value }
                case "pub_date" where undated: continue
                default: break
                }
                if !BackupSQLite.Value.same(translated, other[column]) {
                    problems.append("export table row \(mapped) \(column): phone \(translated.described), server \(other[column]?.described ?? "NULL")")
                }
            }
        }
        for id in byID.keys where !seen.contains(id) { problems.append("export table: the server's row \(id) has no counterpart") }
        return problems
    }

    /// A server library's file keeps its episodes in the order the phone's lists break ties by (local IDs) whatever units
    /// they have: each episode's rows are a block, its units' then its own, the blocks in local-ID order, and every media
    /// row has its item's ID (PROTOCOL §11.7).
    @Test func anEpisodesRowsKeepTheirPlaceWhateverUnitsTheyHave() async throws {
        let vector = try #require(try Self.cases().map(\.vector).first { $0["name"]?.stringValue == "ties-with-units" })
        let phone = try await Phone(try #require(vector["input"]), now: 1_790_000_000_000)
        defer { Task { await phone.fixture.close() } }
        let source = try await phone.source()
        let units = source.contents.statisticsUnits
        #expect(units.values.contains { !$0.isEmpty })
        let file = phone.fixture.directory.appendingPathComponent("export.db")
        try source.databaseData().write(to: file)
        let table = try #require(try ExportComparison.exportTable(file))
        // The file's rows in ID order: per episode in local-ID order, its units (in unit order), then the episode.
        let episodes = source.feeds.flatMap(\.episodes).map(\.id).sorted()
        var expected: [String] = []
        for local in episodes {
            expected += (units[local] ?? []).sorted { $0.unitID < $1.unitID }.map { _ in "unit of \(local)" }
            expected.append("episode \(local)")
        }
        // Each row named by what it is: an episode by its GUID (unique in this case), a unit by its episode's.
        let local = Dictionary(source.feeds.flatMap(\.episodes).compactMap { episode in episode.details.identifier.map { ($0, episode.id) } },
                               uniquingKeysWith: { a, _ in a })
        let db = try BackupSQLite(url: file, create: false)
        let guids = Dictionary(try db.rows("SELECT id, item_identifier FROM FeedItems").compactMap { row -> (Int64, String)? in
            guard let id = row[0].integer, case .text(let guid?) = row[1] else { return nil }
            return (id, guid)
        }, uniquingKeysWith: { a, _ in a })
        try db.close()
        let rows = table.dropFirst().map { row -> String in
            let id = row["id"]?.integer ?? -1
            let episode = local[guids[id] ?? ""] ?? -1
            return row["role"]?.described == "\"episode\"" ? "episode \(episode)" : "unit of \(episode)"
        }
        #expect(rows == expected)
        #expect(try ExportComparison.mediaIDsAreItemIDs(file))
    }

    /// An undated listening placeholder outside the catalog exports pubDate 0 whenever its row was projected, while the
    /// phone keeps showing the date it projected (PROTOCOL §11.7).
    @Test func anUndatedPlaceholderExportsTheSameDateWhenEverItWasProjected() async throws {
        let cases = try Self.cases().map(\.vector)
        let vector = try #require(cases.first { $0["name"]?.stringValue == "undated-placeholder-first-export" })
        let input = try #require(vector["input"])
        let placeholder = try #require(input["records"]?.arrayValue?.first { record in
            record["field_group"]?.stringValue == "identity" && record["value"]?["occurrence"]?["publication_time"] == nil
                && !(input["records"]?.arrayValue ?? []).contains { $0["id"] == record["id"] && $0["field_group"]?.stringValue == "metadata" }
        }?["id"]?.stringValue)
        var shown: [Date?] = []
        var exported: [Int64?] = []
        for now in [Int64(1_790_000_000_000), 1_795_000_000_000] {
            let phone = try await Phone(input, now: now)
            let local = try #require(try await phone.fixture.store.localEpisodeForTesting(wire: placeholder))
            shown.append(try await phone.fixture.store.episode(id: local)?.details.publicationDate)
            let source = try await phone.source()
            let file = phone.fixture.directory.appendingPathComponent("export.db")
            try source.databaseData().write(to: file)
            let item = try #require(AndroidDatabaseBackup.ItemIDs(feeds: source.feeds, units: source.contents.statisticsUnits, blocks: true).item[local])
            let db = try BackupSQLite(url: file, create: false)
            exported.append(try db.integer("SELECT pubDate FROM FeedItems WHERE id = \(item)"))
            try db.close()
            await phone.fixture.close()
        }
        #expect(shown[0] != shown[1], "the phone shows the time it projected the row")
        #expect(exported == [0, 0])
    }
}
#endif
