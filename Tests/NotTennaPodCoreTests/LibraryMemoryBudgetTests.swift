import Darwin
import Foundation
import Testing
@testable import NotTennaPodCore

/// Nothing library-sized and decoded stays resident: the store keeps no decoded episode between reads, the
/// screens' library holds list projections (no show notes, no chapters), statistics read projections, and an episode's
/// page reads its notes by key.
@Suite(.serialized)
struct LibraryMemoryBudgetTests {
    /// The decoded text an episode holds: its details' strings, its show notes and its chapters.
    static func textBytes(_ episode: LibraryEpisode) -> (notes: Int, rest: Int) {
        let details = episode.details
        let notes = (details.description?.utf8.count ?? 0)
            + (details.chapters ?? []).reduce(0) { $0 + ($1.title?.utf8.count ?? 0) + ($1.link?.utf8.count ?? 0) + ($1.imageURL?.utf8.count ?? 0) + 24 }
        let strings = [details.identifier, details.title, details.link, details.imageURL, details.paymentLink, details.chapterURL,
                       details.socialInteractionURL, details.transcript?.url, details.media?.url, details.media?.mimeType, episode.userState.localFileURL]
        return (notes, strings.reduce(0) { $0 + ($1?.utf8.count ?? 0) })
    }

    /// The process's physical footprint (what iOS counts against the app).
    static func footprint() -> Int64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return result == KERN_SUCCESS ? Int64(info.phys_footprint) : 0
    }

    /// The screens' library holds no show notes or chapters, at its open and after patches; statistics read
    /// none; an episode's page reads them by key.
    @Test func theScreensLibraryHoldsNoShowNotes() async throws {
        let directory = try EpisodeListKeysTests.directory(); defer { try? FileManager.default.removeItem(at: directory) }
        let url = try await EpisodeListKeysTests.restoredLibrary(in: directory, episodes: 2_000, feeds: 40)
        let store = try FeedLibraryStore(url: url)
        let open = try await store.screenSnapshot()
        #expect(open.projected)
        var mirror = LibraryScreenMirror(open)
        func notes(_ feeds: [LibraryFeed]) -> Int { feeds.flatMap(\.episodes).reduce(0) { $0 + Self.textBytes($1).notes } }
        let full = try await store.snapshot()
        #expect(notes(full.feeds) > 100_000, "the library has show notes")
        #expect(notes(mirror.feeds) == 0 && mirror.queue.allSatisfy { Self.textBytes($0).notes == 0 })
        // The same episodes otherwise: each is its stored episode's projection.
        #expect(mirror.feeds.flatMap(\.episodes) == full.feeds.flatMap(\.episodes).map(\.listProjection))
        #expect(mirror.queue == full.queue.map(\.listProjection))
        // Patched: a changed episode and a podcast read whole again stay projections.
        let changed = try #require(full.feeds.flatMap(\.episodes).first)
        try await store.markEpisodePlayed(episodeID: changed.id, played: true)
        var request = LibraryMirrorRequest()
        request.episodes = [changed.id]; request.resetFeeds = [full.feeds[1].id]; request.feeds = [full.feeds[1].id]; request.queue = true
        mirror.apply(try await store.mirrorRead(request))
        #expect(notes(mirror.feeds) == 0)
        #expect(try await store.statisticsLibrary().feeds.flatMap(\.episodes).allSatisfy { Self.textBytes($0).notes == 0 })
        #expect(try await store.statisticsFeeds().flatMap(\.episodes).allSatisfy { Self.textBytes($0).notes == 0 })
        // The page's read by key has them.
        let detail = try await store.readers().detail
        #expect(try detail.episode(id: changed.id)?.details.description == (try await store.episode(id: changed.id))?.details.description)
        try await store.close()
    }

}
