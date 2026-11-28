import Foundation
import Testing
@testable import NotTennaPodCore

/// A damaged settings file a Keep sets aside is said to the person, however the process that ran the Keep ended: the
/// notice is recorded durably (`PendingNotices`) by the Keep itself, survives relaunches until it is presented, and
/// goes once it was.
@MainActor @Suite(.serialized) struct KeepSetAsideNoticeTests {
    @Test func theNoticeOutlivesABackgroundStartAndGoesOncePresented() async throws {
        let fixture = LibraryKeepTests()
        let device = try await fixture.device()
        defer { fixture.remove(device) }
        try Data("{broken".utf8).write(to: device.root.appendingPathComponent(ShownotesScrollStore.fileName))
        let keep = LibraryKeep(.init(root: device.root, secrets: device.secrets, clock: { LibraryKeepTests.now },
                                     notices: PendingNotices(root: device.root)))
        try keep.request(source: LibraryKeepTests.source)
        // A background launch: the graph start finishes the Keep before anything opens, and no screen appears; the
        // process ends.
        let started = try #require(try LibraryGraphStart.finishKeep(keep, gate: LibraryGate()))
        #expect(started.outcome == .finished)
        // Every later process finds the notice until a screen has shown it.
        for _ in 0..<2 {
            #expect(try PendingNotices(root: device.root).all().map(\.kind) == [.settingsSetAside])
        }
        let relaunched = PendingNotices(root: device.root)
        let notice = try #require(try relaunched.all().first)
        // Shown: acknowledged, and nothing records this occurrence again.
        try relaunched.acknowledge(notice.id)
        try relaunched.resolved(notice.id)
        #expect(try PendingNotices(root: device.root).all().isEmpty)
        #expect(LibraryLocation.isAbsent(PendingNotices(root: device.root).file))
    }
}
