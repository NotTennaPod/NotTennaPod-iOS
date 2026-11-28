import Foundation
@testable import NotTennaPodCore

/// The Android database backup as the app writes it, for the tests that read one: the manual export
/// (`LibraryViewController.exportPayload`) and the automatic backup (`AppDelegate`) both collect one source under the
/// library gate from the library named by its identity, with that library's credentials from the vault, then encode it
/// (`LibraryExport.collect` + `LibraryExportSource.databaseData()`, PROTOCOL §11.5).
enum DatabaseExportPayload {
    /// `store` as the open library, with its per-feed `speeds`; `vault` holds the credentials its feeds name (a library
    /// that names none reads nothing from it).
    static func data(_ store: FeedLibraryStore, root: URL, speeds: PlaybackSpeedPreferences = .init(),
                     vault: any SynchronizationCredentialStore = MemoryCredentialVault()) async throws -> Data {
        let identity = try await store.libraryIdentity().identity
        return try await LibraryExport.collect(identity: identity, root: root, open: .init(store: store, identity: identity, speeds: speeds),
                                               vault: vault, gate: LibraryGate()).databaseData()
    }
}
