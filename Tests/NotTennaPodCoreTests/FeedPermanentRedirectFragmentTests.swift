import Foundation
import Synchronization
import Testing
@testable import NotTennaPodCore

/// A feed's permanent redirect saves the address Android saves: `HttpDownloader` takes `RedirectChecker`'s second
/// request URL, which OkHttp resolves from the `Location` with its fragment in its encoded spelling unchanged
/// (`HttpUrl` keeps an already encoded fragment), and `FeedUpdateWorker` writes it as the feed's download URL. That
/// address is what the gpodder.net and Nextcloud subscription lists and episode actions name, and what an OPML export
/// writes, so a fragment dropped or spelled differently names another podcast on another device. Only the request on
/// the wire leaves the fragment out.
@Suite struct FeedPermanentRedirectFragmentTests {
    /// Fragments as a server writes them: plain, an escaped space, an escaped slash, a literal percent, non-ASCII bytes.
    static let fragments = ["kept-fragment", "kept%20fragment", "a%2Fb", "100%25", "caf%C3%A9"]

    private actor Moved: FeedHTTPTransport {
        let location: String, status: Int
        private(set) var requests: [URLRequest] = []
        /// Answers a request for http, or for the old host, with `status` and `location`; anything else with the feed.
        init(location: String, status: Int = 301) { self.location = location; self.status = status }
        func send(_ request: URLRequest) async throws -> FeedHTTPResponse {
            requests.append(request)
            if request.url?.scheme == "http" || (request.url?.host == "old.example.test" && status == 301) {
                return .init(url: request.url!, status: status, headers: ["Location": location])
            }
            return .init(url: request.url!, status: 200,
                         body: Data("<rss><channel><title>Podcast</title><item><title>Episode</title></item></channel></rss>".utf8))
        }
    }

    private final class Uploads: SynchronizationProvider, Sendable {
        let added = Mutex<[String]>([])
        func login() async throws {}
        func logout() async throws {}
        func subscriptionChanges(since: Int64) async throws -> SynchronizationSubscriptionChanges { .init(added: [], removed: [], timestamp: 20) }
        func uploadSubscriptions(added: [String], removed: [String]) async throws -> SynchronizationUploadResult {
            self.added.withLock { $0 += added }; return .init(timestamp: 21)
        }
        func episodeChanges(since: Int64) async throws -> SynchronizationEpisodeChanges { throw SynchronizationError.unsupportedOperation }
        func uploadEpisodeActions(_ actions: [SynchronizationEpisodeAction]) async throws -> SynchronizationUploadResult? {
            throw SynchronizationError.unsupportedOperation
        }
    }

    @Test(arguments: fragments)
    func thePermanentRedirectKeepsTheLocationsFragmentWherever(_ fragment: String) async throws {
        let android = "https://new.example.test/feed#" + fragment
        let moved = Moved(location: android, status: 301)
        let result = try await FeedFetcher(transport: moved).fetch(FeedFetchRequest(source: "https://old.example.test/feed"))
        guard case .updated(let fetched) = result else { Issue.record("Expected the feed"); return }
        #expect(fetched.permanentRedirectURL == android)
        let requests = await moved.requests
        #expect(requests.count == 2 && requests.allSatisfy { $0.url?.fragment == nil }, "never on the wire")

        // Saved as the feed's address, uploaded with the first sync's subscription list, and exported in OPML.
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("RedirectFragment-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try FeedLibraryStore(url: root.appendingPathComponent("library.sqlite"))
        do {
            try await store.selectSynchronizationAccount(UUID())
            let epoch = try await store.synchronizationState().epoch
            let feed = try await store.insert(.init(feed: .init(format: .rss, title: "Podcast", episodes: []), source: "https://old.example.test/feed",
                responseURL: URL(string: "https://old.example.test/feed")!, validator: nil, permanentRedirectURL: nil))
            _ = try await store.applyRefresh(fetched, feedID: feed.id)
            #expect(try await store.feeds().map(\.source) == [android])
            let provider = Uploads()
            let deletion = await FeedDeletionCoordinator(store: store, retirePlayback: { _ in }, retireDownloads: { _ in })
            try await SynchronizationSubscriptions(store: store, deletion: deletion, redirect: { _ in nil }).run(provider: provider, epoch: epoch)
            #expect(provider.added.withLock { $0 } == [android])
            let opml = String(decoding: try OPMLExportWriter.data(for: try await store.feeds(), createdAt: Date(timeIntervalSince1970: 0),
                                                                  timeZone: TimeZone(identifier: "UTC")!), as: UTF8.self)
            #expect(opml.contains("xmlUrl=\"\(android)\""), "\(opml)")
            try await store.close()
        } catch { try? await store.close(); throw error }
    }

    @Test(arguments: fragments)
    func anHTTPSUpgradeComparesTheAddressesAndroidCompares(_ fragment: String) async throws {
        // The source's own fragment, in its own spelling, is part of the address its upgrade is compared with.
        let upgrade = Moved(location: "https://old.example.test/feed#" + fragment, status: 302)
        guard case .updated(let same) = try await FeedFetcher(transport: upgrade).fetch(FeedFetchRequest(source: "http://old.example.test/feed#" + fragment)) else {
            Issue.record("Expected the feed"); return
        }
        #expect(same.permanentRedirectURL == "https://old.example.test/feed#" + fragment)
    }
}
