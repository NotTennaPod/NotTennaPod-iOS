import Foundation
import Synchronization
import Testing
@testable import NotTennaPodCore

/// Identification of elementary MP3, ADTS and FLAC that AudioFileStream refuses: bytes between an ID3 tag and the first
/// frame (Buzzsprout writes ten zero bytes, Megaphone one space byte), or junk before the first frame. Android 3.12.1
/// (Media3 1.10.0) plays them: `Mp3Extractor.synchronize` searches up to 128 KiB past the ID3 tags for a frame header
/// followed by three matching ones, or one followed by end of input; `AdtsExtractor.sniff` looks 8 KiB past the tags for
/// four frames totalling over 188 bytes; `FlacExtractor.sniff` takes `fLaC` straight after the tags. Every byte those
/// sniffers peek or skip must exist: a frame body cut short, or a tag declared past the end, fails. The app's own
/// verdicts come first and stay authoritative: a playlist, a container candidate, or a type AudioFileStream names (a WAV
/// whose samples happen to hold MPEG frames stays a WAV); the search only recovers a refusal or a probe left undecided.
/// The inputs are built from `HeardRate/` fixtures; every case runs on a file (random access) and on a stream.
@Suite(.serialized) struct ElementaryIdentificationTests {
    enum Verdict: Equatable, CustomStringConvertible {
        case format(PCMRemoteInput.Format), failed
        var description: String { if case .format(let format) = self { "\(format)" } else { "failed" } }
    }
    static let wav = PCMRemoteInput.Format.native("com.microsoft.waveform-audio")
    static let adts = PCMRemoteInput.Format.native("public.aac-audio")
    static let flac = PCMRemoteInput.Format.native("org.xiph.flac")

    static func url(_ name: String) throws -> URL {
#if SWIFT_PACKAGE
        try #require(Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "Fixtures/HeardRate"))
#else
        try #require(Bundle(for: ElementaryFixtures.self).url(forResource: name, withExtension: nil, subdirectory: "HeardRate"))
#endif
    }
    static func fixture(_ name: String) throws -> Data { try Data(contentsOf: url(name)) }
    /// `ticks.mp3`'s own ID3v2.4 tag (20 bytes) and its MPEG frames after it.
    static func mp3() throws -> (tag: Data, frames: Data) {
        let media = try fixture("ticks.mp3")
        let length = try #require(PCMRemoteInput.Probe.id3v2TagLength(media.prefix(10)))
        return (media.prefix(Int(length)), media.dropFirst(Int(length)))
    }
    /// The size of the MPEG frame whose header starts `data` (Layer III, MPEG-1, as `ticks.mp3`).
    static func frameSize(_ data: Data) -> Int {
        let b = [UInt8](data.prefix(4))
        let bitrates = [0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320]
        let rates = [44_100, 48_000, 32_000]
        return 144 * bitrates[Int(b[2] >> 4)] * 1000 / rates[Int((b[2] >> 2) & 3)] + Int((b[2] >> 1) & 1)
    }
    /// The first `count` whole frames of `frames` (each frame's own size: padding differs between frames).
    static func wholeFrames(_ frames: Data, _ count: Int) -> Data {
        var end = frames.startIndex
        for _ in 0..<count { end += frameSize(frames[end...]) }
        return frames[frames.startIndex..<end]
    }
    static func adtsFrames(_ count: Int) throws -> Data {
        let media = try fixture("ticks.aac")
        var result = Data(), at = media.startIndex
        for _ in 0..<count {
            let size = Int(media[at + 3] & 3) << 11 | Int(media[at + 4]) << 3 | Int(media[at + 5]) >> 5
            result += media[at..<(at + size)]; at += size
        }
        return result
    }
    /// Seven bytes that pass the ADTS sync mask and declare a 7-byte frame, followed by no frame: a false header in junk.
    static let falseADTSHeader = Data([0xff, 0xf1, 0x7c, 0x00, 0x00, 0xff, 0xfc])
    static func pseudoRandom(_ count: Int, seed: UInt64) -> Data {
        var state = seed, bytes = [UInt8]()
        bytes.reserveCapacity(count)
        while bytes.count < count { state ^= state << 13; state ^= state >> 7; state ^= state << 17; bytes.append(UInt8(truncatingIfNeeded: state >> 29)) }
        return Data(bytes)
    }
    static func riff(_ samples: Data) -> Data {
        func le32(_ v: Int) -> Data { withUnsafeBytes(of: UInt32(v).littleEndian) { Data($0) } }
        func le16(_ v: Int) -> Data { withUnsafeBytes(of: UInt16(v).littleEndian) { Data($0) } }
        let padded = samples.count % 2 == 0 ? samples : samples + Data([0])
        let format = le16(1) + le16(1) + le32(44_100) + le32(88_200) + le16(2) + le16(16)
        return Data("RIFF".utf8) + le32(4 + 8 + format.count + 8 + padded.count) + Data("WAVEfmt ".utf8) + le32(format.count)
            + format + Data("data".utf8) + le32(padded.count) + padded
    }

    /// Case name, input, verdict.
    static func cases() throws -> [(String, Data, Verdict)] {
        let (tag, frames) = try mp3()
        let first = frameSize(frames)
        let aac = try fixture("ticks.aac"), flacFile = try fixture("ticks.flac")
        var falseSync = Data(count: 300)
        falseSync.replaceSubrange(100..<104, with: frames.prefix(4))
        // A tag declaring more bytes than the file holds.
        let pastEnd = Data("ID3".utf8) + Data([4, 0, 0, 0, 0x7f, 0x7f, 0x7f]) + frames.prefix(4 * first)
        return [
            ("a WAV whose samples hold an MP3", riff(Data((0..<11).map { UInt8($0) }) + frames), .format(wav)),
            ("tag, ten zero bytes, MP3", tag + Data(count: 10) + frames, .format(.mp3)),
            ("tag, one space byte, MP3", tag + Data([0x20]) + frames, .format(.mp3)),
            ("tag, 835 zero bytes, MP3", tag + Data(count: 835) + frames, .format(.mp3)),
            ("1 KiB of zeros, MP3", Data(count: 1024) + frames, .format(.mp3)),
            ("1 KiB of pseudo-random bytes, MP3", pseudoRandom(1024, seed: 0x5eed) + frames, .format(.mp3)),
            ("131,072 zero bytes, MP3", Data(count: 131_072) + frames, .format(.mp3)),
            ("131,073 zero bytes, MP3", Data(count: 131_073) + frames, .failed),
            ("a single false header in 300 bytes, MP3", falseSync + frames, .format(.mp3)),
            ("junk, one complete MP3 frame, end", Data(repeating: 0x20, count: 7) + wholeFrames(frames, 1), .format(.mp3)),
            ("junk, three complete MP3 frames, end", Data(repeating: 0x20, count: 7) + wholeFrames(frames, 3), .format(.mp3)),
            ("junk, an MP3 frame cut short", Data(repeating: 0x20, count: 7) + frames.prefix(first - 1), .failed),
            ("junk, an MP3 frame header alone", Data(repeating: 0x20, count: 7) + frames.prefix(4), .failed),
            ("a tag declared past the end", pastEnd, .failed),
            ("1 KiB of zeros, ADTS", Data(count: 1024) + aac, .format(adts)),
            ("a false ADTS header in 1 KiB of zeros, ADTS", falseADTSHeader + Data(count: 1_017) + aac, .format(adts)),
            ("8,191 zero bytes, ADTS", Data(count: 8_191) + aac, .format(adts)),
            ("8,192 zero bytes, ADTS", Data(count: 8_192) + aac, .failed),
            ("five zero bytes, three ADTS frames, end", Data(count: 5) + (try adtsFrames(3)), .failed),
            ("five zero bytes, four ADTS frames, end", Data(count: 5) + (try adtsFrames(4)), .format(adts)),
            ("tag, FLAC", tag + flacFile, .format(flac)),
            ("two tags, FLAC", tag + tag + flacFile, .format(flac)),
            ("tag, three junk bytes, FLAC", tag + Data(count: 3) + flacFile, .failed),
            ("an HTML page", Data(String(repeating: "<p>Not an episode.</p>\n", count: 400).utf8), .failed),
            ("64 KiB of pseudo-random bytes", pseudoRandom(65_536, seed: 0xfeed), .failed),
        ]
    }

    static func identify(_ media: Data, randomAccess: Bool) async -> (Verdict, LargeID3TagRoutingTests.Recording) {
        let input = LargeID3TagRoutingTests.Recording(media, randomAccess: randomAccess)
        do { return (.format(try await PCMRemoteInput.Probe(input: input).identify().format), input) }
        catch { return (.failed, input) }
    }

    @Test(arguments: [false, true])
    func eachInputGetsAndroidsVerdictAndRecognisedFormatsStayAuthoritative(randomAccess: Bool) async throws {
        for (name, media, expected) in try Self.cases() {
            let (verdict, input) = await Self.identify(media, randomAccess: randomAccess)
            #expect(verdict == expected, "\(name): \(verdict)")
            // A stream is read once, in order, as far as the verdict needs and never past the input.
            if !randomAccess { #expect(input.isSequential, "\(name): \(input.firstDiscontinuity)") }
            #expect(input.reads.allSatisfy { $0.requested <= 65_536 }, "\(name)")
        }
    }

    /// A stream that cannot be read again keeps what identification reads past its 1 MiB prefix (`ProbedBytes`), up to
    /// its limit; the search reads only what its verdict needs, so a tag ending within the limit still identifies, and
    /// one ending at the limit fails as an over-long tag, never as a different format. A source that can be read again
    /// may stop keeping and identify regardless.
    @Test(arguments: [false, true])
    func theSearchStaysWithinWhatAStreamCanKeep(rereadable: Bool) async throws {
        let (_, frames) = try Self.mp3()
        let mebibyte = 1 << 20, limit: Int64 = 64 * 1024
        func taggedMedia(endingPastThePrefix extra: Int) -> Data {
            LargeID3TagRoutingTests.tag(length: mebibyte + extra) + Data(count: 10) + frames
        }
        let directory = URL.temporaryDirectory.appendingPathComponent("elementary-retention-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for (extra, expected) in [(8 * 1024, Verdict.format(.mp3)), (Int(limit) - 512, rereadable ? Verdict.format(.mp3) : .failed)] {
            let input = Stream(taggedMedia(endingPastThePrefix: extra), rereadable: rereadable)
            var verdict = Verdict.failed, failure: (any Error)?
            do {
                verdict = .format(try await PCMRemoteInput.Probe(input: input,
                    retention: .init(directory: directory, limit: limit)).identify().format)
            } catch { failure = error }
            #expect(verdict == expected, "tag ending \(extra) bytes past the prefix: \(verdict) \(String(describing: failure))")
            if expected == .failed { #expect(failure as? PCMRemoteInput.Failure == .metadataTooLargeToBuffer) }
            #expect(input.sequential, "tag ending \(extra) bytes past the prefix")
        }
    }

    /// A sequential source, of known length (it can be read again) or not.
    final class Stream: MediaByteInput, @unchecked Sendable {
        let media: Data, rereadable: Bool
        private let next = Mutex<(position: Int64, sequential: Bool)>((0, true))
        init(_ media: Data, rereadable: Bool) { self.media = media; self.rereadable = rereadable }
        var length: Int64? { rereadable ? Int64(media.count) : nil }
        var supportsRandomAccess: Bool { false }
        var sequential: Bool { next.withLock { $0.sequential } }
        func prepareForSeek() {}
        func checkFailure() throws {}
        func cancel() {}
        func read(at offset: Int64, maximumCount: Int) throws -> Data {
            next.withLock { if offset != $0.position { $0.sequential = false } }
            let start = Int(min(offset, Int64(media.count))), end = min(media.count, start + maximumCount)
            next.withLock { $0.position = Int64(end) }
            return media.subdata(in: start..<end)
        }
    }
}
private final class ElementaryFixtures: NSObject {}
