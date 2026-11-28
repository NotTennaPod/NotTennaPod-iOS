import CoreMedia
import Foundation

/// Parses encoded audio independently of PCM pulls. The owner supplies a cancellable
/// cache lease; stopping this producer does not cancel the item's shared HTTP cache.
/// The lifecycle is `EncodedPacketLoader`'s; this type keeps the MP3 parsing, range preparation and staged seek.
final class NativeMP3PacketProducer: Sendable {
    fileprivate typealias Loader = EncodedPacketLoader<Packet>
    private let loader: Loader
    private let state: Parsing
    let bufferState: PCMBufferState
    let sourceFailure: PCMSourceFailure

    /// Bounded native parser bootstrap and original source timeline. It belongs
    /// to the item, so retiring an encoded queue does not discard its seek map.
    struct PreparedSource: Sendable {
        var seed: Data
        let firstAudioOffset: Int64
        let mllt: MP3MLLTSeekTable?
        let timing: NativeMP3PacketParser.Timing
        let timeline: MP3SourceTimeline
        let framesPerPacket: Int64
        var initialRollDistance: Int64
        func point(at time: Int64) throws -> MP3SeekIndex.Point? {
            if let mllt { return try mllt.point(for: .timeMicroseconds(time), firstFramePosition: firstAudioOffset) }
            return timeline.byteIndex?.points(at: time).first
        }
        func time(at position: Int64) throws -> Int64? {
            if let mllt { return try mllt.point(for: .bytePosition(position), firstFramePosition: firstAudioOffset)?.timeMicroseconds }
            return timeline.byteIndex?.time(at: position)
        }
    }
    struct RangeRequest: Sendable {
        let source: PreparedSource
        let targetMicroseconds: Int64
    }

    struct Snapshot: Sendable {
        let unreadPackets, retainedPackets: Int
        let parsedFrames, allocatedBytes: Int64
        let reading, waitingForBudget, waitingConsumer, ended, cancelled, exited: Bool
        let bufferedRange: ClosedRange<Int64>?
        let timeline: MP3SourceTimeline?
        var sourceSeekable: Bool? { timeline?.seekable }
        let progressiveLive: Bool?
        let preparedSource: PreparedSource?
    }

    init(input: any MediaByteInput, prepareSourceTimeline: Bool,
         targetBytes: Int64 = PlaybackLoadControl.audioTargetBytes, rangeRequest: RangeRequest? = nil,
         initialSeekMicroseconds: Int64 = 0) {
        state = Parsing(prepareSourceTimeline: prepareSourceTimeline, rangeRequest: rangeRequest, initialSeekMicroseconds: initialSeekMicroseconds)
        loader = Loader(input: input, targetBytes: targetBytes, durationMicroseconds: nil, sourceSeekable: nil,
            estimatesDurationAtEnd: prepareSourceTimeline)
        bufferState = loader.bufferState; sourceFailure = loader.sourceFailure
        loader.start(label: "AntennaPod.MP3EncodedProducer", state: state) { state, loading in try state.produce(loading) }
    }
    /// A prepared period beyond its known end has no load to start. Preserve
    /// its source metadata without retaining a cancelled HTTP input or queue.
    init(completed snapshot: Snapshot, duration: Int64, retry: PCMSourceRetry?) {
        state = Parsing(completed: snapshot)
        loader = Loader(completedWithDuration: duration, sourceSeekable: snapshot.timeline?.seekable, retry: retry)
        bufferState = loader.bufferState; sourceFailure = loader.sourceFailure
    }
    deinit { loader.stop() }
    /// Blocking only on the decoder's dedicated executor, never a cooperative task.
    func next() throws -> NativeMP3PacketParser.Batch? { try loader.next(nil) { try Parsing.deliver($0, $1) } }
    func makeReadLease() -> ReadLease { ReadLease(loader: loader) }
    func seek(to positionMicroseconds: Int64) -> Bool {
        (try? loader.seek(to: positionMicroseconds, by: nil, dependency: Parsing.dependency)) ?? false
    }
    func updatePlayback(_ state: PCMPlaybackLoadState) throws {
        try loader.updatePlayback(positionMicroseconds: state.positionMicroseconds, speed: state.speed)
    }
    func snapshot() -> Snapshot {
        loader.snapshot { core in
            Snapshot(unreadPackets: core.unread, retainedPackets: core.retained, parsedFrames: state.parsedFrames,
                allocatedBytes: core.allocatedBytes, reading: core.reading, waitingForBudget: core.waitingForBudget,
                waitingConsumer: core.waitingConsumer, ended: core.ended, cancelled: core.cancelled, exited: core.exited,
                bufferedRange: core.admittedRange, timeline: state.timeline, progressiveLive: state.progressiveLive,
                preparedSource: state.preparedSource)
        }
    }
    func stop() { loader.stop() }
    func waitForExit() async { await loader.waitForExit() }

    final class ReadLease: Sendable {
        private let loader: Loader, lease: Loader.Lease
        fileprivate init(loader: Loader) { self.loader = loader; lease = loader.makeLease() }
        func next() throws -> NativeMP3PacketParser.Batch? { try loader.next(lease) { try Parsing.deliver($0, $1) } }
        func cancel() { lease.cancel() }
        deinit { cancel() }
    }

    /// Per-packet queue accounting shares the parser's bounded batch.
    /// Decoder delivery preserves those batches and their PCM boundaries.
    fileprivate struct Packet: Sendable { let batch: NativeMP3PacketParser.Batch; let index: Int }

    /// The format's loading state: the parse loop's own fields, and the source metadata snapshots read under the
    /// loader's lock. It holds no reference to the producer.
    fileprivate final class Parsing: @unchecked Sendable {
        typealias Loading = Loader.Loading
        private static let loadCheckInterval: Int64 = 1_048_576
        private let prepareSourceTimeline: Bool
        private let rangeRequest: RangeRequest?
        private let initialSeekMicroseconds: Int64
        /// Under the loader's lock.
        fileprivate private(set) var preparedSource: PreparedSource?
        fileprivate private(set) var timeline: MP3SourceTimeline?
        // Initial source classification survives EOF's estimated duration.
        fileprivate private(set) var progressiveLive: Bool?
        fileprivate private(set) var parsedFrames: Int64 = 0

        init(prepareSourceTimeline: Bool, rangeRequest: RangeRequest?, initialSeekMicroseconds: Int64) {
            self.prepareSourceTimeline = prepareSourceTimeline; self.rangeRequest = rangeRequest
            self.initialSeekMicroseconds = initialSeekMicroseconds
        }
        init(completed snapshot: Snapshot) {
            prepareSourceTimeline = true; rangeRequest = nil; initialSeekMicroseconds = 0
            preparedSource = snapshot.preparedSource; timeline = snapshot.timeline; progressiveLive = snapshot.progressiveLive
        }

        /// The packets a retained seek must decode before its target: the parser's roll distance (the MP3 reservoir
        /// and decoder refresh); none known refuses the retained seek.
        static func dependency(_ packet: Packet) -> Int64? { packet.batch.rollDistances?[packet.index] }

        /// Under the loader's lock: a reader's batch, from its first queued packet and the rest of that parser batch.
        static func deliver(_ first: Packet, _ rest: () -> Packet?) throws -> NativeMP3PacketParser.Batch {
            for index in (first.index + 1)..<first.batch.descriptions.count {
                guard rest()?.index == index else { throw NativeMP3PacketParser.Failure.invalidPacket }
            }
            guard first.index > 0 else { return first.batch }
            let batch = first.batch
            guard let basic = batch.format.audioStreamBasicDescription else { throw NativeMP3PacketParser.Failure.invalidFormat }
            let skipped = batch.descriptions.prefix(first.index).reduce(Int64(0)) {
                $0 + Int64($1.mVariableFramesInPacket == 0 ? basic.mFramesPerPacket : $1.mVariableFramesInPacket)
            }
            let offset = batch.descriptions[first.index].mStartOffset
            let descriptions = batch.descriptions.dropFirst(first.index).map { value in
                var value = value; value.mStartOffset -= offset; return value
            }
            let skippedTime = CMTime(value: skipped, timescale: batch.sampleRate)
            return .init(bytes: batch.bytes.subdata(in: Int(offset)..<batch.bytes.count), descriptions: descriptions,
                format: batch.format, firstFrame: batch.firstFrame + skipped, frameCount: batch.frameCount - skipped,
                timing: batch.timing, rollDistances: batch.rollDistances.map { Array($0.dropFirst(first.index)) },
                rangeOrigin: batch.rangeOrigin.map { $0 + skippedTime }, sourceTime: batch.startTime + skippedTime,
                afterFormatChange: batch.afterFormatChange)
        }

        func produce(_ loading: Loading) throws {
            while true {
                do { try produceOnce(loading); return }
                catch is PCMSourceRetry.RestartUnprepared {
                    // The previous period never admitted packets. Unwind its
                    // ID3 cursor/parser and begin at zero on the same lease;
                    // the input retains retry delay/count and cancellation.
                    guard loading.retry?.snapshot.prepared == false else { throw NativeMP3PacketParser.Failure.invalidPacket }
                }
            }
        }

        private struct Positioned {
            let parser: NativeMP3PacketParser
            let source: PreparedSource
            let offset: Int64
            let batches: [NativeMP3PacketParser.Batch]
            let firstFrame: Int64
            /// The first batch's parser time; later batches are this far apart in source time.
            let firstTime: CMTime
            let origin: CMTime
            let ended: Bool
        }

        private func prepareRange(_ request: RangeRequest, input: any MediaByteInput) throws -> Positioned? {
            let source = request.source
            guard source.mllt != nil || source.timeline.byteIndex != nil, request.targetMicroseconds > 0,
                  let duration = source.timeline.durationMicroseconds, request.targetMicroseconds < duration else { return nil }
            let targetFrames = Int64(clamping: Int128(request.targetMicroseconds) * Int128(source.timing.sampleRate) / 1_000_000)
            let targetPacket = targetFrames / source.framesPerPacket
            var history = max(1, source.initialRollDistance)
            // Source-map positions need not be packet boundaries. Inspect the
            // actual first packet and its source clock, then verify dependency
            // history at the target. Retreat when the map did not supply enough. Unsupported
            // maps/history fall back to the existing complete sequential path.
            for _ in 0..<16 {
                let packet = max(0, targetPacket - history)
                guard packet > 0 else { return nil }
                let parser = try NativeMP3PacketParser()
                var keepParser = false
                defer { if !keepParser { parser.close() } }
                _ = try parser.append(source.seed)
                guard parser.timing != nil else { return nil }
                let seekTime = max(0, request.targetMicroseconds - Int64(clamping:
                    Int128(history) * Int128(source.framesPerPacket) * 1_000_000 / Int128(source.timing.sampleRate)))
                guard let seek = try source.point(at: seekTime), seek.bytePosition > source.firstAudioOffset else { return nil }
                try parser.beginDiscontinuity()
                let offset = seek.bytePosition
                input.prepareForIndexedSeek(to: offset)
                var cursor = offset, prefix = Data(), batches: [NativeMP3PacketParser.Batch] = []
                var origin: CMTime?
                var insufficientHistory = false
                while true {
                    let bytes = try input.read(at: cursor, maximumCount: 4096)
                    cursor += Int64(bytes.count)
                    if origin == nil {
                        prefix.append(bytes)
                        guard prefix.count <= 65_536 else { return nil }
                    }
                    let added = try bytes.isEmpty ? parser.finish() : parser.append(bytes)
                    batches += added
                    if origin == nil, let first = batches.first, let description = first.descriptions.first {
                        let packetBytes = first.bytes.subdata(in: Int(description.mStartOffset)..<(Int(description.mStartOffset) + Int(description.mDataByteSize)))
                        guard let match = prefix.range(of: packetBytes) else { return nil }
                        guard let time = try source.time(at: offset + Int64(match.lowerBound)) else { return nil }
                        origin = CMTime(value: time, timescale: 1_000_000)
                            - CMTime(value: source.timing.primingFrameCount ?? 0, timescale: source.timing.sampleRate)
                    }
                    if origin != nil {
                        prefix.removeAll(keepingCapacity: false)
                        // Sparse VBRI entries may precede the target by more
                        // than64KiB. Keep scanning the chosen range with a
                        // bounded packet window instead of reopening at zero.
                        // Retained native dependency distances still decide
                        // whether this window is sufficient for the target.
                        var retainedBytes = batches.reduce(0) { $0 + $1.bytes.count }
                        while retainedBytes > 65_536, batches.count > 1 {
                            let removed = batches.removeFirst()
                            retainedBytes -= removed.bytes.count
                            origin = origin! + removed.duration
                        }
                    }
                    if let origin, let first = batches.first {
                        var available: Int64 = 0
                        for batch in batches {
                            guard let distances = batch.rollDistances,
                                  let packet = batch.format.audioStreamBasicDescription?.mFramesPerPacket else { return nil }
                            // Each packet at its own batch's rate: a later run of frames can differ.
                            let batchStart = origin + (batch.startTime - first.startTime)
                            for (i, _) in batch.descriptions.enumerated() {
                                let time = batchStart + CMTime(value: Int64(i) * Int64(packet), timescale: batch.sampleRate)
                                if time >= CMTime(value: request.targetMicroseconds, timescale: 1_000_000) {
                                    if available >= distances[i] {
                                        keepParser = true
                                        return Positioned(parser: parser, source: source, offset: cursor, batches: batches,
                                            firstFrame: first.firstFrame, firstTime: first.startTime, origin: origin, ended: bytes.isEmpty)
                                    }
                                    insufficientHistory = true; break
                                }
                                available += 1
                            }
                            if insufficientHistory { break }
                        }
                    }
                    if insufficientHistory || bytes.isEmpty { break }
                }
                history = min(targetPacket, history * 2)
            }
            return nil
        }

        private func produceOnce(_ loading: Loading) throws {
            guard let input = loading.input else { throw CancellationError() }
            var positioned = try rangeRequest.flatMap { try prepareRange($0, input: input) }
            if rangeRequest != nil, positioned == nil { input.prepareForIndexedSeek(to: 0) }
            let required = positioned == nil && prepareSourceTimeline ? try MP3RequiredID3Metadata.read(from: input, retainSeekTable: true) : nil
            var parser = try positioned?.parser ?? NativeMP3PacketParser(captureSourceFrame: prepareSourceTimeline)
            defer { parser.close() }
            var offset: Int64 = positioned?.offset ?? 0, extractedPackets: Int64 = 0
            loading.setLoadCheckOrigin(offset)
            var pending = positioned?.batches
            var configured = positioned != nil
            var preparingSource: PreparedSource?
            var initialSeekPending = prepareSourceTimeline && rangeRequest == nil && initialSeekMicroseconds > 0
            var staged: [NativeMP3PacketParser.Batch] = []
            if let positioned {
                loading.update { facts in
                    preparedSource = positioned.source; timeline = positioned.source.timeline
                    facts.durationMicroseconds = timeline?.durationMicroseconds; facts.sourceSeekable = timeline?.seekable
                    progressiveLive = false
                    facts.positionMicroseconds = rangeRequest!.targetMicroseconds
                }
            }
            while true {
                guard try loading.awaitBudget() else { return }
                loading.setReading(true)
                let reachedEnd: Bool
                let rawBatches: [NativeMP3PacketParser.Batch]
                if let prepared = pending {
                    pending = nil; reachedEnd = positioned?.ended == true; rawBatches = prepared
                } else {
                    let data = try input.read(at: offset, maximumCount: 4096)
                    offset += Int64(data.count); reachedEnd = data.isEmpty
                    rawBatches = try data.isEmpty ? parser.finish() : parser.append(data)
                }
                var batches = rawBatches.map { batch in
                    guard let positioned else { return batch }
                    var batch = batch
                    batch.rangeOrigin = positioned.origin + (batch.startTime - positioned.firstTime)
                    batch.timing = positioned.source.timing
                    return batch
                }
                let initialTimeline: MP3SourceTimeline?
                var preparedMetadata: PreparedSource?
                if !configured, let first = batches.first, prepareSourceTimeline {
                    guard let frame = parser.takeSourceFrame() else { throw MP3SourceTimeline.Failure.invalidMetadata }
                    initialTimeline = try MP3SourceTimeline(frame: frame, firstAudioBytes: first.bytes,
                        declaredLength: input.declaredLength).applying(required)
                    // The first decoded MLLT overrides the frame's seek map.
                    // Its source-owned file outlives this input/producer period.
                    if let timeline = initialTimeline, timeline.byteIndex != nil || required?.seekTable != nil,
                       let distance = first.rollDistances?.max(), (0...65_536).contains(first.timing.remainderFrameCount ?? 0) {
                        let marker = frame.bytes.dropFirst(frame.xingOffset).prefix(4)
                        let hasHeader = marker == Data("Xing".utf8) || marker == Data("Info".utf8)
                            || frame.bytes.dropFirst(36).prefix(4) == Data("VBRI".utf8)
                        var seed = hasHeader ? frame.bytes : Data()
                        seed.append(first.bytes.prefix(4096))
                        let candidate = PreparedSource(seed: seed, firstAudioOffset: frame.offset + (hasHeader ? Int64(frame.bytes.count) : 0),
                            mllt: required?.seekTable, timing: first.timing, timeline: timeline, framesPerPacket: frame.framesPerPacket,
                            initialRollDistance: distance)
                        if seed.count >= 2048 { preparedMetadata = candidate }
                        else { preparingSource = candidate }
                    }
                } else {
                    initialTimeline = nil
                    if var candidate = preparingSource {
                        for batch in batches {
                            candidate.seed.append(batch.bytes.prefix(max(0, 4096 - candidate.seed.count)))
                            candidate.initialRollDistance = max(candidate.initialRollDistance, batch.rollDistances?.max() ?? 0)
                        }
                        if candidate.seed.count >= 2048 { preparedMetadata = candidate; preparingSource = nil }
                        else { preparingSource = candidate }
                    }
                }
                loading.setReading(false)
                if loading.refusesPackets { return }
                if !configured && !batches.isEmpty || preparedMetadata != nil {
                    loading.update { facts in
                        if !configured, !batches.isEmpty {
                            configured = true; preparedSource = preparedMetadata; timeline = initialTimeline
                            facts.durationMicroseconds = initialTimeline?.durationMicroseconds; facts.sourceSeekable = initialTimeline?.seekable
                            if prepareSourceTimeline {
                                progressiveLive = input.declaredLength == nil && initialTimeline?.durationMicroseconds == nil
                            }
                        }
                        if let preparedMetadata { preparedSource = preparedMetadata }
                    }
                }
                if configured, initialSeekPending {
                    // Hold only the bounded parser bootstrap until its native
                    // dependency metadata is complete. No old-position audio is
                    // admitted before a saved-position range has been considered.
                    if preparingSource != nil, !reachedEnd {
                        staged += batches
                        continue
                    }
                    initialSeekPending = false
                    // Targets within the ordinary acquisition interval retain
                    // sequential packet history and the current HTTP response.
                    // Index only a first seek beyond that existing loading window.
                    if let preparedMetadata, let point = try preparedMetadata.point(at: initialSeekMicroseconds),
                       point.bytePosition > offset, point.bytePosition - offset > Self.loadCheckInterval {
                        let request = RangeRequest(source: preparedMetadata, targetMicroseconds: initialSeekMicroseconds)
                        if let initial = try prepareRange(request, input: input) {
                            parser.close(); parser = initial.parser; positioned = initial
                            offset = initial.offset; loading.setLoadCheckOrigin(initial.offset)
                            pending = initial.batches; staged.removeAll()
                            loading.update { $0.positionMicroseconds = initialSeekMicroseconds }
                            continue
                        }
                        // A map with insufficient native history keeps the
                        // original sequential path and its already parsed prefix.
                        input.prepareForIndexedSeek(to: offset)
                    }
                    if !staged.isEmpty { batches = staged + batches; staged.removeAll() }
                }
                let parsed = parser.parsedFrames
                let admitted = try loading.enqueue { append, report in
                    var added = 0
                    for batch in batches {
                        guard let basic = batch.format.audioStreamBasicDescription else { throw NativeMP3PacketParser.Failure.invalidFormat }
                        var frame = batch.firstFrame
                        let batchStart = batch.rangeOrigin ?? batch.startTime
                        for (index, packet) in batch.descriptions.enumerated() {
                            // Source time, so a seek within loaded audio lands where continuous playback is.
                            let sampleTime = batchStart + CMTime(value: frame - batch.firstFrame, timescale: batch.sampleRate)
                            let time = CMTimeConvertScale(sampleTime, timescale: 1_000_000, method: .roundTowardZero).value
                            try append(Packet(batch: batch, index: index), Int(packet.mDataByteSize), time, true)
                            frame += Int64(packet.mVariableFramesInPacket == 0 ? basic.mFramesPerPacket : packet.mVariableFramesInPacket)
                            added += 1
                        }
                    }
                    parsedFrames = parsed
                    extractedPackets = Int64(clamping: Int128(extractedPackets) + Int128(added))
                    report.extractedThrough = extractedPackets
                    report.ended = reachedEnd
                    report.inputPosition = offset
                }
                guard admitted else { return }
                if reachedEnd { return }
            }
        }
    }
}
