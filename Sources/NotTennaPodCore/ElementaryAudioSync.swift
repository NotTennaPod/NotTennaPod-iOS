// Elementary stream synchronization follows AndroidX Media3 1.10.0 (Apache-2.0).
// See Licenses/Android-Native-Audio-Metadata.txt.
import Foundation

/// Where an elementary MP3, ADTS or FLAC stream starts, by the sniffing rules of Media3 1.10.0, the version
/// AntennaPod 3.12.1 plays with: `Mp3Extractor.synchronize(input, sniffing: true)` with `Id3Peeker`, `AdtsExtractor.sniff`
/// and `FlacExtractor.sniff`. Every byte those rules peek or skip must exist: a peek that runs past the end of the input
/// fails the rule (Media3's `EOFException` out of `sniff`), except the MP3 header peek after at least one valid frame,
/// which Media3 accepts as the end of the stream. Identification consults these rules only after its own verdicts
/// (playlists, container candidates, AudioFileStream) refused or stayed undecided; the ADTS timeline uses them to find
/// where its frames start, in source byte coordinates. A caller that has already passed the leading ID3 tags (by its
/// own reading of them) gives where they end, and the rule starts there.
enum ElementaryAudioSync {
    /// Exactly `count` bytes at `offset`, or nil when the input ends first.
    typealias Peek = (_ offset: Int64, _ count: Int) throws -> Data?

    /// `Mp3Extractor.MAX_SEARCH_BYTES`: how far `Id3Peeker` looks for each tag, and how far past the tags a first
    /// frame may start.
    static let mpegSearchBytes = 128 * 1024
    /// `AdtsExtractor.MAX_SNIFF_BYTES`: how far past the tags a first ADTS frame may start.
    static let adtsSniffBytes = 8 * 1024
    /// `Mp3Extractor.MPEG_AUDIO_HEADER_MASK`: the bits that must match between consecutive frames.
    private static let mpegHeaderMask: UInt32 = 0xFFFE_0C00

    /// `MpegAudioUtil.getFrameSize`: the size of the frame this header starts, or nil for anything that is not a
    /// frame header (no sync, reserved version or layer, free or bad bitrate, reserved sample rate).
    static func mpegFrameSize(_ header: UInt32) -> Int? {
        guard header & 0xFFE0_0000 == 0xFFE0_0000 else { return nil }
        let version = Int((header >> 19) & 3), layer = Int((header >> 17) & 3)
        let bitrateIndex = Int((header >> 12) & 15), rateIndex = Int((header >> 10) & 3)
        guard version != 1, layer != 0, bitrateIndex != 0, bitrateIndex != 15, rateIndex != 3 else { return nil }
        var rate = [44_100, 48_000, 32_000][rateIndex]
        if version == 2 { rate /= 2 } else if version == 0 { rate /= 4 }
        let padding = Int((header >> 9) & 1)
        if layer == 3 {
            let bitrate = (version == 3 ? layerOneMPEG1 : layerOneMPEG2)[bitrateIndex - 1]
            return (12 * bitrate / rate + padding) * 4
        }
        let bitrate = version == 3 ? (layer == 2 ? layerTwoMPEG1 : layerThreeMPEG1)[bitrateIndex - 1] : laterLayersMPEG2[bitrateIndex - 1]
        if version == 3 { return 144 * bitrate / rate + padding }
        return (layer == 1 ? 72 : 144) * bitrate / rate + padding
    }
    private static let layerOneMPEG1 = [32, 64, 96, 128, 160, 192, 224, 256, 288, 320, 352, 384, 416, 448].map { $0 * 1000 }
    private static let layerOneMPEG2 = [32, 48, 56, 64, 80, 96, 112, 128, 144, 160, 176, 192, 224, 256].map { $0 * 1000 }
    private static let layerTwoMPEG1 = [32, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 384].map { $0 * 1000 }
    private static let layerThreeMPEG1 = [32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320].map { $0 * 1000 }
    private static let laterLayersMPEG2 = [8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160].map { $0 * 1000 }

    /// The first frame of an MPEG audio stream and its layer (1, 2 or 3), or nil where Media3's MP3 sniff fails.
    static func mpeg(_ peek: Peek, after knownTags: Int64? = nil) throws -> (position: Int64, layer: Int)? {
        // Id3Peeker.peekId3Data(input, predicate, maxTagPeekBytes: MAX_SEARCH_BYTES): each tag is looked for up to that
        // far ahead, stopping at a frame header; its body must exist. The position after the tags is the sum of their
        // lengths (searched bytes before a tag are not added, as in Media3).
        guard let tags = try knownTags ?? id3Tags(peek, search: mpegSearchBytes) else { return nil }
        var valid = 0, candidate: UInt32 = 0, searched = 0, position = tags
        while true {
            guard let bytes = try peek(position, 4) else {
                // The end of the input after at least one valid frame ends the stream (`peekEndOfStreamOrHeader`).
                if valid > 0 { break }
                return nil
            }
            let header = word(bytes)
            let size = mpegFrameSize(header)
            if let size, candidate == 0 || header & mpegHeaderMask == candidate & mpegHeaderMask {
                valid += 1
                if valid == 1 { candidate = header } else if valid == 4 { break }
                // advancePeekPosition(frameSize - 4): the whole frame must exist.
                guard try peek(position + Int64(size) - 1, 1) != nil else { return nil }
                position += Int64(size)
            } else {
                if searched == mpegSearchBytes { return nil }
                searched += 1
                valid = 0; candidate = 0
                position = tags + Int64(searched)
            }
        }
        return (tags + Int64(searched), 4 - Int((candidate >> 17) & 3))
    }

    /// The first frame of an ADTS stream, or nil where Media3's ADTS sniff fails: after leading ID3 tags (their bodies
    /// must exist), a sync word within 8 KiB that starts four frames whose sizes are valid and whose first three total
    /// more than 188 bytes.
    static func adts(_ peek: Peek, after knownTags: Int64? = nil) throws -> Int64? {
        var start: Int64 = knownTags ?? 0
        while knownTags == nil {
            guard let header = try peek(start, 10) else { return nil }
            guard header.starts(with: Data("ID3".utf8)) else { break }
            let length = synchSafe(header, at: 6)
            start += 10 + length
            if length > 0 { guard try peek(start - 1, 1) != nil else { return nil } }
        }
        var candidate = start, position = start, valid = 0, total = 0
        while true {
            guard let sync = try peek(position, 2) else { return nil }
            if (UInt16(sync[sync.startIndex]) << 8 | UInt16(sync[sync.startIndex + 1])) & 0xFFF6 != 0xFFF0 {
                valid = 0; total = 0; candidate += 1; position = candidate
            } else {
                valid += 1
                if valid >= 4 && total > 188 { return candidate }
                // The 4 bytes after the sync word hold the header's 13-bit frame length at bit 14.
                guard let fields = try peek(position + 2, 4) else { return nil }
                let size = Int((word(fields) >> 5) & 0x1FFF)
                if size <= 6 {
                    valid = 0; total = 0; candidate += 1; position = candidate
                } else {
                    guard try peek(position + Int64(size) - 1, 1) != nil else { return nil }
                    position += Int64(size); total += size
                }
            }
            if candidate - start >= Int64(adtsSniffBytes) { return nil }
        }
    }

    /// The position of an FLAC stream's `fLaC` marker, or nil where Media3's FLAC sniff fails: ID3 tags only at the
    /// very start (their bodies must exist), then the marker at once.
    static func flacMarker(_ peek: Peek, after knownTags: Int64? = nil) throws -> Int64? {
        guard let tags = try knownTags ?? id3Tags(peek, search: 0), let marker = try peek(tags, 4) else { return nil }
        return marker == Data("fLaC".utf8) ? tags : nil
    }

    /// `Id3Peeker.peekId3Data`, positions only: nil when a tag's body runs past the end of the input.
    private static func id3Tags(_ peek: Peek, search maximum: Int) throws -> Int64? {
        var position: Int64 = 0, total: Int64 = 0
        tags: while true {
            var searched = 0
            while true {
                guard let window = try peek(position + Int64(searched), 10) else { break tags }
                if window.starts(with: Data("ID3".utf8)) {
                    let length = synchSafe(window, at: 6)
                    let end = position + Int64(searched) + 10 + length
                    if length > 0 { guard try peek(end - 1, 1) != nil else { return nil } }
                    total += 10 + length
                    position = end
                    continue tags
                }
                if mpegFrameSize(word(window)) != nil { break tags }
                searched += 1
                if searched > maximum { break tags }
            }
        }
        return total
    }

    private static func word(_ bytes: Data) -> UInt32 {
        bytes.prefix(4).reduce(0) { $0 << 8 | UInt32($1) }
    }
    /// `ParsableByteArray.readSynchSafeInt`: four 7-bit groups, the top bits not masked.
    private static func synchSafe(_ bytes: Data, at offset: Int) -> Int64 {
        let b = bytes.startIndex + offset
        return Int64(bytes[b]) << 21 | Int64(bytes[b + 1]) << 14 | Int64(bytes[b + 2]) << 7 | Int64(bytes[b + 3])
    }
}
