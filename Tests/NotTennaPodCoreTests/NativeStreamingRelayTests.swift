import AVFoundation
import Foundation
import Synchronization
import Testing
@testable import NotTennaPodCore

@MainActor @Suite(.serialized) struct NativeStreamingRelayTests {
    private func fixture(_ name: String, extension ext: String, subdirectory: String? = nil) -> URL {
#if SWIFT_PACKAGE
        Bundle.module.url(forResource: name, withExtension: ext, subdirectory: subdirectory.map { "Fixtures/" + $0 } ?? "Fixtures")!
#else
        Bundle(for: NativeRelayFixtures.self).url(forResource: name, withExtension: ext, subdirectory: subdirectory)!
#endif
    }
    private func wait(_ predicate: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !predicate(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(predicate(), sourceLocation: sourceLocation)
    }
    /// Through the app's AVPlayer engine, the route the app uses for these items. A raw
    /// AVPlayer-on-relay variant was removed: it repeated these
    /// proxy and credential assertions one layer down without exercising an app route.
    @Test(arguments: [false, true]) func nativePlaybackUsesProxyForPlaylistAndOpenEndedMedia(playlist: Bool) async throws {
        try await playbackCase(playlist: playlist, speed: 1)
    }
    @Test func selectedNativeProxyPlaylistPlaybackAtOneAndAHalfSpeed() async throws {
        try await playbackCase(playlist: true, speed: 1.5)
    }
    /// An open-ended (live) stream behind an authenticated proxy at 1.5×, through the route the
    /// app selects for it. AVPlayer refuses every rate above 1× for an item of indefinite
    /// duration (rate-change reason SetRateFailed),
    /// so the app plays identified progressive streams through its processed engine instead.
    /// The earlier AVPlayer-only and raw-framework variants of this case asserted a speed the
    /// platform never provides for that item and exercised no route the app uses for it.
    @Test func applicationRoutePlaysOpenEndedProxiedStreamAtOneAndAHalfSpeed() async throws {
        let audio = try Data(contentsOf: fixture("playback-30sec", extension: "mp3"))
        let prefix = audio.prefix(audio.count * 3 / 4)
        let chunked = Data("\(String(prefix.count, radix: 16))\r\n".utf8) + prefix + Data("\r\n".utf8)
        let login = FeedCredentials(username: "media", password: "fixture")
        let proxy = try await LoopbackHTTPServer.start { request in
            guard request.headers["proxy-authorization"] == "Basic " + Data("proxy:fixture".utf8).base64EncodedString() else {
                return .init(status: 407, headers: ["Proxy-Authenticate": "Basic realm=\"relay\""])
            }
            guard request.headers["authorization"] == login.authorization(utf8: false) else { return .init(status: 403) }
            return .init(headers: ["Content-Type": "audio/mpeg", "Transfer-Encoding": "chunked"], body: chunked, keepConnectionOpen: true)
        }
        defer { proxy.stop() }
        let configuration = PodcastProxy(kind: .http, host: "127.0.0.1", port: proxy.url.port!, username: "proxy", password: "fixture")
        let root = URL.temporaryDirectory.appendingPathComponent("relay-app-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = ApplicationStreamRoute.engine(cacheDirectory: root, credentials: login, proxy: configuration)
        defer { engine.unload() }
        var failures: [String] = []
        engine.onEvent = { if case .failed(_, let message) = $0 { failures.append(message) } }
        engine.load(episode: .init(id: 1, details: .init(identifier: "open-ended", title: "Open-ended",
            media: .init(url: "http://native-source.invalid/live", size: 0))), generation: UUID(), positionMilliseconds: 0)
        try engine.setSpeed(1.5, commandID: UUID())
        engine.play(commandID: UUID())
        try await wait { (engine.reading?.sample.positionMilliseconds ?? 0) > 500 || !failures.isEmpty }
        try #require(failures.isEmpty, "\(failures)")
        #expect(engine.reading?.speed == 1.5 && engine.reading?.sample.status == .playing)
        let speed = try await ApplicationStreamRoute.measuredSpeed(engine)
        #expect(abs(speed - 1.5) <= 1.5 * 0.05, "measured playback speed \(speed)")
        engine.pause(commandID: UUID())
        #expect(engine.reading?.sample.status == .paused)
        #expect(failures.isEmpty, "\(failures)")
        let authenticated = proxy.requests.filter { $0.headers["proxy-authorization"] != nil }
        #expect(!authenticated.isEmpty)
        #expect(authenticated.allSatisfy { $0.path.hasPrefix("http://native-source.invalid/") && $0.headers["authorization"] != nil })
    }
    private func playbackCase(playlist: Bool, speed: Float) async throws {
        let audio = try Data(contentsOf: fixture("playback-30sec", extension: "mp3"))
        let index = fixture("index", extension: "m3u8", subdirectory: "StreamingHLS")
        let hls = try Dictionary(uniqueKeysWithValues: FileManager.default.contentsOfDirectory(at: index.deletingLastPathComponent(), includingPropertiesForKeys: nil).map { ($0.lastPathComponent, try Data(contentsOf: $0)) })
        let prefix = audio.prefix(audio.count * 3 / 4)
        let chunked = Data("\(String(prefix.count, radix: 16))\r\n".utf8) + prefix + Data("\r\n".utf8)
        let login = FeedCredentials(username: "media", password: "fixture")
        let proxy = try await LoopbackHTTPServer.start { request in
            guard request.headers["proxy-authorization"] == "Basic " + Data("proxy:fixture".utf8).base64EncodedString() else {
                return .init(status: 407, headers: ["Proxy-Authenticate": "Basic realm=\"relay\""])
            }
            guard request.headers["authorization"] == login.authorization(utf8: false) else { return .init(status: 403) }
            if playlist {
                let component = URL(string: request.path)!.lastPathComponent
                if component == "root" {
                    let index = String(decoding: hls["index.m3u8"]!, as: UTF8.self)
                        .replacingOccurrences(of: "#EXTM3U\n", with: "#EXTM3U\n#EXT-X-DEFINE:QUERYPARAM=\"directory\"\n")
                        .replacingOccurrences(of: "\npart", with: "\n{$directory}/part")
                    return .init(headers: ["Content-Type": "application/vnd.apple.mpegurl"], body: Data(index.utf8))
                }
                if let data = hls[component] { return .init(headers: ["Content-Type": "video/mp2t"], body: data) }
                return .init(status: 404)
            }
            return .init(headers: ["Content-Type": "audio/mpeg", "Transfer-Encoding": "chunked"], body: chunked, keepConnectionOpen: true)
        }
        defer { proxy.stop() }
        let configuration = PodcastProxy(kind: .http, host: "127.0.0.1", port: proxy.url.port!, username: "proxy", password: "fixture")
        let source = URL(string: "http://native-source.invalid/root?directory=segments")!
        let client = ProxyNetworkEnvironment.Client(configuration: configuration)
        // A playlist goes the app's way (identification, then AVPlayer on its address through the relay); an open-ended
        // stream on AVPlayer's own progressive route, the route for bytes identification leaves undecided.
        let root = URL.temporaryDirectory.appendingPathComponent("native-relay-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let routed = playlist ? HLSRouteTests.appEngine(root: root, login: login, proxy: configuration) : nil
        let direct = playlist ? nil : AVPlayerPlaybackEngine(muted: true, credentials: { _ in login }, proxyClient: { client })
        let engine: any PlaybackEngine = routed ?? direct!
        defer { engine.unload() }
        var failures: [String] = []
        engine.onEvent = { if case .failed(_, let message) = $0 { failures.append(message) } }
        engine.load(episode: .init(id: 1, details: .init(identifier: "native-relay", title: "Native relay", media: .init(url: source.absoluteString, size: 0))), generation: UUID(), positionMilliseconds: 0)
        try engine.setSpeed(speed, commandID: UUID())
        engine.play(commandID: UUID())
        do {
            try await wait { (engine.reading?.sample.positionMilliseconds ?? 0) > 500 || !failures.isEmpty }
        } catch {
            print("Selected playback timeout: \(Self.diagnostics(routed?.avPlayer?.nativePlayer ?? direct?.nativePlayer)) reading=\(String(describing: engine.reading))")
            throw error
        }
        #expect(failures.isEmpty, "\(failures)")
        #expect((engine.reading?.sample.positionMilliseconds ?? 0) > 500)
        engine.pause(commandID: UUID())
        #expect(engine.reading?.sample.status == .paused)
        let authenticated = proxy.requests.filter { $0.headers["proxy-authorization"] != nil }
        #expect(authenticated.allSatisfy { $0.path.hasPrefix("http://native-source.invalid/") && $0.headers["authorization"] != nil })
        if playlist { #expect(authenticated.contains { $0.path.hasSuffix(".ts") }) }
    }
    private static func diagnostics(_ player: AVPlayer?) -> String {
        guard let player, let item = player.currentItem else { return "no current item" }
        return "time=\(player.currentTime().seconds) rate=\(player.rate) defaultRate=\(player.defaultRate) " +
            "control=\(player.timeControlStatus.rawValue) reason=\(String(describing: player.reasonForWaitingToPlay)) " +
            "status=\(item.status.rawValue) duration=\(item.duration.seconds) fast=\(item.canPlayFastForward) " +
            "slow=\(item.canPlaySlowForward) ranges=\(item.loadedTimeRanges) seekable=\(item.seekableTimeRanges) " +
            "error=\(String(describing: item.error))"
    }
    @Test func playlistRedirectResolvesRelativeResourcesAtFinalURLAndStripsForeignLogin() async throws {
        let login = FeedCredentials(username: "private", password: "fixture")
        let proxy = try await LoopbackHTTPServer.start { request in
            if request.path == "http://original.invalid/start" {
                #expect(request.headers["authorization"] != nil)
                return .init(status: 302, headers: ["Location": "http://foreign.invalid/path/index.m3u8"])
            }
            #expect(request.headers["authorization"] == nil)
            if request.path.hasSuffix("index.m3u8") { return .init(headers: ["Content-Type": "application/vnd.apple.mpegurl"], body: Data("#EXTM3U\n#EXTINF:2,\npart.ts\n#EXT-X-ENDLIST\n".utf8)) }
            return .init(body: Data("foreign-media".utf8))
        }
        defer { proxy.stop() }
        let relay = try await NativeStreamingRelay.start(url: URL(string: "http://original.invalid/start")!, playlist: true,
            proxy: .init(kind: .http, host: "127.0.0.1", port: proxy.url.port!), credentials: login)
        defer { relay.cancel() }
        let (data, _) = try await URLSession.shared.data(from: relay.url)
        let address = try #require(String(decoding: data, as: UTF8.self).components(separatedBy: "\n").first { $0.hasPrefix("http") })
        let (media, _) = try await URLSession.shared.data(from: URL(string: address)!)
        #expect(media == Data("foreign-media".utf8))
        #expect(proxy.requests.last?.path == "http://foreign.invalid/path/part.ts")
    }
    @Test func cancellationClosesListenerAndPendingUpstreamRequest() async throws {
        let proxy = try await LoopbackHTTPServer.start { _ in nil }
        defer { proxy.stop() }
        let relay = try await NativeStreamingRelay.start(url: URL(string: "http://held.invalid/audio")!, playlist: false,
            proxy: .init(kind: .http, host: "127.0.0.1", port: proxy.url.port!))
        let pending = Task { try await URLSession.shared.data(from: relay.url) }
        try await wait { !proxy.requests.isEmpty }
        relay.cancel()
        await #expect(throws: (any Error).self) { _ = try await pending.value }
        await #expect(throws: (any Error).self) { _ = try await URLSession.shared.data(from: relay.url) }
    }
    @Test(arguments: [404, 416, 503]) func upstreamHTTPFailureRemainsRequestScopedAndPreservesResponse(status: Int) async throws {
        let failures = Mutex<[String]>([]), count = Mutex(0)
        let proxy = try await LoopbackHTTPServer.start { request in
            #expect(request.headers["range"] == "bytes=256-511")
            #expect(request.headers["if-range"] == "\"episode-v1\"")
            let first = count.withLock { $0 += 1; return $0 == 1 }
            if first {
                var headers = ["Content-Type": "text/plain"]
                if status == 416 { headers["Content-Range"] = "bytes */128" }
                if status == 503 { headers["Retry-After"] = "2" }
                return .init(status: status, headers: headers, body: Data("upstream response".utf8))
            }
            return .init(status: 206, headers: ["Content-Range": "bytes 256-511/1024", "ETag": "\"episode-v1\""],
                         body: Data(repeating: 42, count: 256))
        }
        defer { proxy.stop() }
        let relay = try await NativeStreamingRelay.start(url: URL(string: "http://retry.invalid/segment")!, playlist: false,
            proxy: .init(kind: .http, host: "127.0.0.1", port: proxy.url.port!),
            onFailure: { error in failures.withLock { $0.append(error.localizedDescription) } })
        defer { relay.cancel() }
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: relay.url)
        request.setValue("bytes=256-511", forHTTPHeaderField: "Range")
        request.setValue("\"episode-v1\"", forHTTPHeaderField: "If-Range")
        let (body, response) = try await session.data(for: request)
        let http = try #require(response as? HTTPURLResponse)
        #expect(http.statusCode == status && body == Data("upstream response".utf8))
        #expect(http.value(forHTTPHeaderField: "Content-Range") == (status == 416 ? "bytes */128" : nil))
        #expect(http.value(forHTTPHeaderField: "Retry-After") == (status == 503 ? "2" : nil))
        let (retry, retriedResponse) = try await session.data(for: request)
        let retried = try #require(retriedResponse as? HTTPURLResponse)
        #expect(retried.statusCode == 206 && retry == Data(repeating: 42, count: 256))
        #expect(retried.value(forHTTPHeaderField: "Content-Range") == "bytes 256-511/1024")
        #expect(retried.value(forHTTPHeaderField: "ETag") == "\"episode-v1\"")
        #expect(failures.withLock { $0.isEmpty })
        #expect(proxy.requests.count == 2)
    }
    @Test(arguments: [false, true]) func retiredNativeRequestCancelsUpstreamWithoutFailingPlayback(beforeHeaders: Bool) async throws {
        let requests = Mutex(0), failures = Mutex<[String]>([])
        let proxy = try await LoopbackHTTPServer.start { _ in
            let number = requests.withLock { $0 += 1; return $0 }
            if number > 1 { return .init(body: Data("replacement".utf8)) }
            if beforeHeaders { return nil }
            let prefix = Data(repeating: 65, count: 128 * 1024)
            return .init(headers: ["Transfer-Encoding": "chunked"],
                body: Data("\(String(prefix.count, radix: 16))\r\n".utf8) + prefix + Data("\r\n".utf8), keepConnectionOpen: true)
        }
        defer { proxy.stop() }
        let relay = try await NativeStreamingRelay.start(url: URL(string: "http://held.invalid/audio")!, playlist: false,
            proxy: .init(kind: .http, host: "127.0.0.1", port: proxy.url.port!),
            onFailure: { error in failures.withLock { $0.append(error.localizedDescription) } })
        defer { relay.cancel() }
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let pending = Task { try await session.data(from: relay.url) }
        try await wait { requests.withLock { $0 == 1 } }
        pending.cancel()
        await #expect(throws: (any Error).self) { _ = try await pending.value }
        let (replacement, _) = try await session.data(from: relay.url)
        #expect(replacement == Data("replacement".utf8))
        #expect(failures.withLock { $0.isEmpty })
    }
    @Test func playlistVariablesAbsoluteAndAttributeReferencesKeepNativeTags() throws {
        let source = """
        #EXTM3U
        #EXT-X-DEFINE:NAME="folder",VALUE="audio"
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="audio",NAME="Spoken, stereo",URI="{$folder}/alt.m3u8"
        #EXT-X-STREAM-INF:BANDWIDTH=100000,AUDIO="audio"
        https://cdn.invalid/main.m3u8
        #EXT-X-KEY:METHOD=AES-128,URI="../key"
        #EXT-X-MAP:URI="init.mp4",BYTERANGE="128@0"
        """
        var addresses: [(String, Bool)] = []
        let result = try HLSRelayPlaylist.rewrite(Data(source.utf8), base: URL(string: "https://podcast.invalid/path/master.m3u8")!) { url, playlist, variables in
            addresses.append((url.absoluteString, playlist)); #expect(variables["folder"] == "audio")
            return URL(string: "http://127.0.0.1:9000/resource/\(addresses.count)")!
        }
        #expect(addresses.map(\.0) == ["https://podcast.invalid/path/audio/alt.m3u8", "https://cdn.invalid/main.m3u8", "https://podcast.invalid/key", "https://podcast.invalid/path/init.mp4"])
        #expect(addresses.map(\.1) == [true,true,false,false])
        #expect(String(decoding: result, as: UTF8.self).contains("NAME=\"Spoken, stereo\""))
        #expect(String(decoding: result, as: UTF8.self).contains("BYTERANGE=\"128@0\""))
    }
    @Test func livePlaylistRoutesStayStableAndOldSegmentsRemainAvailable() async throws {
        let sequence = Mutex(0)
        let proxy = try await LoopbackHTTPServer.start { request in
            let url = URL(string: request.path)!
            if url.path == "/index.m3u8" {
                let start = sequence.withLock { let value = $0; $0 += 1024; return value }
                let body = "#EXTM3U\n#EXT-X-TARGETDURATION:2\n#EXT-X-MEDIA-SEQUENCE:\(start)\n" +
                    (start..<(start + 1024)).map { "#EXTINF:2,\nsegment\($0).ts\n" }.joined()
                return .init(headers: ["Content-Type": "application/vnd.apple.mpegurl"], body: Data(body.utf8))
            }
            return .init(body: Data(url.path.utf8))
        }
        defer { proxy.stop() }
        let relay = try await NativeStreamingRelay.start(url: URL(string: "http://live.invalid/index.m3u8")!, playlist: true,
            proxy: .init(kind: .http, host: "127.0.0.1", port: proxy.url.port!))
        defer { relay.cancel() }
        let (first, _) = try await URLSession.shared.data(from: relay.url)
        let original = try #require(String(decoding: first, as: UTF8.self).components(separatedBy: "\n").first { $0.hasPrefix("http") })
        _ = try await URLSession.shared.data(from: relay.url)
        let (oldSegment, _) = try await URLSession.shared.data(from: URL(string: original)!)
        #expect(oldSegment == Data("/segment0.ts".utf8))
        sequence.withLock { $0 = 0 }
        let (repeated, _) = try await URLSession.shared.data(from: relay.url)
        #expect(repeated == first)
        var blockingReload = URLComponents(url: relay.url, resolvingAgainstBaseURL: false)!
        blockingReload.queryItems = [.init(name: "_HLS_msn", value: "2048"), .init(name: "_HLS_part", value: "3")]
        _ = try await URLSession.shared.data(from: blockingReload.url!)
        #expect(proxy.requests.last?.path == "http://live.invalid/index.m3u8?_HLS_msn=2048&_HLS_part=3")
    }
    @Test func changedOrForeignPlaybackRoutesCannotRequestUpstreamMedia() async throws {
        let failures = Mutex<[String]>([])
        let proxy = try await LoopbackHTTPServer.start { _ in .init(body: Data("authorized".utf8)) }
        defer { proxy.stop() }
        let relay = try await NativeStreamingRelay.start(url: URL(string: "http://private.invalid/audio")!, playlist: false,
            proxy: .init(kind: .http, host: "127.0.0.1", port: proxy.url.port!),
            onFailure: { error in failures.withLock { $0.append(error.localizedDescription) } })
        defer { relay.cancel() }
        var changed = relay.url.deletingLastPathComponent()
        let foreignRoute = try NativeRelayRoute().encode(.init(url: URL(string: "http://other.invalid/audio")!, playlist: false, variables: [:]))
        changed.appendPathComponent(foreignRoute)
        await #expect(throws: (any Error).self) { _ = try await URLSession.shared.data(from: changed) }
        let pieces = relay.url.lastPathComponent.split(separator: ".")
        let forged = Data(#"{"url":"http://other.invalid/audio","playlist":false,"variables":{}}"#.utf8)
            .base64EncodedString().replacingOccurrences(of: "=", with: "")
        changed = relay.url.deletingLastPathComponent().appendingPathComponent(forged + "." + pieces[1] + ".media")
        await #expect(throws: (any Error).self) { _ = try await URLSession.shared.data(from: changed) }
        #expect(proxy.requests.isEmpty)
        let (allowed, _) = try await URLSession.shared.data(from: relay.url)
        #expect(allowed == Data("authorized".utf8))
        #expect(failures.withLock { $0.isEmpty })
    }
    @Test func encryptedMultivariantHLSUsesProxyForRotatingKeysRangesAndSeek() async throws {
        let folder = fixture("master", extension: "m3u8", subdirectory: "StreamingHLSAES").deletingLastPathComponent()
        let contents = try Dictionary(uniqueKeysWithValues: FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).map { ($0.lastPathComponent, try Data(contentsOf: $0)) })
        let login = FeedCredentials(username: "publisher", password: "fixture")
        let proxy = try await LoopbackHTTPServer.start { request in
            guard request.headers["proxy-authorization"] == "Basic " + Data("proxy:fixture".utf8).base64EncodedString() else {
                return .init(status: 407, headers: ["Proxy-Authenticate": "Basic realm=\"encrypted-HLS\""])
            }
            let url = URL(string: request.path)!
            #expect(request.headers["authorization"] == (url.host == "master.invalid" ? login.authorization(utf8: false) : nil))
            let name = url.lastPathComponent == "alternate.m3u8" ? "variant.m3u8" : url.lastPathComponent
            guard let data = contents[name] else { return .init(status: 404) }
            var headers = ["Content-Type": name.hasSuffix("m3u8") ? "application/vnd.apple.mpegurl" : "application/octet-stream", "Accept-Ranges": "bytes"]
            if let range = request.headers["range"], range.hasPrefix("bytes=") {
                let parts = range.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
                guard parts.count == 2, let start = Int(parts[0]), start >= 0, start < data.count else { return .init(status: 416) }
                let end = min(Int(parts[1]) ?? (data.count - 1), data.count - 1)
                guard end >= start else { return .init(status: 416) }
                headers["Content-Range"] = "bytes \(start)-\(end)/\(data.count)"
                return .init(status: 206, headers: headers, body: data.subdata(in: start..<(end + 1)))
            }
            return .init(headers: headers, body: data)
        }
        defer { proxy.stop() }
        let root = URL.temporaryDirectory.appendingPathComponent("encrypted-hls-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = HLSRouteTests.appEngine(root: root, login: login,
            proxy: .init(kind: .http, host: "127.0.0.1", port: proxy.url.port!, username: "proxy", password: "fixture"))
        defer { engine.unload() }
        var failures: [String] = []
        engine.onEvent = { if case .failed(_, let message) = $0 { failures.append(message) } }
        engine.load(episode: .init(id: 1, details: .init(identifier: "encrypted-HLS", title: "Encrypted HLS", media: .init(url: "http://master.invalid/master.m3u8", size: 0))), generation: UUID(), positionMilliseconds: 0)
        engine.play(commandID: UUID())
        try await wait { (engine.reading?.sample.positionMilliseconds ?? 0) > 500 || !failures.isEmpty }
        try #require(failures.isEmpty, "\(failures)")
        engine.seek(to: 5000, commandID: UUID())
        try await wait { (engine.reading?.sample.positionMilliseconds ?? 0) > 5500 || !failures.isEmpty }
        #expect(failures.isEmpty, "\(failures)")
        #expect((engine.reading?.sample.positionMilliseconds ?? 0) > 5500)
        let delivered = proxy.requests.filter { $0.headers["proxy-authorization"] != nil }
        #expect(delivered.contains { $0.path.hasSuffix("/assets/key-a.bin") })
        #expect(delivered.contains { $0.path.hasSuffix("/assets/key-b.bin") })
        #expect(delivered.contains { $0.path.hasSuffix("/assets/media.bin") && $0.headers["range"] != nil })
        engine.pause(commandID: UUID())
        #expect(engine.reading?.sample.status == .paused)
    }
    // MARK: The playlist route resumes a segment only within the same representation

    /// A segment's bytes (64 KiB), and another version of the same length.
    nonisolated static let segment = Data((0..<65_536).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 >> 8) })
    nonisolated static let otherVersion = Data(segment.map { $0 ^ 0xA5 })
    nonisolated static let half = segment.count / 2
    /// Half the segment under its full Content-Length (with `headers` besides), then the connection closes.
    nonisolated static func cutOff(etag: String?, headers extra: [String: String] = [:]) -> LoopbackHTTPServer.Response {
        var headers = ["Content-Type": "video/mp2t", "Content-Length": "\(segment.count)"].merging(extra) { $1 }
        if let etag { headers["ETag"] = etag }
        return .init(headers: headers, body: segment.prefix(half))
    }
    /// A range from `from` to the segment's end under its full Content-Length, without a validator: half the segment's
    /// length of its bytes, then the connection closes.
    nonisolated static func cutOffRange(from: Int) -> LoopbackHTTPServer.Response {
        .init(status: 206, headers: ["Content-Type": "video/mp2t", "Content-Range": "bytes \(from)-\(segment.count - 1)/\(segment.count)",
                                     "Content-Length": "\(segment.count - from)"], body: Data(segment[from..<(from + half)]))
    }
    /// A chunked body whose one chunk announces the whole segment but holds only its first half: the connection then
    /// closes after 250 ms (in the middle of the chunk, as a network cut-off does; URLSession takes a close between
    /// chunks as the body's end), or with `silent`, stays open.
    nonisolated static func chunkedCutOff(etag: String?, silent: Bool = false) -> LoopbackHTTPServer.Response {
        var headers = ["Content-Type": "video/mp2t", "Transfer-Encoding": "chunked"]
        if let etag { headers["ETag"] = etag }
        let chunk = Data("\(String(segment.count, radix: 16))\r\n".utf8) + segment.prefix(half)
        return silent ? .init(headers: headers, body: chunk, keepConnectionOpen: true)
            : .init(headers: headers, body: chunk, pace: chunk.count, paceIntervalMilliseconds: 250)
    }
    /// A 206 of `bytes` from the request's range start (or `from`), reporting `last` and `total` (the true ones by default).
    nonisolated static func partial(_ request: LoopbackHTTPServer.Request, of bytes: Data = segment, etag: String?,
                                    headers extra: [String: String] = [:], from: Int? = nil, last: Int? = nil,
                                    total: Int? = nil) -> LoopbackHTTPServer.Response {
        let from = from ?? request.headers["range"].flatMap { Int($0.dropFirst(6).split(separator: "-")[0]) } ?? 0
        let last = last ?? bytes.count - 1
        var headers = ["Content-Type": "video/mp2t", "Content-Range": "bytes \(from)-\(last)/\(total ?? bytes.count)"].merging(extra) { $1 }
        if let etag { headers["ETag"] = etag }
        return .init(status: 206, headers: headers, body: Data(bytes[from...last]))
    }
    nonisolated static func whole(_ bytes: Data, etag: String?) -> LoopbackHTTPServer.Response {
        var headers = ["Content-Type": "video/mp2t"]
        if let etag { headers["ETag"] = etag }
        return .init(headers: headers, body: bytes)
    }

    /// What AVPlayer receives of the one segment of a playlist through the relay's playlist route (until the response
    /// ends or fails), the segment requests the upstream saw and the relay's reported failures. `answer` serves the
    /// segment by its request number (1 for the first); AVPlayer asks for `range` of it, or the whole.
    private func relayedSegment(range: String? = nil, _ answer: @escaping @Sendable (Int, LoopbackHTTPServer.Request) -> LoopbackHTTPServer.Response?)
        async throws -> (received: Data, failed: Bool, requests: [LoopbackHTTPServer.Request], failures: [String]) {
        let attempts = Mutex(0)
        let proxy = try await LoopbackHTTPServer.start { request in
            guard request.path.hasSuffix("segment.ts") else {
                return .init(headers: ["Content-Type": "application/vnd.apple.mpegurl"],
                             body: Data("#EXTM3U\n#EXT-X-TARGETDURATION:2\n#EXTINF:2,\nsegment.ts\n#EXT-X-ENDLIST\n".utf8))
            }
            return answer(attempts.withLock { $0 += 1; return $0 }, request)
        }
        defer { proxy.stop() }
        let failures = Mutex<[String]>([])
        let relay = try await PlaybackTestWaits.with(idleSeconds: 2, retryWait: { _ in }) {
            try await NativeStreamingRelay.start(url: URL(string: "http://segments.invalid/index.m3u8")!, playlist: true,
                proxy: .init(kind: .http, host: "127.0.0.1", port: proxy.url.port!),
                onFailure: { error in failures.withLock { $0.append(error.localizedDescription) } })
        }
        defer { relay.cancel() }
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let (playlist, _) = try await session.data(from: relay.url)
        let address = try #require(String(decoding: playlist, as: UTF8.self).components(separatedBy: "\n").first { $0.hasPrefix("http") })
        var received = Data(), failed = false
        do {
            var request = URLRequest(url: URL(string: address)!)
            request.setValue(range, forHTTPHeaderField: "Range")
            let (bytes, _) = try await session.bytes(for: request)
            for try await byte in bytes { received.append(byte) }
        } catch { failed = true }
        return (received, failed, proxy.requests.filter { $0.path.hasSuffix("segment.ts") }, failures.withLock { $0 })
    }
    /// The transfer failed once, after `requests` requests of the segment, and AVPlayer received only bytes of the segment
    /// (from `from`) it started, none past the cut-off.
    private func expectFailedWithoutSplicing(_ result: (received: Data, failed: Bool, requests: [LoopbackHTTPServer.Request], failures: [String]),
                                             from: Int = 0, requests: Int = 2, sourceLocation: SourceLocation = #_sourceLocation) {
        let segment = Self.segment.dropFirst(from)
        #expect(result.failed && result.failures.count == 1, "failed \(result.failed), \(result.failures)", sourceLocation: sourceLocation)
        #expect(result.received.count <= Self.half && segment.starts(with: result.received),
                "\(result.received.count) bytes received, \(segment.starts(with: result.received) ? "all" : "not all") of the segment",
                sourceLocation: sourceLocation)
        #expect(result.requests.count == requests, "\(result.requests.map { $0.headers["range"] ?? "whole" })", sourceLocation: sourceLocation)
    }
    private func expectWholeSegment(_ result: (received: Data, failed: Bool, requests: [LoopbackHTTPServer.Request], failures: [String]),
                                    from: Int = 0, sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(!result.failed && result.failures.isEmpty, "\(result.failures)", sourceLocation: sourceLocation)
        #expect(result.received == Self.segment.dropFirst(from), "\(result.received.count) bytes", sourceLocation: sourceLocation)
        #expect(result.requests.count >= 2 && result.requests.dropFirst().allSatisfy { ($0.headers["range"] ?? "").hasPrefix("bytes=") },
                "\(result.requests.map { $0.headers["range"] ?? "whole" })", sourceLocation: sourceLocation)
    }

    /// Cut off once; the upstream answers the resume (`If-Range` the first entity tag) with the whole of a changed
    /// segment of the same length: the transfer fails, and nothing of the new version follows the relayed bytes.
    @Test func aResumeAnsweredWholeWithAnotherEntityTagFailsWithoutSplicing() async throws {
        let result = try await relayedSegment { attempt, _ in
            attempt == 1 ? Self.cutOff(etag: "\"v1\"") : Self.whole(Self.otherVersion, etag: "\"v2\"")
        }
        expectFailedWithoutSplicing(result)
        #expect(result.requests.last?.headers["if-range"] == "\"v1\"")
    }
    /// Cut off once; the resume is answered with the range of another version: another entity tag, or another total.
    @Test(arguments: [("\"v2\"", 0), ("\"v1\"", 100)])
    func aResumeAnsweredWithTheRangeOfAnotherVersionFailsWithoutSplicing(change: (etag: String, longer: Int)) async throws {
        let result = try await relayedSegment { attempt, request in
            attempt == 1 ? Self.cutOff(etag: "\"v1\"")
                : Self.partial(request, of: Self.otherVersion, etag: change.etag, total: Self.segment.count + change.longer)
        }
        expectFailedWithoutSplicing(result)
    }
    /// Cut off once; the resume is answered at the right offset but ends a byte early: the transfer fails there.
    @Test func aResumeAnsweredWithTheWrongExtentFails() async throws {
        let result = try await relayedSegment { attempt, request in
            attempt == 1 ? Self.cutOff(etag: "\"v1\"") : Self.partial(request, etag: "\"v1\"", last: Self.segment.count - 2)
        }
        expectFailedWithoutSplicing(result)
    }
    /// Control: cut off once; the resume is answered with the matching range: AVPlayer receives the segment itself.
    @Test func aResumeAnsweredWithTheMatchingRangeRelaysTheSegment() async throws {
        let result = try await relayedSegment { attempt, request in
            attempt == 1 ? Self.cutOff(etag: "\"v1\"") : Self.partial(request, etag: "\"v1\"")
        }
        expectWholeSegment(result)
        #expect(result.requests.last?.headers["if-range"] == "\"v1\"")
        #expect(result.requests.last?.headers["range"]?.hasSuffix("-\(Self.segment.count - 1)") == true)
    }
    /// Control: cut off once; the upstream ignores the range and answers the whole segment with the same strong entity
    /// tag: the relay passes over the bytes already relayed, and AVPlayer receives the segment itself.
    @Test func aResumeAnsweredWholeWithTheSameEntityTagRelaysTheSegment() async throws {
        let result = try await relayedSegment { attempt, _ in
            attempt == 1 ? Self.cutOff(etag: "\"v1\"") : Self.whole(Self.segment, etag: "\"v1\"")
        }
        expectWholeSegment(result)
    }
    /// Control: a strong Last-Modified date (the response's Date five minutes later) is a validator too: the resume sends
    /// it as `If-Range` and continues only when the answer repeats it; an answer with another date fails.
    @Test(arguments: [false, true]) func aResumeUnderAStrongDateContinuesOnlyTheSameDate(changed: Bool) async throws {
        let modified = "Sun, 01 Nov 2026 10:00:00 GMT"
        let dated = ["Last-Modified": modified, "Date": "Sun, 01 Nov 2026 10:05:00 GMT"]
        let result = try await relayedSegment { attempt, request in
            attempt == 1 ? Self.cutOff(etag: nil, headers: dated)
                : changed ? Self.partial(request, of: Self.otherVersion, etag: nil, headers: ["Last-Modified": "Sun, 01 Nov 2026 10:04:00 GMT",
                                                                                            "Date": "Sun, 01 Nov 2026 10:09:00 GMT"])
                : Self.partial(request, etag: nil, headers: dated)
        }
        if changed { expectFailedWithoutSplicing(result) } else { expectWholeSegment(result) }
        #expect(result.requests.last?.headers["if-range"] == modified)
        #expect(result.requests.last?.headers["range"] == "bytes=\(Self.half)-\(Self.segment.count - 1)")
    }
    /// The first answer of a segment without a validator: half the segment under its Content-Length, a chunked half, or a
    /// range from byte 1000 (AVPlayer asked for `bytes=1000-`).
    enum UnvalidatedFirst: String, CaseIterable, Sendable { case length, chunked, range }
    /// What the upstream would answer a resume with: another version's range (from where the relay asks, or from the
    /// cut-off), the relayed bytes' own range, a range or a whole answer of another version that ends at the cut-off (the
    /// representation shrank to the bytes relayed), or the whole of another version or of the segment itself.
    enum UnvalidatedResume: String, CaseIterable, Sendable {
        case otherRange, otherRangeFromTheCutOff, sameRange, shorterRange, otherWhole, sameWhole, shorterWhole
    }
    /// Without a validator, no answer can show that it continues the bytes already relayed (for example,
    /// another version's range of the same length; an unknown length resumed by a shorter answer, whose end falls at the
    /// cut-off). So a segment cut off after bytes were relayed fails there, without another request, whatever the
    /// upstream would answer, even the same bytes again: a Content-Length body stays short, a chunked one ends inside a
    /// chunk, and nothing follows the relayed bytes.
    @Test(arguments: UnvalidatedFirst.allCases, UnvalidatedResume.allCases)
    func aSegmentWithoutAValidatorCutOffAfterRelayedBytesFails(first: UnvalidatedFirst, resume: UnvalidatedResume) async throws {
        let start = first == .range ? 1000 : 0, cut = start + Self.half
        let result = try await relayedSegment(range: first == .range ? "bytes=\(start)-" : nil) { attempt, request in
            guard attempt > 1 else {
                switch first {
                case .length: return Self.cutOff(etag: nil)
                case .chunked: return Self.chunkedCutOff(etag: nil)
                case .range: return Self.cutOffRange(from: start)
                }
            }
            switch resume {
            case .otherRange: return Self.partial(request, of: Self.otherVersion, etag: nil)
            case .otherRangeFromTheCutOff: return Self.partial(request, of: Self.otherVersion, etag: nil, from: cut)
            case .sameRange: return Self.partial(request, etag: nil)
            case .shorterRange: return Self.partial(request, of: Self.otherVersion.prefix(cut), etag: nil, from: start)
            case .otherWhole: return Self.whole(Self.otherVersion, etag: nil)
            case .sameWhole: return Self.whole(Self.segment, etag: nil)
            case .shorterWhole: return Self.whole(Self.otherVersion.prefix(cut), etag: nil)
            }
        }
        expectFailedWithoutSplicing(result, from: start, requests: 1)
    }
    /// A chunked segment resumed under its entity tag by a whole answer shorter than the bytes already relayed fails: the
    /// answer can't be the representation they came from.
    @Test func aChunkedSegmentResumedWholeShorterThanTheBytesRelayedFails() async throws {
        let result = try await relayedSegment { attempt, _ in
            attempt == 1 ? Self.chunkedCutOff(etag: "\"v1\"") : Self.whole(Self.segment.prefix(Self.half / 2), etag: "\"v1\"")
        }
        expectFailedWithoutSplicing(result)
    }
    /// A chunked segment (no Content-Length) cut off once, or silent past the idle limit (2 s here) once, is resumed with
    /// an open-ended range from the bytes relayed, and AVPlayer receives the segment itself, chunked.
    @Test(arguments: [false, true]) func aChunkedSegmentInterruptedOnceIsResumed(silent: Bool) async throws {
        let result = try await relayedSegment { attempt, request in
            attempt == 1 ? Self.chunkedCutOff(etag: "\"v1\"", silent: silent) : Self.partial(request, etag: "\"v1\"")
        }
        expectWholeSegment(result)
        #expect(result.requests.last?.headers["range"] == "bytes=\(Self.half)-")
        #expect(result.requests.last?.headers["if-range"] == "\"v1\"")
    }
    /// Control: a chunked segment with an entity tag cut off on every request ends in one failure, after the relay's
    /// retries (Media3's three).
    @Test func aChunkedSegmentCutOffOnEveryRequestFailsOnce() async throws {
        let result = try await relayedSegment { _, _ in Self.chunkedCutOff(etag: "\"v1\"") }
        #expect(result.failed && result.failures.count == 1, "\(result.failures)")
        #expect(Self.segment.starts(with: result.received) && result.received.count <= Self.half)
        #expect(result.requests.count == 4, "\(result.requests.map { $0.headers["range"] ?? "whole" })")
    }
}
#if !SWIFT_PACKAGE
private final class NativeRelayFixtures: NSObject {}
#endif

/// The application's playback selection with only the audio-session driver injected: remote
/// progressive media that the app identifies (MP3, AAC, FLAC, Ogg, …), including open-ended
/// live streams, plays through the processed engine; playlists use AVPlayer.
@MainActor enum ApplicationStreamRoute {
    static func engine(cacheDirectory: URL, credentials: FeedCredentials?,
                       proxy: PodcastProxy = PodcastProxy()) -> ApplicationPlaybackEngine {
        let factories = PCMPlaybackFactory(cacheDirectory: cacheDirectory,
            makeTransport: { NativeSampleBufferTransport(muted: true) })
        let client = ProxyNetworkEnvironment.Client(configuration: proxy)
        let engine = ApplicationPlaybackEngine(muted: true, source: AVPlayerPlaybackEngine.mediaURL, localAccess: nil,
            credentials: { _ in credentials }, proxyClient: { client }, userAgent: "AntennaPod/test", factories: factories,
            makePCMEngine: { factory, url in
                PCMPlaybackEngine(driver: PCMPlaybackEngineTests.Driver(), resolveFactory: { _, _ in factory }, source: { _ in url })
            })
        // The app's PlaybackCoordinator always binds listening statistics.
        engine.bindStatistics(lastPlayed: { _ in 0 }, synchronize: { _ in })
        return engine
    }

    /// Media seconds heard per wall-clock second over `window`, measured while audio is heard.
    static func measuredSpeed(_ engine: ApplicationPlaybackEngine, window: Duration = .seconds(2)) async throws -> Double {
        let start = ContinuousClock.now
        let first = try #require(engine.reading?.sample.positionMilliseconds)
        try await Task.sleep(for: window)
        let last = try #require(engine.reading?.sample.positionMilliseconds)
        let wall = ContinuousClock.now - start
        let seconds = Double(wall.components.seconds) + Double(wall.components.attoseconds) / 1e18
        return Double(last - first) / 1000 / seconds
    }
}
