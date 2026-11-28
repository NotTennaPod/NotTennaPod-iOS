import CFFmpegCodec
import Foundation

/// Independent demux execution and retained encoded samples. Each producer owns its input;
/// read leases can retire consumers independently. The source owner retains this
/// producer; dropping/stopping it cancels loading and every pending consumer.
/// The lifecycle is `EncodedPacketLoader`'s; this type keeps the demux, its seeks and the Ogg timestamp rules, and
/// adapts the loader's blocking read to the asynchronous readers: a read that can be served returns at once; a read
/// that must wait is admitted (its slot reserved) in the same critical section, then waits on the lease's own queue.
final class FFmpegPacketProducer: Sendable {
    enum Failure: Error { case invalidPosition }
    fileprivate typealias Loader = EncodedPacketLoader<FFmpegEncodedPacket>
    let configuration: FFmpegStreamConfiguration
    let sourceFailure: PCMSourceFailure
    let bufferState: PCMBufferState
    private let loader: Loader
    /// Kept for the failure check after the load has ended: a source that fails while its cached packets are still
    /// being read must stop those reads (the loader releases its own reference when the load exits).
    private let input: (any MediaByteInput)?
    private let sourceID = UUID()
    /// Waiting reads that use no lease (`next()`) block here.
    private let readQueue = DispatchQueue(label: "AntennaPod.FFmpegPacketRead")
    struct Snapshot: Sendable {
        let sourceID: UUID
        let unread, retained: Int
        let firstIndex, readIndex, writeIndex, startTimeMicroseconds: Int64
        let allocatedBytes: Int64
        let bufferedThroughMicroseconds: Int64?
        let playbackPositionMicroseconds: Int64
        let speed: Float
        let reading, waitingForBudget, waitingConsumer, ended, cancelled, exited: Bool
    }
#if NTP_TEST_SEAMS
    /// Host tests hold an asynchronous read between its admission (its slot reserved) and its blocking wait, to check
    /// the transition. Runs outside the loader's lock; nil (production) adds nothing.
    @TaskLocal static var admissionGate: (@Sendable () async -> Void)? = nil
#endif

    static func open(url: URL? = nil, input: (any MediaByteInput)? = nil,
                     startMicroseconds: Int64 = 0, timing: FFmpegAudioReader.Timing = .media3,
                     useContainerDuration: Bool = true, sourceSeekable: Bool? = nil, sourceDurationMicroseconds: Int64? = nil,
                     sourceSeekPoint: MatroskaTimeline.SeekPoint? = nil,
                     targetBytes: Int64 = PlaybackLoadControl.audioTargetBytes) async throws -> FFmpegPacketProducer {
        guard targetBytes > 0, startMicroseconds >= 0 else { throw PlaybackLoadControl.Failure.invalidInput }
        try Task.checkCancellation()
        let state = Demuxing(url: url, start: startMicroseconds, timing: timing, useContainerDuration: useContainerDuration,
            sourceDurationMicroseconds: sourceDurationMicroseconds, sourceSeekPoint: sourceSeekPoint)
        // The input may be a lease over a shared cache. Retiring this producer
        // must never finish the source signal observed by a later generation.
        let loader = Loader(input: input, targetBytes: targetBytes, positionMicroseconds: startMicroseconds, durationMicroseconds: nil,
            sourceSeekable: sourceSeekable, estimatesDurationAtEnd: timing == .media3)
        loader.start(label: "AntennaPod.FFmpegDemuxProducer", state: state) { state, loading in try state.produce(loading) }
        do {
            let configuration = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<FFmpegStreamConfiguration?, any Error>) in
                    DispatchQueue(label: "AntennaPod.FFmpegDemuxPreparation").async {
                        continuation.resume(with: Result { try loader.awaitPrepared(nil) { state.configuration } })
                    }
                }
            } onCancel: { loader.stop() }
            guard let configuration else { throw FFmpegAudioReader.Failure.invalidFormat }
            try Task.checkCancellation()
            return FFmpegPacketProducer(loader: loader, input: input, configuration: configuration)
        } catch { loader.stop(); await loader.waitForExit(); throw error }
    }

    private init(loader: Loader, input: (any MediaByteInput)?, configuration: FFmpegStreamConfiguration) {
        self.loader = loader; self.input = input; self.configuration = configuration
        sourceFailure = loader.sourceFailure; bufferState = loader.bufferState
    }
    deinit { loader.stop() }

    func makeReadLease() -> ReadLease { ReadLease(owner: self) }

    /// One decoder's cancellation scope over the source's shared read cursor.
    /// The source owner serializes generation changes and retains the producer.
    final class ReadLease: Sendable {
        let configuration: FFmpegStreamConfiguration
        let sourceFailure: PCMSourceFailure
        let bufferState: PCMBufferState
        private let loader: Loader
        private let lease: Loader.Lease
        private let input: (any MediaByteInput)?
        /// This lease's waiting read blocks here, never on the loader's queue or the reader's executor.
        private let queue = DispatchQueue(label: "AntennaPod.FFmpegReadLease")
        fileprivate init(owner: FFmpegPacketProducer) {
            loader = owner.loader; lease = owner.loader.makeLease(); configuration = owner.configuration
            sourceFailure = owner.sourceFailure; bufferState = owner.bufferState; input = owner.input
        }
        deinit { cancel() }
        func cancel() { lease.cancel() }
        func checkFailure() throws { try loader.checkFailure(lease, source: input) }
        func next() async throws -> FFmpegEncodedPacket? {
            try Task.checkCancellation()
            try checkFailure()
            let loader = loader, lease = lease, queue = queue
            let packet = try await withTaskCancellationHandler {
                try await FFmpegPacketProducer.read(loader, lease, on: queue)
            } onCancel: { lease.cancel() }
            try Task.checkCancellation()
            try checkFailure()
            return packet
        }
        func seekWithinBuffer(to positionMicroseconds: Int64) throws -> Bool {
            try checkFailure()
            guard positionMicroseconds >= 0 else { throw Failure.invalidPosition }
            // Opus and Vorbis use the previous-keyframe mode, not the all-sync
            // audio mode.
            return try loader.seek(to: positionMicroseconds, by: lease, dependency: nil)
        }
        func updatePlayback(positionMicroseconds: Int64, speed: Float) throws {
            try checkFailure()
            guard positionMicroseconds >= 0, speed.isFinite, speed > 0 else { throw Failure.invalidPosition }
            try loader.updatePlayback(positionMicroseconds: positionMicroseconds, speed: speed, by: lease)
        }
    }

    func next() async throws -> FFmpegEncodedPacket? {
        try Task.checkCancellation()
        let loader = loader, queue = readQueue
        let packet = try await withTaskCancellationHandler {
            try await Self.read(loader, nil, on: queue)
        } onCancel: { loader.stop() }
        try Task.checkCancellation()
        try loader.checkFailure(nil, source: input)
        return packet
    }
    func updatePlayback(positionMicroseconds: Int64, speed: Float) throws {
        guard positionMicroseconds >= 0, speed.isFinite, speed > 0 else { throw Failure.invalidPosition }
        try loader.updatePlayback(positionMicroseconds: positionMicroseconds, speed: speed)
    }
    func snapshot() -> Snapshot {
        loader.snapshot { core in
            Snapshot(sourceID: sourceID, unread: core.unread, retained: core.retained, firstIndex: core.firstIndex,
                readIndex: core.readIndex, writeIndex: core.writeIndex, startTimeMicroseconds: core.startTimeMicroseconds,
                allocatedBytes: core.allocatedBytes, bufferedThroughMicroseconds: core.largestQueuedMicroseconds,
                playbackPositionMicroseconds: core.positionMicroseconds, speed: core.speed, reading: core.reading,
                waitingForBudget: core.waitingForBudget, waitingConsumer: core.waitingConsumer,
                ended: core.ended, cancelled: core.cancelled, exited: core.exited)
        }
    }
    func stop() { loader.stop() }
    func cancel() async { loader.stop(); await loader.waitForExit() }

    /// The asynchronous read: admission in one critical section, inline (a packet, the end or an error returns at
    /// once, and a second read is rejected before anything is dispatched); only a reserved read hops to `queue` to
    /// wait. The caller's cancellation handler retires the reservation, which ends the wait without consuming.
    private static func read(_ loader: Loader, _ lease: Loader.Lease?, on queue: DispatchQueue) async throws -> FFmpegEncodedPacket? {
        switch try loader.admit(lease, { first, _ in first }) {
        case .served(let packet): return packet
        case .reserved(let token):
#if NTP_TEST_SEAMS
            if let gate = admissionGate { await gate() }
#endif
            return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<FFmpegEncodedPacket?, any Error>) in
                queue.async { continuation.resume(with: Result { try loader.wait(token, lease) { first, _ in first } }) }
            }
        }
    }

    /// The demux's loading state. Only the parse loop touches the native demux context, which is destroyed there
    /// after the final native read returns. It holds no reference to the producer.
    fileprivate final class Demuxing: @unchecked Sendable {
        typealias Loading = Loader.Loading
        private let url: URL?
        private let initialPosition: Int64
        private let timing: FFmpegAudioReader.Timing
        private let useContainerDuration: Bool
        private let initialSourceDuration: Int64?
        private let sourceSeekPoint: MatroskaTimeline.SeekPoint?
        /// Under the loader's lock.
        fileprivate private(set) var configuration: FFmpegStreamConfiguration?

        init(url: URL?, start: Int64, timing: FFmpegAudioReader.Timing, useContainerDuration: Bool,
             sourceDurationMicroseconds: Int64?, sourceSeekPoint: MatroskaTimeline.SeekPoint?) {
            self.url = url; initialPosition = start; self.timing = timing; self.useContainerDuration = useContainerDuration
            initialSourceDuration = sourceDurationMicroseconds; self.sourceSeekPoint = sourceSeekPoint
        }

        func produce(_ loading: Loading) throws {
            // Local ownership guarantees that even cancellation never frees a format in use.
            let input = loading.input
            if initialPosition > 0 { input?.prepareForSeek() }
            let demux = try FFmpegDemuxContext(url: url, byteInput: input)
            guard let descriptor = demux.configuration else { throw FFmpegAudioReader.Failure.invalidFormat }
            if let sourceSeekPoint {
                try demux.seek(to: sourceSeekPoint)
            } else if initialPosition > 0 {
                guard descriptor.sampleRate > 0 else { throw FFmpegAudioReader.Failure.invalidFormat }
                let opusAdmission = timing == .media3 && descriptor.codecID == AV_CODEC_ID_OPUS && descriptor.containerName == "ogg"
                let preroll = av_rescale_q(Int64(opusAdmission ? 0 : max(0, descriptor.seekPreroll)),
                    AVRational(num: 1, den: descriptor.sampleRate), AVRational(num: 1, den: 1_000_000))
                let sourceTime = max(0, initialPosition - preroll)
                if sourceTime > 0 {
                    let timestamp = av_rescale_q_rnd(sourceTime, AVRational(num: 1, den: 1_000_000), descriptor.timeBase, AV_ROUND_DOWN)
                    guard timestamp >= 0 else { throw FFmpegAudioReader.Failure.invalidSeek }
                    // Opus and Vorbis timestamps are their granules (less Opus's pre-skip). Start FFmpeg's search from
                    // the page Media3's seeker finds: without range support a step back across the file is a request
                    // that reads from the beginning again.
                    if descriptor.containerName == "ogg", [AV_CODEC_ID_OPUS, AV_CODEC_ID_VORBIS].contains(descriptor.codecID),
                       let input, input.supportsRandomAccess,
                       let bracket = try OggSeekBracket.lowerBound(input: input, target: timestamp) {
                        demux.addSeekBracket(position: bracket.position, timestamp: bracket.timestamp, target: timestamp)
                    }
                    try demux.seekBackward(to: timestamp)
                }
            }
            guard !loading.isStopped else { return }
            loading.update { facts in
                configuration = descriptor
                facts.durationMicroseconds = useContainerDuration ? descriptor.durationMicroseconds : initialSourceDuration
            }
            loading.setLoadCheckOrigin(demux.inputPosition ?? 0)
            var firstPacket = true
            while true {
                guard try loading.awaitBudget() else { return }
                loading.setReading(true)
                let packet = try demux.next()
                let inputPosition = demux.inputPosition
                loading.setReading(false)
                guard let packet else {
                    _ = try loading.enqueue { _, report in report.ended = true }
                    return
                }
                var timestamp = packet.presentationTimestamp
                if timing == .media3, descriptor.codecID == AV_CODEC_ID_OPUS, descriptor.sampleRate > 0 {
                    timestamp = Int64(clamping: Int128(timestamp) + Int128(av_rescale_q(Int64(descriptor.initialPadding),
                        AVRational(num: 1, den: descriptor.sampleRate), descriptor.timeBase)))
                }
                var time = av_rescale_q(timestamp, descriptor.timeBase, AVRational(num: 1, den: 1_000_000))
                if firstPacket, initialPosition == 0, timing == .media3,
                   descriptor.codecID == AV_CODEC_ID_VORBIS, descriptor.containerName == "ogg", time < 0 {
                    // StreamReader starts currentGranule at zero; VorbisReader's
                    // first audio packet contributes zero granules. Keep this
                    // overlap/preroll packet at queue time zero so an exact-zero
                    // seek selects it before the next packet at the same time.
                    // Native packet timestamps/data remain intact for decoding.
                    time = 0
                }
                firstPacket = false
                // A byte-coordinate identity survives parser recreation and cached
                // packet replay. Do not clear a retry merely by re-reading old PCM.
                let identity = packet.bytePosition >= 0 ? packet.bytePosition : inputPosition
                guard try loading.enqueue({ append, report in
                    try append(packet, packet.encodedByteCount, time, packet.isKeyframe)
                    if let identity, identity >= 0 { report.extractedThrough = identity == Int64.max ? identity : identity + 1 }
                    else { report.recordsProgress = false }
                    report.inputPosition = inputPosition
                }) else { return }
            }
        }
    }
}
