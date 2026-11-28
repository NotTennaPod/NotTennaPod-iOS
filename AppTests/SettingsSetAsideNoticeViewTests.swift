import UIKit
import Testing
@testable import NotTennaPod
@testable import NotTennaPodCore

/// The app's presentation of a settings file a Keep set aside: the main screen takes the durable notice with the words
/// the start uses for a damaged settings file, it is acknowledged once on screen, and no later screen or process shows
/// it again. The app's notice state is swapped for the test's and put back afterwards.
@MainActor @Suite(.serialized) struct SettingsSetAsideNoticeViewTests {
    @Test func theNoticeIsTakenOnceWithTheStartsWordsAndThenGone() throws {
        let app = try #require(UIApplication.shared.delegate as? AppDelegate)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("SettingsSetAsideNotice-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let saved = app.pendingNotices
        defer { app.pendingNotices = saved }
        try PendingNotices(root: root).add(PendingNotice(id: UUID(), kind: .settingsSetAside))
        // A relaunch: the app's notices are a new reader of the same file.
        app.pendingNotices = PendingNotices(root: root)
        let taken = app.takeRecoveryNotices()
        #expect(taken.map { $0.message } == [CocoaError(.coderReadCorrupt).localizedDescription])
        #expect(app.takeRecoveryNotices().isEmpty, "a second screen of this process does not take it again")
        try #require(taken.first).shown()
        #expect(try PendingNotices(root: root).all().isEmpty, "presented once, gone for every later process")
        app.pendingNotices = PendingNotices(root: root)
        #expect(app.takeRecoveryNotices().isEmpty)
    }

    /// A damaged settings file the app opens at a start that no screen follows (a background launch iOS then ends):
    /// the next process shows the notice once, with the same words, and never again. A notice that cannot be recorded
    /// leaves the damaged bytes in place and stops the start, so the next start sets them aside and records it.
    @Test func aSettingsFileSetAsideAtABackgroundStartIsSaidAfterARelaunchOnce() throws {
        let app = try #require(UIApplication.shared.delegate as? AppDelegate)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("SettingsSetAsideStart-\(UUID())", isDirectory: true)
        let noticesRoot = root.appendingPathComponent("notices", isDirectory: true)
        try FileManager.default.createDirectory(at: noticesRoot, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: noticesRoot.path)
            try? FileManager.default.removeItem(at: root)
        }
        let saved = app.pendingNotices
        defer { app.pendingNotices = saved }
        let file = root.appendingPathComponent("sleep-timer.json"), damaged = Data("{broken".utf8)
        try damaged.write(to: file)
        // The notice cannot be saved (its folder is read-only): the damaged bytes stay where they were and the start stops.
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: noticesRoot.path)
        #expect(throws: (any Error).self) {
            _ = try AppDelegate.openSettingsFile(file, notices: PendingNotices(root: noticesRoot)) { try SleepTimerPreferenceStore(file: $0) }
        }
        #expect(try Data(contentsOf: file) == damaged)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted() == ["notices", "sleep-timer.json"])
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: noticesRoot.path)
        // The next start: set aside, the defaults, the notice recorded; no screen appears and the process ends.
        let store = try AppDelegate.openSettingsFile(file, notices: PendingNotices(root: noticesRoot)) { try SleepTimerPreferenceStore(file: $0) }
        #expect(store.value == SleepTimerPreferences())
        // A relaunch: its first screen takes the notice once, with the start's words for a damaged settings file.
        app.pendingNotices = PendingNotices(root: noticesRoot)
        let taken = app.takeRecoveryNotices()
        #expect(taken.map { $0.message } == [CocoaError(.coderReadCorrupt).localizedDescription])
        try #require(taken.first).shown()
        app.pendingNotices = PendingNotices(root: noticesRoot)
        #expect(app.takeRecoveryNotices().isEmpty, "shown once, never again")
    }

    /// A start the system ended after the notice was written and before the damaged file was renamed aside, for a root
    /// settings file and a converted library's file: the next start's open sets the file aside under the notice already
    /// recorded, so the relaunch's first screen says it once.
    @Test(arguments: ["sleep-timer.json", "Libraries/converted/account-policies.json"])
    func aStartEndedBeforeTheRenameIsSaidOnce(_ name: String) throws {
        let app = try #require(UIApplication.shared.delegate as? AppDelegate)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("SettingsSetAsideEnded-\(UUID())", isDirectory: true)
        let file = root.appendingPathComponent(name), damaged = Data("{broken".utf8)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let saved = app.pendingNotices
        defer { app.pendingNotices = saved }
        try damaged.write(to: file)
        // The ended start: its notice recorded, the file still where it was.
        try PendingNotices(root: root).addSettingsSetAside(of: file)
        let notices = PendingNotices(root: root)
        if name.hasSuffix("account-policies.json") {
            let store = try AppDelegate.openSettingsFile(file, notices: notices) { try FileAccountPolicy(file: $0) }
            #expect(store.enqueueLocation == AccountPolicyValuesFile(ServerAccountPolicyValues()).enqueueLocation)
        } else {
            let store = try AppDelegate.openSettingsFile(file, notices: notices) { try SleepTimerPreferenceStore(file: $0) }
            #expect(store.value == SleepTimerPreferences())
        }
        let aside = try FileManager.default.contentsOfDirectory(atPath: file.deletingLastPathComponent().path)
            .filter { $0.hasPrefix(file.lastPathComponent + ".unreadable-") }
        #expect(aside.count == 1)
        app.pendingNotices = PendingNotices(root: root)
        let taken = app.takeRecoveryNotices()
        #expect(taken.map { $0.message } == [CocoaError(.coderReadCorrupt).localizedDescription])
        try #require(taken.first).shown()
        app.pendingNotices = PendingNotices(root: root)
        #expect(app.takeRecoveryNotices().isEmpty, "shown once, never again")
    }
}
