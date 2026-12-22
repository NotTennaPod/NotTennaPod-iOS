import Foundation
import Testing
@testable import NotTennaPodCore

/// The five-second save's work through a long offline session. The accepted accounting is kept at retirement, so a save
/// asks about one pending export however many a session holds.
@Suite(.serialized) struct ServerPlaybackSaveLatencyTests {
    /// C_acc asks about the export after the retired prefix only, not about every export still pending.
    @Test func theAcceptedContributionAsksAboutOnePendingExport() throws {
        var session = ServerSyncSession(localSession: UUID(), episodeID: 1, incarnation: "opening", start: 0)
        session.state = .open
        for ordinal in 1...480 {
            session.exports.append(.init(op: "op-\(ordinal)", ordinal: Int64(ordinal), contribution: Int64(ordinal) * 60_000))
        }
        let pending = Set((241...480).map { "op-\($0)" })
        var asked = 0
        try session.noteRetiredExports { asked += 1; return pending.contains($0) }
        #expect(session.acceptedCount == 240 && asked == 241, "retirement walks the newly retired exports once")
        asked = 0
        #expect(try session.acceptedContribution { asked += 1; return pending.contains($0) } == 240 * 60_000)
        #expect(asked == 1, "a save asks about one pending export")
        session.exports[239].void = true
        #expect(try session.acceptedContribution { pending.contains($0) } == 239 * 60_000, "a refused export adds nothing")
    }
}
