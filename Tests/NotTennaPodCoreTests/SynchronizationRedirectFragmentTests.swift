import Foundation
import Synchronization
import Testing
@testable import NotTennaPodCore

/// A podcast the person just removed is not subscribed again through an alias that permanently redirects to it, when
/// the redirect's target carries a fragment: Android's `RedirectChecker` reports the redirect's target as OkHttp
/// resolves it (`HttpUrl.resolve` keeps the `Location`'s fragment) and `SyncService` refuses an alias whose target is
/// exactly a queued removal. Only the request on the wire leaves the fragment out.
@Suite struct SynchronizationRedirectFragmentTests {
    private let alias = "https://alias.example.test/feed"

    /// Plain, an escaped space, an escaped slash, a literal percent and non-ASCII bytes: the encoded spelling is
    /// compared exactly, so it must come through unchanged.
    @Test(arguments: ["kept-fragment", "kept%20fragment", "a%2Fb", "100%25", "caf%C3%A9"])
    func aPendingRemovalStillRefusesAnAliasRedirectingToItsExactAddress(_ fragment: String) async throws {
        let target = "https://target.example.test/feed#" + fragment
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("SyncRedirectFragment-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try FeedLibraryStore(url: root.appendingPathComponent("library.sqlite"))
        do {
            try await store.selectSynchronizationAccount(UUID())
            let epoch = try await store.synchronizationState().epoch
            // The person subscribed to the target (synchronized), then removed it: the removal waits in the outbox.
            let feed = try await store.insert(.init(feed: .init(format: .rss, title: "Target", episodes: []), source: target,
                responseURL: URL(string: target)!, validator: nil, permanentRedirectURL: nil))
            let ids = try await store.synchronizationQueue().map(\.id)
            try await store.acknowledgeSynchronization(epoch: epoch, phase: .subscriptions, ids: ids, timestamp: 10)
            let deletion = await FeedDeletionCoordinator(store: store, retirePlayback: { _ in }, retireDownloads: { _ in })
            _ = try await store.requestFeedDeletion(feedID: feed.id)
            try await deletion.resume().value
            #expect(try await store.synchronizationQueue().map(\.value) == [.removed(target)])
            // The server adds the alias, which permanently redirects to the removed address, fragment included.
            let head = FragmentHead(location: target)
            let checker = SynchronizationRedirectChecker(transport: head)
            #expect(try await checker.destination(for: alias) == target, "the redirect's target with its fragment")
            #expect(await head.requests.allSatisfy { $0.url?.fragment == nil }, "the wire request carries no fragment")
            let service = SynchronizationSubscriptions(store: store, deletion: deletion, redirects: checker)
            try await service.run(provider: AliasProvider(added: [alias]), epoch: epoch)
            #expect(try await store.feeds().isEmpty, "the alias of a podcast just removed is not subscribed")
            try await store.close()
        } catch { try? await store.close(); throw error }
    }
}

private actor FragmentHead: FeedHTTPTransport {
    let location: String
    var requests: [URLRequest] = []
    init(location: String) { self.location = location }
    func send(_ request: URLRequest) async throws -> FeedHTTPResponse {
        requests.append(request)
        guard request.url?.host == "alias.example.test" else { return .init(url: request.url!, status: 200) }
        return .init(url: request.url!, status: 301, headers: ["Location": location])
    }
}

private final class AliasProvider: SynchronizationProvider, Sendable {
    let added: [String]
    init(added: [String]) { self.added = added }
    func login() async throws {}
    func logout() async throws {}
    func subscriptionChanges(since: Int64) async throws -> SynchronizationSubscriptionChanges {
        .init(added: added, removed: [], timestamp: 20)
    }
    func uploadSubscriptions(added: [String], removed: [String]) async throws -> SynchronizationUploadResult { .init(timestamp: 21) }
    func episodeChanges(since: Int64) async throws -> SynchronizationEpisodeChanges { throw SynchronizationError.unsupportedOperation }
    func uploadEpisodeActions(_ actions: [SynchronizationEpisodeAction]) async throws -> SynchronizationUploadResult? {
        throw SynchronizationError.unsupportedOperation
    }
}
