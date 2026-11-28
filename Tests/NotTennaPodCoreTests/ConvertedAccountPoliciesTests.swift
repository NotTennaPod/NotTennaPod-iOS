import Foundation
import Testing
@testable import NotTennaPodCore

/// A converted library's `account-policies.json` (a committed Keep not yet published, PROTOCOL §15.4) follows the app's
/// one rule for a settings file: content that cannot be read now is never shown as defaults or written over (the start
/// waits), and damaged content is set aside, reported once, and the defaults are used; publication reads it the same way.
@MainActor @Suite(.serialized) struct ConvertedAccountPoliciesTests {
    /// A device whose Keep committed and stopped before publication, and the converted library's policies file.
    private func converted(_ fixture: LibraryKeepTests) async throws -> (LibraryKeepTests.Device, URL) {
        let device = try await fixture.device()
        let interrupted = device.keep { if $0 == .publishCheckpoint { throw LibraryKeepInterruption() } }
        #expect(interrupted.run(try interrupted.request(source: LibraryKeepTests.source)) == .interrupted(committed: true))
        let keep = device.keep()
        let location = try #require(try keep.unfinished().flatMap { try keep.convertedLibrary($0) })
        return (device, try #require(location.accountPoliciesFile))
    }

    /// The app's open (`UnreadableSettingsFile` over the facade's own read), counting what it set aside.
    private func open(_ file: URL, reports: inout Int) throws -> FileAccountPolicy {
        try UnreadableSettingsFile.open(file, { try FileAccountPolicy(file: $0) }) { _ in reports += 1 }
    }

    private func setAside(_ file: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: file.deletingLastPathComponent().path)) ?? [])
            .filter { $0.hasPrefix(file.lastPathComponent + ".unreadable-") }
    }

    @Test func damagedPoliciesAreSetAsideReportedAndNeverHoldPublicationBack() async throws {
        let fixture = LibraryKeepTests()
        let (device, file) = try await converted(fixture)
        defer { fixture.remove(device) }
        let damaged = Data("{broken".utf8)
        try damaged.write(to: file)
        // A device backup restored under another application root has the same damaged file.
        let restored = try fixture.copy(device)
        defer { fixture.remove(restored) }
        for target in [device, restored] {
            let policies = target.root.appendingPathComponent(file.path.dropFirst(device.root.path.count + 1).description)
            var reports = 0
            let opened = try open(policies, reports: &reports)
            #expect(reports == 1 && opened.enqueueLocation == .back && !opened.keepSorted, "damaged: defaults, said once")
            #expect(setAside(policies).count == 1, "the damaged bytes are kept aside")
            // Reopening without an edit says nothing more and keeps the defaults.
            _ = try open(policies, reports: &reports)
            #expect(reports == 1)
            let keep = target.keep()
            let pending = try #require(try keep.unfinished())
            #expect(keep.run(pending) == .finished, "publication is not held back")
            #expect(try keep.unfinished() == nil)
        }
    }

    @Test func publicationReadsDamagedPoliciesAsTheAppDoes() async throws {
        let fixture = LibraryKeepTests()
        let (device, file) = try await converted(fixture)
        defer { fixture.remove(device) }
        try Data("{broken".utf8).write(to: file)
        // No graph opened the file meanwhile: publication itself sets it aside and publishes the defaults.
        let keep = device.keep()
        let pending = try #require(try keep.unfinished())
        #expect(keep.run(pending) == .finished)
        let queue = try JSONDecoder().decode(QueueInteractionPreferences.self,
                                             from: Data(contentsOf: device.root.appendingPathComponent("queue-interaction.json")))
        #expect(!queue.keepSorted)
    }

    @Test func policiesThatCannotBeReadNowAreNeverDefaultedOrWrittenOver() async throws {
        let fixture = LibraryKeepTests()
        let (device, file) = try await converted(fixture)
        defer { fixture.remove(device) }
        let original = try Data(contentsOf: file)
        #expect(try JSONDecoder().decode(AccountPolicyValuesFile.self, from: original).enqueueLocation == .front)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
        var reports = 0
        var denied: (any Error)?
        do { _ = try open(file, reports: &reports) } catch { denied = error }
        #expect(denied.map(SavedState.isUnavailable) == true, "the start waits: \(String(describing: denied))")
        #expect(reports == 0 && setAside(file).isEmpty)
        // Publication waits too: nothing is published with defaults.
        let keep = device.keep()
        #expect(keep.run(try #require(try keep.unfinished())) != .finished)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        #expect(try Data(contentsOf: file) == original, "nothing was written over")
        // Readable again: the person's values; an edit to one policy keeps the others.
        let opened = try open(file, reports: &reports)
        #expect(opened.enqueueLocation == .front && opened.keepSorted && reports == 0)
        try opened.setNewEpisodesAction(.queue)
        let reopened = try open(file, reports: &reports)
        #expect(reopened.enqueueLocation == .front && reopened.keepSorted && reopened.newEpisodesAction == .queue)
        #expect(keep.run(try #require(try keep.unfinished())) == .finished)
        let download = try JSONDecoder().decode(DownloadPreferences.self,
                                                from: Data(contentsOf: device.root.appendingPathComponent("download-preferences.json")))
        #expect(download.enqueueLocation == .front && download.newEpisodesAction == .queue)
    }
}
