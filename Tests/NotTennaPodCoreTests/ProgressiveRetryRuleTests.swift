import AVFoundation
import Foundation
import Synchronization
import Testing
@testable import NotTennaPodCore

/// AVPlayer's progressive source retries a failed transfer by Media3's rule, the one the processed path applies
/// (`PlaybackLoadRetryPolicy`, causes classified by `PCMSourceRetry.causes`), and waits each delay through
/// `PlaybackHTTPWaits.retryWait`: nothing is requested before a wait ends, and nothing after the source is cancelled.
@MainActor @Suite(.serialized) struct ProgressiveRetryRuleTests {
    /// Records each requested retry delay and holds it until the test releases it.
    final class Gate: Sendable {
        private struct State { var delays: [Int64] = []; var held: [UUID: CheckedContinuation<Void, any Error>] = [:] }
        private let state = Mutex(State())
        var delays: [Int64] { state.withLock { $0.delays } }
        var holding: Int { state.withLock { $0.held.count } }
        var wait: PCMSourceRetry.Sleep {
            { [self] milliseconds in
                let id = UUID()
                try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { continuation in
                        let cancelled = state.withLock { state in
                            state.delays.append(milliseconds)
                            if Task.isCancelled { return true }
                            state.held[id] = continuation; return false
                        }
                        if cancelled { continuation.resume(throwing: CancellationError()) }
                    }
                } onCancel: {
                    state.withLock { $0.held.removeValue(forKey: id) }?.resume(throwing: CancellationError())
                }
            }
        }
        func release() {
            let held = state.withLock { state in defer { state.held = [:] }; return Array(state.held.values) }
            for continuation in held { continuation.resume() }
        }
    }

    private func until(_ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while !(await condition()), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(await condition())
    }

    /// A player loading the source, so its resource loader asks for bytes.
    private func play(_ source: ProgressiveHTTPMediaSource) -> AVPlayer {
        let player = AVPlayer(playerItem: AVPlayerItem(asset: source.asset))
        player.isMuted = true
        return player
    }

    /// Which HTTP failures are retried. With one retry allowed, a retried failure costs one more request before the
    /// source fails; one that is not retried fails after the first. Media3 retries every HTTP failure but an invalid
    /// position (416). A proxy that rejects the saved login (407 after the one challenge, two requests) is retried once
    /// more, as on the processed path and on Android.
    @Test(arguments: [("403", 2), ("404", 2), ("500", 2), ("503", 2), ("416", 1), ("407", 3)])
    func anHTTPFailureIsRetriedByMedia3sRule(failure: String, requests: Int) async throws {
        let server = try await LoopbackHTTPServer.start { _ in
            failure == "407" ? .init(status: 407, headers: ["Proxy-Authenticate": "Basic realm=\"rule\""], body: Data())
                : .init(status: Int(failure)!, body: Data())
        }
        defer { server.stop() }
        let proxy = failure == "407"
            ? PodcastProxy(kind: .http, host: "127.0.0.1", port: server.url.port!, username: "proxy", password: "rejected") : PodcastProxy()
        let url = failure == "407" ? URL(string: "http://retry-rule.invalid/media.mp3")! : server.url
        let source = try ProgressiveHTTPMediaSource(url: url, proxy: proxy, transientRetryLimit: 1)
        let player = play(source)
        defer { player.replaceCurrentItem(with: nil); source.cancel() }
        try await until { await source.snapshot().failure != nil }
        #expect(server.requests.count == requests, "\(failure): \(server.requests.count) requests")
    }

    /// Each retry waits Media3's delay (0, 1, 2 s) through the wait: no request until it is released, and the source
    /// fails after the limit.
    @Test func retriesWaitTheirDelayAndNoRequestPrecedesTheRelease() async throws {
        let server = try await LoopbackHTTPServer.start { _ in .init(status: 503, body: Data()) }
        defer { server.stop() }
        let gate = Gate()
        let source = try PlaybackHTTPWaits.$retryWait.withValue(gate.wait) { try ProgressiveHTTPMediaSource(url: server.url) }
        let player = play(source)
        defer { player.replaceCurrentItem(with: nil); source.cancel() }
        for (index, delay) in [Int64(0), 1000, 2000].enumerated() {
            try await until { gate.holding == 1 }
            #expect(gate.delays.last == delay && server.requests.count == index + 1, "retry \(index + 1) sent before its wait ended")
            gate.release()
            try await until { server.requests.count == index + 2 }
        }
        try await until { await source.snapshot().failure != nil }
        #expect(gate.delays == [0, 1000, 2000] && server.requests.count == 4)
    }

    /// A source cancelled while a retry waits sends no request when the wait ends.
    @Test func noRequestFollowsCancellation() async throws {
        let server = try await LoopbackHTTPServer.start { _ in .init(status: 503, body: Data()) }
        defer { server.stop() }
        let gate = Gate()
        let source = try PlaybackHTTPWaits.$retryWait.withValue(gate.wait) { try ProgressiveHTTPMediaSource(url: server.url) }
        let player = play(source)
        try await until { gate.holding == 1 }
        source.cancel()
        player.replaceCurrentItem(with: nil)
        try await until { await source.snapshot().cancelled }
        gate.release() // A wait the cancellation ended is already gone; this releases any other.
        // The source's queue has handled everything the release could start.
        _ = await source.snapshot()
        #expect(server.requests.count == 1 && gate.delays == [0])
    }

    /// The default wait sleeps the requested delay: the retry after a 1 s delay comes about a second after the one
    /// sent at once.
    @Test func theDefaultWaitSleepsTheDelay() async throws {
        let times = Mutex<[ContinuousClock.Instant]>([])
        let server = try await LoopbackHTTPServer.start { _ in
            times.withLock { $0.append(.now) }
            return .init(status: 503, body: Data())
        }
        defer { server.stop() }
        let source = try ProgressiveHTTPMediaSource(url: server.url)
        let player = play(source)
        defer { player.replaceCurrentItem(with: nil); source.cancel() }
        try await until { times.withLock { $0.count } >= 3 }
        let sent = times.withLock { $0 }
        let immediate = sent[0].duration(to: sent[1]), delayed = sent[1].duration(to: sent[2])
        #expect(immediate < .milliseconds(900) && delayed >= .milliseconds(900) && delayed < .seconds(4),
                "retries after \(immediate) and \(delayed)")
    }
}
