import Foundation
@testable import NotTennaPodCore

/// The 50,000-episode library of the large-library view tests (`LargeAndroidLibrary`: written as an Android backup,
/// restored and installed), built once per test run and closed completely; each test opens its own copy of it, never
/// the seed itself or a shared store.
@MainActor enum LargeLibrarySeed {
    struct Seed { let directory: URL; let summary: LargeAndroidLibrary.Summary }
    private static var building: Task<Seed, any Error>?

    /// The closed seed, built at the first call of the run.
    static func seed() async throws -> Seed {
        if let building { return try await building.value }
        let task = Task { @MainActor in try await build() }
        building = task
        do { return try await task.value } catch { building = nil; throw error }
    }

    private static func build() async throws -> Seed {
        let temporary = FileManager.default.temporaryDirectory
        // Seeds of earlier runs in this container are not reused (the library's writer may have changed since).
        for name in (try? FileManager.default.contentsOfDirectory(atPath: temporary.path)) ?? [] where name.hasPrefix("LargeLibrarySeed-") {
            try? FileManager.default.removeItem(at: temporary.appendingPathComponent(name))
        }
        let directory = temporary.appendingPathComponent("LargeLibrarySeed-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let backup = directory.appendingPathComponent("Antennapod.db")
        let summary = try LargeAndroidLibrary.write(to: backup)
        let restored = try AndroidDatabaseRestore.read(backup, staging: directory.appendingPathComponent("staging"))
        let store = try FeedLibraryStore(url: directory.appendingPathComponent("library.sqlite"))
        do {
            try await store.installRestoredLibrary(restored, carrying: try await store.restoreCarryOver())
            await store.closeReaders(); try await store.close()
        } catch { await store.closeReaders(); try? await store.close(); throw error }
        return Seed(directory: directory, summary: summary)
    }

    /// A copy of the installed library in `directory` (the database and its side files), opened as a store.
    static func open(in directory: URL) async throws -> (FeedLibraryStore, LargeAndroidLibrary.Summary) {
        let seed = try await seed()
        for name in try FileManager.default.contentsOfDirectory(atPath: seed.directory.path) where name.hasPrefix("library.sqlite") {
            try FileManager.default.copyItem(at: seed.directory.appendingPathComponent(name), to: directory.appendingPathComponent(name))
        }
        return (try FeedLibraryStore(url: directory.appendingPathComponent("library.sqlite")), seed.summary)
    }
}
