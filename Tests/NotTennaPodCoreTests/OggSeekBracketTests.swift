import CFFmpegCodec
import Foundation
import Testing
@testable import NotTennaPodCore

/// The bracket from Media3's page search (`OggSeekBracket`) narrows FFmpeg's Ogg seek without moving it: on the
/// streamed fixtures of `StreamedBufferedStartupTests`, a seek with the bracket lands on the same packets, with the
/// same timestamps, payloads and side data, and decodes to the same samples as FFmpeg's own search, at targets on,
/// just before and just after every sampled page boundary and inside the page.
@Suite struct OggSeekBracketTests {
    final class Input: MediaByteInput {
        let bytes: Data
        init(_ bytes: Data) { self.bytes = bytes }
        var length: Int64? { Int64(bytes.count) }
        var supportsRandomAccess: Bool { true }
        func prepareForSeek() {}
        func read(at offset: Int64, maximumCount: Int) throws -> Data {
            guard offset < bytes.count else { return Data() }
            return bytes.subdata(in: Int(offset)..<min(bytes.count, Int(offset) + maximumCount))
        }
        func checkFailure() throws {}
        func cancel() {}
    }

    struct Landing: Equatable {
        let packets: [FFmpegEncodedPacket.Snapshot]
        let firstFrameTimestamp: Int64?
        let samples: Data
    }

    /// One second of packets from where a backward seek to `target` lands, and what a fresh decoder makes of them.
    static func landing(_ bytes: Data, target: Int64, bracketed: Bool) throws -> (landing: Landing, bracket: Int64?) {
        let input = Input(bytes), demux = try FFmpegDemuxContext(url: nil, byteInput: input)
        let configuration = try #require(demux.configuration)
        var bracket: Int64?
        if bracketed, let found = try OggSeekBracket.lowerBound(input: input, target: target),
           demux.addSeekBracket(position: found.position, timestamp: found.timestamp, target: target) {
            bracket = found.position
        }
        try demux.seekBackward(to: target)
        var packets: [FFmpegEncodedPacket] = []
        while packets.count < 200, let packet = try demux.next() {
            packets.append(packet)
            if packet.presentationTimestamp > target + 48_000 { break }
        }
        var context: UnsafeMutablePointer<AVCodecContext>? = try configuration.makeCodecContext(manualSkip: false)
        var frame = av_frame_alloc()
        defer { av_frame_free(&frame); avcodec_free_context(&context) }
        let decoder = try #require(context), output = try #require(frame)
        var samples = Data(), firstFrameTimestamp: Int64?
        func receive() throws {
            while true {
                let result = avcodec_receive_frame(decoder, output)
                if result == apCodecAgain() || result == apCodecEOF() { return }
                try #require(result == 0)
                if firstFrameTimestamp == nil { firstFrameTimestamp = output.pointee.best_effort_timestamp }
                let format = AVSampleFormat(rawValue: output.pointee.format), channels = Int(output.pointee.ch_layout.nb_channels)
                let planar = av_sample_fmt_is_planar(format) != 0
                let width = Int(av_get_bytes_per_sample(format)) * Int(output.pointee.nb_samples) * (planar ? 1 : channels)
                for plane in 0..<(planar ? channels : 1) { samples.append(try #require(output.pointee.extended_data[plane]), count: width) }
                av_frame_unref(output)
            }
        }
        for packet in packets { try #require(packet.send(to: decoder) == 0); try receive() }
        try #require(avcodec_send_packet(decoder, nil) == 0)
        try receive()
        return (Landing(packets: packets.map { $0.snapshot() }, firstFrameTimestamp: firstFrameTimestamp, samples: samples), bracket)
    }

    @Test(arguments: ["long-opus.ogg", "long-vorbis.ogg"])
    func theBracketNeverMovesTheLanding(name: String) throws {
        let bytes = try StreamedBufferedStartupTests.media(name), pages = try OggRepetition.pages(bytes)
        let configuration = try #require(try FFmpegDemuxContext(url: nil, byteInput: Input(bytes)).configuration)
        // Timestamps are granules, less the pre-skip for Opus.
        let preSkip = configuration.codecID == AV_CODEC_ID_OPUS ? Int64(configuration.initialPadding) : 0
        let boundaries = pages.filter { $0.granule > 0 }.map { $0.granule - preSkip }
        let stride = max(1, boundaries.count / 24)
        var targets: [Int64] = []
        for index in Swift.stride(from: 1, to: boundaries.count - 1, by: stride) {
            let boundary = boundaries[index], next = boundaries[index + 1]
            targets += [boundary - 1, boundary, boundary + 1, (boundary + next) / 2]
        }
        // The last pages, where no bracket is given, and the first ones.
        targets += boundaries.suffix(3).map { $0 - 1 } + boundaries.prefix(3).map { $0 + 1 }
        var bracketed = 0
        for target in targets where target > 0 {
            let plain = try Self.landing(bytes, target: target, bracketed: false)
            let narrowed = try Self.landing(bytes, target: target, bracketed: true)
            try #require(!plain.landing.packets.isEmpty && !plain.landing.samples.isEmpty, "\(name) at \(target): nothing decoded")
            #expect(narrowed.landing == plain.landing, "\(name) at \(target): the bracket at \(narrowed.bracket ?? -1) moved the landing from \(plain.landing.packets[0].position) (\(plain.landing.packets[0].pts))")
            if let bracket = narrowed.bracket {
                bracketed += 1
                #expect(bracket < plain.landing.packets[0].position, "\(name) at \(target): bracket \(bracket) past the landing")
            }
        }
        // Mid-file targets are bracketed: the comparison exercises the bracket, not only FFmpeg's own search.
        #expect(bracketed >= targets.count * 3 / 4, "\(name): \(bracketed) of \(targets.count) seeks bracketed")
    }
}
