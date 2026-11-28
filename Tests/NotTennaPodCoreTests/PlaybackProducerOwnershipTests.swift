import Foundation
import Synchronization
import Testing
@testable import NotTennaPodCore

/// Closing an episode while its load is blocked must stop the load: the public producer is the only owner of the stop
/// edge (its deinit stops the load), and nothing the running load or a read lease holds keeps it alive. For each
/// producer family, a load blocked in an input read and a load held at the byte budget, each without and with a
/// surviving read lease. The owner's release is asserted immediately after the last reference is dropped; the
/// consequences (the blocked read leaves, the input is cancelled, the failure observer retires, the load exits and
/// releases its input) are then checked with bounded conditions. If the owner was not released, the test stops it
/// through a weak reference so outstanding work is joined.
@Suite(.serialized) struct PlaybackProducerOwnershipTests {
    enum Family: String, Sendable, CaseIterable { case native, mp3, ffmpeg }
    enum Blocked: String, Sendable, CaseIterable { case input, budget }
    struct Case: Sendable, CustomStringConvertible {
        let family: Family, blocked: Blocked, lease: Bool
        var description: String { "\(family) \(blocked) \(lease ? "with a lease" : "no lease")" }
    }
    static let cases = Family.allCases.flatMap { family in Blocked.allCases.flatMap { blocked in
        [false, true].map { Case(family: family, blocked: blocked, lease: $0) } } }

    private func bytes(_ name: String, _ folder: String) throws -> Data {
        try Data(contentsOf: #require(Bundle.module.url(forResource: name, withExtension: nil, subdirectory: folder)))
    }
    /// 48 kHz stereo PCM16 WAV of a quiet tone: past the native producer's 1 MiB load-decision interval.
    static func wav(seconds: Int) -> Data {
        let rate = 48_000, channels = 2, frames = seconds * rate, size = frames * channels * 2
        var data = Data("RIFF".utf8)
        func append<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        append(UInt32(36 + size)); data.append(contentsOf: Data("WAVEfmt ".utf8))
        append(UInt32(16)); append(UInt16(1)); append(UInt16(channels)); append(UInt32(rate))
        append(UInt32(rate * channels * 2)); append(UInt16(channels * 2)); append(UInt16(16))
        data.append(contentsOf: Data("data".utf8)); append(UInt32(size))
        var samples = [Int16](repeating: 0, count: frames * channels)
        for frame in 0..<frames {
            let value = Int16(4_000 * sin(2 * Double.pi * 440 * Double(frame) / Double(rate)))
            samples[frame * 2] = value; samples[frame * 2 + 1] = value
        }
        samples.withUnsafeBytes { data.append(contentsOf: $0) }
        return data
    }
    private func media(_ c: Case) throws -> Data {
        switch (c.family, c.blocked) {
        case (.native, .input): return try bytes("tone.wav", "Fixtures/StreamingFormats")
        case (.native, .budget): return Self.wav(seconds: 30)
        case (.mp3, _): return try bytes("half-hour.mp3", "Fixtures/LongMP3")
        case (.ffmpeg, _): return try bytes("long-opus.webm", "Fixtures/PacketProducer")
        }
    }

    @Test(.timeLimit(.minutes(1)), arguments: cases)
    func droppedOwnerStopsABlockedLoad(_ c: Case) async throws {
        let data = try media(c)
        // The input-blocked FFmpeg load stops at the gate after its demux opened from the prefix (cues at the end served).
        var input: PlaybackGatedInput? = c.blocked == .budget ? PlaybackGatedInput(data, open: data.count)
            : c.family == .ffmpeg ? PlaybackGatedInput(data, open: 524_288, tailOpen: data.count - 262_144)
            : PlaybackGatedInput(data, open: 32_768)
        let gate = input!.gate
        weak let observedInput = input
        let target: Int64 = c.blocked == .budget ? 2 * 65_536 : PlaybackLoadControl.audioTargetBytes
        var lease: Lease?
        var waiting: Task<String, Never>?
        let dropped: Bool
        switch c.family {
        case .native:
            var producer: NativeAudioPacketProducer? = NativeAudioPacketProducer(input: input!,
                timeline: .init(durationMicroseconds: 8_000_000, seekable: true), format: .wav, targetBytes: target)
            input = nil
            weak let observed = producer
            #expect(await playbackEventually { c.blocked == .input ? gate.waitingReaders > 0 : producer!.snapshot().waitingForBudget },
                "the load never reached its blocked state")
            if c.lease {
                let native = producer!.makeReadLease()
                lease = .native(native)
                _ = try native.configuration()
                if c.blocked == .input {
                    while producer!.snapshot().unreadPackets > 0 { _ = try native.next() }
                    waiting = Task.detached { do { _ = try native.next(); return "returned" } catch { return "\(type(of: error))" } }
                    #expect(await playbackEventually { producer!.snapshot().waitingConsumer }, "the read never waited")
                }
            }
            producer = nil
            dropped = observed == nil
            #expect(dropped, "dropping the last reference did not release the producer")
            if let survivor = observed { survivor.stop() }
        case .mp3:
            var producer: NativeMP3PacketProducer? = NativeMP3PacketProducer(input: input!, prepareSourceTimeline: true, targetBytes: target)
            input = nil
            weak let observed = producer
            #expect(await playbackEventually { c.blocked == .input ? gate.waitingReaders > 0 : producer!.snapshot().waitingForBudget },
                "the load never reached its blocked state")
            if c.lease {
                let mp3 = producer!.makeReadLease()
                lease = .mp3(mp3)
                if c.blocked == .input {
                    while producer!.snapshot().unreadPackets > 0 { _ = try mp3.next() }
                    waiting = Task.detached { do { _ = try mp3.next(); return "returned" } catch { return "\(type(of: error))" } }
                    #expect(await playbackEventually { producer!.snapshot().waitingConsumer }, "the read never waited")
                }
            }
            producer = nil
            dropped = observed == nil
            #expect(dropped, "dropping the last reference did not release the producer")
            if let survivor = observed { survivor.stop() }
        case .ffmpeg:
            var producer: FFmpegPacketProducer? = try await FFmpegPacketProducer.open(input: input!, targetBytes: target)
            input = nil
            weak let observed = producer
            #expect(await playbackEventually { c.blocked == .input ? gate.waitingReaders > 0 : producer!.snapshot().waitingForBudget },
                "the load never reached its blocked state")
            if c.lease {
                let ffmpeg = producer!.makeReadLease()
                lease = .ffmpeg(ffmpeg)
                if c.blocked == .input {
                    while producer!.snapshot().unread > 0 { _ = try await ffmpeg.next() }
                    waiting = Task { do { _ = try await ffmpeg.next(); return "returned" } catch { return "\(type(of: error))" } }
                    #expect(await playbackEventually { producer!.snapshot().waitingConsumer }, "the read never waited")
                }
            }
            producer = nil
            dropped = observed == nil
            #expect(dropped, "dropping the last reference did not release the producer")
            if let survivor = observed { survivor.stop() }
        }
        if c.blocked == .input {
            #expect(await playbackEventually { gate.waitingReaders == 0 }, "the blocked input read did not leave")
        }
        #expect(await playbackEventually { gate.isCancelled }, "the input was not cancelled")
        #expect(await playbackEventually { gate.failure.subscriberCount == 0 }, "the failure observer was not retired")
        if let waiting { #expect(await waiting.value == "CancellationError", "the waiting read did not end with CancellationError") }
        if let lease { #expect(await lease.nextOutcome() == "CancellationError", "a later read on the surviving lease did not end") }
        lease = nil
        #expect(await playbackEventually { observedInput == nil }, "the load did not exit and release its input")
    }

    /// Stopping a producer whose load is still reading its first bytes wakes the waiting reader with
    /// `CancellationError` and joins the load (the native and MP3 counterparts of
    /// `FFmpegPacketProducerTests.cancellationDuringOpeningWakesAndJoinsNativeRead`).
    @Test(.timeLimit(.minutes(1)), arguments: [Family.native, .mp3])
    func stoppingWhileOpeningWakesTheReaderAndJoinsTheLoad(_ family: Family) async throws {
        let data = family == .native ? try bytes("tone.wav", "Fixtures/StreamingFormats") : try bytes("half-hour.mp3", "Fixtures/LongMP3")
        let input = PlaybackGatedInput(data, open: 0)
        let reading: Task<String, Never>
        let stop: @Sendable () -> Void
        let join: @Sendable () async -> Void
        switch family {
        case .native:
            let producer = NativeAudioPacketProducer(input: input, timeline: .init(durationMicroseconds: 8_000_000, seekable: true), format: .wav)
            let lease = producer.makeReadLease()
            reading = Task.detached { do { _ = try lease.configuration(); return "configured" } catch { return "\(type(of: error))" } }
            stop = { producer.stop() }; join = { await producer.waitForExit() }
        default:
            let producer = NativeMP3PacketProducer(input: input, prepareSourceTimeline: true)
            let lease = producer.makeReadLease()
            reading = Task.detached { do { _ = try lease.next(); return "read" } catch { return "\(type(of: error))" } }
            stop = { producer.stop() }; join = { await producer.waitForExit() }
        }
        #expect(await playbackEventually { input.gate.waitingReaders > 0 }, "the load never reached its first read")
        stop()
        #expect(await reading.value == "CancellationError")
        let joined = Task { await join(); return true }
        #expect(await playbackEventually { input.gate.waitingReaders == 0 && input.gate.isCancelled })
        #expect(await joined.value)
    }

    /// A read waits while the load is blocked in its input: a second read is rejected with `concurrentRead`, cancelling
    /// the waiting read's lease ends it with `CancellationError`, and stopping the producer then ends the load and
    /// releases its input read (the native and MP3 counterparts of
    /// `FFmpegPacketProducerTests.cancellingWaitingConsumerWakesBothSidesAndRejectsConcurrentPull`).
    @Test(.timeLimit(.minutes(1)), arguments: [Family.native, .mp3])
    func cancellingTheWaitingReadWakesBothSidesAndRejectsAConcurrentRead(_ family: Family) async throws {
        let data = family == .native ? try bytes("tone.wav", "Fixtures/StreamingFormats") : try bytes("playback-30sec.mp3", "Fixtures")
        let input = PlaybackGatedInput(data, open: 32_768)
        let read: @Sendable () -> String
        let unread: () -> Int, waitingConsumer: () -> Bool, exited: () -> Bool
        let cancel: () -> Void, stop: () -> Void, join: @Sendable () async -> Void
        switch family {
        case .native:
            let producer = NativeAudioPacketProducer(input: input, timeline: .init(durationMicroseconds: 8_000_000, seekable: true), format: .wav)
            let lease = producer.makeReadLease()
            _ = try lease.configuration()
            read = { do { _ = try lease.next(); return "returned" } catch { return "\(error)" } }
            unread = { producer.snapshot().unreadPackets }; waitingConsumer = { producer.snapshot().waitingConsumer }
            exited = { producer.snapshot().exited }
            cancel = { lease.cancel() }; stop = { producer.stop() }; join = { await producer.waitForExit() }
        default:
            let producer = NativeMP3PacketProducer(input: input, prepareSourceTimeline: true)
            let lease = producer.makeReadLease()
            read = { do { _ = try lease.next(); return "returned" } catch { return "\(error)" } }
            unread = { producer.snapshot().unreadPackets }; waitingConsumer = { producer.snapshot().waitingConsumer }
            exited = { producer.snapshot().exited }
            cancel = { lease.cancel() }; stop = { producer.stop() }; join = { await producer.waitForExit() }
        }
        defer { stop() }
        #expect(await playbackEventually { input.gate.waitingReaders > 0 }, "the load never blocked in its input")
        while unread() > 0 { _ = read() }
        let waiting = Task.detached { read() }
        #expect(await playbackEventually { waitingConsumer() }, "the read did not wait")
        #expect(read() == "\(NativePCMDecoder.Failure.concurrentRead)", "a second read was not rejected")
        cancel()
        #expect(await waiting.value == "\(CancellationError())", "the waiting read did not end with CancellationError")
        stop()
        let joined = Task { await join(); return true }
        #expect(await joined.value)
        #expect(exited() && !waitingConsumer(), "the load did not exit, or a read still waits")
        #expect(input.gate.waitingReaders == 0 && input.gate.isCancelled, "the input read was not released and cancelled")
    }

    enum Lease: Sendable {
        case native(NativeAudioPacketProducer.ReadLease), mp3(NativeMP3PacketProducer.ReadLease), ffmpeg(FFmpegPacketProducer.ReadLease)
        func nextOutcome() async -> String {
            do {
                switch self {
                case .native(let lease): _ = try lease.next()
                case .mp3(let lease): _ = try lease.next()
                case .ffmpeg(let lease): _ = try await lease.next()
                }
                return "returned"
            } catch { return "\(type(of: error))" }
        }
    }
}
