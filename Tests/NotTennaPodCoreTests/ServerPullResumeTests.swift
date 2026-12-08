import Foundation
import Synchronization
import Testing
@testable import NotTennaPodCore

/// A pull view of several pages (PROTOCOL §6.6: position-based, retry-safe paging; commits up to the head immutable) that is
/// cut off part-way, as the end of a background app refresh task, a lost connection or the app ending cut it, keeps its
/// pages: the next exchange continues from its last page, downloads no page twice, and archives and applies every commit
/// once the whole view verifies.
@Suite struct ServerPullResumeTests {
    typealias Transport = ServerSyncEngineUnitTests.Transport

    /// A server whose log holds `count` empty commits after the library's cursor, one a page, and which can fail one page
    /// request once (no connection).
    final class Server: @unchecked Sendable {
        let commits: [ContractJSON]
        let head: String
        private let lock = NSLock()
        private var failing: (page: String?, error: any Error)?
        private var asked: [String?] = []
        private var answered: (@Sendable (String?) -> Void)?

        init(count: Int, after cursor: SyncCursor) throws {
            var digest = ContractHex.decode(cursor.digest) ?? []
            var commits: [ContractJSON] = []
            for seq in 1...count {
                let commit: ContractJSON = ["epoch": .integer(cursor.epoch), "seq": .integer(cursor.seq + Int64(seq)), "accepted": [],
                                            "decisions": [], "slots": [], "records": []]
                digest = try ContractHash.nextDigest(previous: digest, commit)
                commits.append(commit)
            }
            self.commits = commits
            head = try SyncCursor(logID: cursor.logID, epoch: cursor.epoch, seq: cursor.seq + Int64(count), digest: ContractHex.encode(digest)).encoded
        }

        /// The next request for this page (nil: the first) fails with `error` (no server), once.
        func failOnce(page: String?, with error: any Error = ServerExchangeError.unreachable) {
            lock.withLock { failing = (page, error) }
        }
        /// Told of every page answered (its request's token).
        func onAnswer(_ body: @escaping @Sendable (String?) -> Void) { lock.withLock { answered = body } }
        /// The page tokens of every pull request, in order (nil: a first request).
        var pages: [String?] { lock.withLock { asked } }

        func answer(_ path: String, _ body: ContractJSON?) throws -> ContractJSON {
            guard path == "v1/pull" else { throw ServerExchangeError.server(status: 500, code: "internal", retryAfter: nil) }
            let page = body?["page"]?.stringValue
            let told = try lock.withLock {
                asked.append(page)
                if let failing, failing.page == page { self.failing = nil; throw failing.error }
                return answered
            }
            defer { told?(page) }
            let index = page.flatMap { Int($0.dropFirst("page-".count)) } ?? 0
            var answer: ContractObject = ["head": .string(head), "has_more": .bool(index < commits.count - 1), "install_watermark": 0,
                                          "items": [["commit": commits[index]]]]
            if index < commits.count - 1 { answer["next"] = .string("page-\(index + 1)") }
            return .object(answer)
        }
    }

    private func world(_ body: (ServerLibraryFixture, Server, ServerSyncEngine) async throws -> Void) async throws {
        let fixture = try await ServerLibraryFixture()
        let cursor = try SyncCursor(logID: ContractIdentity.randomUUID(), epoch: 1, seq: 0, digest: String(repeating: "0", count: 64))
        try await fixture.store.setCursorForTesting(cursor)
        let server = try Server(count: 6, after: cursor)
        let transport = Transport { path, body in try server.answer(path, body) }
        let engine = try ServerSyncEngine(store: fixture.store, database: fixture.url,
                                          syncDatabase: fixture.directory.appendingPathComponent("sync.sqlite"),
                                          staging: fixture.directory.appendingPathComponent("staging"), transport: transport, vault: fixture.vault)
        do { try await body(fixture, server, engine) } catch { await engine.close(); await fixture.close(); throw error }
        await engine.close()
        await fixture.close()
    }

    private func folder(_ fixture: ServerLibraryFixture) -> URL {
        fixture.directory.appendingPathComponent("staging").appendingPathComponent("pull", isDirectory: true)
    }

    @Test func aPullCutOffContinuesFromItsLastPage() async throws {
        try await world { fixture, server, engine async throws in
            server.failOnce(page: "page-3")
            let cut = await engine.exchange()
            #expect(cut.unreachable && cut.pulledCommits == 0 && cut.pullUnfinished, "\(cut)")
            #expect(try await fixture.store.serverExchangeState().cursor?.seq == 0, "nothing archived before the view verifies")
            #expect(server.pages == [nil, "page-1", "page-2", "page-3"])
            #expect(ServerPullSpool.read(folder(fixture))?.pages == 3, "three pages kept")
            #expect(await engine.storedState().pullUnfinished, "told before any exchange too (at launch)")
            let resumed = await engine.exchange()
            #expect(resumed.error == nil && !resumed.unreachable && !resumed.pullUnfinished, "\(resumed)")
            #expect(Array(server.pages.dropFirst(4)) == ["page-3", "page-4", "page-5"], "continued, no page twice: \(server.pages)")
            #expect(try await fixture.store.serverExchangeState().cursor?.encoded == server.head, "every commit applied")
            #expect(!FileManager.default.fileExists(atPath: folder(fixture).path), "the pages go once archived")
            #expect(try await engine.logEntries().contains { $0.kind == "pull" && $0.detail == "continued after 3 pages" })
        }
    }

    /// Ended after the last page arrived and before anything was archived: the next exchange asks the server nothing and
    /// archives the kept view.
    @Test func aWholeViewKeptIsArchivedWithoutAskingAgain() async throws {
        try await world { fixture, server, engine async throws in
            await engine.setCrashPoint(ServerExchangePushPullTests.crashOnce(at: "pull.spooled"))
            let crashed = await engine.exchange()
            #expect(crashed.error == "InjectedCrash()", "\(crashed)")
            #expect(server.pages.count == 6)
            let next = await engine.exchange()
            #expect(next.error == nil && next.pulledCommits == 6, "\(next)")
            #expect(server.pages.count == 6, "nothing asked again: \(server.pages)")
            #expect(try await fixture.store.serverExchangeState().cursor?.encoded == server.head)
        }
    }

    /// A kept view whose start the library no longer holds (another installation's, or another lineage's) is never used.
    @Test func aKeptViewOfAnotherStartIsDropped() async throws {
        try await world { fixture, server, engine async throws in
            server.failOnce(page: "page-2")
            _ = await engine.exchange()
            #expect(ServerPullSpool.read(folder(fixture)) != nil)
            let cursor = try #require(try await fixture.store.serverExchangeState().cursor)
            #expect(ServerPullSpool.resumable(folder(fixture), cursor: cursor, installID: "another") == nil)
            #expect(!FileManager.default.fileExists(atPath: folder(fixture).path))
        }
    }

    /// A kept page lost or damaged since it was written (the record counts pages written before it): the view starts again
    /// from the cursor at once, in the same exchange, and is never stuck on it.
    @Test(arguments: ["missing", "damaged", "not JSON"]) func aKeptPageMissingOrDamagedStartsTheViewAgain(damage: String) async throws {
        try await world { fixture, server, engine async throws in
            server.failOnce(page: "page-3")
            _ = await engine.exchange()
            #expect(ServerPullSpool.read(folder(fixture))?.pages == 3)
            let first = folder(fixture).appendingPathComponent("page-000001.json")
            switch damage {
            case "missing": try FileManager.default.removeItem(at: first)
            case "damaged":
                var data = try Data(contentsOf: first)
                data[data.count / 2] ^= 0x01
                try data.write(to: first)
            default: try Data("{\"items\": [".utf8).write(to: first)
            }
            let asked = server.pages.count
            let next = await engine.exchange()
            #expect(next.error == nil && next.retryAfter == nil && !next.pullUnfinished && next.pulledCommits == 6, "\(damage): \(next)")
            #expect(Array(server.pages.dropFirst(asked)) == [nil, "page-1", "page-2", "page-3", "page-4", "page-5"],
                    "\(damage): pulled again from the cursor: \(server.pages)")
            #expect(try await fixture.store.serverExchangeState().cursor?.encoded == server.head, "\(damage): every commit applied")
            #expect(!FileManager.default.fileExists(atPath: folder(fixture).path))
        }
    }

    /// A server busy, restarting or failing for now (its proxy's error page included) keeps the pages: the next exchange
    /// continues from the page that failed. A refusal of the view itself (a page token it does not take) starts again.
    @Test(arguments: [
        (ServerExchangeError.server(status: 503, code: "server_busy", retryAfter: 10), true),
        (ServerExchangeError.server(status: 502, code: "bad_gateway", retryAfter: nil), true),
        (ServerExchangeError.server(status: 429, code: "rate_limited", retryAfter: 5), true),
        (ServerExchangeError.notAServer, true),
        (ServerExchangeError.server(status: 400, code: "invalid_request", retryAfter: nil), false),
    ]) func aServerFailingForNowKeepsThePages(error: ServerExchangeError, kept: Bool) async throws {
        try await world { fixture, server, engine async throws in
            server.failOnce(page: "page-3", with: error)
            let cut = await engine.exchange()
            #expect(cut.pullUnfinished == kept, "\(error): \(cut)")
            #expect((ServerPullSpool.read(folder(fixture))?.pages == 3) == kept, "\(error)")
            let asked = server.pages.count
            let next = await engine.exchange()
            #expect(next.error == nil && next.pulledCommits == 6, "\(error): \(next)")
            let expected: [String?] = kept ? ["page-3", "page-4", "page-5"] : [nil, "page-1", "page-2", "page-3", "page-4", "page-5"]
            #expect(Array(server.pages.dropFirst(asked)) == expected, "\(error): \(server.pages)")
            #expect(try await fixture.store.serverExchangeState().cursor?.encoded == server.head)
        }
    }

    /// A view of more than one page keeps the space the app needs for its own writes (`ServerBulkDiskPolicy`): short of
    /// it, the pages kept stay, nothing more is downloaded while space stays short, and once space is freed the view
    /// continues where it stopped. The first page of a pull is never held back.
    @Test func aLongViewKeepsTheSpaceTheAppNeeds() async throws {
        try await world { fixture, server, engine async throws in
            let free = Mutex<Int64>(100 << 30)
            await engine.setSnapshotTesting(disk: ServerBulkDiskPolicy(available: { _ in free.withLock { $0 } }))
            // Space runs short while the second page arrives.
            server.onAnswer { page in if page == "page-1" { free.withLock { $0 = 1 << 20 } } }
            let short = await engine.exchange()
            #expect(short.insufficientSpace && short.pullUnfinished && short.error == nil, "\(short)")
            #expect(ServerPullSpool.read(folder(fixture))?.pages == 1, "the page that fits is kept, the other is not written")
            #expect(server.pages == [nil, "page-1"])
            server.onAnswer { _ in }
            let still = await engine.exchange()
            #expect(still.insufficientSpace && server.pages.count == 2, "nothing downloaded while space is short: \(server.pages)")
            free.withLock { $0 = 100 << 30 }
            let resumed = await engine.exchange()
            #expect(resumed.error == nil && !resumed.insufficientSpace && resumed.pulledCommits == 6, "\(resumed)")
            #expect(Array(server.pages.dropFirst(2)) == ["page-1", "page-2", "page-3", "page-4", "page-5"], "\(server.pages)")
            #expect(try await fixture.store.serverExchangeState().cursor?.encoded == server.head)
        }
    }

    /// A one-page pull (ordinary sync) is never held back by the reserve.
    @Test func anOrdinaryPullIsNeverHeldBackByTheReserve() async throws {
        let fixture = try await ServerLibraryFixture()
        let cursor = try SyncCursor(logID: ContractIdentity.randomUUID(), epoch: 1, seq: 0, digest: String(repeating: "0", count: 64))
        try await fixture.store.setCursorForTesting(cursor)
        let server = try Server(count: 1, after: cursor)
        let engine = try ServerSyncEngine(store: fixture.store, database: fixture.url,
                                          syncDatabase: fixture.directory.appendingPathComponent("sync.sqlite"),
                                          staging: fixture.directory.appendingPathComponent("staging"),
                                          transport: Transport { path, body in try server.answer(path, body) }, vault: fixture.vault)
        await engine.setSnapshotTesting(disk: ServerBulkDiskPolicy(available: { _ in 1 << 20 }))
        let report = await engine.exchange()
        #expect(report.error == nil && !report.insufficientSpace && report.pulledCommits == 1, "\(report)")
        await engine.close()
        await fixture.close()
    }
}
