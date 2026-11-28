import AudioToolbox
import Foundation
import Testing
import UniformTypeIdentifiers
@testable import NotTennaPodCore

struct StreamingAudioTypeDetectorTests {
    @Test(arguments: [1, 7, 128, 4096, 65_536])
    func discoversMP3FromFragmentedBytesWithoutMetadata(chunkSize: Int) throws {
        let url = Bundle.module.url(forResource: "playback-30sec", withExtension: "mp3", subdirectory: "Fixtures")!
        let bytes = try Data(contentsOf: url)
        let detector = try StreamingAudioTypeDetector()
        for start in stride(from: 0, to: bytes.count / 4, by: chunkSize) {
            try detector.append(bytes[start..<min(start + chunkSize, bytes.count / 4)])
            if detector.typeIdentifier != nil { break }
        }
        #expect(try detector.finish() == UTType.mp3.identifier)
    }

    @Test func emptyOrClosedDetectionCannotInventAType() throws {
        let detector = try StreamingAudioTypeDetector()
        try detector.append(Data())
        #expect(throws: StreamingAudioTypeError.unrecognized) { try detector.finish() }
        detector.close(); detector.close()
        #expect(throws: StreamingAudioTypeError.closed) { try detector.append(Data([0])) }
        #expect(detector.typeIdentifier == nil && detector.bytesExamined == 0)
    }

    @Test func distinguishesWaveFromMP3WithoutAFileExtension() throws {
        let (url, _) = try PCMTestFixture.waveFixture(channels: 1)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let bytes = try Data(contentsOf: url)
        let detector = try StreamingAudioTypeDetector()
        try detector.append(bytes.prefix(4096))
        #expect(try detector.finish() == UTType.wav.identifier)
    }

    @Test func endOfInputFlushesShortPrefixAndCancellationDiscardsUnparsedBytes() throws {
        let url = Bundle.module.url(forResource: "playback-30sec", withExtension: "mp3", subdirectory: "Fixtures")!
        let prefix = try Data(contentsOf: url).prefix(1000)
        let detector = try StreamingAudioTypeDetector()
        try detector.append(prefix)
        #expect(try detector.finish() == UTType.mp3.identifier)
        let cancelled = try StreamingAudioTypeDetector()
        try cancelled.append(prefix)
        cancelled.close()
        #expect(throws: StreamingAudioTypeError.unrecognized) { try cancelled.finish() }
    }
}

extension StreamingAudioTypeDetectorTests {
    @Test(arguments: [1, 7, 4096], [false, true])
    func fragmentedPlaylistRequestsNativeRoutingBeforeAudioParsing(chunkSize: Int, bom: Bool) throws {
        let bytes = (bom ? Data([0xEF, 0xBB, 0xBF]) : Data()) + Data("#EXTM3U\n#EXT-X-VERSION:3\n".utf8)
        let detector = try StreamingAudioTypeDetector()
        defer { detector.close() }
        for start in stride(from: 0, to: bytes.count, by: chunkSize) {
            try detector.append(bytes[start..<min(start + chunkSize, bytes.count)])
        }
        #expect(throws: StreamingAudioTypeError.requiresNativePlaylist) { try detector.finish() }
    }
}

extension StreamingAudioTypeDetectorTests {
    private func quickTime(firstBox: String) throws -> Data {
        var bytes = try Data(contentsOf: #require(Bundle.module.url(forResource: "tone", withExtension: "mov", subdirectory: "Fixtures/QuickTime")))
        bytes.replaceSubrange(4..<8, with: Data(firstBox.utf8))
        return bytes
    }

    /// A QuickTime file AudioFileStream refuses, with `ftyp` first or (an older writer's) a `free` box first, goes to the
    /// typed demux, which inspects and validates it.
    @Test(arguments: ["ftyp", "free", "wide", "skip"], [7, 4096])
    func aQuickTimeFileIsAContainerCandidateWhateverItsFirstBox(firstBox: String, chunkSize: Int) throws {
        let bytes = try quickTime(firstBox: firstBox)
        let detector = try StreamingAudioTypeDetector()
        defer { detector.close() }
        for start in stride(from: 0, to: bytes.count, by: chunkSize) {
            try detector.append(bytes[start..<min(start + chunkSize, bytes.count)])
            if detector.typeIdentifier != nil { break }
        }
        #expect(try detector.finish() == StreamingAudioTypeDetector.bufferedMediaIdentifier)
    }

    /// Box-shaped bytes are not media unless their chain reaches a file-type, movie or media-data box within the first
    /// batch: a `free` box before text, a `free` box running past the first batch, and an unknown first box are refused.
    private static func box(_ size: [UInt8], _ type: String, padding: Int) -> Data {
        var data = Data(size)
        data.append(Data(type.utf8))
        data.append(Data(count: padding))
        return data
    }
    static let notMedia: [Data] = [
        box([0, 0, 0, 16], "free", padding: 8) + Data(String(repeating: "not media at all ", count: 300).utf8),
        box([0, 0, 0x40, 0], "free", padding: 8192),
        box([0, 0, 0, 16], "abcd", padding: 8) + box([0, 0, 0, 8], "moov", padding: 4096),
    ]
    @Test(arguments: notMedia)
    func boxShapedBytesWithoutAMovieAreRefused(bytes: Data) throws {
        let detector = try StreamingAudioTypeDetector()
        defer { detector.close() }
        #expect(throws: (any Error).self) {
            try detector.append(bytes)
            _ = try detector.finish()
        }
        #expect(detector.typeIdentifier != StreamingAudioTypeDetector.bufferedMediaIdentifier)
    }
}
