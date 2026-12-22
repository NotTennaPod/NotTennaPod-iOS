import CryptoKit
import Foundation
import Testing
@testable import NotTennaPodCore

/// An MP4 whose AAC is timed in other media ticks than it decodes to (`mdhd` timescale 24,000 for 48 kHz audio: each
/// 1,024-frame packet spans 1,024 ticks, 42.7 ms, but sounds for 21.3 ms) plays as Android does
/// (`Fixtures/NativeMP4Timeline/android-report.json`, Media3's extractor on an Android 16 emulator): with Media3's
/// duration, every sample from where playback starts, and positions and seeks in Media3's container time, which its
/// audio sink follows by resynchronizing whenever the two drift 200 ms apart (`PCMInputTimeline`). Downloaded and
/// streamed, of known and unknown length, through the app's selection (`PCMPlaybackFactory.processedIfSupported`, as
/// `ApplicationPlaybackEngine` calls it) and a session whose presentation the test advances.
///
/// `timeline-empty-track.m4a` has one audio track without samples: no audio at all, as Android's report shows (no
/// track, no duration). The person sees the playback error, not an episode that ends at once.
@MainActor @Suite(.serialized) struct MP4MediaTimescaleRouteTests {
    private struct Report: Decodable {
        let complete: Bool
        let cases: [Case]
        struct Case: Decodable {
            let name: String, knownLength: Bool, sha256: String, ended: Bool
            let maps: [Map], tracks: [Track]
        }
        struct Map: Decodable { let durationUs: Int64, points: [Point] }
        struct Point: Decodable { let targetUs: Int64, firstTimeUs: Int64 }
        struct Track: Decodable { let output: Output }
        struct Output: Decodable { let samples: Int64, firstTimeUs: Int64, lastTimeUs: Int64, formats: [Format] }
        struct Format: Decodable { let rate: Int }
    }
    enum Route: CaseIterable { case downloaded, streamedKnownLength, streamedUnknownLength }
    private final class Events { var failures: [String] = [], ended = false }

    private func fixture(_ name: String) throws -> URL {
        try #require(Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "Fixtures/NativeMP4Timeline"))
    }
    /// Android's case for these bytes and this length, checked against the bytes the report was made from.
    private func reference(_ name: String, route: Route, bytes: Data) throws -> Report.Case {
        let report = try JSONDecoder().decode(Report.self, from: Data(contentsOf: fixture("android-report.json")))
        try #require(report.complete)
        let found = try #require(report.cases.first { $0.name == name && $0.knownLength == (route != .streamedUnknownLength) })
        try #require(found.ended && SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined() == found.sha256)
        return found
    }
    /// The URL the app plays for this route: the file, or a loopback server answering ranges.
    private func withURL(_ route: Route, _ name: String, _ bytes: Data, _ body: (URL) async throws -> Void) async throws {
        guard route != .downloaded else { return try await body(fixture(name)) }
        let known = route == .streamedKnownLength
        let server = try await LoopbackHTTPServer.start { request in
            if let range = request.headers["range"], let offset = Int(range.dropFirst(6).dropLast()) {
                guard offset < bytes.count else { return .init(status: 416, headers: ["Content-Range": "bytes */\(bytes.count)"], body: Data()) }
                return .init(status: 206, headers: ["Content-Type": "audio/mp4",
                    "Content-Range": "bytes \(offset)-\(bytes.count - 1)/\(known ? String(bytes.count) : "*")"],
                    body: Data(bytes.dropFirst(offset)))
            }
            return .init(headers: ["Content-Type": "audio/mp4"], body: bytes, includeAutomaticContentLength: known)
        }
        defer { server.stop() }
        try await body(server.url)
    }

    @Test(arguments: ["timeline-track-priority.m4a", "timeline-media-timescale.m4a"], Route.allCases)
    func playsWithAndroidsDurationSamplesPositionsAndSeeks(name: String, route: Route) async throws {
        let bytes = try Data(contentsOf: fixture(name))
        let reference = try reference(name, route: route, bytes: bytes)
        let map = try #require(reference.maps.first), output = try #require(reference.tracks.first?.output)
        try #require(reference.tracks.count == 1 && output.samples > 1 && output.formats.map(\.rate) == [48000])
        // Media3 times sample k at first + k × step, a step being the media ticks one sample spans.
        func time(_ k: Int64) -> Int64 { output.firstTimeUs + k * (output.lastTimeUs - output.firstTimeUs) / (output.samples - 1) }
        try await withURL(route, name, bytes) { url in
            for start: Int64 in [0, 4_000_000] {
                // Android's seek map takes the target itself; its player then admits the samples from the target on.
                try #require(map.points.contains { $0.targetUs == start && $0.firstTimeUs == start })
                let first = try #require((0..<output.samples).first { time($0) >= start })
                let directory = URL.temporaryDirectory.appendingPathComponent("mp4-timescale-route-\(UUID())")
                defer { try? FileManager.default.removeItem(at: directory) }
                var transports: [SampleBufferPCMOutputTests.Transport] = []
                let factories = PCMPlaybackFactory(cacheDirectory: directory, makeTransport: {
                    let transport = SampleBufferPCMOutputTests.Transport(); transports.append(transport); return transport
                })
                let factory = try await factories.selected(url)
                let session = try await factory.make(positionMilliseconds: start / 1000, parameters: .init(speed: 1, skipSilence: false))
                defer { session.close() }
                try await session.prepare()
                let label = "\(name) \(route) from \(start) µs"
                let firstShown = try #require(try session.mediaMicroseconds, "\(label): no position")
                try session.play()
                let transport = try #require(transports.last)
                // Present the written audio 20 ms at a time, reading the media position shown at each step.
                var shown: [Int64] = [], presented: Int64 = 0
                let deadline = ContinuousClock.now.advanced(by: .seconds(30))
                while session.state != .ended, session.failure == nil, ContinuousClock.now < deadline {
                    // A renderer's clock runs only while it plays (the output pauses it to rebuffer).
                    if transport.playing, presented < session.writtenFrames {
                        presented = min(session.writtenFrames, presented + 960)
                        transport.advance(presented)
                        if let position = try session.mediaMicroseconds { shown.append(position) }
                    }
                    await Task.yield()
                }
                try #require(session.failure == nil, "\(label): \(String(describing: session.failure))")
                try #require(session.state == .ended, "\(label): never ended, \(presented) of \(session.writtenFrames) frames presented")
                #expect(session.sourceDurationMilliseconds == map.durationUs / 1000,
                    "\(label): duration \(String(describing: session.sourceDurationMilliseconds)) ms, Android \(map.durationUs / 1000) ms")
                // Every sample from there on, 1,024 frames each, within one packet: the edit of
                // timeline-track-priority.m4a ends partway through its last sample, which Media3 keeps and FFmpeg
                // leaves out (21 ms at the very end).
                let expected = (output.samples - first) * 1024
                // `FFmpegPlaybackSource` asks once whether the stream can seek, and one of unknown length can only when its
                // last byte is already here: on a slower network it starts at 0 instead, where Android seeks.
                withKnownIssue("A stream of unknown length still arriving starts at 0", isIntermittent: true) {
                    #expect(abs(firstShown - time(first)) <= 1000,
                        "\(label): starts at \(firstShown) µs, Android's sample \(first) at \(time(first)) µs")
                    #expect(abs(session.writtenFrames - expected) <= 1024,
                        "\(label): \(session.writtenFrames) frames heard, Android's samples \(first)–\(output.samples - 1) are \(expected)")
                } when: {
                    route == .streamedUnknownLength && start > 0 && firstShown == 0
                }
                // The position shown runs in Media3's container time to its last sample, not in the decoded audio's
                // (which ends at half of it).
                let last = try #require(shown.last, "\(label): no position shown")
                #expect(abs(last - output.lastTimeUs) <= 250_000, "\(label): ends at \(last) µs, Android's last sample at \(output.lastTimeUs) µs")
                #expect(zip(shown, shown.dropFirst()).allSatisfy { $0 <= $1 }, "\(label): the position went back")
            }
        }
    }

    @Test(arguments: Route.allCases)
    func anAudioTrackWithoutSamplesShowsThePlaybackError(route: Route) async throws {
        let name = "timeline-empty-track.m4a", bytes = try Data(contentsOf: fixture(name))
        let reference = try reference(name, route: route, bytes: bytes)
        // Android's extractor ends with no track and no duration (Media3's unset time): there is no audio to play.
        try #require(reference.tracks.isEmpty && reference.maps.map(\.durationUs) == [Int64.min + 1])
        try await withURL(route, name, bytes) { url in
            let directory = URL.temporaryDirectory.appendingPathComponent("mp4-empty-track-\(UUID())")
            defer { try? FileManager.default.removeItem(at: directory) }
            let factories = PCMPlaybackFactory(cacheDirectory: directory, makeTransport: { SampleBufferPCMOutputTests.Transport() })
            await #expect(throws: PlaybackTrackSelectionError.unsupported) { try await factories.selected(url) }
            // The app's engine fails the item with the error's description: the error dialog, with the generic
            // explanation above it (`LibraryViewController.showPlaybackError`). The episode does not end.
            let engine = ApplicationPlaybackEngine(muted: true, source: { _ in url }, localAccess: nil, factories: factories,
                makePCMEngine: { factory, source in
                    PCMPlaybackEngine(driver: PCMPlaybackEngineTests.Driver(), resolveFactory: { _, _ in factory }, source: { _ in source })
                })
            defer { engine.unload() }
            let events = Events()
            engine.onEvent = { event in
                if case .failed(_, let message) = event { events.failures.append(message) }
                if case .ended = event { events.ended = true }
            }
            engine.load(episode: LibraryEpisode(id: 1, details: .init(identifier: "1", title: "No audio",
                media: .init(url: url.absoluteString, size: 0))), generation: UUID(), positionMilliseconds: 0)
            engine.play(commandID: UUID())
            #expect(await playbackEventually { !events.failures.isEmpty || events.ended })
            #expect(!events.ended && events.failures.count == 1)
            #expect(events.failures.map { PlaybackFailureExplanation(details: $0) } == [.generic])
        }
    }
}
