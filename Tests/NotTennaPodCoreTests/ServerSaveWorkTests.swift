import Foundation
import Testing
@testable import NotTennaPodCore

/// What a server library's steady-state playback save costs in statements and VM steps: a work ceiling, not a
/// time. Plain five-second saves and the minute's checkpoint saves (which export a `session.checkpoint`) are two classes,
/// each bounded by its own frozen baseline plus one read of `ntp_library`'s context row. `ServerPlaybackSaveLatencyTests`
/// (`NTP_SAVE_LATENCY`) measures the latency of the same saves, compared by hand before and after a change to them.
@Suite(.serialized) struct ServerSaveWorkTests {
    /// The most statements and VM steps one save of each class made on the frozen baseline.
    static let plainBaseline = (statements: 54, steps: Int64(3340))
    // Maintaining ntp_pending_listening for a checkpoint’s overlays adds 29 VM steps.
    static let checkpointBaseline = (statements: 83, steps: Int64(5367))
    /// Context reads a recorded save may add: the write seam's (what its transaction runs uses that copy).
    static let contextReads = 1

    @Test func aSteadyStateSaveAddsOneContextRead() async throws {
        let (fixture, ids, _, _) = try await ServerPlaybackRecorderTests.library()
        defer { Task { await fixture.close() } }
        let store = fixture.store
        let player = StorePlayer(store)
        player.duration = 30_000_000
        try await player.load(ids[1])
        try await player.play()
        // Past the session's start and its first checkpoint: the steady state.
        try await player.listen(65)
        var plain: [StoreWork] = [], checkpoint: [StoreWork] = []
        for _ in 0..<60 {
            let exported = try fixture.outboxCount()
            let before = await store.work
            try await player.listen(5)
            let spent = await store.work - before
            #expect(spent.commits == 1, "one save, one transaction: \(spent)")
            if try fixture.outboxCount() > exported { checkpoint.append(spent) } else { plain.append(spent) }
        }
        // The calibration read, outside every save's interval: the statement that reads the context row.
        let read = try await store.contextRowReadWork()
        #expect(read.statements == 1 && read.steps > 0, "\(read)")
        #expect(plain.count >= 50 && checkpoint.count >= 4, "both classes observed: \(plain.count) plain, \(checkpoint.count) checkpoint")
        func check(_ name: String, _ saves: [StoreWork], _ baseline: (statements: Int, steps: Int64)) {
            let statements = saves.map(\.statements).max() ?? 0, steps = saves.map(\.steps).max() ?? 0
            print("SAVE WORK \(name): \(saves.count) saves, at most \(statements) statements and \(steps) VM steps; one context read \(read.steps) steps; baseline \(baseline.statements) statements, \(baseline.steps) steps")
            #expect(statements <= baseline.statements + Self.contextReads, "\(name) saves: at most \(Self.contextReads) statement more than \(baseline.statements): \(statements)")
            #expect(steps <= baseline.steps + Int64(Self.contextReads) * read.steps,
                    "\(name) saves: at most \(Self.contextReads) context read's steps (\(read.steps) each) more than \(baseline.steps): \(steps)")
        }
        check("plain", plain, Self.plainBaseline)
        check("checkpoint", checkpoint, Self.checkpointBaseline)
    }
}

extension FeedLibraryStore {
    /// One read of the server context's row (`ntp_library`), as the store reads it, and its work.
    func contextRowReadWork() throws -> StoreWork {
        let before = work
        _ = try database.rows("SELECT library_id, account_id, namespace, install_id, main_author FROM ntp_library WHERE id = 1")
        return work - before
    }
}
