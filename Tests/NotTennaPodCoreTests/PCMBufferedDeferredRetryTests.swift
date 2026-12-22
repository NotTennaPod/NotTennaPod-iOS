import CoreMedia
import Foundation
import Synchronization
import Testing
@testable import NotTennaPodCore

/// A live Ogg Opus stream (chunked, no length, no duration) through the engine and the coordinator, as
/// `PCMNativeDeferredRetryTests` does for AAC: the connection drops while paused; Play plays what was buffered, then the
/// stream restarts at zero with the same speed and skip-silence choice, and the listening time of the first period is
/// counted exactly once (saved, and in the new session's baseline). The buffered (FFmpeg) route reaches its
/// source's restart once its producer ends the period and its reader forwards the retry change.
@MainActor @Suite(.serialized, .shortStreamingWaits) struct PCMBufferedDeferredRetryTests {
    @MainActor private final class Output: PCMVolumePresentationTransport {
        var currentTime = CMTime.zero
        var onTimeChanged: (@MainActor () -> Void)?
        var onFailure: (@MainActor (any Error) -> Void)?
        var playing = false, closed = false
        private var endFrame: Int64 = 0
        func enqueue(_ buffer: CMReadySampleBuffer<CMReadOnlyDataBlockBuffer>) async throws {
            let start = CMTimeConvertScale(buffer.presentationTimeStamp, timescale: 48000, method: .roundTowardZero).value
            endFrame = max(endFrame, start + Int64(buffer.sampleCount))
        }
        func setRendererVolume(_ volume: Float) {}
        func setPlaying(_ playing: Bool, at time: CMTime) { self.playing = playing; currentTime = time }
        func observeEnd(_ time: CMTime) {}
        func finishEnqueuing() {}
        func stopMonitoring() {}
        func close() { playing = false; closed = true }
        func consumeAvailable() {
            guard playing else { return }
            currentTime = CMTime(value: endFrame, timescale: 48000); onTimeChanged?()
        }
    }
    private func wait(_ seconds: Int = 30, _ condition: () async throws -> Bool) async throws -> Bool {
        let end = ContinuousClock.now + .seconds(seconds)
        repeat {
            if try await condition() { return true }
            try await Task.sleep(for: .milliseconds(5))
        } while ContinuousClock.now < end
        return try await condition()
    }

    @Test(.timeLimit(.minutes(2))) func liveOpusDropWhilePausedPlaysBufferedAudioThenRestarts() async {
        await sideBySide([false, true]) { try await liveOpusDropWhilePausedPlaysBufferedAudioThenRestarts(skipSilence: $0) }
    }
    private func liveOpusDropWhilePausedPlaysBufferedAudioThenRestarts(skipSilence: Bool) async throws {
        do {
            let bytes = try Data(contentsOf: #require(Bundle.module.url(forResource: "tone-opus.ogg", withExtension: nil, subdirectory: "Fixtures/StreamingFormats")))
            let count = Mutex(0), disconnected = Mutex(0)
            let server = try await LoopbackHTTPServer.start(onClientDisconnect: { disconnected.withLock { $0 += 1 } }) { _ in
                let first = count.withLock { $0 += 1; return $0 == 1 }
                let data = first ? Data(bytes.prefix(bytes.count / 2)) : bytes
                return .init(headers: ["Content-Type": "audio/ogg", "Transfer-Encoding": "chunked"],
                    body: Data("\(String(data.count, radix: 16))\r\n".utf8) + data + Data("\r\n".utf8) + (first ? Data() : Data("0\r\n\r\n".utf8)),
                    keepConnectionOpen: first, includeAutomaticContentLength: false)
            }
            defer { server.stop() }
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("buffered-deferred-\(UUID())")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let store = try FeedLibraryStore(url: directory.appendingPathComponent("library.sqlite"))
            _ = try await store.insert(FetchedFeed(feed: .init(format: .rss, title: "Live", episodes: [
                .init(identifier: "live", title: "Live episode", media: .init(url: server.url.absoluteString, size: 0, durationMilliseconds: 0))]),
                source: "https://example.test/feed", responseURL: URL(string: "https://example.test/feed")!, validator: nil, permanentRedirectURL: nil))
            // Listening from earlier sessions: the restart must add the first period to it once.
            try await store.updateEpisode(id: 1) { $0.userState.playedDurationMilliseconds = 10_000 }
            var outputs: [Output] = []
            let factories = PCMPlaybackFactory(cacheDirectory: directory.appendingPathComponent("cache"),
                minimumQueuedSeconds: PCMRecoveryFactory.productionQueuedSeconds,
                makeTransport: { let output = Output(); outputs.append(output); return output })
            let engine = PCMPlaybackEngine(driver: PCMPlaybackEngineTests.Driver(), resolveFactory: { _, selected in
                try await PlaybackTestWaits.with(idleSeconds: 2) { try await factories.selected(selected) }
            }, positionTicker: PCMPlaybackEngineTests.Ticker(), now: { 5000 })
            defer { engine.unload() }
            let player = PlaybackCoordinator(store: store, engine: engine, clock: { Date(timeIntervalSince1970: 5) })
            var resets: [PlaybackEngineReading] = []
            let consume = engine.onEvent
            engine.onEvent = { event in
                if case .timelineReset(let reading) = event { resets.append(reading) }
                consume?(event)
            }
            try await player.select(episodeID: 1, play: false)
            #expect(try await wait { player.phase == .paused || player.phase == .failed })
            try #require(player.phase == .paused && outputs.count == 1)
            try await player.setSpeed(1.5)
            try await player.setSkipSilence(skipSilence)
            try await player.play()
            #expect(try await wait { outputs[0].playing })
            // Present part of the buffered period, then pause before exhaustion.
            #expect(try await wait {
                outputs[0].consumeAvailable()
                return (engine.reading?.sample.positionMilliseconds ?? 0) >= 1000
            })
            try await player.pause()
            let paused = try #require(engine.reading?.sample.positionMilliseconds)
            // The idle failure arrives while paused (2 s here) and closes the connection; the paused position does not move.
            #expect(try await wait { disconnected.withLock { $0 } >= 1 }, "the held connection was never closed")
            #expect(engine.reading?.sample.positionMilliseconds == paused && !outputs[0].playing)
            try await player.play()
            var lastPosition: Int32 = paused
            let restarted = try await wait {
                if outputs.count > 1 { return true }
                lastPosition = max(lastPosition, engine.reading?.sample.positionMilliseconds ?? 0)
                outputs[0].consumeAvailable()
                return false
            }
            #expect(restarted, "the stream never restarted after its buffered audio")
            try #require(restarted)
            #expect(try await wait { outputs[1].playing })
            #expect(lastPosition >= 3000, "only \(lastPosition) ms of the buffered audio were heard before the restart")
            // The stream restarts at zero. With silence skipping, the source-derived clock also includes audio already
            // processed, as on the native route.
            if skipSilence {
                #expect(outputs[0].closed && (engine.reading?.sample.positionMilliseconds ?? -1) >= 0
                    && (engine.reading?.sample.positionMilliseconds ?? .max) < 3000 && engine.reading?.speed == 1.5)
            } else {
                #expect(outputs[0].closed && engine.reading?.sample.positionMilliseconds == 0 && engine.reading?.speed == 1.5)
            }
            #expect(engine.reading?.skipSilence == skipSilence, "the restart changed the skip-silence choice")
            // Listen to some of the second period, then pause: the first period is counted once.
            #expect(try await wait {
                outputs[1].consumeAvailable()
                return (engine.reading?.sample.positionMilliseconds ?? 0) >= 1500
            })
            try await player.pause()
            #expect(player.phase == .paused && !outputs[1].playing)
            let saved = try await store.episode(id: 1)
            #expect(saved?.userState.positionMilliseconds ?? 0 >= 1500)
            try #require(resets.count == 1, "\(resets.count) timeline resets instead of one")
            let finalPosition = resets[0].sample.positionMilliseconds
            #expect(finalPosition >= lastPosition)
            #expect(saved?.userState.playedDurationMilliseconds == 10_000 + Int64(finalPosition) + Int64(saved?.userState.positionMilliseconds ?? -1),
                "saved listening \(String(describing: saved?.userState.playedDurationMilliseconds)) for a first period of \(finalPosition) ms")
            #expect(try await store.playbackSession()?.playedDurationWhenStarted == 10_000 + Int64(finalPosition),
                "the new session's baseline does not hold the first period once")
            engine.unload()
            try await store.close()
        }
    }
}
