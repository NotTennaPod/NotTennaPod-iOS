import Foundation
import Testing
@testable import NotTennaPodCore

/// The phone's first pruning at a library's size (PROTOCOL §17.18), measured, never bounded: `NTP_PRUNE_MEASURE` episodes
/// (26000: 70 podcasts of 375, the household's shape; 100000: 100 podcasts of 1,000), 80 % played, subscribed and marked on
/// phone A and synchronized. The server then comes back 31 days later and compacts the account; A's reconnection pull brings
/// the floor it prunes on. Printed: the pruning step's time (from the log), the exchange's time and the process's peak
/// footprint above its start during it, and the archive's bytes (`sync.sqlite`: the file, and the pages in use) and rows
/// before and after. Minutes long, so it runs only when the variable is set.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["NTP_PRUNE_MEASURE"] != nil))
struct ServerPruneMeasurementTests {
    typealias Agreement = ServerExchangeAgreementTests

    static var shape: (podcasts: Int, episodes: Int) {
        (Int(ProcessInfo.processInfo.environment["NTP_PRUNE_MEASURE"] ?? "") ?? 26_000) >= 100_000 ? (100, 1_000) : (70, 375)
    }

    /// The archive's bytes: the file (with its WAL) and the pages in use.
    static func bytes(_ url: URL) throws -> (file: Int64, used: Int64) {
        let sizes = try ["", "-wal"].map { suffix -> Int64 in
            let path = url.path + suffix
            guard FileManager.default.fileExists(atPath: path) else { return 0 }
            return (try FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)?.int64Value ?? 0
        }
        let pages = try ServerLibraryFixture.rows(at: url, "SELECT (SELECT page_count FROM pragma_page_count) - (SELECT freelist_count FROM pragma_freelist_count), (SELECT page_size FROM pragma_page_size)")
        let used = (Int64(pages[0][0] ?? "0") ?? 0) * (Int64(pages[0][1] ?? "0") ?? 0)
        return (sizes.reduce(0, +), used)
    }

    @Test func theFirstPruningAtALibrarysSize() async throws {
        let (podcasts, episodes) = Self.shape
        var feeds: [String: ExchangeWorld.Feed] = [:]
        for index in 0..<podcasts { feeds["/p\(index).xml"] = ("Podcast \(index)", "p\(index)", episodes) }
        try await ExchangeWorld.run(feeds: feeds) { world in
            let clock = ContinuousClock(), started = clock.now
            let a = try await world.attach("A")
            var subscribed: [Int64] = []
            for index in 0..<podcasts {
                let feed = try await a.store.insert(Agreement.fetched(world.url("p\(index).xml"), title: "Podcast \(index)", prefix: "p\(index)", count: episodes))
                subscribed.append(feed.id)
                let ids = feed.episodes.map(\.id).sorted()
                for chunk in stride(from: 0, to: episodes * 8 / 10, by: 500) {
                    try await a.store.markEpisodesPlayed(episodeIDs: Array(ids[chunk..<min(chunk + 500, episodes * 8 / 10)]), played: true)
                }
                if index % 10 == 9 { await a.exchange() }
            }
            var exchanges = 0
            while try await a.store.serverUnsentChanges() > 0, exchanges < 20 { await a.exchange(); exchanges += 1 }
            // The server's own observations of the feeds are in, and A, synchronized daily, holds them all.
            for feed in subscribed { try await Agreement.waitForCatalog(a, feedID: feed, deadline: .seconds(600)) }
            await a.exchange()
            await a.exchange()
            #expect(try await a.store.serverUnsentChanges() == 0)
            print(String(format: "MEASURE prune %d episodes: set up in %.0f s", podcasts * episodes, FeedLibraryStore.milliseconds(started.duration(to: clock.now)) / 1_000))
            let archive = try #require(a.location.syncDatabase)
            let compacting = clock.now
            try await world.server.comeBack(afterDays: 31, running: true)
            print(String(format: "MEASURE prune %d episodes: the server compacted the account in %.0f s", podcasts * episodes,
                         FeedLibraryStore.milliseconds(compacting.duration(to: clock.now)) / 1_000))

            // The reconnection after 31 days away: its pull brings the floor, and the library prunes on it once applied.
            let count = "SELECT (SELECT count(*) FROM archive_entries), (SELECT count(*) FROM archive_decisions), (SELECT count(*) FROM archive_history)"
            let before = try Self.bytes(archive), rowsBefore = try ServerProtocol2ExchangeTests.archived(a, count)
            let pruning = try await Self.exchanges(a, until: "prune")
            let after = try Self.bytes(archive), rowsAfter = try ServerProtocol2ExchangeTests.archived(a, count)
            let step = try #require(pruning.log.firstIndex { $0.kind == "prune" })
            let pruned = pruning.log[step], previous = pruning.log[max(0, step - 1)]
            print("MEASURE prune \(podcasts * episodes) episodes (\(podcasts) × \(episodes)): \(pruned.detail)")
            print(String(format: "MEASURE prune the pruning step: %.2f s (from the log entry before it, %@)", Double(pruned.time - previous.time) / 1_000, previous.kind))
            print(String(format: "MEASURE prune the exchange that pruned (the reconnection): %.2f s, peak footprint +%.1f MB above %.1f MB; ",
                         pruning.seconds, Double(pruning.peak) / 1e6, Double(pruning.baseline) / 1e6)
                  + pruning.log.map { String(format: "+%.1f s %@", Double($0.time - pruning.log[0].time) / 1_000, $0.kind) }.joined(separator: ", "))
            print("MEASURE prune archive entries, decisions, history rows: before \(rowsBefore[0].map { $0 ?? "-" }), after \(rowsAfter[0].map { $0 ?? "-" })")
            print(String(format: "MEASURE prune sync.sqlite: file %.1f MB → %.1f MB; pages in use %.1f MB → %.1f MB",
                         Double(before.file) / 1e6, Double(after.file) / 1e6, Double(before.used) / 1e6, Double(after.used) / 1e6))
            #expect(rowsAfter[0][0] != rowsBefore[0][0], "the floor pruned")
        }
    }

    /// Exchanges (at most three) until the log has an entry of `kind`: their time, the process's peak footprint above its
    /// footprint at the start, and the log's entries meanwhile, oldest first.
    static func exchanges(_ phone: ExchangePhone, until kind: String) async throws
        -> (seconds: Double, peak: Int64, baseline: Int64, log: [(time: Int64, kind: String, detail: String)]) {
        let clock = ContinuousClock(), started = clock.now, wall = Int64(Date().timeIntervalSince1970 * 1_000)
        let baseline = LibraryMemoryBudgetTests.footprint(), peak = Peak(baseline)
        let sampler = Task.detached { while !Task.isCancelled { peak.note(LibraryMemoryBudgetTests.footprint()); try? await Task.sleep(for: .milliseconds(10)) } }
        var log: [(time: Int64, kind: String, detail: String)] = []
        for _ in 0..<3 {
            let report = await phone.exchange()
            #expect(report.error == nil, "\(report)")
            log = try await phone.engine.logEntries().filter { $0.time >= wall }.sorted { $0.time < $1.time }
            if log.contains(where: { $0.kind == kind }) { break }
        }
        let seconds = FeedLibraryStore.milliseconds(started.duration(to: clock.now)) / 1_000
        sampler.cancel()
        _ = await sampler.result
        peak.note(LibraryMemoryBudgetTests.footprint())
        #expect(log.contains { $0.kind == kind }, "\(kind): \(log.map(\.detail))")
        return (seconds, peak.value - baseline, baseline, log)
    }

    final class Peak: @unchecked Sendable {
        private let lock = NSLock()
        private var highest: Int64
        init(_ start: Int64) { highest = start }
        func note(_ value: Int64) { lock.withLock { highest = max(highest, value) } }
        var value: Int64 { lock.withLock { highest } }
    }
}
