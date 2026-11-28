import Foundation
import Synchronization
import Testing
@testable import NotTennaPodCore

/// Transcripts and external chapter lists are fetched by one rule (`AuxiliaryMetadataFetch`): the same admission,
/// budgets, budget memory, request and cache, with each loader's own result. The same sequence of network and budget
/// states runs through both loaders at a loopback fixture, and each shows its own loader's result.
@MainActor @Suite(.serialized) struct TranscriptChapterFetchTests {
    enum Kind: String, CaseIterable, Sendable { case transcript, chapters }
    /// What a person is shown: the document's first words or title, a wait for a condition, a refusal (a transcript
    /// says so; a chapter list shows nothing), or a failure.
    enum Outcome: Equatable { case shown(String), waits(AuxiliaryNetworkAdmission.Wake), refused, nothing, failed }

    final class Server: Sendable {
        private final class Script: Sendable { let responses = Mutex<[String: LoopbackHTTPServer.Response]>([:]) }
        private let script: Script
        let server: LoopbackHTTPServer
        init() async throws {
            let script = Script()
            self.script = script
            server = try await LoopbackHTTPServer.start { request in script.responses.withLock { $0[request.path] } ?? .init(status: 404) }
        }
        func url(_ name: String) -> URL { server.url.deletingLastPathComponent().appendingPathComponent(name) }
        func serve(_ name: String, _ response: LoopbackHTTPServer.Response) { script.responses.withLock { $0["/" + name] = response } }
        var requests: [LoopbackHTTPServer.Request] { server.requests }
        deinit { server.stop() }
    }

    /// One loader of either kind behind the same admission and cache.
    struct Loader {
        let kind: Kind
        let transcripts: TranscriptLoader
        let chapters: EpisodeChapterLoader
        init(_ kind: Kind, _ fixture: AuxiliaryNetworkFixture, cache: URLCache) {
            self.kind = kind
            transcripts = TranscriptLoader(transport: URLSessionFeedTransport(), cache: cache, userAgent: "fetch-test", admission: fixture.admission)
            chapters = EpisodeChapterLoader(transport: URLSessionFeedTransport(), cache: cache, userAgent: "fetch-test", admission: fixture.admission)
        }
        func load(_ url: URL, forceRefresh: Bool = false) async -> Outcome {
            switch kind {
            case .transcript:
                do {
                    let load = try await transcripts.loadTranscript(.init(format: .json, url: url.absoluteString), forceRefresh: forceRefresh)
                    if let deferred = load.deferred { return load.transcript == nil ? .waits(deferred) : .failed }
                    return load.transcript.flatMap { $0.segments.first.map { .shown(String($0.words.prefix(3))) } } ?? .nothing
                } catch is FeedBodyLimitExceeded { return .refused } catch { return .failed }
            case .chapters:
                do {
                    let load = try await chapters.loadDeferring(stored: nil, externalURL: url.absoluteString, forceRefresh: forceRefresh) { nil }
                    if let deferred = load.deferred.first { return load.chapters.isEmpty && load.deferred.count == 1 ? .waits(deferred) : .failed }
                    return load.chapters.first.map { .shown(String(($0.title ?? "").prefix(3))) } ?? .nothing
                } catch { return .failed }
            }
        }
        func document(_ word: String, bytes: Int = 0) -> Data {
            switch kind {
            case .transcript: TranscriptLoaderTests.document(word, bytes: bytes)
            case .chapters: ChapterAdmissionFixture.document(padding: bytes, title: word)
            }
        }
        /// A shown document: transcripts show the word, chapter lists the first title (the word and its index).
        func shown(_ word: String) -> Outcome { .shown(String((kind == .transcript ? word : word + "0").prefix(3))) }
    }

    @Test(arguments: Kind.allCases)
    func bothLoadersFollowOneAdmissionBudgetAndCacheRule(kind: Kind) async throws {
        let server = try await Server()
        let cache = URLCache(memoryCapacity: 60_000_000, diskCapacity: 0)
        let fixture = try AuxiliaryNetworkFixture(allowed: [], state: AuxiliaryNetworkFixture.cellular)
        let loader = Loader(kind, fixture, cache: cache), mib = 1024 * 1024
        let small = server.url("small.json")
        server.serve("small.json", .init(headers: ["Content-Type": "application/json"], body: loader.document("A")))

        // Cover images off on cellular: no request; the miss waits for its permission and nothing is cached.
        #expect(await loader.load(small) == .waits(.permitted(.smallMetadata)))
        #expect(server.requests.isEmpty && cache.cachedResponse(for: URLRequest(url: small)) == nil)
        // Cover images on: one request, with the app's User-Agent, past any HTTP cache; the response is cached.
        try fixture.allow(["images"])
        #expect(await loader.load(small) == loader.shown("A"))
        let first = try #require(server.requests.last)
        #expect(server.requests.count == 1 && first.headers["user-agent"] == "fetch-test" && first.headers["cache-control"] == "no-cache")
        #expect(cache.cachedResponse(for: URLRequest(url: small)) != nil)
        // A cached document shows without a request, on any network and with any options.
        fixture.network.update(AuxiliaryNetworkFixture.lowData)
        try fixture.allow([])
        #expect(await loader.load(small) == loader.shown("A"))
        #expect(server.requests.count == 1)
        // A refresh is fetched; a no-store answer is shown but not cached, so the earlier copy stays.
        fixture.network.update(AuxiliaryNetworkFixture.wifi)
        server.serve("small.json", .init(headers: ["Content-Type": "application/json", "Cache-Control": "no-store"], body: loader.document("B")))
        #expect(await loader.load(small, forceRefresh: true) == loader.shown("B"))
        #expect(server.requests.count == 2)
        #expect(await loader.load(small) == loader.shown("A"))
        #expect(server.requests.count == 2)

        // Over the restricted budget (5 MiB): one request, then a wait for an unrestricted network, whatever the
        // options; nothing cached; on Wi-Fi exactly one more request shows it.
        let large = server.url("large.json")
        server.serve("large.json", .init(headers: ["Content-Type": "application/json"], body: loader.document("Big", bytes: 6 * mib)))
        fixture.network.update(AuxiliaryNetworkFixture.cellular)
        try fixture.allow(["images"])
        #expect(await loader.load(large) == .waits(.unrestricted))
        #expect(server.requests.count == 3 && cache.cachedResponse(for: URLRequest(url: large)) == nil)
        try fixture.allow(["images", "streaming", "feed_refresh"])
        #expect(await loader.load(large) == .waits(.unrestricted))
        #expect(await loader.load(large, forceRefresh: true) == .waits(.unrestricted))
        fixture.network.update(AuxiliaryNetworkFixture.lowData)
        #expect(await loader.load(large) == .waits(.unrestricted))
        #expect(server.requests.count == 3)
        fixture.network.update(AuxiliaryNetworkFixture.wifi)
        #expect(await loader.load(large) == loader.shown("Big"))
        #expect(server.requests.count == 4)

        // Over the unrestricted budget (20 MiB): one request, then refused for the session with no further request.
        let huge = server.url("huge.json")
        server.serve("huge.json", .init(headers: ["Content-Type": "application/json"], body: loader.document("Huge", bytes: 21 * mib)))
        let refused: Outcome = kind == .transcript ? .refused : .nothing
        #expect(await loader.load(huge) == refused)
        #expect(server.requests.count == 5 && cache.cachedResponse(for: URLRequest(url: huge)) == nil)
        #expect(await loader.load(huge, forceRefresh: true) == refused)
        #expect(server.requests.count == 5)

        // A failed status is not remembered: each load asks again.
        let missing = server.url("missing.json")
        let failed: Outcome = kind == .transcript ? .failed : .nothing
        #expect(await loader.load(missing) == failed)
        #expect(await loader.load(missing) == failed)
        #expect(server.requests.count == 7 && cache.cachedResponse(for: URLRequest(url: missing)) == nil)
    }

    /// A document admitted only because the network was unrestricted stops when a metered network appears, even one
    /// gone again: it waits for its permission, nothing is cached, and the next load fetches it once.
    @Test(arguments: Kind.allCases)
    func aTransientMeteredRevisionDefersAndCachesNothing(kind: Kind) async throws {
        let disconnected = Mutex(false), hold = Mutex(true)
        let cache = URLCache(memoryCapacity: 1_000_000, diskCapacity: 0)
        let fixture = try AuxiliaryNetworkFixture(allowed: [], state: AuxiliaryNetworkFixture.wifi)
        let loader = Loader(kind, fixture, cache: cache), body = loader.document("A")
        let server = try await LoopbackHTTPServer.start(onClientDisconnect: { disconnected.withLock { $0 = true } }) { _ in
            hold.withLock { $0 } ? nil : .init(headers: ["Content-Type": "application/json"], body: body)
        }
        defer { server.stop() }
        let load = Task { await loader.load(server.url) }
        try await fixture.until { server.requests.count == 1 }
        fixture.network.update(AuxiliaryNetworkFixture.cellular)
        fixture.network.update(AuxiliaryNetworkFixture.wifi)
        #expect(await load.value == .waits(.permitted(.smallMetadata)))
        try await fixture.until { disconnected.withLock { $0 } }
        #expect(cache.cachedResponse(for: URLRequest(url: server.url)) == nil)
        hold.withLock { $0 = false }
        #expect(await loader.load(server.url) == loader.shown("A"))
        #expect(server.requests.count == 2)
    }
}
