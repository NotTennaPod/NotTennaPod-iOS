// The seek-position search follows AndroidX Media3 1.10.0 DefaultOggSeeker (Apache-2.0).
// See NOTICE.md and Licenses/Apache-2.0.txt.
import Foundation

/// Where Media3's `DefaultOggSeeker` starts reading for a seek, found from the pages themselves, so FFmpeg's binary
/// search (`ff_seek_frame_binary`) can start there instead of bisecting the whole file: from a server without range
/// support, every step back is a request that reads from the beginning again.
///
/// The search is Media3's: the seek map's linear estimate (`getSeekPoints`, `DEFAULT_OFFSET` before it), then
/// `getNextSeekPosition` until a page's granule is less than `MATCH_RANGE` before the target, or the range is under
/// `MATCH_BYTE_RANGE`. Each step reads one page header where Media3 makes a request.
///
/// The bracket is the byte before a page whose own granule is at or before the target, with that granule below the
/// target as its timestamp. FFmpeg's first packet at that page starts no later than the granule (a page's granule is
/// where its last packet ends; Opus also subtracts its pre-skip), so the place the search lands is at or after the
/// page, and it is a page FFmpeg has read itself: the search's first read after the bracket is that page, so it never
/// returns the bracket. The landing and its timestamp are therefore the ones FFmpeg finds without it.
enum OggSeekBracket {
    struct Page: Equatable { let offset: Int64; let size: Int64; let granule: Int64; let serial: UInt32 }
    static let maximumPageSize: Int64 = 65_307
    static let matchRange: Int64 = 72_000
    static let matchByteRange: Int64 = 100_000
    static let defaultOffset: Int64 = 30_000

    /// `target` in granules, which are the stream's timestamps for Opus and Vorbis. nil when the input has no declared
    /// length, holds more than one logical stream, the target may land in the last page (whose end trimming FFmpeg
    /// derives from the search's last read), or the pages give no bracket past the first audio page.
    static func lowerBound(input: any MediaByteInput, target requested: Int64) throws -> (position: Int64, timestamp: Int64)? {
        guard let size = input.declaredLength, size > 0, requested > 0 else { return nil }
        let reader = PageReader(input: input, size: size)
        // The audio starts at the first page with a granule: the header pages' granules are zero.
        var cursor: Int64 = 0, payloadStart: Int64?, serial: UInt32?
        while let page = try reader.page(atOrAfter: cursor, before: size) {
            guard serial == nil || page.serial == serial else { return nil }
            serial = page.serial
            if page.granule > 0 { payloadStart = page.offset; break }
            cursor = page.offset + page.size
        }
        guard let payloadStart else { return nil }
        // The last page from MAX_PAGE_SIZE before the end, as `ogg_get_length` and Media3 read it, and the one before.
        var total: Int64?, previous: Int64?
        cursor = max(payloadStart, size - maximumPageSize)
        while let page = try reader.page(atOrAfter: cursor, before: size) {
            guard page.serial == serial else { return nil }
            if page.granule > 0 { previous = total; total = page.granule }
            cursor = page.offset + page.size
        }
        // A pre-skip is at most 65,535 samples: a target that close to the last page is left to FFmpeg.
        guard let total, total > 1, let previous, requested < previous - 65_536 else { return nil }
        let target = requested
        var start = payloadStart, end = size, startGranule: Int64 = 0, endGranule = total
        var bracket: Page?
        var position = constrained(payloadStart + Int64(Int128(target) * Int128(size - payloadStart) / Int128(total)) - defaultOffset,
                                   payloadStart, size - 1)
        for _ in 0..<64 where start != end {
            guard let page = try reader.page(atOrAfter: position, before: end) else { break }
            guard page.serial == serial else { return nil }
            let pageEnd = page.offset + page.size, distance = target - page.granule
            // A page on which no packet ends has no granule (-1): read on to the next one.
            guard page.granule >= 0 else { position = pageEnd; continue }
            if 0 <= distance && distance < matchRange { bracket = page; break }
            if distance < 0 { end = position; endGranule = page.granule } else { start = pageEnd; startGranule = page.granule; bracket = page }
            if end - start < matchByteRange { break }
            let offset = page.size * (distance <= 0 ? 2 : 1)
            position = constrained(page.offset - offset
                + Int64(Int128(distance) * Int128(end - start) / Int128(endGranule - startGranule)), start, end - 1)
        }
        guard let bracket, bracket.offset > payloadStart, bracket.granule > 0 else { return nil }
        return (bracket.offset - 1, min(bracket.granule, target - 1))
    }

    private static func constrained(_ value: Int64, _ low: Int64, _ high: Int64) -> Int64 { max(low, min(high, value)) }

    /// Page headers read through the input, each read away from the last one an indexed seek, as the demuxer's are.
    private final class PageReader {
        let input: any MediaByteInput, size: Int64
        private var buffer = Data(), bufferStart: Int64 = 0, readEnd: Int64?
        init(input: any MediaByteInput, size: Int64) { self.input = input; self.size = size }

        /// The first page whose capture pattern starts at or after `offset` and before `end`.
        func page(atOrAfter offset: Int64, before end: Int64) throws -> Page? {
            var position = offset
            while position < end {
                guard let window = try bytes(at: position, count: 4096), window.count >= 27 else { return nil }
                if let found = window.range(of: Data("OggS".utf8)) {
                    let start = position + Int64(found.lowerBound - window.startIndex)
                    guard start < end else { return nil }
                    guard let header = try bytes(at: start, count: 27), header.count == 27 else { return nil }
                    let base = header.startIndex
                    let segments = Int(header[base + 26])
                    guard header[base + 4] == 0, let table = try bytes(at: start + 27, count: segments), table.count == segments else {
                        position = start + 1; continue
                    }
                    func field(_ at: Int, _ count: Int) -> UInt64 {
                        (0..<count).reduce(UInt64(0)) { $0 | UInt64(header[base + at + $1]) << (8 * UInt64($1)) }
                    }
                    let body = table.reduce(Int64(0)) { $0 + Int64($1) }
                    return Page(offset: start, size: 27 + Int64(segments) + body, granule: Int64(bitPattern: field(6, 8)),
                                serial: UInt32(field(14, 4)))
                }
                // A pattern may straddle the window: continue three bytes before its end.
                position += Int64(window.count) - 3
            }
            return nil
        }

        private func bytes(at offset: Int64, count: Int) throws -> Data? {
            guard offset >= 0, offset < size else { return nil }
            let wanted = Int(min(Int64(count), size - offset))
            if offset >= bufferStart, offset + Int64(wanted) <= bufferStart + Int64(buffer.count) {
                let from = buffer.startIndex + Int(offset - bufferStart)
                return buffer.subdata(in: from..<(from + wanted))
            }
            if readEnd != offset { input.prepareForIndexedSeek(to: offset) }
            var data = Data()
            while data.count < wanted {
                let part = try input.read(at: offset + Int64(data.count), maximumCount: min(65_536, wanted - data.count))
                if part.isEmpty { break }
                data.append(part)
            }
            readEnd = offset + Int64(data.count)
            buffer = data; bufferStart = offset
            return data
        }
    }
}
