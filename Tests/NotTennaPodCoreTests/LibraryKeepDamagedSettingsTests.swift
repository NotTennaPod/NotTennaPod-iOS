import Foundation
import Testing
@testable import NotTennaPodCore

/// "Keep using this library" while the old library's `shownotes-scroll.json` is damaged. The app's rule for a damaged
/// settings file is to set it aside and start that group from its defaults (`UnreadableSettingsFile`), but while a
/// server library is open the root `shownotes-scroll.json` is never opened (the server library keeps its position in
/// its own `playback-library.json`), so nothing sets it aside. The Keep must still finish: the old library's reading
/// position is the only value that file holds.
@MainActor @Suite(.serialized) struct LibraryKeepDamagedSettingsTests {
    @Test func aDamagedOldShownotesPositionNeverHoldsTheKeepBack() async throws {
        let fixture = LibraryKeepTests()
        let device = try await fixture.device()
        defer { fixture.remove(device) }
        try Data("{broken".utf8).write(to: device.root.appendingPathComponent("shownotes-scroll.json"))
        let keep = LibraryKeep(.init(root: device.root, secrets: device.secrets, clock: { LibraryKeepTests.now },
                                     notices: PendingNotices(root: device.root)))
        let manifest = try keep.request(source: LibraryKeepTests.source)
        let first = keep.run(manifest)
        // Every later graph start tries again; the file is still damaged, as nothing opened it meanwhile.
        let retried = try keep.unfinished().map { keep.run($0) }
        #expect(first == .finished || retried == .finished, "first: \(first), retried: \(String(describing: retried))")
        #expect(device.registry.active == .standalone && device.registry.library(LibraryKeepTests.source) == nil)
        // The damaged bytes are kept aside, as the app keeps a damaged settings file it opens, and it is said once: a
        // notice kept until a person has seen it, whatever process reads it next.
        let aside = try FileManager.default.contentsOfDirectory(atPath: device.root.path).filter { $0.hasPrefix("shownotes-scroll.json.unreadable-") }
        #expect(aside.count == 1)
        #expect(try PendingNotices(root: device.root).all().map(\.kind) == [.settingsSetAside])
    }
}
