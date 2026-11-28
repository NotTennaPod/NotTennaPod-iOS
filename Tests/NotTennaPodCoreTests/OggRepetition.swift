import Foundation

/// A long Ogg episode made from a short one, so streaming tests can tell startup reads from reading the whole file
/// without a large fixture: the header pages once, then the audio pages `times` times with their granule positions
/// moved on by the original's final granule each time, page sequence numbers renumbered, the end-of-stream flag only
/// on the last page and every page checksum recomputed. Each page must end its last packet (as the fixtures' do).
enum OggRepetition {
    struct Page {
        let offset: Int; let size: Int; let headerType: UInt8; let granule: Int64
        /// The segment table: each packet is a run of 255-byte laces ended by a shorter one.
        let laces: [UInt8]
        var headerEnd: Int { offset + 27 + laces.count }
        /// Where the first packet that starts on this page ends, if it ends here.
        var firstPacketEnd: Int? {
            guard let last = laces.firstIndex(where: { $0 < 255 }) else { return nil }
            return headerEnd + laces[...last].reduce(0) { $0 + Int($1) }
        }
    }

    static func pages(_ data: Data) throws -> [Page] {
        let bytes = [UInt8](data)
        var pages: [Page] = [], offset = 0
        while offset < bytes.count {
            guard offset + 27 <= bytes.count, bytes[offset..<(offset + 4)].elementsEqual(Array("OggS".utf8)) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let segments = Int(bytes[offset + 26])
            guard offset + 27 + segments <= bytes.count else { throw CocoaError(.fileReadCorruptFile) }
            let body = bytes[(offset + 27)..<(offset + 27 + segments)].reduce(0) { $0 + Int($1) }
            let granule = (0..<8).reduce(Int64(0)) { $0 | Int64(bytes[offset + 6 + $1]) << (8 * Int64($1)) }
            pages.append(Page(offset: offset, size: 27 + segments + body, headerType: bytes[offset + 5], granule: granule,
                              laces: Array(bytes[(offset + 27)..<(offset + 27 + segments)])))
            offset += 27 + segments + body
        }
        return pages
    }

    static func repeated(_ data: Data, times: Int) throws -> Data {
        let bytes = [UInt8](data), all = try pages(data)
        guard times > 0, let firstAudio = all.firstIndex(where: { $0.granule > 0 }), let period = all.last?.granule else {
            throw CocoaError(.fileReadCorruptFile)
        }
        var output = [UInt8](), sequence: UInt32 = 0
        func append(_ page: Page, granuleOffset: Int64, last: Bool) {
            var copy = Array(bytes[page.offset..<(page.offset + page.size)])
            copy[5] = last ? page.headerType | 0x04 : page.headerType & ~0x04
            if page.granule >= 0 {
                let granule = page.granule + granuleOffset
                for index in 0..<8 { copy[6 + index] = UInt8(truncatingIfNeeded: granule >> (8 * Int64(index))) }
            }
            for index in 0..<4 { copy[18 + index] = UInt8(truncatingIfNeeded: sequence >> (8 * UInt32(index))) }
            sequence += 1
            for index in 22..<26 { copy[index] = 0 }
            let crc = checksum(copy)
            for index in 0..<4 { copy[22 + index] = UInt8(truncatingIfNeeded: crc >> (8 * UInt32(index))) }
            output += copy
        }
        for page in all[..<firstAudio] { append(page, granuleOffset: 0, last: false) }
        for repetition in 0..<times {
            for (index, page) in all[firstAudio...].enumerated() {
                append(page, granuleOffset: Int64(repetition) * period,
                       last: repetition == times - 1 && index == all.count - firstAudio - 1)
            }
        }
        return Data(output)
    }

    /// Ogg's CRC-32: polynomial 0x04c11db7, no reflection, zero initial value and no final XOR.
    private static let table: [UInt32] = (0..<256).map { index in
        var value = UInt32(index) << 24
        for _ in 0..<8 { value = value & 0x8000_0000 != 0 ? (value << 1) ^ 0x04c1_1db7 : value << 1 }
        return value
    }
    private static func checksum(_ bytes: [UInt8]) -> UInt32 {
        bytes.reduce(UInt32(0)) { ($0 << 8) ^ table[Int(($0 >> 24) ^ UInt32($1))] }
    }
}
