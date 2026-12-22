import CoreMedia
import Foundation
import Synchronization
import Testing
@testable import NotTennaPodCore

/// What a listener gets when a stream's source fails, for every packet producer, through the presentation session
/// (Media3's rules, `PlaybackLoadRetryPolicy`):
/// - a live stream (no length, no duration) that drops plays what it buffered, then asks for the restart at zero;
/// - a finite stream whose source keeps failing plays what it buffered, then reports the error;
/// - an error committed for the drain stays the one reported, after the codec and processor tail is heard, even if
///   the loader then fails differently.
/// The renderer is a test transport presenting what is written (at once, or at a multiple of real time where a renderer
/// running ahead of the decoder would hide the case); the waits are short.
@Suite(.serialized, .shortStreamingWaits) @MainActor struct PlaybackRetryPeriodEndTests {
    struct Case: Sendable, CustomStringConvertible {
        let name: String, folder: String, type: String, rate: Int32, ffmpeg: Bool
        var description: String { name }
    }
    @MainActor final class Transport: PCMPresentationTransport {
        var currentTime = CMTime.zero
        var onTimeChanged: (@MainActor () -> Void)?
        var onFailure: (@MainActor (any Error) -> Void)?
        var playing = false, closed = false
        private(set) var endFrame: Int64 = 0
        let rate: Int32
        /// Presentation speed as a multiple of real time; infinite presents everything written at once.
        let pace: Double
        private var playingFrom: (wall: ContinuousClock.Instant, frame: Int64)?
        init(rate: Int32, pace: Double = .infinity) { self.rate = rate; self.pace = pace }
        func enqueue(_ buffer: CMReadySampleBuffer<CMReadOnlyDataBlockBuffer>) async throws {
            let start = CMTimeConvertScale(buffer.presentationTimeStamp, timescale: rate, method: .roundTowardZero).value
            endFrame = max(endFrame, start + Int64(buffer.sampleCount))
        }
        func setPlaying(_ playing: Bool, at time: CMTime) {
            self.playing = playing; currentTime = time
            playingFrom = playing ? (.now, CMTimeConvertScale(time, timescale: rate, method: .roundTowardZero).value) : nil
        }
        func observeEnd(_ time: CMTime) {}
        func finishEnqueuing() {}
        func stopMonitoring() {}
        func close() { playing = false; closed = true }
        /// Presents what is written, at once or at `pace` times real time, as a renderer that keeps up does.
        func consumeAvailable(keepingLastFrame: Bool = false) {
            guard playing else { return }
            var frame = keepingLastFrame ? max(0, endFrame - 1) : endFrame
            if pace.isFinite, let from = playingFrom {
                let elapsed = from.wall.duration(to: .now)
                let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
                frame = min(frame, from.frame + Int64(seconds * pace * Double(rate)))
            }
            currentTime = CMTime(value: frame, timescale: rate); onTimeChanged?()
        }
    }
    private func fixture(_ name: String, _ folder: String) throws -> Data {
        try Data(contentsOf: #require(Bundle.module.url(forResource: name, withExtension: nil, subdirectory: folder)))
    }
    nonisolated private static func chunk(_ data: Data) -> Data {
        Data("\(String(data.count, radix: 16))\r\n".utf8) + data + Data("\r\n".utf8)
    }
    private func drive(_ session: SampleBufferPlaybackSession, _ transport: Transport, seconds: Int,
                       until done: () -> Bool) async throws {
        let start = ContinuousClock.now
        while !done(), start.duration(to: .now) < .seconds(seconds) {
            transport.consumeAvailable()
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    nonisolated static let live = [
        Case(name: "tone.aac", folder: "Fixtures/StreamingFormats", type: "audio/aac", rate: 48000, ffmpeg: false),
        Case(name: "playback-unknown-duration.mp3", folder: "Fixtures", type: "audio/mpeg", rate: 44100, ffmpeg: false),
        Case(name: "tone-opus.ogg", folder: "Fixtures/StreamingFormats", type: "audio/ogg", rate: 48000, ffmpeg: true),
        Case(name: "tone-vorbis.ogg", folder: "Fixtures/StreamingFormats", type: "audio/ogg", rate: 48000, ffmpeg: true),
    ]
    /// A live stream (chunked, no length, no duration) sends half its bytes, then nothing until the idle failure;
    /// `PCMSourceRetry` defers the restart until the buffered audio is played.
    @Test(.timeLimit(.minutes(2))) func liveDropPlaysTheBufferedAudioThenAsksForTheRestart() async {
        await sideBySide(Self.live) { try await liveDropPlaysTheBufferedAudioThenAsksForTheRestart($0) }
    }
    private func liveDropPlaysTheBufferedAudioThenAsksForTheRestart(_ c: Case) async throws {
        do {
            let data = try fixture(c.name, c.folder), prefix = Data(data.prefix(data.count / 2)), count = Mutex(0)
            let server = try await LoopbackHTTPServer.start { _ in
                let first = count.withLock { $0 += 1; return $0 == 1 }
                return first ? .init(headers: ["Content-Type": c.type, "Transfer-Encoding": "chunked"], body: Self.chunk(prefix),
                        keepConnectionOpen: true, includeAutomaticContentLength: false)
                    : .init(headers: ["Content-Type": c.type, "Transfer-Encoding": "chunked"],
                        body: Self.chunk(data) + Data("0\r\n\r\n".utf8), includeAutomaticContentLength: false)
            }
            defer { server.stop() }
            let root = URL.temporaryDirectory.appendingPathComponent("live-drop-\(UUID())")
            defer { try? FileManager.default.removeItem(at: root) }
            var transports: [Transport] = []
            let owner = PCMPlaybackFactory(cacheDirectory: root, minimumQueuedSeconds: PCMRecoveryFactory.productionQueuedSeconds,
                makeTransport: { let t = Transport(rate: c.rate); transports.append(t); return t })
            let factory = try await owner.selected(server.url)
            let session = try await factory.make(positionMilliseconds: 0, parameters: .init(speed: 1, skipSilence: false))
            let transport = try #require(transports.last)
            let starting = Task { @MainActor in try await session.prepare(); try session.play() }
            defer { session.close(); starting.cancel() }
            try await drive(session, transport, seconds: 20) {
                session.sourceRestartRequired || session.failure != nil || session.state == .ended
            }
            let heard = Double(session.presentedFrames) / Double(c.rate)
            #expect(session.sourceRestartRequired && session.failure == nil,
                "\(c.name): no restart asked after the buffered audio (state \(session.state), \(heard) s heard)")
            #expect(session.presentedFrames == session.writtenFrames && heard >= 1.5,
                "\(c.name): \(heard) s heard of \(Double(session.writtenFrames) / Double(c.rate)) s written before the restart")
        }
    }

    nonisolated static let finite = [
        Case(name: "playback-30sec.mp3", folder: "Fixtures", type: "audio/mpeg", rate: 44100, ffmpeg: false),
        Case(name: "long.flac", folder: "Fixtures/LongNativeFormats", type: "audio/flac", rate: 48000, ffmpeg: false),
    ]
    /// A finite stream (declared length) never delivers more than its first seconds: every response stops there and
    /// holds the connection (a request starting before it gets the bytes up to it), later requests fail (503), and a
    /// request in the file's last 70 kB is answered. Media3 retries, then the error is reported once the buffered
    /// audio is played. The renderer presents at 8× real time, behind the decoder as a real one is. The FFmpeg
    /// producer's finite-source rule is checked through the session over a gated input (the tail check below):
    /// over HTTP its preparation reads past any drop point of these fixtures (a WebM's cue discovery, an Ogg's end).
    @Test(.timeLimit(.minutes(2))) func finiteDropThatKeepsFailingReportsTheErrorAfterTheBufferedAudio() async {
        await sideBySide(Self.finite) { try await finiteDropThatKeepsFailingReportsTheErrorAfterTheBufferedAudio($0) }
    }
    private func finiteDropThatKeepsFailingReportsTheErrorAfterTheBufferedAudio(_ c: Case) async throws {
        do {
            // About ten seconds of each: a third of the MP3, less of the six-minute FLAC.
            let data = try fixture(c.name, c.folder), prefix = Data(data.prefix(data.count / (c.name.hasSuffix(".flac") ? 30 : 3)))
            let count = Mutex(0)
            let server = try await LoopbackHTTPServer.start { request in
                count.withLock { $0 += 1 }
                guard let range = request.headers["range"], let offset = Int(range.dropFirst(6).prefix { $0 != "-" }) else {
                    return .init(headers: ["Content-Type": c.type, "Content-Length": String(data.count)], body: prefix,
                        keepConnectionOpen: true, includeAutomaticContentLength: false)
                }
                if offset < prefix.count {
                    return .init(status: 206, headers: ["Content-Type": c.type, "Content-Length": String(data.count - offset),
                        "Content-Range": "bytes \(offset)-\(data.count - 1)/\(data.count)"], body: Data(prefix.suffix(from: offset)),
                        keepConnectionOpen: true, includeAutomaticContentLength: false)
                }
                if offset > prefix.count, offset >= data.count - 70_000 {
                    return .init(status: 206, headers: ["Content-Type": c.type,
                        "Content-Range": "bytes \(offset)-\(data.count - 1)/\(data.count)"], body: Data(data.suffix(from: offset)))
                }
                return .init(status: 503, body: Data())
            }
            defer { server.stop() }
            let root = URL.temporaryDirectory.appendingPathComponent("finite-drop-\(UUID())")
            defer { try? FileManager.default.removeItem(at: root) }
            var transports: [Transport] = []
            let owner = PCMPlaybackFactory(cacheDirectory: root, minimumQueuedSeconds: PCMRecoveryFactory.productionQueuedSeconds,
                makeTransport: { let t = Transport(rate: c.rate, pace: 8); transports.append(t); return t })
            let factory = try await owner.selected(server.url)
            let session = try await factory.make(positionMilliseconds: 0, parameters: .init(speed: 1, skipSilence: false))
            let transport = try #require(transports.last)
            let starting = Task { @MainActor in try await session.prepare(); try session.play() }
            defer { session.close(); starting.cancel() }
            try await drive(session, transport, seconds: 40) {
                session.failure != nil || session.state == .ended || session.sourceRestartRequired
            }
            let heard = Double(session.presentedFrames) / Double(c.rate)
            #expect((session.failure as? MediaDownloadError) == .httpStatus(503),
                "\(c.name): \(String(describing: session.failure)) instead of the 503 (state \(session.state), \(heard) s heard, \(count.withLock { $0 }) requests)")
            #expect(session.presentedFrames == session.writtenFrames && heard >= 2,
                "\(c.name): \(heard) s heard of \(Double(session.writtenFrames) / Double(c.rate)) s written before the error")
        }
    }

    enum Family: String, Sendable, CaseIterable { case native, mp3, ffmpeg }
    /// The relayed MP3 input's retry delays: the third waits until the test releases it, so the fourth failure (the one
    /// that makes the error outstanding) comes when the test chooses; the others are short.
    final class RetryDelays: Sendable {
        private let state = Mutex<(calls: Int, released: Bool, waiter: CheckedContinuation<Void, Never>?)>((0, false, nil))
        var holdingThird: Bool { state.withLock { $0.calls >= 3 && !$0.released } }
        func sleep() async throws {
            let call = state.withLock { $0.calls += 1; return $0.calls }
            guard call == 3 else { try await Task.sleep(for: .milliseconds(20)); return }
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let resume = state.withLock { s -> Bool in
                    if s.released { return true }
                    s.waiter = continuation; return false
                }
                if resume { continuation.resume() }
            }
        }
        func release() {
            let waiter = state.withLock { s -> CheckedContinuation<Void, Never>? in
                s.released = true; defer { s.waiter = nil }; return s.waiter
            }
            waiter?.resume()
        }
    }
    /// Through the session: the outstanding error is committed while the reader waits; the decoder ends its period
    /// and the codec and speed-processor tail is written but not yet heard; then the held load fails differently on the
    /// loader thread. The tail is heard, and the error reported is the committed one. The native producer reads a gated
    /// input; the MP3 producer its own relayed HTTP input (`NativeMP3PlaybackSource`), whose fourth failure the test
    /// releases and whose later request fails with a 416 that is not retried; the FFmpeg producer a gated input. The
    /// renderer presents at 8× real time.
    @Test(.timeLimit(.minutes(1))) func aLaterLoaderFailureLeavesTheCommittedTailAndError() async {
        await sideBySide(Family.allCases) { try await aLaterLoaderFailureLeavesTheCommittedTailAndError($0) }
    }
    private func aLaterLoaderFailureLeavesTheCommittedTailAndError(_ family: Family) async throws {
        do {
            let rate: Int32 = family == .mp3 ? 44100 : 48000
            let fatal = Mutex(false), requests = Mutex(0)
            var server: LoopbackHTTPServer?
            defer { server?.stop() }
            let retry: PCMSourceRetry
            let decoder: any PCMDecoding
            let exited: () -> Bool, ownFailure: () -> (any Error)?
            let failLater: () -> Void
            // Makes the error outstanding while the reader waits: four failed attempts, or the relay's fourth failure.
            let makeOutstanding: () async throws -> Void
            let delays = RetryDelays()
            defer { delays.release() }
            switch family {
            case .native:
                retry = PCMSourceRetry(sleep: { _ in })
                let data = try fixture("tone.wav", "Fixtures/StreamingFormats")
                let input = PlaybackGatedInput(data, open: data.count - 65_536, retry: retry)
                makeOutstanding = { for _ in 0..<4 { _ = try retry.plan(for: URLError(.networkConnectionLost), lengthKnown: true) } }
                let producer = NativeAudioPacketProducer(input: input, timeline: .init(durationMicroseconds: 8_000_000, seekable: true), format: .wav)
                decoder = try await NativeBufferedAudioDecoder.open(producer: producer)
                exited = { producer.snapshot().exited }; ownFailure = { producer.sourceFailure.error }
                failLater = { input.gate.open(.error(URLError(.badServerResponse))) }
            case .mp3:
                retry = PCMSourceRetry(sleep: { _ in try await delays.sleep() })
                makeOutstanding = {
                    #expect(await playbackEventually { delays.holdingThird }, "the relay did not fail three times")
                    delays.release()
                }
                let data = try fixture("playback-30sec.mp3", "Fixtures")
                let started = try await LoopbackHTTPServer.start { _ in
                    let first = requests.withLock { $0 += 1; return $0 == 1 }
                    if first {
                        return .init(headers: ["Content-Type": "audio/mpeg", "Content-Length": String(data.count)],
                            body: Data(data.prefix(data.count / 2)), keepConnectionOpen: true, includeAutomaticContentLength: false)
                    }
                    return fatal.withLock { $0 } ? .init(status: 416, headers: ["Content-Range": "bytes */\(data.count)"], body: Data())
                        : .init(status: 503, body: Data())
                }
                server = started
                let source = NativeMP3PlaybackSource(url: started.url, proxy: PodcastProxy(), retry: retry)
                let mp3 = try await source.makeDecoder(start: .zero, prepareSourceTimeline: true)
                decoder = mp3
                exited = { mp3.producerSnapshot.exited }; ownFailure = { mp3.sourceFailure?.error }
                failLater = { fatal.withLock { $0 = true } }
            case .ffmpeg:
                retry = PCMSourceRetry(sleep: { _ in })
                let data = try fixture("long-opus.webm", "Fixtures/PacketProducer")
                let input = PlaybackGatedInput(data, open: 524_288, tailOpen: data.count - 262_144, retry: retry)
                makeOutstanding = { for _ in 0..<4 { _ = try retry.plan(for: URLError(.networkConnectionLost), lengthKnown: true) } }
                let ffmpeg = try await FFmpegPCMDecoder.openBuffered(input: input, prepareSourceTimeline: true)
                decoder = ffmpeg
                exited = { input.gate.waitingReaders == 0 }; ownFailure = { ffmpeg.sourceFailure?.error }
                failLater = { input.gate.open(.error(URLError(.badServerResponse))) }
            }
            let transport = Transport(rate: rate, pace: 8)
            let session = try SampleBufferPlaybackSession(stream: LocalPCMPlaybackStream(decoder: decoder, skipSilence: false, speed: 1.5),
                transport: transport)
            defer { session.close() }
            try await session.prepare(); try session.play()
            // The accelerated renderer must not outrun a busy decoder and enter rebuffering before
            // the source actually stalls. Keep one frame until the decoder is waiting on the source.
            let buffer = try #require(decoder.bufferState)
            let drained = await playbackEventually {
                let snapshot = buffer.snapshot
                let stalled = snapshot.isWaitingForSamples && snapshot.isWaitingForSource
                transport.consumeAvailable(keepingLastFrame: !stalled)
                return stalled && session.presentedFrames == session.writtenFrames && session.writtenFrames > 0 && session.state == .buffering
            }
            try #require(drained, "the renderer did not drain at the source stall")
            // Nothing more can be written until the error is committed: the reader waits for the source.
            #expect(retry.currentError == nil, "the error was outstanding before the test made it so")
            let atCommit = session.writtenFrames
            try await makeOutstanding()
            #expect(await playbackEventually { retry.committedError != nil }, "the session did not commit the outstanding error")
            let committed = try #require(retry.committedError)
            // The period ends: the decoder's and the speed processor's tail is written, not yet heard.
            #expect(await playbackEventually { session.writtenFrames > atCommit }, "no tail was written after the commit")
            failLater()
            #expect(await playbackEventually { exited() }, "the load did not exit after the later failure")
            #expect(ownFailure() == nil, "the later failure was published: \(String(describing: ownFailure()))")
            try await drive(session, transport, seconds: 5) { session.failure != nil }
            #expect((session.failure as NSError?)?.isEqual(committed as NSError) == true,
                "the session reported \(String(describing: session.failure)) instead of the committed \(committed)")
            #expect(session.presentedFrames == session.writtenFrames && session.writtenFrames > atCommit,
                "the tail was not heard: \(session.presentedFrames) of \(session.writtenFrames) frames, \(atCommit) at the commit")
        }
    }

    /// A stream that stalls while rebuffering: the renderer ran dry, a little more audio arrived (less than the
    /// rebuffer threshold, so playback does not restart), then the source keeps failing. The error is reported, as
    /// Media3 throws a reportable load error while it buffers, instead of the session buffering for ever. The production
    /// queue and rebuffer threshold (half the one-second queue) are kept; the renderer presents at 8× real time.
    @Test(.timeLimit(.minutes(1)))
    func anErrorWhileRebufferingBelowTheResumeThresholdIsReported() async throws {
        let retry = PCMSourceRetry(sleep: { _ in })
        let data = try fixture("tone.wav", "Fixtures/StreamingFormats")
        let second = 96_000, header = 44 // 48 kHz mono PCM16
        let input = PlaybackGatedInput(data, open: header + 4 * second, retry: retry)
        let producer = NativeAudioPacketProducer(input: input, timeline: .init(durationMicroseconds: 8_000_000, seekable: true), format: .wav)
        let decoder = try await NativeBufferedAudioDecoder.open(producer: producer)
        let transport = Transport(rate: 48000, pace: 8)
        // The production queue at 48 kHz (`PCMRecoveryFactory.queuedBuffers`: a second of 4096-frame buffers) and its
        // rebuffer threshold (half of it).
        let buffers = Int((PCMRecoveryFactory.productionQueuedSeconds * 48000 / 4096).rounded(.up))
        let session = try SampleBufferPlaybackSession(stream: LocalPCMPlaybackStream(decoder: decoder, skipSilence: false, speed: 1),
            transport: transport, maximumQueuedBuffers: buffers, starvationResumeSeconds: PCMRecoveryFactory.productionQueuedSeconds / 2)
        defer { session.close() }
        try await session.prepare(); try session.play()
        // The renderer runs dry at the gate: everything written is heard and the reader waits for the source.
        try await drive(session, transport, seconds: 15) {
            input.gate.waitingReaders > 0 && producer.snapshot().waitingConsumer
                && session.presentedFrames == session.writtenFrames && session.writtenFrames > 0 && session.state == .buffering
        }
        try #require(session.state == .buffering && session.presentedFrames == session.writtenFrames, "the renderer never ran dry")
        // A quarter second more arrives: below the rebuffer threshold, so playback does not restart.
        let dry = session.writtenFrames
        input.gate.open(through: header + 4 * second + second / 4)
        try await drive(session, transport, seconds: 5) {
            session.writtenFrames > dry && input.gate.waitingReaders > 0 && producer.snapshot().waitingConsumer
        }
        try #require(session.writtenFrames > dry && session.state == .buffering && session.presentedFrames < session.writtenFrames,
            "the stalled piece did not stay below the rebuffer threshold: state \(session.state), \(session.writtenFrames - session.presentedFrames) frames queued")
        // The source keeps failing: the error becomes reportable while the session buffers.
        for _ in 0..<4 { _ = try retry.plan(for: URLError(.networkConnectionLost), lengthKnown: true) }
        let reported = await playbackEventually { session.failure != nil }
        #expect(reported, "the outstanding error was never reported while rebuffering (state \(session.state))")
        #expect((session.failure as? URLError)?.code == .networkConnectionLost)
    }
}
