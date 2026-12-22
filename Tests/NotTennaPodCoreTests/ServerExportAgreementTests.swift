#if os(macOS)
import Foundation
import Testing
@testable import NotTennaPodCore

/// The phone's and the server's exports of one server library agree (PROTOCOL §11.7), against the pinned server: each
/// Android file is imported on the server through the web session's import, a phone library is attached and synced to
/// rest, then the phone exports the library (Database export and OPML export) and the server exports it for a web
/// session. The two databases compare equal through `compare_libraries.py` with only what one device cannot know of
/// another's (`device-only`) and the documented date of an episode its feed never dated (`never-dated`) left out, the
/// order of every Android list included; the two OPML documents are equal byte for byte at the same time and offset.
/// The same holds after listening on the phone, a statistics reset, a history removal and queue edits, pushed.
@Suite(.serialized) struct ServerExportAgreementTests {
    static let fixtures: [URL] = {
        let root = ContractVectorTests.root
        let folders = ["TestSupport/Data/database-restore/android-3.12.1", "TestSupport/Contract/vectors/import",
                       "TestSupport/Contract/vectors/import-table"]
        return folders.flatMap { folder in
            ((try? FileManager.default.contentsOfDirectory(at: root.appendingPathComponent(folder), includingPropertiesForKeys: nil)) ?? [])
                .filter { $0.pathExtension == "db" && !["export-table-absent.db", "export-table-rows-changed.db"].contains($0.lastPathComponent) }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        }
    }()

    /// A browser's session on the server: its cookie, a web installation, and the import and export the web client makes.
    final class WebSession: @unchecked Sendable {
        let base: URL
        let session = URLSession(configuration: .ephemeral)

        init(_ server: ExchangeServer, username: String = "alice", password: String = "alice-password-1") async throws {
            base = server.base
            _ = try await send("POST", "v1/auth/web", ["username": .string(username), "password": .string(password)])
            _ = try await send("POST", "v1/installations", ["install_id": .string(ContractIdentity.randomUUID()),
                "instance_nonce": .string(ContractIdentity.randomUUID()), "name": "Browser", "app_version": "test",
                "capabilities": ["favorites", "history", "inbox", "queue", "statistics"]])
        }

        func data(_ method: String, _ path: String, _ body: ContractJSON? = nil) async throws -> Data {
            var request = URLRequest(url: base.appendingPathComponent(path), timeoutInterval: 120)
            request.httpMethod = method
            request.setValue(base.absoluteString, forHTTPHeaderField: "Origin")
            if let body {
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.httpBody = try body.canonicalData()
            }
            let (data, response) = try await session.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard (200..<300).contains(status) else { throw HarnessError.http(status, String(decoding: data, as: UTF8.self)) }
            return data
        }

        func send(_ method: String, _ path: String, _ body: ContractJSON? = nil) async throws -> ContractJSON {
            let data = try await data(method, path, body)
            if data.isEmpty { return .null }
            return try ContractJSON.decode(data)
        }

        /// The web client's library import (PROTOCOL §11.5), until it is published and the server's first refresh of its
        /// podcasts has ended, so nothing changes the library after the phone syncs.
        func importLibrary(_ file: URL) async throws {
            let bytes = try Data(contentsOf: file)
            let reserved = try await send("POST", "v1/import", ["kind": "android_db", "fingerprint": .string(ContractIdentity.sha256Hex(Array(bytes))),
                                                                 "size": .integer(Int64(bytes.count)), "file_name": .string(file.lastPathComponent)])
            let id = try #require(reserved["import_id"]?.stringValue)
            let chunk = 3 << 20
            for (number, start) in stride(from: 0, to: bytes.count, by: chunk).enumerated() {
                let part = bytes[start..<min(bytes.count, start + chunk)]
                _ = try await send("PUT", "v1/import/\(id)/chunks/\(number)", ["data": .string(part.base64EncodedString())])
            }
            _ = try await send("POST", "v1/import/\(id)/finish", .object([:]))
            try await until("the import of \(file.lastPathComponent) is published") {
                let status = try await self.send("GET", "v1/import/\(id)")["status"]?.stringValue
                if status == "failed" { throw HarnessError.server("the import of \(file.lastPathComponent) failed") }
                return status == "published"
            }
            try await until("the first refresh after the import ends") {
                let refresh = try await self.send("GET", "v1/import/\(id)/progress")["refresh"]
                return refresh == nil || refresh?["status"]?.stringValue != "running"
            }
        }

        /// The server's export of `kind` at `offset` minutes: its file and the time it started.
        func export(_ kind: String, offset: Int64) async throws -> (file: Data, createdAt: Int64, name: String) {
            let started = try await send("POST", "v1/export", ["kind": .string(kind), "utc_offset_minutes": .integer(offset)])
            let id = try #require(started["export"]?["export_id"]?.stringValue)
            var last = ContractJSON.null
            try await until("the \(kind) export is ready") {
                last = try await self.send("GET", "v1/export/\(id)")["export"] ?? .null
                if last["status"]?.stringValue == "failed" { throw HarnessError.server("the \(kind) export failed: \(last)") }
                return last["status"]?.stringValue == "ready"
            }
            return (try await data("GET", "v1/export/\(id)/file"), try #require(last["created_at"]?.integerValue),
                    try #require(last["file_name"]?.stringValue))
        }

        /// Waits for `condition`, checking every 100 ms for at most `seconds`.
        func until(_ what: String, seconds: Int = 120, _ condition: () async throws -> Bool) async throws {
            let clock = ContinuousClock(), deadline = clock.now.advanced(by: .seconds(seconds))
            while clock.now < deadline {
                if try await condition() { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            throw HarnessError.server("timed out waiting until \(what)")
        }
    }

    @Test(arguments: fixtures.map(\.lastPathComponent))
    func thePhoneAndTheServerExportTheSameLibrary(_ name: String) async throws {
        let fixture = try #require(Self.fixtures.first { $0.lastPathComponent == name })
        // Some backups name loopback ports another test may be serving. Import the original bytes,
        // but refuse all outbound refreshes so they cannot replace any of the imported episodes.
        let server = try await ExchangeServer.start(offline: true)
        let root = ExchangeServer.throwaway.appendingPathComponent("ExportAgreement-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { server.stop(); try? FileManager.default.removeItem(at: root) }
        try await server.setUp()
        let web = try await WebSession(server)
        try await web.importLibrary(fixture)
        let phone = try await ExchangePhone.attach(server: server, root: root, name: "phone")
        await phone.exchange()
        await phone.exchange()
        var problems = try await Self.differences(phone: phone, web: web, root: root, offset: 330)
        Self.expectEqual(problems, "\(name), synced")

        // Listening on the phone, a statistics reset, a history removal and queue edits, pushed.
        let acted = try await Self.act(phone.store)
        await phone.exchange()
        await phone.exchange()
        problems = try await Self.differences(phone: phone, web: web, root: root, offset: -570)
        Self.expectEqual(problems, "\(name), after \(acted)")
        await phone.close()
    }

    /// No difference; the order of rows Android leaves tied, which the phone writes as its own lists show them, is a known
    /// issue (the server numbers them by its catalog order and creation rank).
    static func expectEqual(_ problems: [String], _ what: String) {
        let ties = problems.filter { $0.hasPrefix("TIE ") || ExportComparison.isTieOrder($0) }
        let others = problems.filter { !($0.hasPrefix("TIE ") || ExportComparison.isTieOrder($0)) }
        print("\(what): differences=\(others.count) tie orders=\(ties.count)")
        for problem in problems { print("export agreement difference (\(what)): \(problem)") }
        #expect(others.isEmpty, "\(what):\n\(others.prefix(30).joined(separator: "\n"))")
        if !ties.isEmpty {
            withKnownIssue("the order of rows Android leaves tied: the server numbers them by its catalog order and creation rank, which the phone does not hold") {
                Issue.record("\(what):\n\(ties.joined(separator: "\n"))")
            }
        }
    }

    /// Both exports of the library as it is now, compared.
    static func differences(phone: ExchangePhone, web: WebSession, root: URL, offset: Int64) async throws -> [String] {
        let work = root.appendingPathComponent("compare-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let zone = try #require(TimeZone(secondsFromGMT: Int(offset) * 60))
        let theirs = work.appendingPathComponent("server.db"), mine = work.appendingPathComponent("phone.db")
        let database = try await web.export("android_db", offset: offset)
        try database.file.write(to: theirs)
        let opml = try await web.export("opml", offset: offset)

        let identity = try await phone.store.libraryIdentity().identity
        let source = try await LibraryExport.collect(identity: identity, root: root,
                                                     open: .init(store: phone.store, identity: identity, speeds: .init()),
                                                     vault: phone.vault, gate: LibraryGate())
        let at = Date(timeIntervalSince1970: Double(database.createdAt) / 1_000)
        try source.databaseData(now: at).write(to: mine)
        var problems: [String] = []
        if ExportFileName.database(at: at, timeZone: zone) != database.name { problems.append("database file name: the server's \(database.name)") }
        problems += try ExportComparison.compare(mine, leftRoles: try ExportComparison.roles(of: mine),
                                                 theirs, rightRoles: try ExportComparison.roles(of: theirs),
                                                 ignore: ["device-only", "never-dated"], work: work)
        let opmlAt = Date(timeIntervalSince1970: Double(opml.createdAt) / 1_000)
        let document = String(decoding: try source.opmlData(createdAt: opmlAt, timeZone: zone), as: UTF8.self)
        let theirDocument = String(decoding: opml.file, as: UTF8.self)
        if document != theirDocument {
            problems.append("\(ExportComparison.isTieOrder(opml: document, theirDocument) ? "TIE " : "")OPML differs:\n\(document)\n--- the server's:\n\(theirDocument)")
        }
        if ExportFileName.opml(at: opmlAt, timeZone: zone) != opml.name { problems.append("OPML file name: the server's \(opml.name)") }
        return problems
    }

    /// What a person does on the phone: plays one episode part way and finishes another, resets the statistics, removes
    /// a finished episode from the history, and edits the queue (adds at the back and at the front, removes).
    static func act(_ store: FeedLibraryStore) async throws -> String {
        let feeds = try await store.feeds()
        let playable = feeds.filter { $0.subscriptionState == .subscribed }.flatMap(\.episodes)
            .filter { $0.details.media?.url != nil }.map(\.id).sorted()
        guard playable.count >= 2 else { return "nothing (fewer than two playable episodes)" }
        var done: [String] = []
        let partly = playable[0], finished = playable[playable.count - 1]
        var session = try await store.beginPlayback(episodeID: partly)
        _ = try await store.recordPlaybackIntent(sessionID: session.id, positionMilliseconds: 10_000, durationMilliseconds: 600_000,
                                             baseline: UUID(), intentional: true, now: Date())
        _ = try await store.recordPlayback(sessionID: session.id, sample: PlaybackSample(positionMilliseconds: 95_000,
            durationMilliseconds: 600_000, status: .paused))
        session = try await store.beginPlayback(episodeID: finished)
        _ = try await store.recordPlaybackIntent(sessionID: session.id, positionMilliseconds: 0, durationMilliseconds: 600_000,
                                             baseline: UUID(), intentional: true, now: Date())
        _ = try await store.recordPlayback(sessionID: session.id, sample: PlaybackSample(positionMilliseconds: 599_000,
            durationMilliseconds: 600_000, status: .playing))
        _ = try await store.endPlayback(sessionID: session.id, reason: .ended, continueQueue: false)
        done.append("listening")
        try await store.resetPlayedDurationStatistics()
        done.append("a statistics reset")
        if let receipt = try await store.removeFromPlaybackHistoryWithUndo(finished) {
            await store.releaseHistoryRemoval(receipt)
            done.append("a history removal")
        }
        let queued = try await store.queue().map(\.id)
        let added = Array(playable.filter { !queued.contains($0) }.prefix(2))
        if let back = added.first { _ = try await store.enqueue([back]) }
        if added.count > 1 { _ = try await store.enqueue([added[1]], location: .front) }
        if let first = queued.first { _ = try await store.removeFromQueue([first]) }
        done.append("queue edits")
        return done.joined(separator: ", ")
    }
}
#endif
