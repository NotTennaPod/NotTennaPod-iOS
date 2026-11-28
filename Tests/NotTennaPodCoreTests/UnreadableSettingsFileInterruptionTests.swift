import Foundation
import Testing
@testable import NotTennaPodCore

/// A damaged settings file whose start the system ends at any moment of its recovery (before the notice is written,
/// after it, after the rename aside): the next start leaves the file set aside once, starts the group from the
/// defaults and says it once, for a root settings file and a converted library's file. A start ended the same way
/// again and again still says it once, and a later damage of the same file is said again.
@MainActor @Suite(.serialized) struct UnreadableSettingsFileInterruptionTests {
    enum File: String, CaseIterable, Sendable { case root, converted }
    enum Moment: String, CaseIterable, Sendable { case beforeTheNoticeWrite, afterTheNoticeWrite, afterTheRename }

    private static let damaged = Data("{damaged".utf8)

    /// A process the system ends at a moment: its start runs on a thread of its own and stops there for good, so
    /// nothing after that moment runs while the next process (the test) reads what the disk holds. It is let go only
    /// after the test has looked, ending with an error, and the test waits for it before removing the files.
    private final class EndedStart: @unchecked Sendable {
        private let reached = DispatchSemaphore(value: 0), resume = DispatchSemaphore(value: 0), done = DispatchSemaphore(value: 0)
        struct Ended: Error {}

        init(_ start: @escaping @Sendable (EndedStart) throws -> Void) {
            Thread { [self] in
                _ = try? start(self)
                done.signal()
            }.start()
        }

        /// Called by the start at the moment the system ends it.
        func end() throws -> Never {
            reached.signal()
            resume.wait()
            throw Ended()
        }

        /// Whether the start reached its end.
        func stopped() -> Bool { reached.wait(timeout: .now() + 60) == .success }

        func letGo() { resume.signal(); _ = done.wait(timeout: .now() + 60) }
    }

    /// The device's root (whose `pending-notices.json` the app reads) and the damaged file.
    private func damagedFile(_ file: File) async throws -> (root: URL, file: URL, cleanup: () -> Void) {
        let fixture = LibraryKeepTests()
        let device = try await fixture.device()
        let path: URL
        switch file {
        case .root:
            path = device.root.appendingPathComponent(DownloadPreferenceStore.fileName)
        case .converted:
            let interrupted = device.keep { if $0 == .publishCheckpoint { throw LibraryKeepInterruption() } }
            _ = interrupted.run(try interrupted.request(source: LibraryKeepTests.source))
            let keep = device.keep()
            let converted = try #require(try keep.unfinished().flatMap { try keep.convertedLibrary($0) })
            path = try #require(converted.accountPoliciesFile)
        }
        try Self.damaged.write(to: path)
        return (device.root, path, { fixture.remove(device) })
    }

    nonisolated private static func record(_ root: URL, _ file: URL) throws {
        try PendingNotices(root: root).addSettingsSetAside(of: file)
    }

    /// A start that the system ends at `moment`, through the app's rule with the app's notice.
    nonisolated private static func endedStart(_ file: File, root: URL, path: URL, at moment: Moment) -> EndedStart {
        EndedStart { ended in
            var attempts = 0
            func attempt(_ url: URL) throws -> Bool? {
                attempts += 1
                if attempts > 1, moment == .afterTheRename { try ended.end() }
                switch file {
                case .root: return try DownloadPreferenceStore.value(in: url).map { _ in true }
                case .converted: return try FileAccountPolicy.value(in: url).map { _ in true }
                }
            }
            _ = try UnreadableSettingsFile.read(path, now: Date(timeIntervalSince1970: 1_000), attempt) { _ in
                if moment == .beforeTheNoticeWrite { try ended.end() }
                try record(root, path)
                if moment == .afterTheNoticeWrite { try ended.end() }
            }
        }
    }

    /// A start that completes, as the app opens the file (`AppDelegate.openSettingsFile`).
    private func start(_ file: File, root: URL, path: URL, now: Date = Date(timeIntervalSince1970: 2_000)) throws {
        switch file {
        case .root:
            let store = try UnreadableSettingsFile.open(path, now: now, { try DownloadPreferenceStore(file: $0) }) { _ in
                try Self.record(root, path)
            }
            #expect(store.value == DownloadPreferences())
        case .converted:
            let store = try UnreadableSettingsFile.open(path, now: now, { try FileAccountPolicy(file: $0) }) { _ in
                try Self.record(root, path)
            }
            let defaults = AccountPolicyValuesFile(ServerAccountPolicyValues())
            #expect(store.newEpisodesAction == defaults.newEpisodesAction && store.enqueueLocation == defaults.enqueueLocation
                    && store.keepSorted == defaults.keepSorted)
        }
    }

    /// The first screen: takes every notice and presents it, as `AppDelegate.takeRecoveryNotices` does.
    private func present(_ root: URL) throws -> Int {
        let notices = PendingNotices(root: root), taken = try notices.all().filter { $0.kind == .settingsSetAside }
        for notice in taken { try notices.acknowledge(notice.id); try notices.resolved(notice.id) }
        return taken.count
    }

    /// The damaged bytes' copies beside the file, and whether the file itself is gone.
    private func aside(_ path: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: path.deletingLastPathComponent().path)
            .filter { $0.hasPrefix(path.lastPathComponent + ".unreadable-") }
            .filter { try Data(contentsOf: path.deletingLastPathComponent().appendingPathComponent($0)) == Self.damaged }
    }

    @Test(arguments: File.allCases, Moment.allCases)
    func aStartEndedAtAnyMomentIsSaidOnceAfterTheRelaunch(_ file: File, _ moment: Moment) async throws {
        let (root, path, cleanup) = try await damagedFile(file)
        defer { cleanup() }
        let ended = Self.endedStart(file, root: root, path: path, at: moment)
        defer { ended.letGo() }
        try #require(ended.stopped())
        // The relaunch: the file is set aside once, its group starts from the defaults, the notice is said once.
        try start(file, root: root, path: path)
        #expect(try aside(path).count == 1, "the damaged bytes, kept aside once")
        #expect(!FileManager.default.fileExists(atPath: path.path))
        #expect(try present(root) == 1, "said once after the start the system ended \(moment)")
        try start(file, root: root, path: path)
        #expect(try present(root) == 0, "never again")
    }

    @Test(arguments: File.allCases)
    func startsEndedAgainAndAgainSayItOnceAndALaterDamageAgain(_ file: File) async throws {
        let (root, path, cleanup) = try await damagedFile(file)
        defer { cleanup() }
        var ended: [EndedStart] = []
        defer { ended.forEach { $0.letGo() } }
        for _ in 0..<3 {
            ended.append(Self.endedStart(file, root: root, path: path, at: .afterTheNoticeWrite))
            try #require(ended.last?.stopped() == true)
        }
        try start(file, root: root, path: path)
        #expect(try aside(path).count == 1)
        #expect(try present(root) == 1, "three ended starts and one that completed: one occurrence")
        // The same file damaged again later: a new occurrence, said once.
        try Self.damaged.write(to: path)
        try start(file, root: root, path: path, now: Date(timeIntervalSince1970: 3_000))
        #expect(try aside(path).count == 2, "both damaged copies kept")
        #expect(try present(root) == 1)
    }
}
