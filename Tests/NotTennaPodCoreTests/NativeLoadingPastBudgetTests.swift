import CoreMedia
import Foundation
import Synchronization
import Testing
@testable import NotTennaPodCore

/// The state `FFmpegPacketProducer`'s on-demand rule names ("If the reader has consumed every loaded sample and is
/// waiting, playback can only advance with more input, so waiting for playback progress would stall it
/// permanently"), set up on each native producer as the app builds it for a downloaded episode
/// (`NativeAudioPacketProducer` for WAV, ADTS, FLAC and MP4; `NativeMP3PacketProducer`): the byte target is reached,
/// every loaded packet has been read, and the heard position is still zero, seconds behind them (decoded audio not
/// yet heard). The waiting read must be served, as `FFmpegPacketProducerTests.aWaitingReaderIsServedPastTheByteBudget`
/// shows for the FFmpeg producer.
@Suite(.serialized) struct NativeLoadingPastBudgetTests {
    private func wait(_ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !predicate() {
            guard ContinuousClock.now < deadline else { throw CancellationError() }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @Test func aWaitingReaderIsServedPastTheByteBudget() async throws {
        let url = try #require(Bundle.module.url(forResource: "long.flac", withExtension: nil, subdirectory: "Fixtures/LongNativeFormats"))
        let file = try LocalAudioBytes(url: url)
        let timeline = try await NativeAudioSourceTimeline.read(input: file.lease(), format: .flac)
        let producer = NativeAudioPacketProducer(input: file.lease(), timeline: timeline, format: .flac, targetBytes: 2 * 65_536)
        defer { producer.stop() }
        try await wait { producer.snapshot().waitingForBudget }
        let lease = producer.makeReadLease()
        defer { lease.cancel() }
        _ = try lease.configuration()
        // Read every loaded packet; the heard position stays at zero, seconds behind them.
        while producer.snapshot().unreadPackets > 0 { _ = try lease.next() }
        let loaded = producer.snapshot()
        try #require(loaded.waitingForBudget && !loaded.ended && loaded.unreadPackets == 0)
        let served = Mutex(false)
        let read = Task.detached { () -> Bool in
            let batch = try lease.next()
            served.withLock { $0 = true }
            return batch != nil
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !served.withLock({ $0 }), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        let stalled = !served.withLock { $0 }
        let state = producer.snapshot()
        if stalled { lease.cancel() }
        let packet = try? await read.value
        #expect(!stalled, "the waiting read was never served: waiting for budget \(state.waitingForBudget), consumer waiting \(state.waitingConsumer), unread \(state.unreadPackets), allocated \(state.allocatedBytes)")
        // Served with more audio, not ended early: most of the file is still to come.
        #expect(packet == true, "the waiting read returned no packet")
    }

    @Test func aWaitingMP3ReaderIsServedPastTheByteBudget() async throws {
        let url = try #require(Bundle.module.url(forResource: "half-hour.mp3", withExtension: nil, subdirectory: "Fixtures/LongMP3"))
        let file = try LocalAudioBytes(url: url)
        let producer = NativeMP3PacketProducer(input: file.lease(), prepareSourceTimeline: true, targetBytes: 2 * 65_536)
        defer { producer.stop() }
        try await wait { producer.snapshot().waitingForBudget }
        let lease = producer.makeReadLease()
        defer { lease.cancel() }
        while producer.snapshot().unreadPackets > 0 { _ = try lease.next() }
        let loaded = producer.snapshot()
        try #require(loaded.waitingForBudget && !loaded.ended && loaded.unreadPackets == 0)
        let served = Mutex(false)
        let read = Task.detached { () -> Bool in
            let batch = try lease.next()
            served.withLock { $0 = true }
            return batch != nil
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !served.withLock({ $0 }), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        let stalled = !served.withLock { $0 }
        let state = producer.snapshot()
        if stalled { lease.cancel() }
        let packet = try? await read.value
        #expect(!stalled, "the waiting read was never served: waiting for budget \(state.waitingForBudget), consumer waiting \(state.waitingConsumer), unread \(state.unreadPackets), allocated \(state.allocatedBytes)")
        // Served with more audio, not ended early: most of the file is still to come.
        #expect(packet == true, "the waiting read returned no packet")
    }

    /// A 48 kHz stereo PCM16 WAV: `silentFrames` of digital silence, then a 440 Hz tone.
    private static func wav(rate: Int, channels: Int, silentFrames: Int, toneFrames: Int) -> Data {
        let bytes = (silentFrames + toneFrames) * channels * 2
        var data = Data("RIFF".utf8)
        func append<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        append(UInt32(36 + bytes)); data.append(contentsOf: Data("WAVEfmt ".utf8))
        append(UInt32(16)); append(UInt16(1)); append(UInt16(channels)); append(UInt32(rate))
        append(UInt32(rate * channels * 2)); append(UInt16(channels * 2)); append(UInt16(16))
        data.append(contentsOf: Data("data".utf8)); append(UInt32(bytes))
        data.append(Data(count: silentFrames * channels * 2))
        var tone = [Int16](repeating: 0, count: toneFrames * channels)
        for frame in 0..<toneFrames {
            let value = Int16(12_000 * sin(2 * Double.pi * 440 * Double(frame) / Double(rate)))
            for channel in 0..<channels { tone[frame * channels + channel] = value }
        }
        tone.withUnsafeBytes { data.append(contentsOf: $0) }
        return data
    }

    /// The same state reached in playback, with skip-silence: a downloaded 48 kHz stereo WAV with 90 s of digital
    /// silence (16.5 MiB, past the 12.5 MiB byte target) and then a 2 s tone, through the app's selection with the
    /// production queue and byte target. Skipping reads the silence without presenting it, so the reader asks for more
    /// while the heard position stays behind what it read. The tone must be reached and the episode end; the renderer
    /// is the test's transport, presented as fast as it is fed.
    @Test(arguments: [Float(1), 1.75, 3]) @MainActor
    func skipSilenceThroughALongSilenceReachesTheTail(speed: Float) async throws {
        let rate = 48_000, channels = 2, toneFrames = 2 * rate
        let root = URL.temporaryDirectory.appendingPathComponent("silence-budget-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("episode.wav")
        try Self.wav(rate: rate, channels: channels, silentFrames: 90 * rate, toneFrames: toneFrames).write(to: url)
        var transports: [SampleBufferPCMOutputTests.Transport] = []
        let factories = PCMPlaybackFactory(cacheDirectory: root.appendingPathComponent("cache"),
            minimumQueuedSeconds: PCMRecoveryFactory.productionQueuedSeconds, makeTransport: {
                let transport = SampleBufferPCMOutputTests.Transport(); transports.append(transport); return transport
            })
        let factory = try #require(try await factories.processedIfSupported(url: url, proxy: PodcastProxy(), credentials: nil,
            userAgent: HTTPUserAgent.unversioned))
        let session = try await factory.make(positionMilliseconds: 0, parameters: .init(speed: speed, skipSilence: true))
        let transport = try #require(transports.last)
        // Preparation itself can wait for the stalled read; the deadline below bounds it too.
        let starting = Task { @MainActor in try await session.prepare(); try session.play() }
        defer { session.close(); starting.cancel() }
        var presented: Int64 = 0
        let deadline = ContinuousClock.now.advanced(by: .seconds(30))
        while session.state != .ended, session.failure == nil, ContinuousClock.now < deadline {
            // A renderer's clock runs only while it plays (the output pauses it to rebuffer).
            if transport.playing, presented < session.writtenFrames {
                presented = min(session.writtenFrames, presented + 4096)
                transport.advance(presented)
            }
            await Task.yield()
        }
        #expect(session.failure == nil, "\(speed)×: \(String(describing: session.failure))")
        #expect(session.state == .ended, "\(speed)×: stalled after \(presented) presented frames of \(session.writtenFrames) written")
        // The tone is not skipped: at least its length at this speed was written.
        #expect(Double(session.writtenFrames) >= 0.9 * Double(toneFrames) / Double(speed), "\(speed)×: \(session.writtenFrames) frames")
    }
}
