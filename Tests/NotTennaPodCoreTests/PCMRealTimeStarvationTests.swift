import AVFoundation
import Foundation
import Synchronization
import Testing
@testable import NotTennaPodCore

/// Real-time sufficiency of the production processed-PCM path (a device report: constant skipping at
/// 1.75× on a downloaded MP3). A long downloaded episode of each packet producer (the MP3, a FLAC for the native
/// producer, a WebM Opus for the FFmpeg producer) plays through the application's factory settings and Apple's renderer
/// while the main thread is blocked 400 ms of every second, like a busy screen, and every core is loaded. Any
/// moment the renderer runs out of written audio is a gap a listener hears (`PCMStarvationDiagnostics`); the
/// heard position must also advance at the selected speed. The former 0.37 s queue failed this from ~250 ms.
@Suite(.serialized) @MainActor struct PCMRealTimeStarvationTests {
    @MainActor final class Driver: AudioSessionActivationDriver {
        func setActive(_ active: Bool) async throws -> Bool { true }
    }

    nonisolated static let episodes = ["LongMP3/half-hour.mp3", "NativeBuffering/half-hour.flac", "PacketProducer/long-opus.webm"]

    private func withProductionPlayer(speed: Float, episode: String = "LongMP3/half-hour.mp3",
                                      _ body: (PlaybackCoordinator, PCMPlaybackEngine) async throws -> Void) async throws {
        let fixture = try #require(Bundle.module.url(forResource: (episode as NSString).lastPathComponent, withExtension: nil,
            subdirectory: "Fixtures/" + (episode as NSString).deletingLastPathComponent))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try FeedLibraryStore(url: dir.appendingPathComponent("library.sqlite"))
        _ = try await store.insert(FetchedFeed(feed: ParsedFeed(format: .rss, title: "Real time", episodes: [
            ParsedEpisode(identifier: "1", title: "Episode", media: ParsedMedia(url: "https://example.test/1.mp3", size: 0, durationMilliseconds: 1_800_000))]),
            source: "https://example.test/feed", responseURL: URL(string: "https://example.test/feed")!, validator: nil, permanentRedirectURL: nil))
        let factories = PCMPlaybackFactory(cacheDirectory: dir.appendingPathComponent("cache"),
            minimumQueuedSeconds: PCMRecoveryFactory.productionQueuedSeconds,
            makeTransport: { NativeSampleBufferTransport(muted: true) })
        let engine = PCMPlaybackEngine(driver: Driver(), resolveFactory: { _, url in
            try #require(try await factories.processedIfSupported(url: url, proxy: PodcastProxy(), credentials: nil, userAgent: "t"))
        }, source: { _ in fixture })
        let player = PlaybackCoordinator(store: store, engine: engine, preferences: { _ in
            var preferences = PlaybackPreferences(); preferences.speed = speed; return preferences
        }, clock: { Date() })
        let episodeID = try #require(try await store.feeds().first?.episodes.first?.id)
        do {
            try await player.select(episodeID: episodeID)
            let deadline = ContinuousClock.now + .seconds(30)
            while player.phase != .playing, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            try #require(player.phase == .playing)
            try await body(player, engine)
            try await player.pause()
        } catch { engine.unload(); try? await store.close(); throw error }
        engine.unload(); try await store.close()
    }

    private static func seconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }

    /// 1.75× and then 3× on the same playback, so the change itself is heard without a gap too. (Normal speed,
    /// which plays without the speed processor: `halfAMinuteAtNormalSpeedHasNoGap`.)
    @Test(arguments: episodes)
    func busyMainThreadAndLoadedCoresNeverStarveTheRenderer(episode: String) async throws {
        try await withProductionPlayer(speed: 1.75, episode: episode) { player, engine in
            try await Task.sleep(for: .milliseconds(500))
            let cores = LoadedCores()
            defer { cores.stop() }
            PCMStarvationDiagnostics.reset()
            for speed in [Float(1.75), 3] {
                if speed == 3 { try await player.setSpeed(speed); try await busyScreen(seconds: 2) } // The queued audio first.
                let startMedia = Double(engine.reading?.sample.positionMilliseconds ?? 0) / 1000
                let start = ContinuousClock.now
                try await busyScreen(seconds: 5)
                let elapsed = Self.seconds(start.duration(to: .now))
                let advanced = Double(engine.reading?.sample.positionMilliseconds ?? 0) / 1000 - startMedia
                let starvation = PCMStarvationDiagnostics.current
                #expect(starvation.events == 0, "\(episode): renderer ran dry \(starvation.events)× for \(starvation.overrunSeconds) s at \(speed)×")
                #expect(abs(advanced / elapsed - Double(speed)) / Double(speed) < 0.03, "\(episode): heard \(advanced / elapsed)× at \(speed)×")
            }
        }
    }

    enum Play: CaseIterable { case mp3, m4a, flac, opus, mp3PastThePause, m4aPastThePause, busyPhone }
    /// Half a minute at normal speed, which goes without the speed processor, while the phone is busy: not one gap. The
    /// app's own player plays a file of each packet producer (and an M4A). Beside them an MP3 and an M4A have a small memory
    /// budget, so loading first pauses ten to twenty seconds in, as it does minutes into a long episode, and they play on at
    /// least fifteen seconds past that point. They all play at the same time; `PCMStarvationDiagnostics` counts every gap.
    @Test func halfAMinuteAtNormalSpeedHasNoGap() async {
        await sideBySide(Play.allCases) { play in
            switch play {
            case .mp3: try await playSteadily("LongMP3/half-hour.mp3")
            case .m4a: try await playSteadily("LongNativeFormats/long.m4a")
            case .flac: try await playSteadily("NativeBuffering/half-hour.flac")
            case .opus: try await playSteadily("PacketProducer/long-opus.webm")
            case .mp3PastThePause: try await playPastTheFirstLoadingPause("LongMP3/half-hour.mp3")
            case .m4aPastThePause: try await playPastTheFirstLoadingPause("LongNativeFormats/long.m4a")
            case .busyPhone:
                try await Task.sleep(for: .seconds(2)) // Everything plays.
                let cores = LoadedCores()
                defer { cores.stop() }
                PCMStarvationDiagnostics.reset()
                try await busyScreen(seconds: 31)
                let gaps = PCMStarvationDiagnostics.current
                #expect(gaps.events == 0, "\(gaps.events) gaps, the longest \(gaps.worstOverrunSeconds) s past the written audio")
            }
        }
    }

    private func playSteadily(_ episode: String) async throws {
        try await withProductionPlayer(speed: 1, episode: episode) { _, engine in
            try await Task.sleep(for: .seconds(35))
            #expect(engine.reading?.sample.status == .playing && (engine.reading?.sample.positionMilliseconds ?? 0) > 33_000, "\(episode)")
        }
    }

    private func playPastTheFirstLoadingPause(_ episode: String) async throws {
        let url = try #require(Bundle.module.url(forResource: (episode as NSString).lastPathComponent, withExtension: nil,
            subdirectory: "Fixtures/" + (episode as NSString).deletingLastPathComponent))
        // Loading weighs the budget at every position it is told, so it is held just past the budget and told one there.
        let budget: Int64 = 2 * 65_536, data = try Data(contentsOf: url, options: .mappedIfSafe)
        let audio = episode.hasSuffix(".mp3") ? 0 : try #require(data.range(of: Data("mdat".utf8))).upperBound
        let input = PlaybackGatedInput(data, open: audio + 135_168)
        let decoder: any PCMDecoding, heardAt: (Int64) throws -> Void, loading: () -> (paused: Bool, through: Int64?)
        if episode.hasSuffix(".mp3") {
            let producer = NativeMP3PacketProducer(input: input.makeReadLease(), prepareSourceTimeline: true, targetBytes: budget)
            decoder = try await NativeMP3SourceDecoder.open(producer: producer, start: .zero, prepareSourceTimeline: true, ownsProducer: true, owner: nil)
            heardAt = { try producer.updatePlayback(PCMPlaybackLoadState(positionMicroseconds: $0, speed: 1)) }
            loading = { let now = producer.snapshot(); return (now.waitingForBudget, now.bufferedRange?.upperBound) }
        } else {
            let timeline = try await NativeAudioSourceTimeline.read(input: LocalAudioBytes(url: url).lease(), format: .mp4)
            let producer = NativeAudioPacketProducer(input: input.makeReadLease(), timeline: timeline, format: .mp4, targetBytes: budget)
            decoder = try await NativeBufferedAudioDecoder.open(producer: producer)
            heardAt = { try producer.updatePlayback(PCMPlaybackLoadState(positionMicroseconds: $0, speed: 1)) }
            loading = { let now = producer.snapshot(); return (now.waitingForBudget, now.bufferedRange?.upperBound) }
        }
        try #require(await playbackEventually { input.gate.waitingReaders > 0 || loading().paused }, "\(episode): never loaded the budget")
        try heardAt(0)
        input.gate.open(.data)
        let queued = Int((PCMRecoveryFactory.productionQueuedSeconds * Double(decoder.sampleRate) / 4096).rounded(.up))
        let session = try SampleBufferPlaybackSession(stream: LocalPCMPlaybackStream(decoder: decoder, skipSilence: false),
            transport: NativeSampleBufferTransport(muted: true), maximumQueuedBuffers: queued)
        defer { session.close() }
        try await session.prepare()
        try #require(await playbackEventually { loading().paused }, "\(episode): loading never paused")
        let pause = try #require(loading().through)
        try session.play()
        try await Task.sleep(for: .seconds(35))
        let reached = try #require(try session.mediaMicroseconds)
        #expect(session.failure == nil && reached > 33_000_000 && reached > pause + 15_000_000,
                "\(episode): reached \(reached) µs, loading first paused at \(pause) µs")
    }

    /// Every core busy until `stop`.
    private final class LoadedCores: Sendable {
        private let spinning = Atomic<Bool>(true)
        init() {
            for _ in 0..<ProcessInfo.processInfo.activeProcessorCount {
                Thread.detachNewThread { [self] in var x = 0.0; while spinning.load(ordering: .relaxed) { x += sin(x) } }
            }
        }
        func stop() { spinning.store(false, ordering: .relaxed) }
    }

    /// The main thread is busy 400 ms of every second, as with heavy synchronous screen work.
    private func busyScreen(seconds: Int) async throws {
        for _ in 0..<seconds {
            usleep(400_000)
            try await Task.sleep(for: .milliseconds(600))
        }
    }

    /// The deeper queue keeps a speed change within about a second, comparable to Android's AudioTrack buffer.
    @Test func speedChangeIsHeardWithinASecondAndAHalf() async throws {
        try await withProductionPlayer(speed: 1) { player, engine in
            try await Task.sleep(for: .seconds(1))
            let command = ContinuousClock.now
            try await player.setSpeed(2)
            var samples: [(Double, Double)] = []
            while command.duration(to: .now) < .seconds(2) {
                samples.append((Self.seconds(command.duration(to: .now)), Double(engine.reading?.sample.positionMilliseconds ?? 0) / 1000))
                try await Task.sleep(for: .milliseconds(50))
            }
            let heard = samples.indices.first { i in
                guard let j = samples.indices.first(where: { samples[$0].0 >= samples[i].0 + 0.3 }) else { return false }
                return (samples[j].1 - samples[i].1) / (samples[j].0 - samples[i].0) >= 1.9
            }.map { samples[$0].0 }
            let delay = try #require(heard, "2× was never heard")
            #expect(delay < 1.5, "2× heard after \(delay) s")
        }
    }

    @Test func productionQueueHoldsAboutASecondAtEverySampleRate() throws {
        var factory = try PCMRecoveryFactory(nativeSourceURL: URL(fileURLWithPath: "/dev/null"), makeTransport: { NativeSampleBufferTransport(muted: true) })
        factory.minimumQueuedSeconds = PCMRecoveryFactory.productionQueuedSeconds
        for rate in [8_000, 22_050, 44_100, 48_000, 96_000] {
            let seconds = Double(factory.queuedBuffers(sampleRate: rate) * 4096) / Double(rate)
            #expect(seconds >= 1 && seconds < 2.1, "\(rate) Hz queues \(seconds) s")
        }
        factory.minimumQueuedSeconds = 0
        #expect(factory.queuedBuffers(sampleRate: 48_000) == 4) // tests keep their explicit queue
    }
}
