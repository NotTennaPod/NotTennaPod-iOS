import Foundation
import Testing
@testable import NotTennaPodCore

/// A library's kind: a store is a server library exactly when its database holds the `ntp_library` row, and it
/// becomes one only through provisioning, on a library no store has open, before any podcast is added. Provisioning
/// again changes nothing; provisioning a library that already has podcasts is refused and changes nothing. The exchange
/// engine is built only on a server library's store: every engine path relies on that one check.
@Suite(.serialized) struct LibraryKindTests {
    typealias Snapshot = CanonicalPreservationTests.Snapshot

    static func provision(_ id: String) -> ServerLibraryProvision {
        let uuid = { ContractIdentity.randomUUID() }
        return ServerLibraryProvision(libraryID: id, serverURL: "http://127.0.0.1:1", serverID: "test", accountID: uuid(), namespace: uuid(),
                                      username: "alice", installID: uuid(), deviceMarker: uuid())
    }

    /// A server library's location under a folder of its own, and its library ID.
    static func location() throws -> (LibraryLocation, String) {
        let id = ContractIdentity.randomUUID()
        return (LibraryLocation(root: try EpisodeListKeysTests.directory(), reference: .server(id)), id)
    }

    @Test func aStandaloneLibraryIsNotAServerLibraryWritableOrReadOnly() async throws {
        let directory = try EpisodeListKeysTests.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("library.sqlite")
        let store = try FeedLibraryStore(url: url)
        _ = try await store.insert(ServerLibraryFixture.fetched(count: 2), options: .init(now: EpisodeListKeysTests.now))
        #expect(await store.isServerLibrary == false)
        try await store.close()
        let reader = try FeedLibraryStore(readingOnly: url)
        #expect(await reader.isServerLibrary == false)
        try await reader.close()
        let reopened = try FeedLibraryStore(url: url)
        #expect(await reopened.isServerLibrary == false)
        try await reopened.close()
    }

    @Test func aProvisionedLibraryIsAServerLibraryWhenOpenedWritableOrReadOnly() async throws {
        let (location, id) = try Self.location()
        defer { try? FileManager.default.removeItem(at: location.root) }
        let provision = Self.provision(id)
        try await StoreServerLibraryProvisioning().provision(location, provision)
        let store = try FeedLibraryStore(url: location.database)
        #expect(await store.isServerLibrary == true)
        #expect(try await store.libraryIdentity().identity == provision.libraryID, "its identity is its library ID")
        try await store.close()
        let reader = try FeedLibraryStore(readingOnly: location.database)
        #expect(await reader.isServerLibrary == true)
        try await reader.close()
    }

    @Test func provisioningAgainChangesNothing() async throws {
        let (location, id) = try Self.location()
        defer { try? FileManager.default.removeItem(at: location.root) }
        let provision = Self.provision(id)
        try await StoreServerLibraryProvisioning().provision(location, provision)
        let before = try Snapshot.take(location.database)
        try await StoreServerLibraryProvisioning().provision(location, provision)
        try await StoreServerLibraryProvisioning().provision(location, Self.provision(id))
        let after = try Snapshot.take(location.database)
        #expect(after == before, "changed: \(Set(before.tables.keys).union(after.tables.keys).filter { before.tables[$0] != after.tables[$0] }.sorted())")
    }

    @Test func provisioningALibraryWithPodcastsIsRefusedAndChangesNothing() async throws {
        let (location, id) = try Self.location()
        defer { try? FileManager.default.removeItem(at: location.root) }
        try location.prepare()
        let store = try FeedLibraryStore(url: location.database)
        _ = try await store.insert(ServerLibraryFixture.fetched(count: 2), options: .init(now: EpisodeListKeysTests.now))
        try await store.close()
        let before = try Snapshot.take(location.database)
        await #expect(throws: ServerRecordingError.alreadyAServerLibrary) {
            try await StoreServerLibraryProvisioning().provision(location, Self.provision(id))
        }
        let after = try Snapshot.take(location.database)
        #expect(after == before, "changed: \(Set(before.tables.keys).union(after.tables.keys).filter { before.tables[$0] != after.tables[$0] }.sorted())")
        let reopened = try FeedLibraryStore(url: location.database)
        #expect(await reopened.isServerLibrary == false)
        try await reopened.close()
    }

    /// The engine on a standalone store is refused (`notAServerLibrary`) by its primary initializer, before it makes or
    /// opens anything: the library stays byte-equal and no sync database appears. The paths are a real library, sync
    /// database and staging folder: once the same library is provisioned, an engine is built on exactly these paths, so
    /// only the store's kind refused the first.
    @Test func anEngineIsRefusedOnAStandaloneStoreAndBuiltOnceTheLibraryIsAServerLibrary() async throws {
        let directory = try EpisodeListKeysTests.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("library.sqlite")
        let sync = directory.appendingPathComponent("sync.sqlite"), staging = directory.appendingPathComponent("staging")
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        let vault = StandaloneSeamTests.CountingVault()
        func engine(_ store: FeedLibraryStore) throws -> ServerSyncEngine {
            try ServerSyncEngine(store: store, database: url, syncDatabase: sync, staging: staging, transport: SQLiteWriteBudgetTests.NoServer(), vault: vault)
        }
        let standalone = try FeedLibraryStore(url: url)
        #expect(await standalone.isServerLibrary == false)
        let before = try Snapshot.take(url)
        #expect(throws: ServerRecordingError.notAServerLibrary) { _ = try engine(standalone) }
        #expect(try Snapshot.take(url) == before, "the library is unchanged")
        #expect(!FileManager.default.fileExists(atPath: sync.path), "no sync database")
        try await standalone.close()

        try FeedLibraryStore.initializeServerLibrary(at: url, ServerLibraryIdentity(libraryID: ContractIdentity.randomUUID(), serverURL: "http://127.0.0.1:1",
            serverID: nil, accountID: ContractIdentity.randomUUID(), namespace: ContractIdentity.randomUUID(), username: "alice",
            installID: ContractIdentity.randomUUID(), deviceMarker: nil))
        let server = try FeedLibraryStore(url: url)
        #expect(await server.isServerLibrary == true)
        let built = try engine(server)
        await built.close()
        try await server.close()
        #expect(vault.count == 0)
    }
}
