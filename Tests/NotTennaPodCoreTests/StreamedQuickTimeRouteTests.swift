import CoreMedia
import Foundation
import Testing
@testable import NotTennaPodCore

/// A QuickTime episode (`ftyp qt  `, AAC; `Fixtures/QuickTime/tone.mov`, a synthetic 4 s mono 44.1 kHz 440 Hz tone), which
/// a feed can carry as an ordinary `video/quicktime` enclosure, and the same file as an older QuickTime writer leaves it,
/// its first box a `free` box instead of `ftyp` (every offset unchanged). AudioFileStream refuses both
/// (`kAudioFileStreamError_UnsupportedFileType`); the app must still play them, downloaded and streamed, through its
/// routing boundary (`ApplicationPlaybackEngine`), from start to end, as the tone.
@MainActor @Suite(.serialized) struct StreamedQuickTimeRouteTests {
    /// `ftyp`: the file as committed; `free`: its first box renamed.
    private func fixture(_ firstBox: String) throws -> Data {
        var bytes = try Data(contentsOf: #require(Bundle.module.url(forResource: "tone", withExtension: "mov", subdirectory: "Fixtures/QuickTime")))
        try #require(bytes[4..<8].elementsEqual("ftyp".utf8))
        bytes.replaceSubrange(4..<8, with: Data(firstBox.utf8))
        return bytes
    }

    @Test(arguments: ["ftyp", "free"])
    func aStreamedQuickTimeEpisodeIsSelectedAsTheDownloadedOneIs(firstBox: String) async throws {
        let bytes = try fixture(firstBox)
        let root = URL.temporaryDirectory.appendingPathComponent("quicktime-route-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("download")
        try bytes.write(to: file)
        let factories = PCMPlaybackFactory(cacheDirectory: root.appendingPathComponent("cache"),
            makeTransport: { SampleBufferPCMOutputTests.Transport() })
        _ = try await factories.processedIfSupported(url: file, proxy: PodcastProxy(), credentials: nil,
            userAgent: HTTPUserAgent.unversioned)
        let server = try await LoopbackHTTPServer.start { _ in .init(headers: ["Content-Type": "video/quicktime"], body: bytes) }
        defer { server.stop() }
        var thrown: (any Error)?
        do { _ = try await factories.processedIfSupported(url: server.url, proxy: PodcastProxy(), credentials: nil,
            userAgent: HTTPUserAgent.unversioned) }
        catch { thrown = error }
        #expect(thrown == nil, "a streamed QuickTime episode is refused: \(String(describing: thrown))")
    }

    @Test(arguments: [false, true], ["ftyp", "free"])
    func aQuickTimeEpisodePlaysToItsEndThroughTheApplicationEngine(streamed: Bool, firstBox: String) async throws {
        let bytes = try fixture(firstBox)
        let server = try await LoopbackHTTPServer.start { _ in .init(headers: ["Content-Type": "video/quicktime"], body: bytes) }
        defer { server.stop() }
        let root = URL.temporaryDirectory.appendingPathComponent("quicktime-engine-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("download.media")
        try bytes.write(to: file)
        let url = streamed ? server.url : file
        let store = try FeedLibraryStore(url: root.appendingPathComponent("library.sqlite"))
        _ = try await store.insert(FetchedFeed(feed: ParsedFeed(format: .rss, title: "QuickTime", episodes: [
            ParsedEpisode(identifier: "1", title: "Episode", media: ParsedMedia(url: server.url.absoluteString, size: 0,
                mimeType: "video/quicktime", durationMilliseconds: 4000))]),
            source: "https://example.test/feed", responseURL: URL(string: "https://example.test/feed")!, validator: nil, permanentRedirectURL: nil))
        let episode = try #require(try await store.episode(id: 1))
        var transports: [SampleBufferPCMOutputTests.Transport] = []
        let factories = PCMPlaybackFactory(cacheDirectory: root.appendingPathComponent("cache"), makeTransport: {
            let transport = SampleBufferPCMOutputTests.Transport(); transports.append(transport); return transport
        })
        // The application's routing boundary; only the PCM engine's session driver and ticker are test ones.
        let engine = ApplicationPlaybackEngine(muted: true, source: { _ in url }, localAccess: nil, factories: factories,
            makePCMEngine: { factory, url in
                PCMPlaybackEngine(driver: PCMPlaybackEngineTests.Driver(), resolveFactory: { _, _ in factory }, source: { _ in url },
                    positionTicker: PCMPlaybackEngineTests.Ticker(), now: { 5000 })
            })
        defer { engine.unload() }
        engine.bindStatistics(lastPlayed: { _ in 0 }, synchronize: { _ in })
        var failures: [String] = [], ended = false
        engine.onEvent = { event in
            switch event {
            case .failed(_, let message): failures.append(message)
            case .ended: ended = true
            default: break
            }
        }
        let generation = UUID()
        engine.load(episode: episode, generation: generation, positionMilliseconds: 0)
        engine.play(commandID: generation)
        let deadline = ContinuousClock.now + .seconds(15)
        while !ended, failures.isEmpty, ContinuousClock.now < deadline {
            // Present whatever was written, as the renderer would.
            for transport in transports where transport.playing {
                let written = transport.buffers.reduce(Int64(0)) { $0 + Int64($1.sampleCount) }
                let end = CMTime(value: written, timescale: 44_100) // The tone's rate.
                if transport.currentTime < end { transport.currentTime = end; transport.onTimeChanged?() }
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        let label = (streamed ? "streamed" : "downloaded") + " (\(firstBox) first)"
        #expect(failures.isEmpty, "the \(label) QuickTime episode failed: \(failures)")
        #expect(ended, "the \(label) QuickTime episode never ended")
        // The whole 4 s tone was heard (within 50 ms), and it is the tone: 440 Hz at its level, not silence.
        let transport = try #require(transports.last)
        let presented = transport.buffers.reduce(0) { $0 + $1.sampleCount }
        #expect(abs(presented - 4 * 44_100) <= 2_205, "\(label): \(presented) frames presented")
        let pcm = try Self.firstChannel(transport.buffers)
        let middle = pcm[(pcm.count / 4)..<(pcm.count * 3 / 4)]
        let rms = (middle.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(max(1, middle.count))).squareRoot() / 32768
        #expect(rms > 0.05, "\(label): level \(rms) of full scale")
        let hz = Self.frequency(middle, sampleRate: 44_100)
        #expect(abs(hz - 440) <= 5, "\(label): \(hz) Hz")
        try await store.close()
    }

    /// The first channel of the PCM handed to the renderer, in order.
    static func firstChannel(_ buffers: [CMReadySampleBuffer<CMReadOnlyDataBlockBuffer>]) throws -> [Int16] {
        var result: [Int16] = []
        for buffer in buffers {
            let channels = Int(try #require(buffer.formatDescription.audioStreamBasicDescription).mChannelsPerFrame)
            let samples = PCMTestFixture.samples(try #require(buffer.content.withContiguousStorageIfAvailable { Data($0) }))
            result += stride(from: 0, to: samples.count, by: channels).map { samples[$0] }
        }
        return result
    }

    /// Frequency from rising zero crossings.
    static func frequency(_ samples: ArraySlice<Int16>, sampleRate: Double) -> Double {
        var crossings: [Int] = []
        var index = samples.startIndex
        while index + 1 < samples.endIndex {
            if samples[index] < 0, samples[index + 1] >= 0 { crossings.append(index) }
            index += 1
        }
        guard let first = crossings.first, let last = crossings.last, last > first else { return 0 }
        return Double(crossings.count - 1) * sampleRate / Double(last - first)
    }
}
