import Foundation
import Synchronization
import Testing
@testable import NotTennaPodCore

/// The source-retry rules every packet producer applies, at the producer, with a gated input and a `PCMSourceRetry`
/// the test drives (Media3's rules, `PlaybackLoadRetryPolicy`):
/// - once the outstanding error is committed for the drain, the period ends for the waiting reader, a late successful
///   read admits nothing and a late failing read changes nothing: the committed error stays the one reported;
/// - while no presentation owns the retry, a reader that has read everything and waits for a failing source gets the
///   outstanding error, as Media3's `Loader.maybeThrowError` does.
/// Every producer applies them through its shared loader (`EncodedPacketLoader`).
@Suite(.serialized) struct PlaybackProducerRetryRuleTests {
    enum Family: String, Sendable, CaseIterable { case native, mp3, ffmpeg }
    enum Late: String, Sendable, CaseIterable { case success, failure }

    private func bytes(_ name: String, _ folder: String) throws -> Data {
        try Data(contentsOf: #require(Bundle.module.url(forResource: name, withExtension: nil, subdirectory: folder)))
    }
    private func input(_ family: Family, retry: PCMSourceRetry) throws -> PlaybackGatedInput {
        switch family {
        case .native: return PlaybackGatedInput(try bytes("tone.wav", "Fixtures/StreamingFormats"), open: 32_768, retry: retry)
        case .mp3: return PlaybackGatedInput(try bytes("playback-30sec.mp3", "Fixtures"), open: 32_768, retry: retry)
        case .ffmpeg:
            let data = try bytes("long-opus.webm", "Fixtures/PacketProducer")
            return PlaybackGatedInput(data, open: 524_288, tailOpen: data.count - 262_144, retry: retry)
        }
    }
    /// Four failed load attempts without progress make the error outstanding (the fourth passes Media3's minimum
    /// retry count of three).
    private func failFourTimes(_ retry: PCMSourceRetry) throws {
        for _ in 0..<4 { _ = try retry.plan(for: URLError(.networkConnectionLost), lengthKnown: true) }
        #expect(retry.currentError != nil)
    }
    private static func label(_ error: any Error) -> String {
        (error as? URLError).map { "URLError \($0.code.rawValue)" } ?? "\(type(of: error))"
    }

    /// After the commit, a late successful read admits nothing; the period stays ended for the reader.
    @Test(.timeLimit(.minutes(1)), arguments: Family.allCases)
    func committedDrainRejectsLateSuccessfulPackets(family: Family) async throws {
        try await committedDrain(family: family, late: .success)
    }

    /// At the producer: after the commit, a late read that fails differently changes nothing; the committed error
    /// stays the one reported, and the producer publishes no failure of its own.
    @Test(.timeLimit(.minutes(1)), arguments: Family.allCases)
    func committedDrainIgnoresALaterLoaderFailure(family: Family) async throws {
        try await committedDrain(family: family, late: .failure)
    }

    private func committedDrain(family: Family, late: Late) async throws {
        let body = {
            let retry = PCMSourceRetry(sleep: { _ in }), presentation = retry.claimPresentation()
            defer { withExtendedLifetime(presentation) {} }
            let input = try self.input(family, retry: retry)
            let lateError = URLError(.badServerResponse)
            var measure: () -> (written: Int64, unread: Int, ended: Bool)
            var stop: () -> Void, join: () async -> Void
            var ownFailure: () -> (any Error)?, usable: () -> Bool
            var waiting: Task<String, Never>
            switch family {
            case .native:
                let producer = NativeAudioPacketProducer(input: input, timeline: .init(durationMicroseconds: 8_000_000, seekable: true), format: .wav)
                let lease = producer.makeReadLease()
                _ = try lease.configuration()
                #expect(await playbackEventually { input.gate.waitingReaders > 0 })
                while producer.snapshot().unreadPackets > 0 { _ = try lease.next() }
                waiting = Task.detached { do { return try lease.next() == nil ? "end" : "packet" } catch { return Self.label(error) } }
                #expect(await playbackEventually { producer.snapshot().waitingConsumer })
                measure = { let s = producer.snapshot(); return (s.encodedBytes, s.unreadPackets, s.ended) }
                stop = { producer.stop() }; join = { await producer.waitForExit() }
                ownFailure = { producer.sourceFailure.error }; usable = { producer.bufferState.snapshot.isUsable }
            case .mp3:
                let producer = NativeMP3PacketProducer(input: input, prepareSourceTimeline: true)
                let lease = producer.makeReadLease()
                #expect(await playbackEventually { input.gate.waitingReaders > 0 })
                while producer.snapshot().unreadPackets > 0 { _ = try lease.next() }
                waiting = Task.detached { do { return try lease.next() == nil ? "end" : "packet" } catch { return Self.label(error) } }
                #expect(await playbackEventually { producer.snapshot().waitingConsumer })
                measure = { let s = producer.snapshot(); return (s.parsedFrames, s.unreadPackets, s.ended) }
                stop = { producer.stop() }; join = { await producer.waitForExit() }
                ownFailure = { producer.sourceFailure.error }; usable = { producer.bufferState.snapshot.isUsable }
            case .ffmpeg:
                let producer = try await FFmpegPacketProducer.open(input: input)
                let lease = producer.makeReadLease()
                #expect(await playbackEventually { input.gate.waitingReaders > 0 })
                while producer.snapshot().unread > 0 { _ = try await lease.next() }
                waiting = Task { do { return try await lease.next() == nil ? "end" : "packet" } catch { return Self.label(error) } }
                #expect(await playbackEventually { producer.snapshot().waitingConsumer })
                measure = { let s = producer.snapshot(); return (s.writeIndex, s.unread, s.ended) }
                // The FFmpeg producer's exit is observed through its snapshot (it has no exit wait of its own).
                stop = { producer.stop() }
                join = { while !producer.snapshot().exited { try? await Task.sleep(for: .milliseconds(5)) } }
                ownFailure = { producer.sourceFailure.error }; usable = { producer.bufferState.snapshot.isUsable }
            }
            defer { stop() }
            try self.failFourTimes(retry)
            #expect(retry.commitErrorForDrain())
            let committed = try #require(retry.committedError as? URLError)
            // The period ends for the waiting reader once the error is committed.
            let ended = Mutex<String?>(nil)
            let watcher = Task { let value = await waiting.value; ended.withLock { $0 = value } }
            let periodEnded = await playbackEventually(seconds: 3) { ended.withLock { $0 } == "end" }
            #expect(periodEnded, "the waiting read did not end after the commit: \(ended.withLock { $0 } ?? "still waiting")")
            let before = measure()
            input.gate.open(late == .success ? .data : .error(lateError))
            // The loader processes the late result and exits on its own.
            let exited = Mutex(false)
            let exit = Task { await join(); exited.withLock { $0 = true } }
            let exitedAlone = await playbackEventually(seconds: 10) { exited.withLock { $0 } }
            #expect(exitedAlone, "the load did not exit after the late \(late) read")
            let after = measure()
            if !exitedAlone || ended.withLock({ $0 }) == nil { stop() }
            _ = await exit.value
            _ = await watcher.value
            #expect(after.written == before.written && after.unread == 0 && !after.ended,
                "a late \(late) read changed the load after the commit: \(before) -> \(after)")
            #expect(ownFailure() == nil, "the producer reported \(String(describing: ownFailure())) after the commit")
            #expect(usable(), "the producer's buffer state was retired after the commit")
            #expect((retry.committedError as? URLError)?.code == committed.code)
            #expect(ended.withLock { $0 } == "end", "the waiting read got \(ended.withLock { $0 } ?? "nothing") instead of the end")
        }
        try await body()
    }

    /// No presentation owns the retry (a decoder being prepared), the reader has read everything and waits, and
    /// the source keeps failing: the read throws the outstanding error instead of waiting.
    @Test(.timeLimit(.minutes(1)), arguments: Family.allCases)
    func readSurfacesTheOutstandingError(family: Family) async throws {
        let body = {
            let retry = PCMSourceRetry(sleep: { _ in })
            let input = try self.input(family, retry: retry)
            let outcome = Mutex<String?>(nil)
            var stop: () -> Void
            switch family {
            case .native:
                let producer = NativeAudioPacketProducer(input: input, timeline: .init(durationMicroseconds: 8_000_000, seekable: true), format: .wav)
                let lease = producer.makeReadLease()
                _ = try lease.configuration()
                #expect(await playbackEventually { input.gate.waitingReaders > 0 })
                while producer.snapshot().unreadPackets > 0 { _ = try lease.next() }
                Task.detached { let value: String; do { value = try lease.next() == nil ? "end" : "packet" } catch { value = Self.label(error) }; outcome.withLock { $0 = value } }
                #expect(await playbackEventually { producer.snapshot().waitingConsumer })
                stop = { producer.stop() }
            case .mp3:
                let producer = NativeMP3PacketProducer(input: input, prepareSourceTimeline: true)
                let lease = producer.makeReadLease()
                #expect(await playbackEventually { input.gate.waitingReaders > 0 })
                while producer.snapshot().unreadPackets > 0 { _ = try lease.next() }
                Task.detached { let value: String; do { value = try lease.next() == nil ? "end" : "packet" } catch { value = Self.label(error) }; outcome.withLock { $0 = value } }
                #expect(await playbackEventually { producer.snapshot().waitingConsumer })
                stop = { producer.stop() }
            case .ffmpeg:
                let producer = try await FFmpegPacketProducer.open(input: input)
                let lease = producer.makeReadLease()
                #expect(await playbackEventually { input.gate.waitingReaders > 0 })
                while producer.snapshot().unread > 0 { _ = try await lease.next() }
                Task { let value: String; do { value = try await lease.next() == nil ? "end" : "packet" } catch { value = Self.label(error) }; outcome.withLock { $0 = value } }
                #expect(await playbackEventually { producer.snapshot().waitingConsumer })
                stop = { producer.stop() }
            }
            defer { stop() }
            try self.failFourTimes(retry)
            let surfaced = await playbackEventually(seconds: 3) { outcome.withLock { $0 } != nil }
            if !surfaced { stop() }
            _ = await playbackEventually { outcome.withLock { $0 } != nil }
            #expect(surfaced && outcome.withLock { $0 } == "URLError \(URLError.networkConnectionLost.rawValue)",
                "the waiting read got \(outcome.withLock { $0 } ?? "nothing") instead of the outstanding error")
        }
        try await body()
    }
}
