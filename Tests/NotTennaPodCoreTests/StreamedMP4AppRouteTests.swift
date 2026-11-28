import CoreMedia
import CryptoKit
import Foundation
import Testing
@testable import NotTennaPodCore

/// A streamed M4A whose edit list leaves a gap plays the sections Media3 1.10.0 admits
/// (`Fixtures/AACEdits/android-report.json`, the renderer's admitted buffers), through whatever source the app's
/// selection (`PCMPlaybackFactory.processedIfSupported`, as `ApplicationPlaybackEngine` calls it) picks, heard through
/// a session whose presentation the test advances. `AACEditSequenceTests` checks the same reference one level down,
/// on the native source; this checks that the app plays a streamed file through a source that meets it, as it plays
/// the downloaded copy. The four network routes rotate over the cases as in `AACEditSequenceTests`.
@MainActor @Suite(.serialized) struct StreamedMP4AppRouteTests {
    private struct Report: Decodable {
        let complete: Bool
        let cases: [Case]
        struct Case: Decodable {
            let file: String, startMs: Int64, durationMs: Int64, ended: Bool, timedOut: Bool
            let buffers: [Buffer]
        }
        struct Buffer: Decodable { let mediaPtsUs: Int64, bytes: Int, decodeOnly: Bool }
    }
    private struct Manifest: Decodable {
        let files: [File]
        struct File: Decodable { let name: String, sha256: String }
    }
    private func fixture(_ name: String) throws -> URL {
        try #require(Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "Fixtures/AACEdits"))
    }
    /// Section starts: the first admitted time, then every jump of more than 200 ms in media time.
    private static func jumps(_ times: [Int64]) -> [Int64] {
        var result = times.first.map { [$0] } ?? []
        for (previous, next) in zip(times, times.dropFirst()) where abs(next - previous) > 200_000 { result.append(next) }
        return result
    }

    @Test(arguments: 0..<24)
    func streamedEditListPlaysTheSectionsMedia3AdmitsThroughTheAppRoute(index: Int) async throws {
        let configuration = (index / 8 + (index % 8) / 2 + index % 2) % 4
        let proxyEnabled = configuration & 1 != 0, known = configuration & 2 == 0
        let report = try JSONDecoder().decode(Report.self, from: Data(contentsOf: fixture("android-report.json")))
        try #require(report.complete && report.cases.count == 24)
        let original = report.cases[index]
        try #require(original.ended && !original.timedOut)
        let manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: fixture("manifest.json")))
        let entry = try #require(manifest.files.first { $0.name == original.file })
        let bytes = try Data(contentsOf: fixture(original.file))
        try #require(SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined() == entry.sha256)
        let server = try await LoopbackHTTPServer.start { request in
            if let range = request.headers["range"], let offset = Int(range.dropFirst(6).dropLast()) {
                guard offset < bytes.count else { return .init(status: 416, headers: ["Content-Range": "bytes */\(bytes.count)"]) }
                return .init(status: 206, headers: ["Content-Type": "audio/mp4", "Content-Range": "bytes \(offset)-\(bytes.count - 1)/\(bytes.count)"],
                    body: Data(bytes.dropFirst(offset)))
            }
            return .init(headers: ["Content-Type": "audio/mp4"], body: bytes, includeAutomaticContentLength: known)
        }
        defer { server.stop() }
        let directory = URL.temporaryDirectory.appendingPathComponent("streamed-mp4-route-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        var transports: [SampleBufferPCMOutputTests.Transport] = []
        let factories = PCMPlaybackFactory(cacheDirectory: directory, makeTransport: {
            let transport = SampleBufferPCMOutputTests.Transport(); transports.append(transport); return transport
        })
        let proxy = proxyEnabled ? PodcastProxy(kind: .http, host: "127.0.0.1", port: server.url.port!) : PodcastProxy()
        let url = proxyEnabled ? URL(string: "http://edit-route.invalid/opaque.media")! : server.url
        let factory = try #require(try await factories.processedIfSupported(url: url, proxy: proxy, credentials: nil,
            userAgent: HTTPUserAgent.unversioned))
        let session = try await factory.make(positionMilliseconds: original.startMs, parameters: .init(speed: 1, skipSilence: false))
        defer { session.close() }
        try await session.prepare()
        try session.play()
        let transport = try #require(transports.last)
        // Present the written audio 20 ms at a time, reading the media position shown at each step.
        var shown: [Int64] = [], presented: Int64 = 0
        let deadline = ContinuousClock.now.advanced(by: .seconds(20))
        while session.state != .ended, session.failure == nil, ContinuousClock.now < deadline {
            // A renderer's clock runs only while it plays (the output pauses it to rebuffer).
            if transport.playing, presented < session.writtenFrames {
                presented = min(session.writtenFrames, presented + 960)
                transport.advance(presented)
                if let position = try session.mediaMicroseconds { shown.append(position) }
            }
            await Task.yield()
        }
        let label = "\(original.file) @\(original.startMs), route \(configuration)"
        try #require(session.failure == nil, "\(label): \(String(describing: session.failure))")
        try #require(session.state == .ended, "\(label): never ended, \(presented) of \(session.writtenFrames) frames presented")
        let admitted = original.buffers.filter { !$0.decodeOnly }
        let expectedFrames = admitted.reduce(0) { $0 + $1.bytes } / 4
        #expect(abs(Int(session.writtenFrames) - expectedFrames) <= 2400, "\(label): \(session.writtenFrames) frames, Media3 \(expectedFrames)")
        // A section the listener hears starts where Media3's does: the shown position jumps there.
        let actual = Self.jumps(shown.map { $0 }), expected = Self.jumps(admitted.map(\.mediaPtsUs))
        let sameSections = actual.count == expected.count && zip(actual, expected).allSatisfy { abs($0 - $1) <= 250_000 }
        #expect(sameSections, "\(label): sections \(actual), Media3 \(expected)")
    }
}
