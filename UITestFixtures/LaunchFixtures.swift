#if DEBUG
import Foundation
import OSLog
import Synchronization
import NotTennaPodCore

/// What a UI journey's launch arguments prepare, only for a UUID test library (`-test-library-id`).
@MainActor enum LaunchFixtures {
    /// The arguments of this launch. A launch by the system (another app hands over a document) has none: while a journey
    /// asked for it (`-test-keep-library`, until `-test-forget-library`), it opens that journey's library.
    static func arguments(_ supplied: [String]) -> [String] {
        let kept = URL.applicationSupportDirectory.appendingPathComponent("ui-journey-library")
        if supplied.contains("-test-forget-library") { try? FileManager.default.removeItem(at: kept) }
        if let index = supplied.firstIndex(of: "-test-library-id"), index + 1 < supplied.count {
            if supplied.contains("-test-keep-library") { try? Data(supplied[index + 1].utf8).write(to: kept) }
            return supplied
        }
        guard let library = try? String(contentsOf: kept, encoding: .utf8) else { return supplied }
        return supplied + ["-test-library-id", library, "-test-muted-playback"]
    }

    /// Prepares its library once the graph is running (first launch only, not after an import).
    static func start(arguments: [String], directory: URL, store: FeedLibraryStore, downloads preferences: DownloadPreferenceStore) {
        guard arguments.contains("-test-list-inbox-cleanup"), directory.lastPathComponent.hasPrefix("UITests-") else { return }
        Task {
            do {
                _ = try await ListInboxActionFixture.prepare(root: directory.appendingPathComponent("list-inbox-fixture", isDirectory: true),
                                                             store: store, preferences: preferences)
                for controller in AppDelegate.libraryControllers { await controller.reloadLibrary()?.value }
            } catch {
                Logger(subsystem: "org.nottennapod.app", category: "TestFixture")
                    .error("List-inbox fixture failed: \(String(describing: error), privacy: .public)")
            }
        }
    }

    /// Installs an Android database as the UUID test library before it opens, through the database import.
    static func seedAndroidDatabase(_ source: URL, library: URL) throws {
        guard !FileManager.default.fileExists(atPath: library.path) else { return }
        let staging = library.deletingLastPathComponent().appendingPathComponent("seed-staging-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: staging) }
        let restored = try AndroidDatabaseRestore.read(source, staging: staging)
        let done = DispatchSemaphore(value: 0)
        let failure = Mutex<(any Error)?>(nil)
        Task.detached {
            do {
                let store = try FeedLibraryStore(url: library)
                try await store.installRestoredLibrary(restored, carrying: try await store.restoreCarryOver())
                try await store.close()
            } catch { failure.withLock { $0 = error } }
            done.signal()
        }
        done.wait()
        if let error = failure.withLock({ $0 }) { throw error }
    }
}
#endif
