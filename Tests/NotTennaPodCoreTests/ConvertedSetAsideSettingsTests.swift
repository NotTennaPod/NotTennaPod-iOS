import Foundation
import Testing
@testable import NotTennaPodCore

/// A damaged settings file of a converted library (a committed Keep not yet published) is set aside, not deleted:
/// its exact bytes survive the Keep's publication and the cleanup that removes the converted library's folder,
/// whether it was set aside when the app opened it or by publication itself, through an interrupted cleanup and its
/// retry, and in a device backup restored under another root.
@MainActor @Suite(.serialized) struct ConvertedSetAsideSettingsTests {
    enum File: String, CaseIterable, Sendable { case accountPolicies, playbackLibrary }
    enum Moment: String, CaseIterable, Sendable { case appOpen, publication }

    /// Every file under `root` whose bytes are exactly `bytes`.
    private func copies(of bytes: Data, under root: URL) -> [String] {
        let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey])
        var found: [String] = []
        while let url = walker?.nextObject() as? URL {
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
                  (try? Data(contentsOf: url)) == bytes else { continue }
            found.append(String(url.standardizedFileURL.path.dropFirst(root.standardizedFileURL.path.count)))
        }
        return found
    }

    @Test(arguments: File.allCases, Moment.allCases)
    func theDamagedBytesSurvivePublicationAndCleanup(_ file: File, _ moment: Moment) async throws {
        let fixture = LibraryKeepTests()
        let device = try await fixture.device()
        defer { fixture.remove(device) }
        let interrupted = device.keep { if $0 == .publishCheckpoint { throw LibraryKeepInterruption() } }
        _ = interrupted.run(try interrupted.request(source: LibraryKeepTests.source))
        let keep = device.keep()
        let converted = try #require(try keep.unfinished().flatMap { try keep.convertedLibrary($0) })
        let damagedFile = try #require(file == .accountPolicies ? converted.accountPoliciesFile : converted.playbackLibraryFile)
        let relative = String(damagedFile.standardizedFileURL.path.dropFirst(device.root.standardizedFileURL.path.count))
        let damaged = Data("{damaged \(file.rawValue) \(moment.rawValue)".utf8)
        try damaged.write(to: damagedFile)
        let restored = try fixture.copy(device)
        defer { fixture.remove(restored) }
        for target in [device, restored] {
            let path = URL(fileURLWithPath: target.root.standardizedFileURL.path + relative)
            if moment == .appOpen {
                // The app opens the converted library's file and sets the damaged bytes aside.
                switch file {
                case .accountPolicies: _ = try UnreadableSettingsFile.open(path, { try FileAccountPolicy(file: $0) }) { _ in }
                case .playbackLibrary: _ = try UnreadableSettingsFile.open(path, { try PlaybackLibraryFile(url: $0) }) { _ in }
                }
                #expect(copies(of: damaged, under: target.root).count == 1, "set aside at the open")
            }
            // Publication, then a cleanup interrupted before it removes the converted library's folder, then its retry.
            let stopped = target.keep { if $0 == .cleanupFolder { throw LibraryKeepInterruption() } }
            _ = stopped.run(try #require(try stopped.unfinished()))
            let retry = target.keep()
            if let pending = try retry.unfinished() { #expect(retry.run(pending) == .finished) }
            #expect(try retry.unfinished() == nil)
            #expect(LibraryLocation.isAbsent(LibraryLocation(root: target.root, reference: .server(LibraryKeepTests.source)).folder))
            let kept = copies(of: damaged, under: target.root)
            #expect(kept.count == 1, "the damaged bytes, once, after cleanup: \(kept)")
        }
    }
}
