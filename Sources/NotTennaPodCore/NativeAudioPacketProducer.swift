import AudioToolbox
import CoreMedia
import Foundation

/// Native packet extraction continues independently of PCM pulls. Retained
/// encoded bytes, source timestamps and renderer position drive load control.
/// The lifecycle is `EncodedPacketLoader`'s; this type keeps the WAV, ADTS, FLAC and MP4 parsing.
final class NativeAudioPacketProducer: Sendable {
    struct ADTSStart: Sendable {
        let bytePosition: Int64
        let time: CMTime
    }
    let adtsStart: ADTSStart?
    let mp4Edit: NativeMP4SourceTimeline.AudioEdit?
    let mp4Sequence: [NativeMP4SourceTimeline.AudioEdit]?
    var hasMP4SourceTiming: Bool { mp4Edit != nil || mp4Sequence != nil }
    struct Snapshot: Sendable {
        let unreadPackets: Int, retainedPackets: Int
        let parsedFrames: Int64, allocatedBytes: Int64, encodedBytes: Int64
        let bufferedRange: ClosedRange<Int64>?
        let waitingForBudget: Bool, waitingConsumer: Bool, ended: Bool, cancelled: Bool, exited: Bool
    }
    fileprivate typealias Loader = EncodedPacketLoader<Packet>
    private let loader: Loader
    private let state: Parsing
    let bufferState: PCMBufferState
    let sourceFailure: PCMSourceFailure
    init(input: any MediaByteInput, timeline: NativeAudioSourceTimeline, format: NativeAudioSourceTimeline.Format,
         targetBytes: Int64 = PlaybackLoadControl.audioTargetBytes, indexedStart: CMTime? = nil, adtsStart: ADTSStart? = nil, flacStart: CMTime? = nil, applyMP4Edits: Bool = false) {
        self.adtsStart = adtsStart
        mp4Edit = applyMP4Edits && format == .mp4 ? timeline.mp4AudioEdit : nil
        mp4Sequence = applyMP4Edits && format == .mp4 ? timeline.mp4AudioSequence : nil
        state = Parsing(timeline: timeline, format: format, indexedStart: indexedStart, adtsStart: adtsStart, flacStart: flacStart,
            mp4Edit: mp4Edit, mp4Sequence: mp4Sequence, exactMP4Interval: format == .mp4 && !applyMP4Edits)
        loader = Loader(input: input, targetBytes: targetBytes, durationMicroseconds: timeline.durationMicroseconds,
            sourceSeekable: timeline.seekable, estimatesDurationAtEnd: true)
        bufferState = loader.bufferState; sourceFailure = loader.sourceFailure
        loader.start(label: "AntennaPod.NativeEncodedProducer", state: state) { state, loading in try state.produce(loading) }
    }
    deinit { loader.stop() }
    func makeReadLease() -> ReadLease { ReadLease(loader: loader, state: state) }
    func updatePlayback(_ state: PCMPlaybackLoadState) throws {
        try loader.updatePlayback(positionMicroseconds: state.positionMicroseconds, speed: state.speed)
    }
    func snapshot() -> Snapshot {
        loader.snapshot { core in
            Snapshot(unreadPackets: core.unread, retainedPackets: core.retained, parsedFrames: state.parsedFrames,
                allocatedBytes: core.allocatedBytes, encodedBytes: core.encodedBytes, bufferedRange: core.queuedRange,
                waitingForBudget: core.waitingForBudget, waitingConsumer: core.waitingConsumer,
                ended: core.ended, cancelled: core.cancelled, exited: core.exited)
        }
    }
    func seek(to positionMicroseconds: Int64) -> Bool {
        guard positionMicroseconds >= 0 else { return false }
        return (try? loader.seek(to: positionMicroseconds, by: nil, dependency: Parsing.dependency)) ?? false
    }
    func stop() { loader.stop() }
    func waitForExit() async { await loader.waitForExit() }

    final class ReadLease: Sendable {
        private let loader: Loader, lease: Loader.Lease, state: Parsing
        fileprivate init(loader: Loader, state: Parsing) { self.loader = loader; self.state = state; lease = loader.makeLease() }
        func configuration() throws -> NativeAudioStreamParser.Configuration {
            guard let config = try loader.awaitPrepared(lease, { state.config }) else { throw NativeAudioStreamParser.Failure.invalidFormat }
            return config
        }
        func next() throws -> NativeAudioStreamParser.Batch? {
            let state = state
            return try loader.next(lease) { first, rest in try state.deliver(first, rest) }
        }
        func cancel() { lease.cancel() }
        deinit { cancel() }
    }

    fileprivate struct Packet: Sendable {
        let batch: NativeAudioStreamParser.Batch; let index: Int; let count: Int
        let firstFrame: Int64, rollDistance: Int64?
    }

    /// The format's loading state: the parse loop's own fields, and the configuration and parsed frames readers and
    /// snapshots read under the loader's lock. It holds no reference to the producer.
    fileprivate final class Parsing: @unchecked Sendable {
        typealias Loading = Loader.Loading
        private let timeline: NativeAudioSourceTimeline, format: NativeAudioSourceTimeline.Format
        private let indexedStart: CMTime?
        private let exactMP4Interval: Bool
        private let adtsStart: ADTSStart?
        private let mp4Edit: NativeMP4SourceTimeline.AudioEdit?
        private let mp4Sequence: [NativeMP4SourceTimeline.AudioEdit]?
        private let flacStart: CMTime?
        private var timestampOffset: Int64 = 0
        /// Raw ADTS segments after a configuration change. Segment zero keeps the
        /// producer's configuration and timing exactly; a later one has its own
        /// configuration, and its clock continues from the previous frame's end.
        private var segment = 0
        private var segmentConfig: NativeAudioStreamParser.Configuration?
        private var segmentTime: Int64 = 0, segmentPackets: Int64 = 0, nextFrameTime: Int64 = 0
        /// A seek's first parsed frame has been placed: in the stream's first
        /// configuration (segment zero) or, landing in another, as a later segment.
        private var adtsPositioned = false
        /// Under the loader's lock.
        fileprivate private(set) var config: NativeAudioStreamParser.Configuration?
        fileprivate private(set) var parsedFrames: Int64 = 0

        init(timeline: NativeAudioSourceTimeline, format: NativeAudioSourceTimeline.Format, indexedStart: CMTime?, adtsStart: ADTSStart?,
             flacStart: CMTime?, mp4Edit: NativeMP4SourceTimeline.AudioEdit?, mp4Sequence: [NativeMP4SourceTimeline.AudioEdit]?, exactMP4Interval: Bool) {
            self.timeline = timeline; self.format = format; self.indexedStart = indexedStart; self.adtsStart = adtsStart
            self.flacStart = flacStart; self.mp4Edit = mp4Edit; self.mp4Sequence = mp4Sequence; self.exactMP4Interval = exactMP4Interval
        }

        /// The packets a retained seek must decode before its target: none at the stream's first frame, else the
        /// parser's roll distance (none known refuses the retained seek).
        static func dependency(_ packet: Packet) -> Int64? { packet.firstFrame == 0 ? 0 : packet.rollDistance }

        /// Under the loader's lock: a reader's batch, from its first queued packet and the rest of that parser batch.
        func deliver(_ first: Packet, _ rest: () -> Packet?) throws -> NativeAudioStreamParser.Batch {
            if first.index + 1 < first.count {
                for i in (first.index + 1)..<first.count {
                    guard rest()?.index == i else { throw NativeAudioStreamParser.Failure.invalidPacket }
                }
            }
            var batch = first.batch
            if first.index > 0 {
                let offset = batch.descriptions?[first.index].mStartOffset
                    ?? Int64(first.index) * Int64(config!.basic.mBytesPerPacket)
                guard offset >= 0, offset < batch.bytes.count else { throw NativeAudioStreamParser.Failure.invalidPacket }
                batch = .init(bytes: Data(batch.bytes.dropFirst(Int(offset))), packetCount: batch.packetCount - UInt32(first.index),
                    descriptions: batch.descriptions.map { Array($0.dropFirst(first.index)).map { value in
                        var value = value; value.mStartOffset -= offset; return value
                    } }, firstFrame: first.firstFrame,
                    rollDistances: batch.rollDistances.map { Array($0.dropFirst(first.index)) },
                    sourceTimes: batch.sourceTimes.map { Array($0.dropFirst(first.index)) },
                    segment: batch.segment, configuration: batch.configuration)
            } else { batch.firstFrame = first.firstFrame }
            return batch
        }

        func produce(_ loading: Loading) throws {
            guard let input = loading.input else { throw CancellationError() }
            if let mp4Sequence {
                try produceSequence(loading, input: input, edits: mp4Sequence, start: indexedStart ?? .zero)
                return
            }
            if let indexedStart {
                // Native file frame-to-packet lookup rejects variable-block
                // FLAC. The validated source map supplies the containing frame;
                // the decoder's exact/whole-buffer admission remains unchanged.
                if format == .flac, timeline.flacByteIndex != nil { try produceFLAC(loading, input: input, start: indexedStart) }
                else { try produceIndexed(loading, input: input, start: indexedStart) }
                return
            }
            if let flacStart { try produceFLAC(loading, input: input, start: flacStart); return }
            var original: NativeAudioStreamParser.Configuration?
            if let adtsStart {
                guard format == .adts, adtsStart.bytePosition >= 0, adtsStart.time.isNumeric,
                      adtsStart.time.epoch == 0, adtsStart.time >= .zero else { throw NativeAudioStreamParser.Failure.invalidPacket }
                // Every presentation keeps the stream's first format,
                // so a seek first learns it from the stream's own start: a bounded read
                // there, before the seek byte, in the same input and coordinates.
                let first = try emptyADTSConfiguration(loading, input: input)
                original = first
                input.prepareForIndexedSeek(to: adtsStart.bytePosition)
                timestampOffset = CMTimeConvertScale(adtsStart.time, timescale: 1_000_000, method: .roundTowardZero).value
                loading.update { facts in
                    facts.positionMicroseconds = timestampOffset; nextFrameTime = timestampOffset
                    config = first
                }
            }
            var parser = try NativeAudioStreamParser()
            defer { parser.close() }
            // Starts at the first parsed byte: where the elementary stream starts (past leading tags and any bytes
            // before the first ADTS frame; the file's start for WAV and MP4) or the synchronized frame.
            var scanner = format == .adts && adtsStart == nil ? ADTSSegmentScanner(start: 0) : nil
            var offset = adtsStart?.bytePosition ?? timeline.elementaryStart, extracted: Int64 = 0
            loading.setLoadCheckOrigin(offset)
            var wavePending = Data(), syncPending = Data()
            var needsSync = adtsStart != nil
            var choseExactInterval = false
            while true {
                guard try loading.awaitBudget() else { return }
                let bytes = try input.read(at: offset, maximumCount: 4096)
                guard bytes.count <= 4096, offset <= Int64.max - Int64(bytes.count) else { throw NativeAudioStreamParser.Failure.invalidCapacity }
                offset += Int64(bytes.count)
                let eof = bytes.isEmpty
                var parsingBytes = bytes
                if needsSync {
                    syncPending.append(bytes)
                    if try synchronizeADTS(&syncPending, eof: eof) {
                        parsingBytes = syncPending; syncPending.removeAll(); needsSync = false
                        scanner = ADTSSegmentScanner(start: 0)
                    } else {
                        if eof {
                            // No complete frame remains after the source byte
                            // point. Preserve native format discovery without
                            // inventing audio or turning ordinary EOF into error.
                            let configuration = try original ?? emptyADTSConfiguration(loading, input: input)
                            _ = try enqueue(loading, [], configuration: configuration, eof: true, extracted: &extracted, inputPosition: nil)
                            return
                        }
                        continue
                    }
                }
                var batches: [NativeAudioStreamParser.Batch] = []
                if var active = scanner {
                    // A new configuration ends this parser and starts the next at
                    // the same byte; nothing is read again or skipped.
                    let pieces = active.consume(parsingBytes, eof: eof)
                    scanner = active
                    for piece in pieces {
                        switch piece {
                        case .bytes(let data): batches += try parser.append(data)
                        case .segment:
                            batches += try parser.finish()
                            guard try enqueue(loading, batches, configuration: parser.configuration, eof: false,
                                extracted: &extracted, inputPosition: nil) else { return }
                            batches.removeAll()
                            parser.close(); parser = try NativeAudioStreamParser()
                            loading.locked {
                                segment += 1; segmentConfig = nil; segmentTime = nextFrameTime; segmentPackets = 0
                            }
                        }
                    }
                } else { batches = try parser.append(parsingBytes) }
                if eof { batches += try parser.finish() }
                // Some MP4 files without an edit list expose a native valid
                // interval through AudioFile but omit it from AudioFileStream.
                // Exact readers must retain that interval before admitting any
                // audio. Source whole-buffer mode keeps its separate trim policy.
                if exactMP4Interval, !choseExactInterval, let configuration = parser.configuration {
                    choseExactInterval = true
                    if configuration.validFrames == nil, input.length != nil {
                        try produceIndexed(loading, input: input, start: .zero)
                        return
                    }
                }
                if let config = parser.configuration, format == .wav {
                    let basic = config.basic
                    guard basic.mFramesPerPacket == 1, basic.mBytesPerPacket > 0 else { throw NativeAudioStreamParser.Failure.invalidFormat }
                    let block = Int(basic.mBytesPerPacket)
                    let target = min(NativeAudioStreamParser.maximumBatchBytes / block, max(1, Int(basic.mSampleRate) / 10)) * block
                    for batch in batches { wavePending.append(batch.bytes) }
                    batches.removeAll()
                    while wavePending.count >= target || (eof && !wavePending.isEmpty) {
                        let size = min(target, wavePending.count)
                        guard size % block == 0 else { throw NativeAudioStreamParser.Failure.invalidPacket }
                        batches.append(.init(bytes: Data(wavePending.prefix(size)), packetCount: UInt32(size / block), descriptions: nil))
                        wavePending.removeFirst(size)
                    }
                }
                guard try enqueue(loading, batches, configuration: parser.configuration, eof: eof,
                    extracted: &extracted, inputPosition: offset) else { return }
                if eof { return }
            }
        }
        /// ADTS synchronization follows Media3 AdtsReader (Apache-2.0); see
        /// Licenses/Android-Native-Audio-Metadata.txt.
        /// The CBR byte point can fall inside an ADTS frame. Native parsing
        /// starts only after synchronization to this stream's version/rate, or
        /// to a differently encoded segment's frame confirmed by two more headers.
        /// At most two 8191-byte ADTS frames plus the next header are retained.
        private func synchronizeADTS(_ bytes: inout Data, eof: Bool) throws -> Bool {
            guard let identity = timeline.adtsSyncFormat else { throw NativeAudioStreamParser.Failure.invalidFormat }
            var offset = 0
            func matches(_ at: Int) -> Bool {
                bytes[at] == 0xff && bytes[at + 1] & 0xf6 == 0xf0 &&
                    UInt16(bytes[at + 1] & 8) << 8 | UInt16(bytes[at + 2] & 0x3c) == identity
            }
            while offset + 7 <= bytes.count {
                if !matches(offset) {
                    // A differently encoded segment (another rate) is not skipped:
                    // its frame counts when the next two headers repeat its whole
                    // configuration, stricter than the stream-format rule below.
                    guard let frame = ADTSSegmentScanner.header(bytes, at: offset) else { offset += 1; continue }
                    let next = offset + frame.length
                    let second = ADTSSegmentScanner.header(bytes, at: next)
                    let third = second.flatMap { ADTSSegmentScanner.header(bytes, at: next + $0.length) }
                    if third == nil, !eof, next + (second?.length ?? 0) + 7 > bytes.count {
                        bytes = Data(bytes.dropFirst(offset)); return false
                    }
                    if next > bytes.count { bytes.removeAll(); return false }
                    let agrees = [second, third].allSatisfy { $0.map { $0.key == frame.key } ?? eof }
                    guard agrees, second != nil || next == bytes.count else { offset += 1; continue }
                    bytes = Data(bytes.dropFirst(offset)); return true
                }
                let size = Int(bytes[offset + 3] & 3) << 11 | Int(bytes[offset + 4]) << 3 | Int(bytes[offset + 5] >> 5)
                let headerSize = bytes[offset + 1] & 1 == 0 ? 9 : 7
                if size < headerSize { offset += 1; continue }
                let next = offset + size
                if next + 3 > bytes.count && !eof {
                    bytes = Data(bytes.dropFirst(offset)); return false
                }
                if next > bytes.count {
                    // The original extractor ends without emitting metadata for
                    // an incomplete terminal frame. Reaching EOF here leaves no
                    // complete sample; input failures still propagate from read.
                    bytes.removeAll(); return false
                }
                if next + 3 <= bytes.count && !matches(next) && bytes[next..<(next + 3)] != Data("ID3".utf8) {
                    offset += 1; continue
                }
                bytes = Data(bytes.dropFirst(offset)); return true
            }
            if eof { bytes.removeAll(); return false }
            bytes = Data(bytes.dropFirst(offset)); return false
        }

        /// The decoded format two configurations produce is the same.
        static func sameFormat(_ a: NativeAudioStreamParser.Configuration, _ b: NativeAudioStreamParser.Configuration) -> Bool {
            a.basic.mFormatID == b.basic.mFormatID && a.basic.mSampleRate == b.basic.mSampleRate
                && a.basic.mChannelsPerFrame == b.basic.mChannelsPerFrame && a.basic.mFramesPerPacket == b.basic.mFramesPerPacket
        }
        /// The stream's own first configuration, from at most four maximum-sized frames at its start.
        private func emptyADTSConfiguration(_ loading: Loading, input: any MediaByteInput) throws -> NativeAudioStreamParser.Configuration {
            guard let index = timeline.adtsByteIndex else { throw NativeAudioStreamParser.Failure.invalidFormat }
            let prefix = try NativeAudioStreamParser()
            defer { prefix.close() }
            let start = index.points(at: 0).first.bytePosition
            input.prepareForIndexedSeek(to: start)
            var offset = start, readCount = 0
            // ADTS frames are at most8191 bytes. This bounds native format
            // discovery to four maximum-sized frames; parsed audio is discarded.
            while readCount < 32768 {
                guard try loading.awaitBudget() else { throw CancellationError() }
                try input.checkFailure()
                let bytes = try input.read(at: offset, maximumCount: min(4096, 32768 - readCount))
                guard bytes.count <= min(4096, 32768 - readCount), offset <= Int64.max - Int64(bytes.count) else {
                    throw NativeAudioStreamParser.Failure.invalidCapacity
                }
                _ = try prefix.append(bytes)
                if bytes.isEmpty { _ = try prefix.finish() }
                if let configuration = prefix.configuration { return configuration }
                if bytes.isEmpty { break }
                offset += Int64(bytes.count); readCount += bytes.count
            }
            throw NativeAudioStreamParser.Failure.invalidFormat
        }

        private func produceFLAC(_ loading: Loading, input: any MediaByteInput, start: CMTime) throws {
            guard format == .flac, let index = timeline.flacByteIndex else { throw NativeAudioStreamParser.Failure.invalidFormat }
            let target = CMTimeConvertScale(start, timescale: 1_000_000, method: .roundTowardZero)
            guard target.isNumeric, target.value >= 0 else { throw NativePCMDecoder.Failure.invalidStart }
            let point = try index.position(at: target.value, input: input)
            let parser = try NativeAudioStreamParser()
            defer { parser.close() }
            _ = try parser.append(index.nativePrefix)
            input.prepareForIndexedSeek(to: point.byte)
            loading.locked { parsedFrames = point.sample }
            loading.update { $0.positionMicroseconds = target.value }
            var offset = point.byte, extracted: Int64 = 0
            loading.setLoadCheckOrigin(offset)
            while true {
                guard try loading.awaitBudget() else { return }
                let bytes = try input.read(at: offset, maximumCount: 4096)
                guard bytes.count <= 4096, offset <= Int64.max - Int64(bytes.count) else { throw NativeAudioStreamParser.Failure.invalidCapacity }
                offset += Int64(bytes.count)
                let eof = bytes.isEmpty
                var batches = try eof ? parser.finish() : parser.append(bytes)
                // FLAC predictors/warmup are contained in each complete frame.
                // A retained frame needs stream info, not an earlier audio frame.
                for i in batches.indices { batches[i].rollDistances = Array(repeating: 0, count: Int(batches[i].packetCount)) }
                guard try enqueue(loading, batches, configuration: parser.configuration, eof: eof,
                    extracted: &extracted, inputPosition: offset) else { return }
                if eof { return }
            }
        }

        private func rawTime(edit: NativeMP4SourceTimeline.AudioEdit, packet: Int64) throws -> CMTime {
            guard let units = Int64(exactly: Int128(packet) * Int128(edit.packetDuration)) else { throw NativeAudioStreamParser.Failure.invalidFormat }
            return CMTime(value: units, timescale: Int32(edit.mediaScale))
        }
        private func produceSequence(_ loading: Loading, input: any MediaByteInput, edits: [NativeMP4SourceTimeline.AudioEdit], start: CMTime) throws {
            guard let last = edits.last else { throw NativeAudioStreamParser.Failure.invalidFormat }
            let target = CMTimeConvertScale(start, timescale: 1_000_000, method: .roundTowardZero).value
            let total = last.outputPacketOffset + Int64(last.packets.count)
            func segment(at packet: Int64) -> Int {
                edits.lastIndex(where: { $0.outputPacketOffset <= packet }) ?? 0
            }
            // Search the composed sample table, not the unedited file clock.
            // Keeping ordinals compact avoids allocating one entry per packet.
            func time(at packet: Int64) throws -> Int64 {
                let edit = edits[segment(at: packet)]
                return try edit.time(at: edit.packets.lowerBound + packet - edit.outputPacketOffset)
            }
            // Match Util.binarySearchFloor's Arrays.binarySearch and first
            // equal timestamp. An upper-bound search is not interchangeable
            // when edit preroll produces a small overlap between segments.
            var lower: Int64 = 0, upper = total - 1, found: Int64?
            while lower <= upper {
                let middle = lower + (upper - lower) / 2
                let value = try time(at: middle)
                if value < target { lower = middle + 1 }
                else if value > target { upper = middle - 1 }
                else { found = middle; break }
            }
            var selected = max(0, found ?? upper)
            if found != nil {
                while selected > 0 {
                    guard try time(at: selected - 1) == target else { break }
                    selected -= 1
                }
            }
            let firstSegment = segment(at: selected)
            var extracted: Int64 = 0
            for index in firstSegment..<edits.count {
                let edit = edits[index]
                let selectedRaw = index == firstSegment ? edit.packets.lowerBound + selected - edit.outputPacketOffset : edit.packets.lowerBound
                let rawStart = try rawTime(edit: edit, packet: selectedRaw)
                let reader = try NativeAudioPacketFileReader(input: input, format: .mp4, start: .zero, rawStart: rawStart)
                let sourceConfig = try sourceConfiguration(reader.configuration)
                let frames = Int64(sourceConfig.basic.mFramesPerPacket)
                loading.update { facts in
                    if config == nil {
                        config = sourceConfig
                        parsedFrames = (edit.outputPacketOffset + max(edit.packets.lowerBound, reader.firstPacket) - edit.packets.lowerBound) * frames
                        extracted = parsedFrames / frames
                        facts.positionMicroseconds = target
                    }
                }
                while true {
                    guard try loading.awaitBudget() else { return }
                    guard let raw = try reader.next() else { throw NativeMP3PCMDecoder.Failure.incompleteStream }
                    if let selected = try sourceBatch(raw, configuration: sourceConfig, edit: edit) {
                        let firstRaw = selected.firstFrame / frames
                        let times = try (0..<Int64(selected.packetCount)).map { try edit.time(at: firstRaw + $0) }
                        let batch = NativeAudioStreamParser.Batch(bytes: selected.bytes, packetCount: selected.packetCount,
                            descriptions: selected.descriptions,
                            firstFrame: (edit.outputPacketOffset + firstRaw - edit.packets.lowerBound) * frames,
                            rollDistances: selected.rollDistances, sourceTimes: times)
                        guard try enqueue(loading, [batch], configuration: sourceConfig, eof: false, extracted: &extracted,
                            inputPosition: nil, forceLoadCheck: true) else { return }
                    }
                    if raw.firstFrame / frames + Int64(raw.packetCount) >= edit.packets.upperBound { break }
                }
            }
            _ = try enqueue(loading, [], configuration: nil, eof: true, extracted: &extracted, inputPosition: nil, forceLoadCheck: true)
        }

        private func produceIndexed(_ loading: Loading, input: any MediaByteInput, start: CMTime) throws {
            let rawStart = try mp4Edit.map { edit in
                min(start + CMTime(value: edit.mediaStart, timescale: Int32(edit.mediaScale)),
                    try rawTime(edit: edit, packet: max(edit.packets.lowerBound, edit.packets.upperBound - 1)))
            }
            let reader = try NativeAudioPacketFileReader(input: input, format: format, start: start, rawStart: rawStart)
            let sourceConfig = try sourceConfiguration(reader.configuration)
            loading.update { facts in
                config = sourceConfig; parsedFrames = reader.firstFrame
                facts.positionMicroseconds = CMTimeConvertScale(start, timescale: 1_000_000, method: .roundTowardZero).value
            }
            var extracted = mp4Edit.map { max(0, reader.firstPacket - $0.packets.lowerBound) } ?? reader.firstSampleOrdinal
            loading.setLoadCheckOrigin(reader.bytesRead)
            while true {
                guard try loading.awaitBudget() else { return }
                let batch = try reader.next()
                guard try enqueue(loading, batch.map { [$0] } ?? [], configuration: reader.configuration, eof: batch == nil,
                    extracted: &extracted, inputPosition: reader.bytesRead) else { return }
                if batch == nil { return }
            }
        }
        private func sourceConfiguration(_ value: NativeAudioStreamParser.Configuration) throws -> NativeAudioStreamParser.Configuration {
            guard let edit = mp4Edit ?? mp4Sequence?.first else { return value }
            let basic = value.basic
            guard [kAudioFormatMPEG4AAC, kAudioFormatMPEG4AAC_HE, kAudioFormatMPEG4AAC_HE_V2].contains(basic.mFormatID),
                  basic.mFramesPerPacket > 0,
                  Int128(basic.mFramesPerPacket) * Int128(edit.mediaScale) == Int128(edit.packetDuration) * Int128(Int64(basic.mSampleRate)),
                  let endPackets = mp4Sequence.map({ $0.reduce(Int128(0)) { $0 + Int128($1.packets.count) } }) ?? Optional(Int128(edit.packets.upperBound)),
                  let end = Int64(exactly: endPackets * Int128(basic.mFramesPerPacket)) else {
                throw NativeAudioStreamParser.Failure.invalidFormat
            }
            return .init(basic: basic, cookie: value.cookie, primingFrames: 0, validFrames: end,
                maximumPacketFrames: value.maximumPacketFrames, channelLayout: value.channelLayout)
        }
        private func sourceBatch(_ batch: NativeAudioStreamParser.Batch,
                                 configuration: NativeAudioStreamParser.Configuration, edit explicitEdit: NativeMP4SourceTimeline.AudioEdit? = nil) throws -> NativeAudioStreamParser.Batch? {
            guard let edit = explicitEdit ?? mp4Edit else { return batch }
            let frames = Int64(configuration.basic.mFramesPerPacket)
            guard batch.firstFrame >= 0, batch.firstFrame % frames == 0 else { throw NativeAudioStreamParser.Failure.invalidPacket }
            let ordinal = batch.firstFrame / frames
            let lower = max(0, edit.packets.lowerBound - ordinal)
            let upper = min(Int64(batch.packetCount), edit.packets.upperBound - ordinal)
            guard lower < upper else { return nil }
            guard let descriptions = batch.descriptions, descriptions.count == Int(batch.packetCount) else {
                throw NativeAudioStreamParser.Failure.invalidPacket
            }
            let selected = descriptions[Int(lower)..<Int(upper)]
            guard selected.allSatisfy({ $0.mVariableFramesInPacket == 0 || $0.mVariableFramesInPacket == frames }),
                  let first = selected.first, let last = selected.last else { throw NativeAudioStreamParser.Failure.invalidPacket }
            let end = last.mStartOffset + Int64(last.mDataByteSize)
            guard first.mStartOffset >= 0, end <= batch.bytes.count else { throw NativeAudioStreamParser.Failure.invalidPacket }
            return .init(bytes: batch.bytes.subdata(in: Int(first.mStartOffset)..<Int(end)), packetCount: UInt32(upper - lower),
                descriptions: selected.map { item in var item = item; item.mStartOffset -= first.mStartOffset; return item },
                firstFrame: batch.firstFrame + lower * frames,
                rollDistances: batch.rollDistances.map { Array($0[Int(lower)..<Int(upper)]) })
        }

        /// Admits a parser's batches as per-packet queue entries, with each format's timestamps. False when the loader
        /// refuses (stopped, failed or its error committed) or an MP4 edit ended: the parse loop stops.
        private func enqueue(_ loading: Loading, _ batches: [NativeAudioStreamParser.Batch], configuration: NativeAudioStreamParser.Configuration?,
                             eof: Bool, extracted: inout Int64, inputPosition: Int64?, forceLoadCheck: Bool = false) throws -> Bool {
            var reachedEditEnd = false
            let accepted = try loading.enqueue { append, report in
                if config == nil { config = try configuration.map(sourceConfiguration) }
                if let configuration, let adtsStart, !adtsPositioned, let config {
                    adtsPositioned = true
                    if Self.sameFormat(configuration, config) {
                        parsedFrames = CMTimeConvertScale(adtsStart.time, timescale: Int32(configuration.basic.mSampleRate), method: .roundTowardZero).value
                    } else {
                        // Landed in a differently encoded segment: its own configuration,
                        // converted to the stream's first format by the decoder.
                        segment = 1; segmentConfig = nil; segmentTime = timestampOffset; segmentPackets = 0
                    }
                }
                if segment > 0, segmentConfig == nil, let configuration {
                    // The segment's first frame starts where the previous one ended.
                    segmentConfig = configuration
                    parsedFrames = CMTimeConvertScale(CMTime(value: segmentTime, timescale: 1_000_000),
                        timescale: Int32(configuration.basic.mSampleRate), method: .roundTowardZero).value
                }
                if let config = segment > 0 ? segmentConfig : config {
                    for var original in batches {
                        if segment > 0 { original.segment = segment; original.configuration = config }
                        guard let batch = try sourceBatch(original, configuration: config) else { continue }
                        if mp4Edit != nil || mp4Sequence != nil { parsedFrames = batch.firstFrame }
                        let count = format == .wav ? 1 : Int(batch.packetCount)
                        guard count > 0 else { throw NativeAudioStreamParser.Failure.invalidPacket }
                        for i in 0..<count {
                            let description = batch.descriptions?[i]
                            let frames = format == .wav ? Int64(batch.packetCount) : Int64(description?.mVariableFramesInPacket ?? 0) == 0
                                ? Int64(config.basic.mFramesPerPacket) : Int64(description!.mVariableFramesInPacket)
                            let size = format == .wav ? batch.bytes.count : Int(description?.mDataByteSize ?? config.basic.mBytesPerPacket)
                            guard frames > 0, size > 0, parsedFrames <= Int64.max - frames, extracted < Int64.max else { throw NativeAudioStreamParser.Failure.invalidPacket }
                            // ADTS advances by its integer per-frame duration; it does
                            // not recompute a rational cumulative timestamp.
                            let rate = Int128(Int64(config.basic.mSampleRate))
                            var time = Int64(clamping: format == .adts
                                ? segment > 0 ? Int128(segmentTime) + Int128(segmentPackets) * (Int128(frames) * 1_000_000 / rate)
                                    : Int128(timestampOffset) + Int128(extracted) * (Int128(frames) * 1_000_000 / rate)
                                : Int128(parsedFrames) * 1_000_000 / rate)
                            if format == .adts {
                                nextFrameTime = Int64(clamping: Int128(time) + Int128(frames) * 1_000_000 / rate)
                                if segment > 0 { segmentPackets += 1 }
                            }
                            if let edit = mp4Edit {
                                time = Int64(clamping: (Int128(parsedFrames) * Int128(edit.mediaScale) - Int128(edit.mediaStart) * rate) * 1_000_000 / (rate * Int128(edit.mediaScale)))
                            }
                            if let times = batch.sourceTimes { time = times[i] }
                            try append(Packet(batch: batch, index: i, count: count, firstFrame: parsedFrames,
                                rollDistance: format == .wav ? 0 : batch.rollDistances?[i]), size, time, true)
                            parsedFrames += frames; extracted += 1
                        }
                    }
                }
                reachedEditEnd = mp4Edit != nil && config.map { parsedFrames >= ($0.validFrames ?? .max) } == true
                report.extractedThrough = extracted
                report.ended = eof || reachedEditEnd
                report.inputPosition = inputPosition
                report.forceLoadCheck = forceLoadCheck
            }
            return accepted && !reachedEditEnd
        }
    }
}
