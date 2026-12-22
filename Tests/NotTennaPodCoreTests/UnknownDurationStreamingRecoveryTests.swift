import AVFoundation
import Foundation
import Synchronization
import Testing
@testable import NotTennaPodCore

@MainActor @Suite(.serialized, .shortStreamingWaits)
struct UnknownDurationStreamingRecoveryTests {
    private var fixture: URL {
#if SWIFT_PACKAGE
        Bundle.module.url(forResource: "playback-unknown-duration", withExtension: "mp3", subdirectory: "Fixtures")!
#else
        Bundle(for: UnknownRecoveryFixtures.self).url(forResource: "playback-unknown-duration", withExtension: "mp3")!
#endif
    }

    /// A live stream (no length, no duration) through a proxy with a login: it drops while half of what was buffered is still
    /// to be heard. The person pauses then: nothing is consumed or lost. Resumed, the buffered audio is played out, and only
    /// then the stream reconnects, from its start, whatever the proxy settings have become since.
    @Test func aDroppedLiveStreamKeepsItsBufferThroughAPauseAndThenReconnects() async throws {
        let audio = try Data(contentsOf: fixture)
        let login = FeedCredentials(username: "stream", password: "saved")
        let began = ContinuousClock.now, requests = Mutex<[Duration]>([])
        let server = try await LoopbackHTTPServer.start { request in
            if request.headers["proxy-authorization"] != "Basic " + Data("proxy:saved".utf8).base64EncodedString() {
                return .init(status: 407, headers: ["Proxy-Authenticate": "Basic realm=\"recovery\""])
            }
            guard request.headers["authorization"] == login.authorization(utf8: false) else {
                return .init(status: 401, headers: ["WWW-Authenticate": "Basic realm=\"recovery\""])
            }
            let elapsed = began.duration(to: .now)
            requests.withLock { $0.append(elapsed) }
            // The first connections see a valid first third (ten seconds); the later live connection fresh media from its start.
            let body = elapsed < .seconds(8) ? Data(audio.prefix(audio.count / 3)) : audio
            return .init(headers: ["Content-Type": "audio/mpeg", "Transfer-Encoding": "chunked"],
                         body: Data("\(String(body.count, radix: 16))\r\n".utf8) + body + Data("\r\n".utf8), keepConnectionOpen: true)
        }
        defer { server.stop() }
        let client = Mutex(ProxyNetworkEnvironment.Client(configuration:
            PodcastProxy(kind: .http, host: "127.0.0.1", port: server.url.port!, username: "proxy", password: "saved")))
        let engine = AVPlayerPlaybackEngine(muted: true, credentials: { _ in login }, proxyClient: { client.withLock { $0 } })
        defer { engine.unload() }
        var failures: [String] = [], ended = false, resets: [Int32] = []
        engine.onEvent = {
            if case .failed(_, let message) = $0 { failures.append(message) }
            if case .ended = $0 { ended = true }
            if case .timelineReset(let reading) = $0 { resets.append(reading.sample.positionMilliseconds) }
        }
        func position() -> Int32 { engine.reading?.sample.positionMilliseconds ?? 0 }
        func wait(_ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(30)
            while !condition(), failures.isEmpty, !ended, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            try #require(failures.isEmpty && !ended && condition(), "\(failures), ended \(ended), at \(position()) ms")
        }
        PlaybackTestWaits.with(idleSeconds: 4) {
            engine.load(episode: .init(id: 1, details: .init(identifier: "live-recovery", title: "Live recovery",
                        media: .init(url: "http://live-recovery.invalid/media.mp3", size: 0))), generation: UUID(), positionMilliseconds: 0)
        }
        engine.play(commandID: UUID())
        try await wait { position() >= 1_000 }
        #expect(engine.reading?.sample.durationMilliseconds == -1)
        client.withLock { $0 = .init(configuration: .init(kind: .http, host: "unreachable.invalid", port: 1)) }
        try await wait { engine.nativeRelay?.snapshot.deferredRequests == 1 }
        engine.pause(commandID: UUID())
        let pausedAt = position()
        #expect(pausedAt < 9_000)
        try await Task.sleep(for: .seconds(1))
        #expect(engine.reading?.sample.status == .paused && abs(position() - pausedAt) < 250 && resets.isEmpty)
        engine.play(commandID: UUID())
        try await wait { !resets.isEmpty }
        #expect(resets[0] >= 9_000, "the buffered audio was played out before reconnecting: \(resets)")
        try await wait { position() >= 1_000 && position() < 5_000 }
        #expect(requests.withLock { $0.contains { $0 > .seconds(8) } })
    }
}
private final class UnknownRecoveryFixtures: NSObject {}
