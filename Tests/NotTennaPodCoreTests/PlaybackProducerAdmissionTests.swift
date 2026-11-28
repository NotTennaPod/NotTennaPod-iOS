import Foundation
import Synchronization
import Testing
@testable import NotTennaPodCore

/// One waiting read per producer: two reads started together on one lease over an empty queue (without first waiting
/// for the producer to show a waiting consumer) admit exactly one; the other is rejected with `concurrentRead`.
/// Cancelling the lease ends the admitted read with `CancellationError`, and a replacement reader then receives the
/// retained audio without a packet lost or repeated.
@Suite(.serialized) struct PlaybackProducerAdmissionTests {
    enum Family: String, Sendable, CaseIterable { case native, mp3, ffmpeg }
    struct Case: Sendable, CustomStringConvertible {
        let family: Family, iteration: Int
        var description: String { "\(family) #\(iteration)" }
    }
    static let cases = Family.allCases.flatMap { family in (0..<8).map { Case(family: family, iteration: $0) } }

    private func url(_ name: String, _ folder: String) throws -> URL {
        try #require(Bundle.module.url(forResource: name, withExtension: nil, subdirectory: folder))
    }
    private static func outcome(_ body: () throws -> Void) -> String {
        do { try body(); return "packet" } catch { return "\(error)" }
    }

    @Test(.timeLimit(.minutes(1)), arguments: cases)
    func twoReadsAtOnceAdmitOneAndRejectTheOther(_ c: Case) async throws {
        let results = Mutex<[String]>([])
        let concurrent = "\(NativePCMDecoder.Failure.concurrentRead)", cancelled = "\(CancellationError())"
        switch c.family {
        case .native:
            let input = PlaybackGatedInput(try Data(contentsOf: url("tone.wav", "Fixtures/StreamingFormats")), open: 32_768)
            let producer = NativeAudioPacketProducer(input: input, timeline: .init(durationMicroseconds: 8_000_000, seekable: true), format: .wav)
            defer { producer.stop() }
            let lease = producer.makeReadLease()
            _ = try lease.configuration()
            #expect(await playbackEventually { input.gate.waitingReaders > 0 })
            var frames: Int64 = 0
            while producer.snapshot().unreadPackets > 0 {
                let batch = try #require(try lease.next())
                frames = batch.firstFrame + Int64(batch.packetCount)
            }
            let a = Task.detached { let value = Self.outcome { _ = try lease.next() }; results.withLock { $0.append(value) } }
            let b = Task.detached { let value = Self.outcome { _ = try lease.next() }; results.withLock { $0.append(value) } }
            #expect(await playbackEventually { results.withLock { $0.count } == 1 }, "neither read was rejected")
            lease.cancel()
            _ = await (a.value, b.value)
            let replacement = producer.makeReadLease()
            input.gate.open(.data)
            let next = try #require(try replacement.next())
            #expect(next.firstFrame == frames, "the replacement started at \(next.firstFrame), not \(frames)")
        case .mp3:
            let input = PlaybackGatedInput(try Data(contentsOf: url("playback-30sec.mp3", "Fixtures")), open: 32_768)
            let producer = NativeMP3PacketProducer(input: input, prepareSourceTimeline: true)
            defer { producer.stop() }
            let lease = producer.makeReadLease()
            #expect(await playbackEventually { input.gate.waitingReaders > 0 })
            var frames: Int64 = 0
            while producer.snapshot().unreadPackets > 0 {
                let batch = try #require(try lease.next())
                frames = batch.firstFrame + batch.frameCount
            }
            let a = Task.detached { let value = Self.outcome { _ = try lease.next() }; results.withLock { $0.append(value) } }
            let b = Task.detached { let value = Self.outcome { _ = try lease.next() }; results.withLock { $0.append(value) } }
            #expect(await playbackEventually { results.withLock { $0.count } == 1 }, "neither read was rejected")
            lease.cancel()
            _ = await (a.value, b.value)
            let replacement = producer.makeReadLease()
            input.gate.open(.data)
            let next = try #require(try replacement.next())
            #expect(next.firstFrame == frames, "the replacement started at \(next.firstFrame), not \(frames)")
        case .ffmpeg:
            let file = try url("long-opus.webm", "Fixtures/PacketProducer")
            let data = try Data(contentsOf: file)
            let expected: [FFmpegEncodedPacket.Snapshot] = try {
                let demux = try FFmpegDemuxContext(url: file)
                var result: [FFmpegEncodedPacket.Snapshot] = []
                while let packet = try demux.next() { result.append(packet.snapshot()) }
                return result
            }()
            let input = PlaybackGatedInput(data, open: 524_288, tailOpen: data.count - 262_144)
            let producer = try await FFmpegPacketProducer.open(input: input)
            let old = producer.makeReadLease()
            #expect(await playbackEventually { input.gate.waitingReaders > 0 })
            var prefix = 0
            while producer.snapshot().unread > 0 {
                #expect(try #require(try await old.next()).snapshot() == expected[prefix]); prefix += 1
            }
            let a = Task { do { _ = try await old.next(); results.withLock { $0.append("packet") } } catch { results.withLock { $0.append("\(error)") } } }
            let b = Task { do { _ = try await old.next(); results.withLock { $0.append("packet") } } catch { results.withLock { $0.append("\(error)") } } }
            #expect(await playbackEventually { results.withLock { $0.count } == 1 }, "neither read was rejected")
            old.cancel()
            _ = await (a.value, b.value)
            input.gate.open(.data)
            #expect(await playbackEventually(seconds: 20) { producer.snapshot().ended }, "the load did not reach the end")
            let current = producer.makeReadLease()
            #expect(try current.seekWithinBuffer(to: 0))
            var index = 0
            while let packet = try await current.next() {
                if index < expected.count { #expect(packet.snapshot() == expected[index], "packet \(index) differs") }
                index += 1
            }
            #expect(index == expected.count && producer.snapshot().retained == expected.count)
            await producer.cancel()
        }
        let outcomes = results.withLock { $0 }
        #expect(outcomes.count == 2 && outcomes.first == concurrent, "\(c): \(outcomes)")
        #expect(outcomes.last == cancelled, "\(c): the admitted read did not end with CancellationError: \(outcomes)")
    }
}
