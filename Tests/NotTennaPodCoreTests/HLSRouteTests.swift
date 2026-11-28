import AVFoundation
import Foundation
import Synchronization
import Testing
@testable import NotTennaPodCore

/// An HLS episode through the app's routing (`ApplicationPlaybackEngine`, as `AppDelegate` builds it): direct, with a
/// feed login, through a configured proxy, and after a transient 503 on the first request. AVPlayer plays it on the
/// playlist's own URL (Android 3.12.1 cannot play HLS; the app does, a deliberate addition). Checked: it becomes ready
/// at the saved position, plays, seeks, pauses and resumes; the login reaches only the playlist's origin and the proxy
/// authorization only the proxy; and the engine obligations of an AVPlayer item (a replaced, unloaded or released
/// preparation publishes nothing and lets its requests go; a failure, before readiness or after playback began, is
/// reported once and stops playback; the streaming Once admission) hold for an HLS item. Request totals are
/// AVFoundation's own and only printed.
@MainActor @Suite(.serialized) struct HLSRouteTests {
    nonisolated static let login = FeedCredentials(username: "hls-listener", password: "fixture-secret")
    nonisolated static let proxyAuthorization = "Basic " + Data("proxy:fixture".utf8).base64EncodedString()
    nonisolated static func segments() throws -> [String: Data] {
#if SWIFT_PACKAGE
        let folder = try #require(Bundle.module.url(forResource: "index", withExtension: "m3u8", subdirectory: "Fixtures/StreamingHLS")).deletingLastPathComponent()
#else
        let folder = try #require(Bundle(for: HLSRouteFixtures.self).url(forResource: "index", withExtension: "m3u8", subdirectory: "StreamingHLS")).deletingLastPathComponent()
#endif
        return try Dictionary(uniqueKeysWithValues: FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .map { ($0.lastPathComponent, try Data(contentsOf: $0)) })
    }
    private func wait(_ seconds: Double = 12, _ predicate: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while !predicate(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(predicate(), sourceLocation: sourceLocation)
    }
    final class Events {
        var values: [PlaybackEngineEvent] = []
        var ready: [PlaybackEngineReading] { values.compactMap { if case .ready(let v) = $0 { v } else { nil } } }
        var failures: [UUID] { values.compactMap { if case .failed(let id, _) = $0 { id } else { nil } } }
        var messages: [String] { values.compactMap { if case .failed(_, let message) = $0 { message } else { nil } } }
        var ended: Bool { values.contains { if case .ended = $0 { true } else { false } } }
    }

    /// The app's routing over this server's playlist: `ApplicationPlaybackEngine` with the real `PCMPlaybackFactory`.
    static func appEngine(root: URL, login: FeedCredentials? = nil, proxy: PodcastProxy = PodcastProxy(),
                          userAgent: String = "NotTennaPod/hls-test") -> ApplicationPlaybackEngine {
        let factories = PCMPlaybackFactory(cacheDirectory: root, makeTransport: { SampleBufferPCMOutputTests.Transport() })
        return ApplicationPlaybackEngine(muted: true, source: AVPlayerPlaybackEngine.mediaURL, localAccess: nil,
            credentials: { _ in login }, proxyClient: { ProxyNetworkEnvironment.Client(configuration: proxy) },
            userAgent: userAgent, factories: factories, makePCMEngine: { factory, url in
                PCMPlaybackEngine(driver: PCMPlaybackEngineTests.Driver(), resolveFactory: { _, _ in factory }, source: { _ in url })
            })
    }
    static func episode(_ url: URL, id: Int64 = 1) -> LibraryEpisode {
        .init(id: id, details: .init(identifier: "hls-\(id)", title: "HLS episode", media: .init(url: url.absoluteString, size: 0)))
    }
    /// Serves `index.m3u8` and its segments under `/show/`; `hold` names segments to hold until released.
    static func server(login: FeedCredentials?, proxied: Bool, first503: Bool, hold: Set<String> = []) async throws -> LoopbackHTTPServer {
        let files = try segments(), rejected = Mutex(false)
        return try await LoopbackHTTPServer.start { request in
            if proxied && request.headers["proxy-authorization"] != proxyAuthorization {
                return .init(status: 407, headers: ["Proxy-Authenticate": "Basic realm=\"hls-proxy\""], body: Data())
            }
            if let login, request.headers["authorization"] != login.authorization(utf8: false) {
                return .init(status: 401, headers: ["WWW-Authenticate": "Basic realm=\"hls\""], body: Data())
            }
            if first503, rejected.withLock({ value in defer { value = true }; return !value }) { return .init(status: 503, body: Data()) }
            let name = String(request.path.split(separator: "?")[0].split(separator: "/").last ?? "")
            if hold.contains(name) { return nil }
            guard let bytes = files[name] else { return .init(status: 404, body: Data()) }
            return .init(headers: ["Content-Type": name.hasSuffix("m3u8") ? "application/vnd.apple.mpegurl" : "video/mp2t"], body: bytes)
        }
    }
    static func playlistURL(_ server: LoopbackHTTPServer, proxied: Bool) -> URL {
        proxied ? URL(string: "http://hls-origin.invalid/show/index.m3u8")! : server.url.deletingLastPathComponent().appendingPathComponent("show/index.m3u8")
    }

    nonisolated static let configurations = [("direct", false, false), ("login", true, false), ("proxied login", true, true)]

    @Test(arguments: configurations, [false, true])
    func hlsPlaysSeeksAndPausesWithTheLoginAtItsOriginAndTheProxyAuthorizationAtTheProxy(
        configuration: (String, Bool, Bool), first503: Bool) async throws {
        let (name, withLogin, proxied) = configuration
        let login = withLogin ? Self.login : nil
        let server = try await Self.server(login: login, proxied: proxied, first503: first503)
        defer { server.stop() }
        let root = URL.temporaryDirectory.appendingPathComponent("hls-route-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let proxy = proxied ? PodcastProxy(kind: .http, host: "127.0.0.1", port: server.url.port!, username: "proxy", password: "fixture") : PodcastProxy()
        let engine = Self.appEngine(root: root, login: login, proxy: proxy)
        defer { engine.unload() }
        let events = Events()
        engine.onEvent = { events.values.append($0) }
        let progressiveSources = ProgressiveHTTPMediaSource.createdForTesting.load(ordering: .relaxed)
        let generation = UUID()
        engine.load(episode: Self.episode(Self.playlistURL(server, proxied: proxied)), generation: generation, positionMilliseconds: 3_000)
        try engine.setSpeed(1.5, commandID: generation)
        engine.play(commandID: generation)
        try await wait { !events.ready.isEmpty || !events.failures.isEmpty }
        try #require(events.failures.isEmpty, "\(name): failed")
        // Ready at the saved position, at the chosen speed, playing; then it advances.
        let ready = try #require(events.ready.first)
        #expect(abs(ready.sample.positionMilliseconds - 3_000) <= 250 && ready.speed == 1.5, "\(name): ready \(ready)")
        try await wait { (engine.reading?.sample.positionMilliseconds ?? 0) > 3_500 || !events.failures.isEmpty }
        #expect(!engine.supportsSkipSilence, "\(name): an HLS item plays on AVPlayer, without skip-silence")
        // Identification's playlist verdict is the only detection: AVPlayer plays the playlist's own address, through
        // the relay exactly when a proxy is configured, and no progressive source is ever made for it.
        #expect(engine.avPlayer?.httpSource == nil && (engine.avPlayer?.nativeRelay != nil) == proxied, "\(name)")
        // A seek lands; pause holds the position; play resumes.
        engine.seek(to: 7_000, commandID: UUID())
        try await wait { (engine.reading?.sample.positionMilliseconds ?? 0) >= 7_000 || !events.failures.isEmpty }
        let pause = UUID()
        engine.pause(commandID: pause)
        let paused = engine.reading?.sample.positionMilliseconds ?? -1
        try await Task.sleep(for: .milliseconds(300))
        #expect(engine.reading?.sample.status == .paused && engine.reading?.commandID == pause, "\(name)")
        #expect(abs((engine.reading?.sample.positionMilliseconds ?? -1) - paused) <= 50, "\(name): position moved while paused")
        engine.play(commandID: UUID())
        try await wait { (engine.reading?.sample.positionMilliseconds ?? 0) > paused + 300 || !events.failures.isEmpty }
        #expect(events.failures.isEmpty, "\(name)")
        #expect(ProgressiveHTTPMediaSource.createdForTesting.load(ordering: .relaxed) == progressiveSources, "\(name): a progressive source was made")
        // Every request the origin answered carried the login when there is one, and nothing else ever did; the proxy
        // authorization appears only on requests to the proxy (in the direct configurations, nowhere).
        let requests = server.requests
        #expect(requests.allSatisfy { $0.headers["authorization"] == nil || $0.headers["authorization"] == login?.authorization(utf8: false) }, "\(name)")
        if login != nil { #expect(requests.contains { $0.headers["authorization"] != nil }, "\(name): the login never reached the origin") }
        if !proxied { #expect(requests.allSatisfy { $0.headers["proxy-authorization"] == nil }, "\(name)") }
        print("HLS route \(name) first503=\(first503): requests \(requests.map { ($0.path.split(separator: "/").last.map(String.init) ?? $0.path) + ($0.headers["authorization"] != nil ? "+login" : "") })")
    }

    // MARK: The engine obligations of an AVPlayer item, on an HLS item entered the app's way

    @Test func aReplacedPreparationPublishesNothingIntoTheNextItem() async throws {
        let stalled = try await Self.server(login: nil, proxied: false, first503: false, hold: ["part00.ts", "part01.ts"])
        defer { stalled.stop() }
        let working = try await Self.server(login: nil, proxied: false, first503: false)
        defer { working.stop() }
        let root = URL.temporaryDirectory.appendingPathComponent("hls-replaced-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = Self.appEngine(root: root)
        defer { engine.unload() }
        let events = Events()
        engine.onEvent = { events.values.append($0) }
        engine.load(episode: Self.episode(Self.playlistURL(stalled, proxied: false)), generation: UUID(), positionMilliseconds: 0)
        try await wait { !stalled.heldRequestPaths.isEmpty }
        let next = UUID()
        engine.load(episode: Self.episode(Self.playlistURL(working, proxied: false), id: 2), generation: next, positionMilliseconds: 2_000)
        try await wait { events.ready.contains { $0.generation == next } || !events.failures.isEmpty }
        // The old item's held segments now arrive or fail: nothing of it reaches the new item.
        stalled.stop()
        try await Task.sleep(for: .milliseconds(300))
        #expect(events.failures.isEmpty && events.ready.allSatisfy { $0.generation == next })
        #expect(abs((engine.reading?.sample.positionMilliseconds ?? -1) - 2_000) <= 250 && engine.reading?.generation == next)
    }

    /// Held segment requests whose connection the client has not closed (each observed on its own connection).
    final class HeldSegments: Sendable {
        private let state = Mutex((held: 0, closed: 0))
        var open: Int { state.withLock { $0.held - $0.closed } }
        var held: Int { state.withLock { $0.held } }
        func hold() { state.withLock { $0.held += 1 } }
        func close() { state.withLock { $0.closed += 1 } }
    }
    /// Serves the playlist and holds every segment request, counting them in `segments`.
    static func heldSegmentServer(proxied: Bool, segments held: HeldSegments) async throws -> LoopbackHTTPServer {
        let files = try segments()
        let refused: @Sendable (LoopbackHTTPServer.Request) -> Bool = { proxied && $0.headers["proxy-authorization"] != proxyAuthorization }
        return try await LoopbackHTTPServer.start(onRequestDisconnect: { request in
            // Only a held request counts (a proxy challenge's request was answered, not held).
            if request.path.hasSuffix(".ts") && !refused(request) { held.close() }
        }) { request in
            if refused(request) {
                return .init(status: 407, headers: ["Proxy-Authenticate": "Basic realm=\"hls-proxy\""], body: Data())
            }
            let name = String(request.path.split(separator: "/").last ?? "")
            if name.hasSuffix(".ts") { held.hold(); return nil }
            return .init(headers: ["Content-Type": "application/vnd.apple.mpegurl"], body: files[name] ?? Data())
        }
    }

    @Test func unloadingAPreparingItemFencesItsLateCallbacksAndReleasesItsRequests() async throws {
        let segments = HeldSegments()
        let server = try await Self.heldSegmentServer(proxied: false, segments: segments)
        defer { server.stop() }
        let root = URL.temporaryDirectory.appendingPathComponent("hls-unload-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = Self.appEngine(root: root)
        let events = Events()
        engine.onEvent = { events.values.append($0) }
        engine.load(episode: Self.episode(Self.playlistURL(server, proxied: false)), generation: UUID(), positionMilliseconds: 0)
        engine.play(commandID: UUID())
        try await wait { segments.open > 0 }
        try await Task.sleep(for: .milliseconds(300))
        try #require(segments.open > 0, "no held segment request was open before the unload")
        engine.unload()
        let count = events.values.count
        // AVFoundation lets every held segment request go once its item is gone: their own connections close, while
        // the server still holds them open (sooner than any request timeout of its own: the relay's is 8 seconds).
        try await wait(5) { segments.open == 0 }
        server.stop()
        try await Task.sleep(for: .milliseconds(300))
        #expect(events.values.count == count && engine.reading == nil)
    }

    /// The engine released without an unload (the app replacing it): the held segment requests are let go, directly or
    /// through the relay a proxy needs, and the AVPlayer engine itself is gone.
    @Test(arguments: [false, true])
    func releasingTheEngineWithoutAnUnloadReleasesItsHeldSegmentRequest(proxied: Bool) async throws {
        let segments = HeldSegments()
        let server = try await Self.heldSegmentServer(proxied: proxied, segments: segments)
        defer { server.stop() }
        let root = URL.temporaryDirectory.appendingPathComponent("hls-release-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let proxy = proxied ? PodcastProxy(kind: .http, host: "127.0.0.1", port: server.url.port!, username: "proxy", password: "fixture") : PodcastProxy()
        var engine: ApplicationPlaybackEngine? = Self.appEngine(root: root, proxy: proxy)
        let events = Events()
        engine?.onEvent = { events.values.append($0) }
        engine?.load(episode: Self.episode(Self.playlistURL(server, proxied: proxied)), generation: UUID(), positionMilliseconds: 0)
        engine?.play(commandID: UUID())
        try await wait { segments.open > 0 }
        weak let avPlayer = engine?.avPlayer
        try #require(avPlayer != nil && (avPlayer?.nativeRelay != nil) == proxied)
        try await Task.sleep(for: .milliseconds(300))
        try #require(segments.open > 0, "no held segment request was open before the release")
        engine = nil
        try await wait(5) { segments.open == 0 }
        #expect(avPlayer == nil, "the AVPlayer engine outlived its owner")
        #expect(events.failures.isEmpty)
        print("HLS release proxied=\(proxied): \(segments.held) segment requests held")
    }

    /// A segment the server refuses after playback began (a signed address that expired: 403), directly or through
    /// the relay: the failure is reported once and playback stops. (AVPlayer retries a 404 segment without a failure,
    /// and reports a gone server or a cut-off segment only after about 30 seconds.)
    @Test(arguments: [false, true])
    func aSegmentRefusedAfterPlaybackBeganIsReportedOnceAndStopsPlayback(proxied: Bool) async throws {
        let files = try Self.segments(), refusing = Mutex(false)
        let late: Set<String> = ["part02.ts", "part03.ts", "part04.ts"]
        let server = try await LoopbackHTTPServer.start { request in
            if proxied && request.headers["proxy-authorization"] != Self.proxyAuthorization {
                return .init(status: 407, headers: ["Proxy-Authenticate": "Basic realm=\"hls-proxy\""], body: Data())
            }
            let name = String(request.path.split(separator: "/").last ?? "")
            if late.contains(name) { return refusing.withLock { $0 } ? .init(status: 403, body: Data()) : nil }
            return .init(headers: ["Content-Type": name.hasSuffix("m3u8") ? "application/vnd.apple.mpegurl" : "video/mp2t"], body: files[name] ?? Data())
        }
        defer { server.stop() }
        let root = URL.temporaryDirectory.appendingPathComponent("hls-refused-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let proxy = proxied ? PodcastProxy(kind: .http, host: "127.0.0.1", port: server.url.port!, username: "proxy", password: "fixture") : PodcastProxy()
        let engine = Self.appEngine(root: root, proxy: proxy)
        defer { engine.unload() }
        let events = Events()
        engine.onEvent = { events.values.append($0) }
        let generation = UUID()
        engine.load(episode: Self.episode(Self.playlistURL(server, proxied: proxied)), generation: generation, positionMilliseconds: 0)
        engine.play(commandID: UUID())
        try await wait { (engine.reading?.sample.positionMilliseconds ?? 0) >= 1_000 || !events.failures.isEmpty }
        try #require(events.failures.isEmpty && events.ready.count == 1 && engine.reading?.sample.status == .playing)
        try await wait { !server.heldRequestPaths.isEmpty }
        refusing.withLock { $0 = true }
        for path in server.heldRequestPaths { try server.respond(toPath: path, with: .init(status: 403, body: Data())) }
        try await wait(20) { !events.failures.isEmpty }
        let count = events.values.count
        try await Task.sleep(for: .milliseconds(500))
        #expect(events.failures == [generation])
        #expect(events.values.count == count, "events after the failure: \(events.values.dropFirst(count))")
        #expect((engine.avPlayer?.nativePlayer?.rate ?? 0) == 0 && engine.reading?.sample.status != .playing)
    }

    /// A playlist identification read that AVPlayer then cannot load (gone by its own request): one failure, the item retired.
    @Test func aPlaylistAVPlayerCannotLoadIsReportedOnce() async throws {
        let files = try Self.segments(), served = Mutex(0)
        let server = try await LoopbackHTTPServer.start { request in
            let name = String(request.path.split(separator: "/").last ?? "")
            if name == "index.m3u8", served.withLock({ value in defer { value += 1 }; return value > 0 }) { return .init(status: 404, body: Data()) }
            return .init(headers: ["Content-Type": name.hasSuffix("m3u8") ? "application/vnd.apple.mpegurl" : "video/mp2t"], body: files[name] ?? Data())
        }
        defer { server.stop() }
        let root = URL.temporaryDirectory.appendingPathComponent("hls-failing-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = Self.appEngine(root: root)
        defer { engine.unload() }
        let events = Events()
        engine.onEvent = { events.values.append($0) }
        let generation = UUID()
        engine.load(episode: Self.episode(Self.playlistURL(server, proxied: false)), generation: generation, positionMilliseconds: 0)
        engine.play(commandID: UUID())
        try await wait(20) { !events.failures.isEmpty }
        try await Task.sleep(for: .milliseconds(300))
        #expect(events.failures == [generation])
        #expect(engine.reading == nil)
    }

    // MARK: Segments that go missing or come back corrupt after playback began

    /// What the server answers for the held segments once the test decides (nil: hold them).
    final class LateAnswer: Sendable {
        private let state = Mutex<(@Sendable (String) -> LoopbackHTTPServer.Response)?>(nil)
        var current: (@Sendable (String) -> LoopbackHTTPServer.Response)? { state.withLock { $0 } }
        /// Answers the held requests, and every later request for those segments, with `answer`.
        func send(_ server: LoopbackHTTPServer, _ answer: @escaping @Sendable (String) -> LoopbackHTTPServer.Response) {
            state.withLock { $0 = answer }
            for path in server.heldRequestPaths { try? server.respond(toPath: path, with: answer(String(path.split(separator: "/").last ?? ""))) }
        }
    }
    /// Serves the playlist and its segments, as the origin or as the proxy; the `late` segments are held until `answer`
    /// is sent.
    static func lateSegmentServer(proxied: Bool, late: Set<String>, answer: LateAnswer) async throws -> LoopbackHTTPServer {
        let files = try segments()
        return try await LoopbackHTTPServer.start { request in
            if proxied && request.headers["proxy-authorization"] != proxyAuthorization {
                return .init(status: 407, headers: ["Proxy-Authenticate": "Basic realm=\"hls-proxy\""], body: Data())
            }
            let name = String(request.path.split(separator: "?")[0].split(separator: "/").last ?? "")
            if late.contains(name) { return answer.current?(name) }
            return .init(headers: ["Content-Type": name.hasSuffix("m3u8") ? "application/vnd.apple.mpegurl" : "video/mp2t"], body: files[name] ?? Data())
        }
    }
    nonisolated static let laterSegments: Set<String> = ["part02.ts", "part03.ts", "part04.ts"]
    nonisolated static let missing: @Sendable (String) -> LoopbackHTTPServer.Response = { _ in .init(status: 404, body: Data()) }

    /// An HLS item through the app's routing, ready once and playing past 1 s.
    private func playingHLS(_ server: LoopbackHTTPServer, proxied: Bool, root: URL) async throws -> (ApplicationPlaybackEngine, Events, UUID) {
        let proxy = proxied ? PodcastProxy(kind: .http, host: "127.0.0.1", port: server.url.port!, username: "proxy", password: "fixture") : PodcastProxy()
        let engine = Self.appEngine(root: root, proxy: proxy)
        let events = Events()
        engine.onEvent = { events.values.append($0) }
        let generation = UUID()
        engine.load(episode: Self.episode(Self.playlistURL(server, proxied: proxied)), generation: generation, positionMilliseconds: 0)
        engine.play(commandID: UUID())
        try await wait { (engine.reading?.sample.positionMilliseconds ?? 0) >= 1_000 || !events.failures.isEmpty }
        try #require(events.failures.isEmpty && events.ready.count == 1 && engine.reading?.sample.status == .playing,
                     "not playing past 1 s: \(events.messages), ready \(events.ready.count)")
        try #require((engine.avPlayer?.nativeRelay != nil) == proxied)
        return (engine, events, generation)
    }

    /// The failure ended playback once, as a failure (never as the episode's end), and nothing followed it.
    private func expectOneFailureAndPlaybackStopped(_ engine: ApplicationPlaybackEngine, _ events: Events, _ generation: UUID,
                                                    sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let count = events.values.count
        try await Task.sleep(for: .milliseconds(500))
        #expect(events.failures == [generation], sourceLocation: sourceLocation)
        #expect(!events.ended, "the episode was reported as ended", sourceLocation: sourceLocation)
        #expect(events.values.count == count, "events after the failure: \(events.values.dropFirst(count))", sourceLocation: sourceLocation)
        #expect((engine.avPlayer?.nativePlayer?.rate ?? 0) == 0 && engine.reading?.sample.status != .playing, sourceLocation: sourceLocation)
    }

    /// The rest of the episode's segments answer 404 once playback has begun: AVPlayer logs the failed requests and waits
    /// for media indefinitely (shown as buffering). The wait ends after the bounded time (`nativeStallLimit`, shortened
    /// here) as one failure naming the HTTP status, and playback stops.
    @Test(arguments: [false, true])
    func segmentsMissingAfterPlaybackBeganEndInOneBoundedFailure(proxied: Bool) async throws {
        let answer = LateAnswer()
        let server = try await Self.lateSegmentServer(proxied: proxied, late: Self.laterSegments, answer: answer)
        defer { server.stop() }
        let root = URL.temporaryDirectory.appendingPathComponent("hls-missing-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let (engine, events, generation) = try await playingHLS(server, proxied: proxied, root: root)
        defer { engine.unload() }
        let limit = Duration.seconds(3)
        engine.avPlayer?.nativeStallLimit = limit
        try await wait { !server.heldRequestPaths.isEmpty }
        answer.send(server, Self.missing)
        try await wait { engine.reading?.buffering == true || !events.failures.isEmpty }
        let stalled = ContinuousClock.now
        try #require(events.failures.isEmpty, "failed before the wait began: \(events.messages)")
        try await wait(20) { !events.failures.isEmpty }
        let waited = ContinuousClock.now - stalled
        #expect(waited >= limit - .milliseconds(100) && waited <= limit + .seconds(3), "the failure came \(waited) into the wait")
        #expect(events.messages.first?.contains("HTTP 404") == true, "\(events.messages)")
        try await expectOneFailureAndPlaybackStopped(engine, events, generation)
    }

    /// The rest of the episode's segments come back as bytes that are not media once playback has begun: AVPlayer ends
    /// the item where its playable media stops (4 s of 8 s), without an error. That is one failure, not the episode's
    /// end (which would mark it played).
    @Test(arguments: [false, true])
    func corruptSegmentsAfterPlaybackBeganEndInOneFailureNotAnEnd(proxied: Bool) async throws {
        let answer = LateAnswer(), files = try Self.segments()
        let server = try await Self.lateSegmentServer(proxied: proxied, late: Self.laterSegments, answer: answer)
        defer { server.stop() }
        let root = URL.temporaryDirectory.appendingPathComponent("hls-corrupt-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let (engine, events, generation) = try await playingHLS(server, proxied: proxied, root: root)
        defer { engine.unload() }
        try await wait { !server.heldRequestPaths.isEmpty }
        answer.send(server) { name in
            .init(headers: ["Content-Type": "video/mp2t"], body: ElementaryIdentificationTests.pseudoRandom(files[name]?.count ?? 1_000, seed: 7))
        }
        try await wait(20) { !events.failures.isEmpty || events.ended }
        #expect(events.messages.first?.contains("could not be played") == true, "\(events.messages)")
        try await expectOneFailureAndPlaybackStopped(engine, events, generation)
    }

    /// Control: a wait for a slow segment without any failed request is buffering, however long (here longer than the
    /// shortened limit). The third segment trickles in slower than real time, so AVPlayer waits for it mid-episode
    /// (the connection never idles, so the relay's own 8-second request timeout does not end it); once it has arrived,
    /// playback goes on and the episode ends normally.
    @Test(arguments: [false, true])
    func aStallWithoutAFailedRequestRecoversAndEndsNormally(proxied: Bool) async throws {
        let answer = LateAnswer(), files = try Self.segments()
        let server = try await Self.lateSegmentServer(proxied: proxied, late: ["part02.ts"], answer: answer)
        defer { server.stop() }
        answer.send(server) { name in .init(headers: ["Content-Type": "video/mp2t"], body: files[name] ?? Data(), pace: 4) }
        let root = URL.temporaryDirectory.appendingPathComponent("hls-slow-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let (engine, events, _) = try await playingHLS(server, proxied: proxied, root: root)
        defer { engine.unload() }
        let limit = Duration.milliseconds(1_500)
        engine.avPlayer?.nativeStallLimit = limit
        try await wait { engine.reading?.buffering == true || !events.failures.isEmpty }
        let stalled = ContinuousClock.now
        try await wait(30) { engine.reading?.buffering == false || events.ended || !events.failures.isEmpty }
        let waited = ContinuousClock.now - stalled
        #expect(events.failures.isEmpty, "\(events.messages)")
        #expect(waited > limit + .seconds(1), "the wait lasted only \(waited)")
        try await wait(20) { events.ended || !events.failures.isEmpty }
        #expect(events.ended && events.failures.isEmpty, "\(events.messages)")
        print("HLS slow segment proxied=\(proxied): waited \(waited)")
    }

    /// Control: a pause by the person during a wait that would fail is not counted; playing again counts the wait anew.
    @Test(arguments: [false, true])
    func aPauseDuringAFailingWaitIsNotCounted(proxied: Bool) async throws {
        let answer = LateAnswer()
        let server = try await Self.lateSegmentServer(proxied: proxied, late: Self.laterSegments, answer: answer)
        defer { server.stop() }
        let root = URL.temporaryDirectory.appendingPathComponent("hls-paused-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let (engine, events, generation) = try await playingHLS(server, proxied: proxied, root: root)
        defer { engine.unload() }
        let limit = Duration.seconds(2)
        engine.avPlayer?.nativeStallLimit = limit
        try await wait { !server.heldRequestPaths.isEmpty }
        answer.send(server, Self.missing)
        try await wait { engine.reading?.buffering == true || !events.failures.isEmpty }
        let pause = UUID()
        engine.pause(commandID: pause)
        try await Task.sleep(for: limit * 2 + .seconds(1))
        #expect(events.failures.isEmpty && engine.reading?.sample.status == .paused && engine.reading?.commandID == pause, "\(events.messages)")
        let resumed = ContinuousClock.now
        engine.play(commandID: UUID())
        try await wait(20) { !events.failures.isEmpty }
        #expect(ContinuousClock.now - resumed >= limit - .milliseconds(100), "the paused time was counted")
        try await expectOneFailureAndPlaybackStopped(engine, events, generation)
    }

    // MARK: The bounded wait counts each wait from its own start, and only for media a failed request was for

    /// Serves the playlist and segments, as the origin or as the proxy; `script` answers a segment by its name and its
    /// request number (1 for the first request of that segment), nil to hold it, or the segment itself by default.
    /// `ranges`: the segments it serves itself answer a `Range` request with that range (206).
    static func scriptedSegmentServer(proxied: Bool, long: Bool = false, ranges: Bool = false, entityTags: Bool = false,
                                      script: @escaping @Sendable (String, Int) -> LoopbackHTTPServer.Response??) async throws -> LoopbackHTTPServer {
        let files = long ? try longSegments() : try segments(), attempts = Mutex<[String: Int]>([:])
        return try await LoopbackHTTPServer.start { request in
            if proxied && request.headers["proxy-authorization"] != proxyAuthorization {
                return .init(status: 407, headers: ["Proxy-Authenticate": "Basic realm=\"hls-proxy\""], body: Data())
            }
            let name = String(request.path.split(separator: "?")[0].split(separator: "/").last ?? "")
            if name.hasSuffix(".ts") {
                let attempt = attempts.withLock { $0[name, default: 0] += 1; return $0[name]! }
                if let scripted = script(name, attempt) { return scripted }
                let bytes = files[name] ?? Data()
                let tag = entityTags ? ["ETag": "\"\(name)\""] : [:]
                if ranges, let range = request.headers["range"], let from = Int(range.dropFirst(6).split(separator: "-")[0]), from < bytes.count {
                    return .init(status: 206, headers: ["Content-Type": "video/mp2t", "Accept-Ranges": "bytes",
                        "Content-Range": "bytes \(from)-\(bytes.count - 1)/\(bytes.count)"].merging(tag) { $1 }, body: Data(bytes.dropFirst(from)))
                }
                if entityTags { return .init(headers: ["Content-Type": "video/mp2t"].merging(tag) { $1 }, body: bytes) }
            }
            return .init(headers: ["Content-Type": name.hasSuffix("m3u8") ? "application/vnd.apple.mpegurl" : "video/mp2t"], body: files[name] ?? Data())
        }
    }
    nonisolated static func segment(_ name: String) -> LoopbackHTTPServer.Response {
        .init(headers: ["Content-Type": "video/mp2t"], body: (try? segments())?[name] ?? Data())
    }
    /// A 24-second playlist (`index.m3u8`): the fixture's first four segments three times, `a00.ts`…`a03.ts`,
    /// `b00.ts`…`b03.ts`, `c00.ts`…`c03.ts`, each run after a discontinuity.
    nonisolated static func longSegments() throws -> [String: Data] {
        let files = try segments()
        var result: [String: Data] = [:]
        var playlist = "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:2\n#EXT-X-MEDIA-SEQUENCE:0\n#EXT-X-PLAYLIST-TYPE:VOD\n"
        for (run, prefix) in ["a", "b", "c"].enumerated() {
            if run > 0 { playlist += "#EXT-X-DISCONTINUITY\n" }
            for (index, duration) in ["2.005333", "2.005333", "2.005333", "1.984000"].enumerated() {
                let name = "\(prefix)0\(index).ts"
                result[name] = files["part0\(index).ts"]
                playlist += "#EXTINF:\(duration),\n\(name)\n"
            }
        }
        result["index.m3u8"] = Data((playlist + "#EXT-X-ENDLIST\n").utf8)
        return result
    }

    /// A seek during a failing wait, into media the failed requests were for: the wait after it gets the full bound
    /// from the seek, however long the wait before it lasted.
    @Test(arguments: [false, true])
    func aSeekDuringAFailingWaitRestartsTheFullBound(proxied: Bool) async throws {
        let answer = LateAnswer()
        let server = try await Self.lateSegmentServer(proxied: proxied, late: Self.laterSegments, answer: answer)
        defer { server.stop() }
        let root = URL.temporaryDirectory.appendingPathComponent("hls-seek-wait-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let (engine, events, generation) = try await playingHLS(server, proxied: proxied, root: root)
        defer { engine.unload() }
        let limit = Duration.seconds(3)
        engine.avPlayer?.nativeStallLimit = limit
        try await wait { !server.heldRequestPaths.isEmpty }
        answer.send(server, Self.missing)
        try await wait { engine.reading?.buffering == true || !events.failures.isEmpty }
        try await Task.sleep(for: .seconds(2))
        try #require(events.failures.isEmpty)
        let seek = ContinuousClock.now
        engine.seek(to: 5_000, commandID: UUID())
        try await wait(20) { !events.failures.isEmpty }
        let waited = ContinuousClock.now - seek
        #expect(waited >= limit - .milliseconds(100) && waited <= limit + .seconds(3), "the failure came \(waited) after the seek")
        #expect(events.messages.first?.contains("HTTP 404") == true, "\(events.messages)")
        try await expectOneFailureAndPlaybackStopped(engine, events, generation)
    }

    /// A failing wait (the later segments answer 404 once playback has begun; AVPlayer waits for them indefinitely)
    /// that lasts `firstWait`, a recovery (a seek back into loaded media plays it), and a new wait for the same failed
    /// media. Returns when the new wait has begun.
    private func recoveryThenANewFailingWait(proxied: Bool, root: URL, limit: Duration, firstWait: Duration, seekBackTo position: Int64)
        async throws -> (LoopbackHTTPServer, ApplicationPlaybackEngine, Events, UUID, ContinuousClock.Instant) {
        let answer = LateAnswer()
        let server = try await Self.lateSegmentServer(proxied: proxied, late: Self.laterSegments, answer: answer)
        let (engine, events, generation) = try await playingHLS(server, proxied: proxied, root: root)
        engine.avPlayer?.nativeStallLimit = limit
        try await wait { !server.heldRequestPaths.isEmpty }
        answer.send(server, Self.missing)
        try await wait { engine.reading?.buffering == true || !events.failures.isEmpty }
        try await Task.sleep(for: firstWait)
        try #require(events.failures.isEmpty, "failed during the first wait: \(events.messages)")
        engine.seek(to: position, commandID: UUID())
        try await wait { (engine.reading?.buffering == false && engine.reading?.sample.status == .playing) || !events.failures.isEmpty }
        let recovered = ContinuousClock.now
        try await wait { engine.reading?.buffering == true || !events.failures.isEmpty }
        try #require(events.failures.isEmpty, "failed during the recovery: \(events.messages)")
        print("HLS recovery proxied=\(proxied): played \(ContinuousClock.now - recovered) before the new wait")
        return (server, engine, events, generation, .now)
    }

    /// A recovery from a failing wait that lasted nearly the bound, then a new wait for the same failed media: the new
    /// wait gets the full bound from its own start. (A seek back to one second short of the missing media does not
    /// resume playback: AVPlayer keeps waiting, which counts as one wait.)
    @Test(arguments: [false, true])
    func aRecoveryThenANewWaitRestartsTheFullBound(proxied: Bool) async throws {
        let root = URL.temporaryDirectory.appendingPathComponent("hls-recovery-wait-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let limit = Duration.seconds(3)
        let (server, engine, events, generation, newWait) = try await recoveryThenANewFailingWait(
            proxied: proxied, root: root, limit: limit, firstWait: limit - .milliseconds(500), seekBackTo: 1_000)
        defer { server.stop(); engine.unload() }
        try await wait(20) { !events.failures.isEmpty }
        let waited = ContinuousClock.now - newWait
        #expect(waited >= limit - .milliseconds(100) && waited <= limit + .seconds(3), "the failure came \(waited) into the new wait")
        #expect(events.messages.first?.contains("HTTP 404") == true, "\(events.messages)")
        try await expectOneFailureAndPlaybackStopped(engine, events, generation)
    }

    /// Segments that failed while prefetched (logged three seconds ahead of the playhead), a recovery of three seconds
    /// after a short wait, then the wait for them again: it ends in the bounded failure (the failures logged before the
    /// recovery are still this wait's).
    @Test(arguments: [false, true])
    func segmentsThatFailedWhilePrefetchedEndTheWaitTheyCauseAfterARecovery(proxied: Bool) async throws {
        let root = URL.temporaryDirectory.appendingPathComponent("hls-prefetched-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let limit = Duration.seconds(3)
        let (server, engine, events, generation, newWait) = try await recoveryThenANewFailingWait(
            proxied: proxied, root: root, limit: limit, firstWait: .milliseconds(500), seekBackTo: 1_000)
        defer { server.stop(); engine.unload() }
        try await wait(20) { !events.failures.isEmpty }
        let waited = ContinuousClock.now - newWait
        #expect(waited >= limit - .milliseconds(100) && waited <= limit + .seconds(3), "the failure came \(waited) into the wait")
        #expect(events.messages.first?.contains("HTTP 404") == true, "\(events.messages)")
        try await expectOneFailureAndPlaybackStopped(engine, events, generation)
    }

    /// On the 24-second playlist, every segment from the seventh on answers 404 while it is prefetched, twelve seconds
    /// ahead: AVPlayer logs them, shortens the item to the media it has and ends it there, without an error. That is
    /// one failure, not the episode's end.
    @Test(arguments: [false, true])
    func aRunOfFailedSegmentsUpToTheEndEndsInAFailureNotAnEnd(proxied: Bool) async throws {
        let refused: Set<String> = ["b02.ts", "b03.ts", "c00.ts", "c01.ts", "c02.ts", "c03.ts"]
        // Each is held a moment, then refused (a 404 at once makes AVPlayer report the failure itself).
        let server = try await Self.scriptedSegmentServer(proxied: proxied, long: true) { name, _ in
            refused.contains(name) ? .some(nil) : .none
        }
        defer { server.stop() }
        let root = URL.temporaryDirectory.appendingPathComponent("hls-missing-tail-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let proxy = proxied ? PodcastProxy(kind: .http, host: "127.0.0.1", port: server.url.port!, username: "proxy", password: "fixture") : PodcastProxy()
        let engine = Self.appEngine(root: root, proxy: proxy)
        defer { engine.unload() }
        let events = Events()
        engine.onEvent = { events.values.append($0) }
        let generation = UUID()
        engine.load(episode: Self.episode(Self.playlistURL(server, proxied: proxied)), generation: generation, positionMilliseconds: 0)
        engine.play(commandID: UUID())
        var answered = 0
        try await wait(30) {
            for path in server.heldRequestPaths { try? server.respond(toPath: path, with: .init(status: 404, body: Data())); answered += 1 }
            return !events.failures.isEmpty || events.ended
        }
        #expect(answered >= 2 && events.ready.count == 1, "\(answered) refused")
        #expect(events.messages.first?.contains("could not be played") == true, "\(events.messages)")
        try await expectOneFailureAndPlaybackStopped(engine, events, generation)
    }

    /// A failed request that AVPlayer recovered from (the second segment fails on its first request and loads on the
    /// next), then a later wait for a slow segment without any failed request: that wait stays buffering, longer than
    /// the limit, and the episode ends normally.
    /// (Through the relay the relay itself resumes a cut-off request, so AVPlayer logs nothing:
    /// `aSegmentCutOffOnceThroughTheRelayIsResumedAndPlaysToTheEnd`; the cut-off case here runs direct.)
    @Test(arguments: [(false, "503"), (true, "503"), (false, "cut off")])
    func anOldRecoveredFailureDoesNotEndALaterCleanWait(route: (proxied: Bool, firstFailure: String)) async throws {
        let (proxied, firstFailure) = route
        let files = try Self.segments()
        let server = try await Self.scriptedSegmentServer(proxied: proxied) { name, attempt in
            if name == "part01.ts", attempt == 1 {
                let bytes = files[name] ?? Data()
                return firstFailure == "503" ? .some(LoopbackHTTPServer.Response(status: 503, body: Data()))
                    : .some(LoopbackHTTPServer.Response(headers: ["Content-Type": "video/mp2t", "Content-Length": "\(bytes.count)"], body: bytes.prefix(bytes.count / 2)))
            }
            if name == "part02.ts" { return .some(LoopbackHTTPServer.Response(headers: ["Content-Type": "video/mp2t"], body: files[name] ?? Data(), pace: 4)) }
            return .none
        }
        defer { server.stop() }
        let root = URL.temporaryDirectory.appendingPathComponent("hls-old-failure-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let (engine, events, _) = try await playingHLS(server, proxied: proxied, root: root)
        defer { engine.unload() }
        let limit = Duration.milliseconds(1_500)
        engine.avPlayer?.nativeStallLimit = limit
        try await wait { (engine.reading?.sample.positionMilliseconds ?? 0) > 2_500 || !events.failures.isEmpty }
        let logged = engine.avPlayer?.nativePlayer?.currentItem?.errorLog()?.events.count ?? 0
        try #require(events.failures.isEmpty && logged > 0, "\(firstFailure): the first request's failure was not logged (\(logged)), or failed: \(events.messages)")
        try await wait { engine.reading?.buffering == true || events.ended || !events.failures.isEmpty }
        let stalled = ContinuousClock.now
        try await wait(30) { engine.reading?.buffering == false || events.ended || !events.failures.isEmpty }
        let waited = ContinuousClock.now - stalled
        #expect(events.failures.isEmpty, "\(events.messages)")
        #expect(waited > limit + .seconds(1), "the wait lasted only \(waited)")
        try await wait(20) { events.ended || !events.failures.isEmpty }
        #expect(events.ended && events.failures.isEmpty, "\(events.messages)")
        print("HLS old failure \(firstFailure) proxied=\(proxied): \(logged) logged, waited \(waited)")
    }

    // MARK: Through the relay, a segment request that fails in transport is retried

    /// A segment through the relay, played to its end or its failure.
    private func playThroughTheRelay(_ server: LoopbackHTTPServer, root: URL) async throws -> (ApplicationPlaybackEngine, Events, UUID) {
        let proxy = PodcastProxy(kind: .http, host: "127.0.0.1", port: server.url.port!, username: "proxy", password: "fixture")
        let engine = Self.appEngine(root: root, proxy: proxy)
        let events = Events()
        engine.onEvent = { events.values.append($0) }
        let generation = UUID()
        try await PlaybackTestWaits.with(idleSeconds: 2) {
            engine.load(episode: Self.episode(Self.playlistURL(server, proxied: true)), generation: generation, positionMilliseconds: 0)
            engine.play(commandID: UUID())
            try await wait { !events.ready.isEmpty || !events.failures.isEmpty }
        }
        try await wait(30) { events.ended || !events.failures.isEmpty }
        return (engine, events, generation)
    }
    nonisolated static func segmentRequests(_ server: LoopbackHTTPServer, _ name: String) -> [LoopbackHTTPServer.Request] {
        server.requests.filter { $0.path.hasSuffix(name) && $0.headers["proxy-authorization"] == proxyAuthorization }
    }

    /// The second segment is cut off on its first request (half its bytes, then the connection closes). With a strong
    /// entity tag, the relay asks again from the bytes it relayed (a range request under `If-Range`), and the episode
    /// plays to its end, as AVPlayer's own retry recovers it on the direct route. Without one, nothing shows that another
    /// answer would continue the bytes relayed: the relay fails the segment, AVPlayer does not ask for it again, and
    /// playback ends in one failure, the connection lost (neither a hang nor a spliced segment).
    @Test(arguments: [true, false]) func aSegmentCutOffOnceThroughTheRelayResumesOnlyUnderAValidator(validator: Bool) async throws {
        let files = try Self.segments()
        let server = try await Self.scriptedSegmentServer(proxied: true, ranges: true, entityTags: validator) { name, attempt in
            guard name == "part01.ts", attempt == 1 else { return .none }
            let bytes = files[name] ?? Data()
            return .some(LoopbackHTTPServer.Response(headers: ["Content-Type": "video/mp2t", "Content-Length": "\(bytes.count)",
                "Accept-Ranges": "bytes"].merging(validator ? ["ETag": "\"\(name)\""] : [:]) { $1 }, body: bytes.prefix(bytes.count / 2)))
        }
        defer { server.stop() }
        let root = URL.temporaryDirectory.appendingPathComponent("hls-relay-cut-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let (engine, events, generation) = try await playThroughTheRelay(server, root: root)
        defer { engine.unload() }
        let requests = Self.segmentRequests(server, "part01.ts"), shown = requests.map { $0.headers["range"] ?? "whole" }
        if validator {
            #expect(events.ended && events.failures.isEmpty, "\(events.messages)")
            let resumed = requests.dropFirst().compactMap { $0.headers["range"].flatMap { Int($0.dropFirst(6).split(separator: "-")[0]) } }
            #expect(requests.count >= 2 && resumed.contains { $0 > 0 && $0 <= (files["part01.ts"]?.count ?? 0) / 2 }, "part01 requests: \(shown)")
            #expect(requests.last?.headers["if-range"] == "\"part01.ts\"")
        } else {
            try #require(!events.failures.isEmpty, "\(events.ended ? "ended" : "neither ended nor failed")")
            try await expectOneFailureAndPlaybackStopped(engine, events, generation)
            #expect(events.messages == ["The network connection was lost."], "\(events.messages)")
            #expect(requests.count == 1, "part01 requests: \(shown)")
        }
    }

    /// The third segment sends nothing on its first request for longer than the idle limit (shortened to 2 s in host
    /// builds; Media3's 8 s in the app-hosted one): the relay asks again, and playback goes on to the end.
    @Test func aSegmentSilentPastTheIdleLimitOnceThroughTheRelayIsRequestedAgainAndPlaysOn() async throws {
        let server = try await Self.scriptedSegmentServer(proxied: true) { name, attempt in
            name == "part02.ts" && attempt == 1 ? .some(nil) : .none
        }
        defer { server.stop() }
        let root = URL.temporaryDirectory.appendingPathComponent("hls-relay-idle-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let (engine, events, _) = try await playThroughTheRelay(server, root: root)
        defer { engine.unload() }
        #expect(events.ended && events.failures.isEmpty, "\(events.messages)")
        #expect(Self.segmentRequests(server, "part02.ts").count >= 2)
    }

    /// Control: a segment with an entity tag cut off on every request through the relay ends in one failure, after the relay's retries
    /// (Media3's three), and playback stops.
    @Test func aSegmentCutOffOnEveryRequestThroughTheRelayEndsOnce() async throws {
        let files = try Self.segments()
        let server = try await Self.scriptedSegmentServer(proxied: true, entityTags: true) { name, _ in
            guard name == "part01.ts" else { return .none }
            let bytes = files[name] ?? Data()
            return .some(LoopbackHTTPServer.Response(headers: ["Content-Type": "video/mp2t", "Content-Length": "\(bytes.count)",
                "ETag": "\"\(name)\""], body: bytes.prefix(bytes.count / 2)))
        }
        defer { server.stop() }
        let root = URL.temporaryDirectory.appendingPathComponent("hls-relay-cut-always-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let (engine, events, generation) = try await playThroughTheRelay(server, root: root)
        defer { engine.unload() }
        try #require(!events.failures.isEmpty, "\(events.ended ? "ended" : "neither ended nor failed")")
        try await expectOneFailureAndPlaybackStopped(engine, events, generation)
        print("HLS relay cut every time: \(Self.segmentRequests(server, "part01.ts").count) requests of part01, \(events.messages)")
    }

    @Test func theStreamingOnceAdmissionPlaysAndSavesProgressThroughTheCoordinator() async throws {
        let server = try await Self.server(login: nil, proxied: false, first503: false)
        defer { server.stop() }
        let directory = URL.temporaryDirectory.appendingPathComponent("hls-once-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try FeedLibraryStore(url: directory.appendingPathComponent("library.sqlite"))
        let url = Self.playlistURL(server, proxied: false)
        _ = try await store.insert(FetchedFeed(feed: ParsedFeed(format: .rss, title: "HLS", episodes: [
            ParsedEpisode(identifier: "1", title: "Episode", media: ParsedMedia(url: url.absoluteString, size: 0))]),
            source: "https://example.test/feed", responseURL: URL(string: "https://example.test/feed")!, validator: nil, permanentRedirectURL: nil))
        let engine = Self.appEngine(root: directory.appendingPathComponent("cache"))
        let player = PlaybackCoordinator(store: store, engine: engine,
            streamingAccess: { _ in .init(needsStreaming: true, streamingAllowed: false) })
        do {
            try await player.select(episodeID: 1)
            #expect(player.phase == .awaitingStreamingConfirmation)
            try await player.play()
            try await wait { (player.sample?.positionMilliseconds ?? 0) >= 1_000 }
            #expect(player.phase == .playing)
            try await player.pause()
            #expect((try await store.episode(id: 1)?.userState.positionMilliseconds ?? 0) >= 1_000)
            try await player.stop(); try await store.close()
        } catch {
            engine.unload(); try? await store.close(); throw error
        }
    }
}
extension ApplicationPlaybackEngine {
    /// The AVPlayer engine the app's routing selected for the current item, if it chose AVPlayer.
    var avPlayer: AVPlayerPlaybackEngine? { selected as? AVPlayerPlaybackEngine }
}
#if !SWIFT_PACKAGE
private final class HLSRouteFixtures: NSObject {}
#endif
