import Foundation
import Testing
@testable import NotTennaPodCore

/// What each account change keeps and resets, from the same saved state: disconnecting (selecting no account),
/// installing a new account after its login, and the gpodder.net host step that clears the account before a login.
/// Each transition's result is specified on its own; they differ on purpose (host, request, staged credential).
@Suite struct SynchronizationAccountChangeTests {
    private let now = Date(timeIntervalSince1970: 1_700_000_000)
    private let staged = UUID()
    private let first = SynchronizationAccount(backend: .gpodder, host: "https://first.example.test", username: "first", device: "phone")

    /// A connected account with a pending request, a queued change, a finished pass, mobile sync allowed and one
    /// credential already waiting for removal; a pass is executing when `executing`.
    private func fixture(executing: Bool = false,
                         _ body: (FeedLibraryStore, URL, SynchronizationState, Int) async throws -> Void) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("SyncChange-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("library.sqlite")
        let store = try FeedLibraryStore(url: file, synchronizationClock: { now })
        do {
            try await store.stageSynchronizationCredential(first.credentialID)
            try await store.installSynchronizationAccount(first, fullSync: false)
            try await store.setSynchronizationMobileAllowed(true)
            let pass = try #require(try await store.requestSynchronization(immediately: true, now: now))
            let begun = try await store.beginSynchronization(pass, now: now)
            try await store.finishSynchronization(pass, epoch: begun.epoch, successful: true, now: now)
            try await store.stageSynchronizationCredential(staged)
            _ = try await store.insert(.init(feed: .init(format: .rss, title: "Queued", episodes: []), source: "https://feed.example.test/rss",
                responseURL: URL(string: "https://feed.example.test/rss")!, validator: nil, permanentRedirectURL: nil))
            let request = try #require(try await store.requestSynchronization(now: now))
            if executing { _ = try await store.beginSynchronization(request, now: now) }
            let before = try await store.synchronizationState()
            #expect(before.lastAttemptSuccessful && before.allowMobile && before.request != nil)
            #expect(before.credentialCleanup == [staged] && before.lastHost == first.host)
            let queued = try await store.synchronizationQueue().count
            #expect(queued == 1)
            try await body(store, file, before, queued)
            try await store.close()
        } catch { try? await store.close(); throw error }
    }

    private func reopened(_ file: URL) async throws -> SynchronizationState {
        let store = try FeedLibraryStore(url: file)
        let state = try await store.synchronizationState()
        try await store.close()
        return state
    }

    /// Whether a new pass can begin, that is, whether the execution lease was cleared.
    private func leaseCleared(_ store: FeedLibraryStore) async throws -> Bool {
        let request = try #require(try await store.requestSynchronization(immediately: true, now: now))
        do { _ = try await store.beginSynchronization(request, now: now); return true } catch is CancellationError { return false }
    }

    @Test func disconnectingResetsTheAccountAndItsQueueAndKeepsHostMobileResultAndCleanup() async throws {
        try await fixture(executing: true) { store, file, before, _ in
            try await store.selectSynchronizationAccount(nil)
            let after = try await store.synchronizationState()
            #expect(after.accountID == nil && after.account == nil && after.epoch != before.epoch)
            #expect(after.lastHost == first.host, "the host stays for the next login")
            #expect(after.allowMobile && after.lastAttemptSuccessful)
            #expect(after.credentialCleanup == [staged, first.credentialID])
            #expect(after.request == nil && after.lastAttempt == nil && after.subscriptionTimestamp == 0 && after.episodeTimestamp == 0)
            #expect(try await store.synchronizationQueue().isEmpty)
            #expect(try await reopened(file) == after)
            #expect(try await leaseCleared(store))
        }
    }

    @Test func selectingTheSameAccountOrAStaleOneChangesNothing() async throws {
        try await fixture(executing: true) { store, _, before, queued in
            try await store.selectSynchronizationAccount(first.id)
            await #expect(throws: CancellationError.self) { try await store.selectSynchronizationAccount(nil, expectedAccountID: UUID()) }
            #expect(try await store.synchronizationState() == before)
            #expect(try await store.synchronizationQueue().count == queued)
            #expect(try await leaseCleared(store) == false, "the running pass keeps its lease")
        }
    }

    @Test func installingAnAccountTakesItsCredentialOutOfCleanupAndRetiresTheOldOne() async throws {
        try await fixture(executing: true) { store, file, before, _ in
            let next = SynchronizationAccount(backend: .nextcloud, host: "https://next.example.test", username: "next")
            try await store.stageSynchronizationCredential(next.credentialID)
            await #expect(throws: CancellationError.self) {
                try await store.installSynchronizationAccount(next, fullSync: true, expectedEpoch: UUID())
            }
            #expect(try await store.synchronizationState().account == first)
            try await store.installSynchronizationAccount(next, fullSync: true, expectedEpoch: before.epoch)
            let after = try await store.synchronizationState()
            #expect(after.accountID == next.id && after.account == next && after.epoch != before.epoch)
            #expect(after.lastHost == next.host && after.allowMobile && after.lastAttemptSuccessful)
            #expect(after.credentialCleanup == [staged, first.credentialID])
            #expect(after.request?.notBefore == now && after.request?.network == .connected, "only an install may request a full sync")
            #expect(after.subscriptionTimestamp == 0 && after.episodeTimestamp == 0 && after.lastAttempt == nil)
            #expect(try await store.synchronizationQueue().isEmpty)
            #expect(try await reopened(file) == after)
            #expect(try await leaseCleared(store))
        }
    }

    @Test func installingWithoutFullSyncRequestsNothing() async throws {
        try await fixture { store, _, _, _ in
            let next = SynchronizationAccount(backend: .gpodder, host: "https://next.example.test", username: "next", device: "tablet")
            try await store.stageSynchronizationCredential(next.credentialID)
            try await store.installSynchronizationAccount(next, fullSync: false)
            #expect(try await store.synchronizationState().request == nil)
        }
    }

    @Test func theHostStepClearsTheAccountAndRemembersTheNewHost() async throws {
        try await fixture(executing: true) { store, file, before, queued in
            await #expect(throws: CancellationError.self) {
                _ = try await store.resetSynchronizationForAuthentication(host: "other.example.test", expectedEpoch: UUID())
            }
            #expect(try await store.synchronizationState() == before)
            #expect(try await store.synchronizationQueue().count == queued)
            let epoch = try await store.resetSynchronizationForAuthentication(host: "other.example.test", expectedEpoch: before.epoch)
            let after = try await store.synchronizationState()
            #expect(after.epoch == epoch && epoch != before.epoch)
            #expect(after.accountID == nil && after.account == nil && after.lastHost == "other.example.test")
            #expect(after.allowMobile && after.lastAttemptSuccessful)
            #expect(after.credentialCleanup == [staged, first.credentialID])
            #expect(after.request == nil && after.lastAttempt == nil && after.subscriptionTimestamp == 0)
            #expect(try await store.synchronizationQueue().isEmpty)
            #expect(try await reopened(file) == after)
            #expect(try await leaseCleared(store))
        }
    }
}
