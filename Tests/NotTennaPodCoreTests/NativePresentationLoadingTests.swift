import CoreMedia
import Foundation
import Testing
@testable import NotTennaPodCore

/// `PCMPresentationLoadingTests`' two loading-past-the-budget checks, written for the FFmpeg producer, on the native
/// producers: `NativeAudioPacketProducer` for a downloaded FLAC, ADTS and MP4 with the same small byte target, and
/// `NativeMP3PacketProducer` for a downloaded MP3 at the production target (its source fixes the target). Loading must
/// continue past the budget, and in wall-clock time across the point where it first stopped the renderer must never
/// run out of audio.
@Suite(.serialized) @MainActor struct NativePresentationLoadingTests {
    private enum Failure: Error { case deadline, playbackDeadline(reached: Int64, target: Int64) }
    private func wait(seconds: Int = 5, _ predicate: () async -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(seconds))
        while !(await predicate()) {
            guard ContinuousClock.now < deadline else { throw Failure.deadline }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
    nonisolated static let names = ["long.flac", "long.aac", "long.m4a"]
    private func makeProducer(_ name: String) async throws -> NativeAudioPacketProducer {
        let url = try #require(Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "Fixtures/LongNativeFormats"))
        let format: NativeAudioSourceTimeline.Format = name.hasSuffix(".flac") ? .flac : name.hasSuffix(".aac") ? .adts : .mp4
        let file = try LocalAudioBytes(url: url)
        let timeline = try await NativeAudioSourceTimeline.read(input: file.lease(), format: format)
        return NativeAudioPacketProducer(input: file.lease(), timeline: timeline, format: format, targetBytes: 2 * 65_536)
    }

    @Test(.timeLimit(.minutes(2)), arguments: names)
    func longEpisodeKeepsLoadingAndPlayingPastTheMemoryBudget(name: String) async throws {
        let producer = try await makeProducer(name)
        let decoder = try await NativeBufferedAudioDecoder.open(producer: producer, maximumFrames: 65_536)
        let transport = ClockTransport()
        let session = try SampleBufferPlaybackSession(stream: LocalPCMPlaybackStream(decoder: decoder,
            skipSilence: false, maximumOutputFrames: 65_536), transport: transport, maximumQueuedBuffers: 2)
        defer { session.close() }
        try await session.prepare()
        try await wait { producer.snapshot().waitingForBudget }
        let end = try #require(producer.snapshot().bufferedRange?.upperBound)
        #expect(end < 300_000_000)
        let target = end + 5_000_000
        try session.play()
        let deadline = ContinuousClock.now.advanced(by: .seconds(20))
        while (try session.mediaMicroseconds ?? 0) < target {
            guard ContinuousClock.now < deadline else {
                let s = producer.snapshot()
                Issue.record("\(name): stalled at \((try? session.mediaMicroseconds) ?? -1) µs of \(target); waiting for budget \(s.waitingForBudget), consumer waiting \(s.waitingConsumer), unread \(s.unreadPackets), allocated \(s.allocatedBytes)")
                throw Failure.playbackDeadline(reached: (try? session.mediaMicroseconds) ?? -1, target: target)
            }
            if let error = session.failure { throw error }
            if session.state == .playing { transport.advance(session.writtenFrames) }
            await Task.yield()
        }
        let loadedThrough = try #require(producer.snapshot().bufferedRange?.upperBound)
        #expect(loadedThrough > end && session.failure == nil)
    }

    @Test(.timeLimit(.minutes(2)), arguments: names, [Float(1), 4])
    func pastTheMemoryBudgetLoadingKeepsUpWithRealTimePlayback(name: String, speed: Float) async throws {
        let producer = try await makeProducer(name)
        let decoder = try await NativeBufferedAudioDecoder.open(producer: producer)
        let transport = ClockTransport()
        let session = try SampleBufferPlaybackSession(stream: LocalPCMPlaybackStream(decoder: decoder,
            skipSilence: false, speed: speed), transport: transport)
        defer { session.close() }
        try await session.prepare()
        try await wait { producer.snapshot().waitingForBudget }
        let end = try #require(producer.snapshot().bufferedRange?.upperBound)
        try session.play()
        let fastDeadline = ContinuousClock.now.advanced(by: .seconds(20))
        while (try session.mediaMicroseconds ?? 0) < end - 3_000_000 {
            guard ContinuousClock.now < fastDeadline else { throw Failure.playbackDeadline(reached: (try? session.mediaMicroseconds) ?? -1, target: end) }
            if let error = session.failure { throw error }
            if session.state == .playing { transport.advance(session.writtenFrames) }
            await Task.yield()
        }
        let base = session.presentedFrames, start = ContinuousClock.now
        var starved: Duration = .zero, last = start
        while start.duration(to: .now) < .seconds(10) {
            if let error = session.failure { throw error }
            let now = ContinuousClock.now, elapsed = start.duration(to: now)
            let due = base + Int64(Double(elapsed.components.seconds) * 48_000 + Double(elapsed.components.attoseconds) * 48_000 / 1e18)
            if due > session.writtenFrames { starved += last.duration(to: now) }
            last = now
            if session.state == .playing || session.state == .buffering { transport.advance(min(due, session.writtenFrames)) }
            try await Task.sleep(for: .milliseconds(5))
        }
        let reached = try #require(try session.mediaMicroseconds)
        #expect(reached > end + Int64(Double(speed) * 5_000_000), "\(name) \(speed)×: playback reached \(reached) µs; loading had stopped at \(end) µs")
        #expect(starved < .milliseconds(150), "\(name) \(speed)×: audio ran out for \(starved) around the memory budget")
        #expect(session.failure == nil)
    }

    /// The same real-time check for MP3 through the downloaded-MP3 source, at the production byte target: the long
    /// MP3 first stops loading about 18 minutes in; playback is fast-forwarded to 3 s before that point, then
    /// presented in wall-clock time across it.
    @Test(.timeLimit(.minutes(4)), arguments: [Float(1), 3])
    func mp3PastTheProductionBudgetKeepsUpWithRealTimePlayback(speed: Float) async throws {
        let url = try #require(Bundle.module.url(forResource: "half-hour.mp3", withExtension: nil, subdirectory: "Fixtures/LongMP3"))
        let source = NativeMP3PlaybackSource(localURL: url, file: try LocalAudioBytes(url: url))
        let decoder = try await source.makeDecoder(start: .zero, prepareSourceTimeline: true)
        let transport = ClockTransport(rate: 44_100)
        let session = try SampleBufferPlaybackSession(stream: LocalPCMPlaybackStream(decoder: decoder,
            skipSilence: false, speed: speed), transport: transport)
        defer { session.close() }
        try await session.prepare()
        try await wait(seconds: 30) { decoder.producerSnapshot.waitingForBudget }
        let end = try #require(decoder.producerSnapshot.bufferedRange?.upperBound)
        #expect(end < 1_800_000_000 - 60_000_000, "the budget did not stop loading before the end of the file")
        try session.play()
        let fastDeadline = ContinuousClock.now.advanced(by: .seconds(150))
        while (try session.mediaMicroseconds ?? 0) < end - 3_000_000 {
            guard ContinuousClock.now < fastDeadline else { throw Failure.playbackDeadline(reached: (try? session.mediaMicroseconds) ?? -1, target: end) }
            if let error = session.failure { throw error }
            if session.state == .playing { transport.advance(session.writtenFrames) }
            await Task.yield()
        }
        let base = session.presentedFrames, start = ContinuousClock.now
        var starved: Duration = .zero, last = start
        while start.duration(to: .now) < .seconds(10) {
            if let error = session.failure { throw error }
            let now = ContinuousClock.now, elapsed = start.duration(to: now)
            let due = base + Int64(Double(elapsed.components.seconds) * 44_100 + Double(elapsed.components.attoseconds) * 44_100 / 1e18)
            if due > session.writtenFrames { starved += last.duration(to: now) }
            last = now
            if session.state == .playing || session.state == .buffering { transport.advance(min(due, session.writtenFrames)) }
            try await Task.sleep(for: .milliseconds(5))
        }
        let reached = try #require(try session.mediaMicroseconds)
        #expect(reached > end + Int64(Double(speed) * 5_000_000), "\(speed)×: playback reached \(reached) µs; loading had stopped at \(end) µs")
        #expect(starved < .milliseconds(150), "\(speed)×: audio ran out for \(starved) around the memory budget")
        #expect(session.failure == nil)
    }

    private final class ClockTransport: PCMPresentationTransport {
        let rate: Int32
        init(rate: Int32 = 48_000) { self.rate = rate }
        var currentTime = CMTime.zero
        var onTimeChanged: (@MainActor () -> Void)?
        var onFailure: (@MainActor (any Error) -> Void)?
        func enqueue(_ buffer: CMReadySampleBuffer<CMReadOnlyDataBlockBuffer>) async throws {}
        func setPlaying(_ playing: Bool, at time: CMTime) { currentTime = time }
        func observeEnd(_ time: CMTime) {}
        func finishEnqueuing() {}
        func stopMonitoring() {}
        func close() {}
        func advance(_ frame: Int64) { currentTime = CMTime(value: frame, timescale: rate); onTimeChanged?() }
    }
}
