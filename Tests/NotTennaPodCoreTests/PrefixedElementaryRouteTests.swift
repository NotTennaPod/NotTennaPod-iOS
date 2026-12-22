import AVFoundation
import Foundation
import Synchronization
import Testing
@testable import NotTennaPodCore

/// Episodes Android 3.12.1 plays whose first frame comes after other bytes, through the app's selection, downloaded and streamed:
/// an MP3 with bytes between its ID3 tag and its first frame (ten zero bytes, as Buzzsprout writes; one space byte, as
/// Megaphone does; 1 KiB of junk), an ADTS file after 1 KiB of zeros or after 1 KiB of junk that starts with a false
/// ADTS header, and an FLAC file after an ID3 tag. Each must play what its clean original holds, decoded independently
/// (`PCMReferenceDecoder` over the `HeardRate/` fixture), from start to end, with the original's duration, and from a
/// seek; and through the app's engine, coordinator and library it must end and be saved as played. A streamed FLAC seek
/// is a range request that starts at an FLAC frame of the file as served (the seek index keeps source byte coordinates,
/// tag included). The prefixed ADTS files are unseekable, with no duration until they have been read to their end, as
/// on Android: Media3's AdtsExtractor maps constant-bitrate seeking from the end of the tags, and bytes there that are
/// not a frame leave it without one (its reader still plays from the first frame after them); once loading completes,
/// Media3's `ProgressiveMediaPeriod.onLoadCompleted` sets the duration to the largest sample timestamp plus
/// `DEFAULT_LAST_SAMPLE_DURATION_US` (10 ms).
@MainActor @Suite(.serialized) struct PrefixedElementaryRouteTests {
    struct Variant: CustomStringConvertible, Sendable {
        let name: String, original: String
        /// Android seeks it (MP3: its frames' own seek data; FLAC: its stream info); the prefixed ADTS it does not.
        var seekable: Bool { original != "ticks.aac" }
        var description: String { name }
        func media() throws -> Data {
            let clean = try ElementaryIdentificationTests.fixture(original)
            let (tag, frames) = try ElementaryIdentificationTests.mp3()
            switch name {
            case "MP3, ten zero bytes after the tag": return tag + Data(count: 10) + frames
            case "MP3, one space byte after the tag": return tag + Data([0x20]) + frames
            case "MP3, 1 KiB of junk after the tag": return tag + ElementaryIdentificationTests.pseudoRandom(1024, seed: 0x5eed) + frames
            case "ADTS after 1 KiB of zeros": return Data(count: 1024) + clean
            case "ADTS after 1 KiB of junk with a false header":
                return ElementaryIdentificationTests.falseADTSHeader + Data(count: 1024 - ElementaryIdentificationTests.falseADTSHeader.count) + clean
            default: return tag + clean // "FLAC after an ID3 tag"
            }
        }
    }
    nonisolated static let variants = [
        Variant(name: "MP3, ten zero bytes after the tag", original: "ticks.mp3"),
        Variant(name: "MP3, one space byte after the tag", original: "ticks.mp3"),
        Variant(name: "MP3, 1 KiB of junk after the tag", original: "ticks.mp3"),
        Variant(name: "ADTS after 1 KiB of zeros", original: "ticks.aac"),
        Variant(name: "ADTS after 1 KiB of junk with a false header", original: "ticks.aac"),
        Variant(name: "FLAC after an ID3 tag", original: "ticks.flac"),
    ]
    /// 0 downloaded; 1 streamed with a length and ranges; 2 streamed with neither (a live-style response).
    nonisolated static let configurations = [0, 1, 2]

    /// Decoded audio of the clean original, by the tests' independent reference decoder.
    private func reference(_ name: String) async throws -> (samples: [Int16], channels: Int, rate: Int) {
        let decoder = try PCMReferenceDecoder(url: ElementaryIdentificationTests.url(name))
        var result: [Int16] = []
        while let packet = try await decoder.next() { result += packet.samples }
        await decoder.cancel()
        return (result, decoder.channels, decoder.sampleRate)
    }

    /// The duration Media3 learns for an unseekable ADTS stream once it has been read to its end, from the clean file's
    /// own frame headers: `AdtsReader` stamps frame i at i × `1_000_000 × 1024 / sampleRate` µs (integer arithmetic),
    /// and `ProgressiveMediaPeriod.onLoadCompleted` adds 10 ms to the largest timestamp. (The last frame's end would
    /// be a frame later; Media3 does not use it.)
    static func learnedADTSDurationMilliseconds() throws -> Int64 {
        let media = try ElementaryIdentificationTests.fixture("ticks.aac")
        var frames: Int64 = 0, at = media.startIndex, rate: Int64 = 0
        let rates: [Int64] = [96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350]
        while at + 6 <= media.endIndex {
            try #require(media[at] == 0xff && media[at + 1] & 0xf6 == 0xf0, "frame \(frames) has no sync word")
            if frames == 0 { rate = rates[Int(media[at + 2] >> 2 & 15)] }
            at += Int(media[at + 3] & 3) << 11 | Int(media[at + 4]) << 3 | Int(media[at + 5]) >> 5
            frames += 1
        }
        try #require(at == media.endIndex && rate > 0)
        return ((frames - 1) * (1_000_000 * 1024 / rate) + 10_000) / 1000
    }

    /// What a session showed, and what it presented.
    struct Played {
        var samples: [Int16] = []
        /// Once prepared (what a person sees before it plays).
        var duration: Int64?, seekable: Bool?
        /// Once it has ended (the stream read to its end).
        var endDuration: Int64?
        var requests: [LoopbackHTTPServer.Request] = []
    }

    /// Plays a session to its end. `prepared` runs once the session is prepared, before it plays.
    private func play(_ factory: PCMRecoveryFactory, from position: Int64, outputs: () -> SampleBufferPCMOutputTests.Transport?,
                      prepared: (SampleBufferPlaybackSession) async throws -> Void) async throws -> Played {
        let session = try await factory.make(positionMilliseconds: position, parameters: .init(speed: 1, skipSilence: false))
        defer { session.close() }
        try await session.prepare()
        var result = Played(duration: session.sourceDurationMilliseconds, seekable: session.sourceSeekable)
        try await prepared(session)
        try session.play()
        let output = try #require(outputs())
        let deadline = ContinuousClock.now + .seconds(30)
        while session.state != .ended, session.failure == nil, ContinuousClock.now < deadline {
            if output.playing { output.currentTime = output.end; output.onTimeChanged?() }
            await Task.yield()
        }
        try #require(session.state == .ended && session.failure == nil, "state \(session.state), failure \(String(describing: session.failure))")
        result.endDuration = session.sourceDurationMilliseconds
        var actual = Data()
        for buffer in output.buffers { actual.append(try #require(buffer.content.withContiguousStorageIfAvailable { Data($0) })) }
        result.samples = PCMTestFixture.samples(actual)
        return result
    }

    /// Selects `media` the app's way, downloaded or served, and plays it from `start` as a fresh episode load.
    /// `gateTail`: a streamed response first delivers only the first half of the file and holds the rest until
    /// `prepared` has run, so what the session shows before the end of the stream is observed before that end exists.
    private func playThroughTheAppSelection(_ media: Data, extension ext: String, configuration: Int, start: Int64,
                                            gateTail: Bool = false,
                                            prepared: (SampleBufferPlaybackSession) async throws -> Void = { _ in }) async throws -> Played {
        let root = URL.temporaryDirectory.appendingPathComponent("prefixed-route-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("episode.\(ext)")
        try media.write(to: file)
        let ranged = configuration == 1
        let tail = Mutex<Data?>(nil), gate = Mutex(gateTail && configuration != 0)
        let server = try await LoopbackHTTPServer.start { request in
            var offset = 0
            if ranged, let range = request.headers["range"], let from = Int(range.dropFirst(6).split(separator: "-")[0]) { offset = from }
            guard offset < media.count else { return .init(status: 416, headers: ["Content-Range": "bytes */\(media.count)"]) }
            var headers = ["Content-Type": "application/octet-stream", "ETag": "\"prefixed\""]
            if ranged {
                headers["Accept-Ranges"] = "bytes"
                if request.headers["range"] != nil { headers["Content-Range"] = "bytes \(offset)-\(media.count - 1)/\(media.count)" }
            }
            let body = Data(media.dropFirst(offset))
            let status = ranged && request.headers["range"] != nil ? 206 : 200
            if gate.withLock({ value in defer { value = false }; return value }) {
                let half = body.count / 2
                tail.withLock { $0 = body.dropFirst(half) }
                if configuration != 2 { headers["Content-Length"] = "\(body.count)" }
                return .init(status: status, headers: headers, body: body.prefix(half), keepConnectionOpen: true,
                             includeAutomaticContentLength: false)
            }
            return .init(status: status, headers: headers, body: body, includeAutomaticContentLength: configuration != 2)
        }
        defer { server.stop() }
        var outputs: [SampleBufferPCMOutputTests.Transport] = []
        let owner = PCMPlaybackFactory(cacheDirectory: root.appendingPathComponent("cache"), makeTransport: {
            let output = SampleBufferPCMOutputTests.Transport(); outputs.append(output); return output
        })
        let factory = try await owner.selected(configuration == 0 ? file : server.url)
        var result = try await play(factory, from: start, outputs: { outputs.last }) { session in
            try await prepared(session)
            if let rest = tail.withLock({ $0 }) {
                try await server.appendResponseBody(rest, toLatestRequestFor: server.url.path, isFinal: true)
            }
        }
        result.requests = server.requests
        return result
    }

    @Test(arguments: [(variants[0], 1), (variants[1], 0), (variants[2], 2), (variants[3], 2), (variants[4], 0), (variants[5], 1)])
    func aPrefixedEpisodePlaysItsOriginalFromTheStartAndFromASeek(variant: Variant, configuration: Int) async throws {
        let ext = (variant.original as NSString).pathExtension
        let media = try variant.media()
        let expected = try await reference(variant.original)
        let live = configuration == 2 || !variant.seekable
        // The clean original through the same route: its duration is the reference for the prefixed copy's.
        let clean = try await playThroughTheAppSelection(ElementaryIdentificationTests.fixture(variant.original),
            extension: ext, configuration: configuration, start: 0)
        let actual = try await playThroughTheAppSelection(media, extension: ext, configuration: configuration, start: 0,
                                                          gateTail: !variant.seekable) { session in
            // Streamed, its end is held back: until it arrives the stream shows no duration (a downloaded file may
            // be read to its end before preparation returns, so only its seekability is known at this point).
            if !variant.seekable {
                #expect(session.sourceSeekable == false)
                if configuration != 0 { #expect(session.sourceDurationMilliseconds == nil, "\(String(describing: session.sourceDurationMilliseconds))") }
            }
        }
        PCMTestFixture.expectAudiblyEquivalent(actual.samples, expected.samples, channels: expected.channels, sampleRate: expected.rate)
        if !variant.seekable {
            // Read to its end, it shows the duration Media3 learns there.
            let learned = try Self.learnedADTSDurationMilliseconds()
            #expect(actual.endDuration == learned, "duration after the end \(String(describing: actual.endDuration)) ms, Media3's \(learned) ms")
            #expect(actual.seekable == false)
        } else if let duration = clean.duration {
            #expect(abs((actual.duration ?? -1) - duration) <= 30, "duration \(String(describing: actual.duration)) ms, the original's \(duration) ms")
            #expect(actual.seekable == clean.seekable)
        } else {
            #expect(actual.duration == nil && actual.seekable == clean.seekable)
        }
        if !live {
            // A fresh load at a saved position of 20 s plays exactly what the clean original plays from there (the same
            // seek: source byte coordinates kept, the tag and the bytes after it included), and a streamed one starts
            // with a range request past what the probe read, not a download from the start. Where the seek lands is
            // measured from the audio by `HeardPlaybackRateTests.whatIsHeardFollowsTheChosenSpeedAndSilenceOnEveryRoute`.
            let seek = try await playThroughTheAppSelection(media, extension: ext, configuration: configuration, start: 20_000)
            let cleanSeek = try await playThroughTheAppSelection(ElementaryIdentificationTests.fixture(variant.original),
                extension: ext, configuration: configuration, start: 20_000)
            #expect(seek.samples.count == cleanSeek.samples.count, "from 20 s: \(seek.samples.count) samples, the original \(cleanSeek.samples.count)")
            PCMTestFixture.expectAudiblyEquivalent(seek.samples, cleanSeek.samples, channels: expected.channels, sampleRate: expected.rate)
            if configuration == 1 && ext == "flac" {
                let offsets = seek.requests.compactMap { $0.headers["range"].flatMap { Int($0.dropFirst(6).split(separator: "-")[0]) } }
                #expect(offsets.contains { $0 > media.count / 2 }, "the seek fetched no range past half the file: \(offsets)")
            }
        }
    }

    /// Through the app as a person plays it: the library's episode, downloaded or streamed, selected and played by the
    /// coordinator on `ApplicationPlaybackEngine`, which plays it on the processed route; it presents the clean
    /// original's audio, ends, and the library saves it as played (also after reopening).
    @Test(arguments: [(variants[0], true), (variants[3], false), (variants[5], true)])
    func aPrefixedEpisodeEndsThroughTheAppAndIsSavedAsPlayed(variant: Variant, streamed: Bool) async throws {
        let ext = (variant.original as NSString).pathExtension
        let media = try variant.media()
        let expected = try await reference(variant.original)
        let root = URL.temporaryDirectory.appendingPathComponent("prefixed-played-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("episode.\(ext)")
        try media.write(to: file)
        let server = try await LoopbackHTTPServer.start { request in
            if let range = request.headers["range"], let offset = Int(range.dropFirst(6).split(separator: "-")[0]) {
                guard offset < media.count else { return .init(status: 416, headers: ["Content-Range": "bytes */\(media.count)"]) }
                return .init(status: 206, headers: ["Content-Type": "application/octet-stream", "Accept-Ranges": "bytes",
                    "Content-Range": "bytes \(offset)-\(media.count - 1)/\(media.count)"], body: Data(media.dropFirst(offset)))
            }
            return .init(headers: ["Content-Type": "application/octet-stream", "Accept-Ranges": "bytes"], body: media)
        }
        defer { server.stop() }
        let database = root.appendingPathComponent("library.sqlite")
        let store = try FeedLibraryStore(url: database)
        _ = try await store.insert(FetchedFeed(feed: .init(format: .rss, title: "Prefixed", episodes: [
            .init(identifier: "one", title: "Episode", media: .init(url: streamed ? server.url.absoluteString : "https://example.test/episode.\(ext)", size: 0))]),
            source: "https://example.test/feed", responseURL: URL(string: "https://example.test/feed")!, validator: nil, permanentRedirectURL: nil))
        if !streamed { try await store.updateEpisode(id: 1) { $0.userState.isDownloaded = true; $0.userState.localFileURL = file.path } }
        var outputs: [SampleBufferPCMOutputTests.Transport] = []
        let factories = PCMPlaybackFactory(cacheDirectory: root.appendingPathComponent("cache"), makeTransport: {
            let output = SampleBufferPCMOutputTests.Transport(); outputs.append(output); return output
        })
        let engine = ApplicationPlaybackEngine(muted: true, source: AVPlayerPlaybackEngine.mediaURL,
            localAccess: LocalPlaybackAccess(store: store), factories: factories, makePCMEngine: { factory, url in
                PCMPlaybackEngine(driver: PCMPlaybackEngineTests.Driver(), resolveFactory: { _, _ in factory }, source: { _ in url })
            })
        let player = PlaybackCoordinator(store: store, engine: engine, preferences: { _ in
            var preferences = PlaybackPreferences(); preferences.end.smartMarkAsPlayedSeconds = 0; return preferences
        })
        do {
            try await player.select(episodeID: 1, play: true)
            let deadline = ContinuousClock.now + .seconds(30)
            var started = false
            while !(started && player.phase == .idle), ContinuousClock.now < deadline {
                if player.phase == .playing || player.phase == .buffering { started = true }
                // Present whatever was written, as the renderer would.
                for output in outputs where output.playing { output.currentTime = output.end; output.onTimeChanged?() }
                await Task.yield()
            }
            try #require(started && player.phase == .idle, "\(variant) \(streamed ? "streamed" : "downloaded"): \(player.phase)")
            // One processed presentation, holding the clean original's audio from start to end.
            try #require(outputs.count == 1, "\(outputs.count) processed outputs")
            var actual = Data()
            for buffer in outputs[0].buffers { actual.append(try #require(buffer.content.withContiguousStorageIfAvailable { Data($0) })) }
            PCMTestFixture.expectAudiblyEquivalent(PCMTestFixture.samples(actual), expected.samples, channels: expected.channels, sampleRate: expected.rate)
            #expect(try await store.episode(id: 1)?.userState.playState == .played)
            engine.unload(); try await store.close()
            let reopened = try FeedLibraryStore(url: database)
            #expect(try await reopened.episode(id: 1)?.userState.playState == .played)
            try await reopened.close()
        } catch { engine.unload(); try? await store.close(); throw error }
    }
}
