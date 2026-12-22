import Foundation
import Synchronization
import Testing
@testable import NotTennaPodCore

/// A streamed WebM or Ogg episode starts as Android's Media3 1.10.0 starts it, through the app's selection
/// (`PCMPlaybackFactory.processedIfSupported`, as `ApplicationPlaybackEngine` calls it):
///
/// - **Reads.** `MatroskaExtractor` seeks to the Cues the SeekHead declares (an extractor seek is a new request at that
///   position) and back to the first Cluster; `StreamReader` reads the header packets and the first audio packet, then
///   `DefaultOggSeeker` reads the last page from `MAX_PAGE_SIZE` (65,307) bytes before the end for the duration and
///   returns after that packet. A seek in a prepared Ogg episode is `DefaultOggSeeker`'s page search. On a server
///   without range support each of those requests gets the whole file again and `DefaultHttpDataSource` reads up to
///   the position (`skipFully`). `media3Requests` is a model of what Media3's extractor consumes from each request,
///   from its source, not a measurement of Android: Matroska to the end of the block that reaches the first second,
///   Ogg's packets and the page headers its search peeks, and for Ogg's first second a conservative bound, the end of
///   the page that reaches it. Before its first audio the app reads no more than the model plus, for each request it
///   makes, one read-ahead window of its own (the HTTP input's 64 KiB, FFmpeg's 32 KiB I/O buffer and a 16 KiB network
///   piece in flight), kept apart from the model; that allowance bounds what each request carries, not how many the
///   app makes. So it never reads the whole file a server with ranges did not need to send.
/// - **Errors.** A load that keeps failing during cue discovery is retried after 0, 1 and 2 s
///   (`DefaultLoadErrorHandlingPolicy`) and its fourth failure ends preparation with that error
///   (`Loader.maybeThrowError`: `errorCount > 3`, thrown by `maybeThrowPrepareError` while the period prepares); one
///   that fails once plays.
@MainActor @Suite(.serialized, .shortStreamingWaits) struct StreamedBufferedStartupTests {
    enum Server: String, CaseIterable, Sendable { case ranges, noRanges }
    /// What one request may read beyond what the demuxer asked for (see above).
    static let readAheadAllowance = 65_536 + 32_768 + 16_384

    nonisolated static func media(_ name: String) throws -> Data {
        switch name {
        case "long-opus.webm":
            return try Data(contentsOf: #require(Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "Fixtures/PacketProducer")))
        case "long-opus.ogg":
            return try OggRepetition.repeated(Data(contentsOf: #require(Bundle.module.url(forResource: "tone-opus.ogg",
                withExtension: nil, subdirectory: "Fixtures/StreamingFormats"))), times: 75)
        default:
            return try OggRepetition.repeated(Data(contentsOf: #require(Bundle.module.url(forResource: "tone-vorbis.ogg",
                withExtension: nil, subdirectory: "Fixtures/StreamingFormats"))), times: 190)
        }
    }

    /// What Media3's extractor consumes from each request before its first audio from `startUs`, as byte ranges: its
    /// demuxing requests, then audio until a sample one second after the start is queued
    /// (`DefaultLoadControl.DEFAULT_BUFFER_FOR_PLAYBACK_MS`; the buffered position is the largest queued sample time).
    /// `seekSession` is a seek in an episode already prepared, whose seek map Media3 keeps.
    nonisolated static func media3Requests(_ name: String, _ bytes: Data, startUs: Int64, seekSession: Bool) throws -> [Range<Int64>] {
        let size = Int64(bytes.count)
        if name.hasSuffix(".webm") {
            let timeline = try MatroskaTimeline.read(bytes: { offset, count in
                Data(bytes[Int(offset)..<min(bytes.count, Int(offset) + count)])
            })
            let cues = try #require(timeline.primaryTrack.flatMap { timeline.cues[$0] }), cueOffset = try #require(timeline.declaredCueOffset)
            let start = try #require(cues.last { $0.timeMicroseconds <= startUs })
            let end = try matroskaBlockEnd(bytes, from: start.clusterOffset, cues: cues, reaching: startUs + 1_000_000)
            // The seek map's cue point, or: up to the first Cluster, the Cues, back to the first Cluster.
            return seekSession ? [start.clusterOffset..<end] : [0..<cues[0].clusterOffset, cueOffset..<size, start.clusterOffset..<end]
        }
        let pages = try OggRepetition.pages(bytes)
        let firstAudio = try #require(pages.firstIndex { $0.granule > 0 }), total = try #require(pages.last?.granule)
        // Granules are 48 kHz samples for both fixtures (Vorbis at 48 kHz; Opus always). The first second, conservatively:
        // to the end of the page whose granule (where its last packet ends) reaches it.
        let target = startUs * 48 / 1000, oneSecond = pages[firstAudio...].first { $0.granule >= target + 48_000 } ?? pages[pages.count - 1]
        let oneSecondEnd = Int64(oneSecond.offset + oneSecond.size)
        guard seekSession else {
            // The header packets and the first audio packet, the last page from MAX_PAGE_SIZE before the end, then back to
            // after that packet (`DefaultOggSeeker`'s `positionBeforeSeekToEnd`): Media3 keeps the packet it read.
            let firstPacketEnd = Int64(try #require(pages[firstAudio].firstPacketEnd))
            return [0..<firstPacketEnd, max(0, size - 65_307)..<size, firstPacketEnd..<oneSecondEnd]
        }
        return media3OggSeek(pages, firstAudio: firstAudio, total: total, size: size, target: target, oneSecond: oneSecondEnd)
    }

    /// `DefaultOggSeeker`'s requests for a seek to `target` granules: the seek map's estimate (`getSeekPoints`), then the
    /// bisection (`getNextSeekPosition`), each position a new request that peeks up to the next page's header (the capture
    /// pattern, then `OggPageHeader.populate`), until a page is within `MATCH_RANGE` of the target or the range is under
    /// `MATCH_BYTE_RANGE`; the last request then reads forward to the target's page (`skipToPageOfTargetGranule`) and the
    /// first second.
    nonisolated static func media3OggSeek(_ pages: [OggRepetition.Page], firstAudio: Int, total: Int64, size: Int64,
                                          target requested: Int64, oneSecond: Int64) -> [Range<Int64>] {
        let payloadStart = Int64(pages[firstAudio].offset), target = min(max(requested, 0), total - 1)
        func constrained(_ value: Int64, _ low: Int64, _ high: Int64) -> Int64 { max(low, min(high, value)) }
        var start = payloadStart, end = size, startGranule: Int64 = 0, endGranule = total
        var position = constrained(payloadStart + target * (size - payloadStart) / total - 30_000, payloadStart, size - 1)
        var requests: [Range<Int64>] = []
        while start != end {
            guard let page = pages.first(where: { Int64($0.offset) >= position && Int64($0.offset) < end }) else { break }
            let pageEnd = Int64(page.offset + page.size), distance = target - page.granule
            if 0 <= distance && distance < 72_000 { break }
            requests.append(position..<Int64(page.headerEnd))
            if distance < 0 { end = position; endGranule = page.granule } else { start = pageEnd; startGranule = page.granule }
            if end - start < 100_000 { end = start; position = start; break }
            let offset = Int64(page.size) * (distance <= 0 ? 2 : 1)
            position = constrained(Int64(page.offset) - offset + distance * (end - start) / (endGranule - startGranule), start, end - 1)
        }
        requests.append(position..<max(position + 1, oneSecond))
        return requests
    }

    /// The end of the first Matroska block at or after `timeUs`, walking the Clusters from `clusterOffset`. Times are the
    /// Cluster's Timecode plus the block's relative timecode, in the units the cues give (microseconds per unit from a cue
    /// whose Cluster's Timecode is not zero).
    nonisolated static func matroskaBlockEnd(_ data: Data, from clusterOffset: Int64, cues: [MatroskaTimeline.Cue],
                                             reaching timeUs: Int64) throws -> Int64 {
        let bytes = [UInt8](data)
        func vint(_ at: Int, marker: Bool) throws -> (value: UInt64, length: Int) {
            guard at < bytes.count else { throw CocoaError(.fileReadCorruptFile) }
            let length = bytes[at].leadingZeroBitCount + 1
            guard length <= 8, at + length <= bytes.count else { throw CocoaError(.fileReadCorruptFile) }
            var value = UInt64(marker ? bytes[at] : bytes[at] & UInt8(0xFF >> length))
            for byte in bytes[(at + 1)..<(at + length)] { value = value << 8 | UInt64(byte) }
            return (value, length)
        }
        func element(_ at: Int) throws -> (id: UInt64, content: Int, end: Int) {
            let id = try vint(at, marker: true), size = try vint(at + id.length, marker: false)
            let content = at + id.length + size.length
            return (id.value, content, content + Int(size.value))
        }
        func timecode(ofCluster at: Int) throws -> Int64? {
            let cluster = try element(at)
            var child = cluster.content
            while child < cluster.end {
                let item = try element(child)
                if item.id == 0xE7 { return Int64(bytes[item.content..<item.end].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }) }
                child = item.end
            }
            return nil
        }
        // Microseconds per timecode unit.
        var scale: Int64?
        for cue in cues {
            if let units = try timecode(ofCluster: Int(cue.clusterOffset)), units > 0 { scale = cue.timeMicroseconds / units; break }
        }
        let unit = try #require(scale)
        var at = Int(clusterOffset)
        while at < bytes.count {
            let top = try element(at)
            if top.id == 0x1F43B675 {
                let base = try #require(try timecode(ofCluster: at))
                var child = top.content
                while child < top.end {
                    let item = try element(child)
                    // A SimpleBlock, or the Block inside a BlockGroup: track number, then a signed 16-bit relative timecode.
                    var block = item.id == 0xA3 ? item.content : nil
                    if item.id == 0xA0 {
                        var inner = item.content
                        while inner < item.end {
                            let part = try element(inner)
                            if part.id == 0xA1 { block = part.content; break }
                            inner = part.end
                        }
                    }
                    if let block {
                        let track = try vint(block, marker: false)
                        let relative = Int64(Int16(bitPattern: UInt16(bytes[block + track.length]) << 8 | UInt16(bytes[block + track.length + 1])))
                        if (base + relative) * unit >= timeUs { return Int64(item.end) }
                    }
                    child = item.end
                }
            }
            at = top.end
        }
        return Int64(bytes.count)
    }

    nonisolated static func respond(_ bytes: Data, _ request: LoopbackHTTPServer.Request, _ server: Server, type: String) -> LoopbackHTTPServer.Response {
        // 16 KiB every 50 ms with ranges (320 KiB/s, a mobile network); a server without ranges sends ten times faster
        // only to keep the test short, since every request reads the file from its start there.
        let interval = server == .ranges ? 50 : 5
        if server == .ranges, let range = request.headers["range"], let offset = Int(range.dropFirst(6).prefix { $0 != "-" }) {
            guard offset < bytes.count else { return .init(status: 416, headers: ["Content-Range": "bytes */\(bytes.count)"], body: Data()) }
            return .init(status: 206, headers: ["Content-Type": type, "Accept-Ranges": "bytes",
                "Content-Range": "bytes \(offset)-\(bytes.count - 1)/\(bytes.count)"], body: Data(bytes.suffix(from: offset)),
                pace: 16_384, paceIntervalMilliseconds: interval)
        }
        return .init(headers: ["Content-Type": type, "Accept-Ranges": server == .ranges ? "bytes" : "none"], body: bytes,
            pace: 16_384, paceIntervalMilliseconds: interval)
    }

    @Test(.timeLimit(.minutes(2)), arguments: [("long-opus.webm", Server.ranges), ("long-vorbis.ogg", Server.noRanges)])
    func startupReadsNoMoreThanMedia3(name: String, server mode: Server) async throws {
        let bytes = try Self.media(name), type = name.hasSuffix(".webm") ? "audio/webm" : "audio/ogg"
        let server = try await LoopbackHTTPServer.start { Self.respond(bytes, $0, mode, type: type) }
        defer { server.stop() }
        let root = URL.temporaryDirectory.appendingPathComponent("buffered-startup-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let factories = PCMPlaybackFactory(cacheDirectory: root, makeTransport: { SampleBufferPCMOutputTests.Transport() })
        var factory: PCMRecoveryFactory?, durationMs: Int64 = 0
        for seekSession in [false, true] {
            // The first session counts the app's selection too; the second is a seek to the middle of the prepared episode.
            let sent = server.pacedBodyBytesSent, requests = server.requests.count
            let startUs = seekSession ? durationMs * 500 : 0
            let regions = try Self.media3Requests(name, bytes, startUs: startUs, seekSession: seekSession)
            // With ranges each of Media3's requests reads its range; without, each reads the file from its start.
            let media3 = mode == .ranges ? regions.reduce(0) { $0 + Int($1.count) } : regions.reduce(0) { $0 + Int($1.upperBound) }
            func bound() -> Int { media3 + (server.requests.count - requests) * Self.readAheadAllowance }
            if factory == nil { factory = try await factories.selected(server.url) }
            let selected = try #require(factory)
            let session = try await selected.make(positionMilliseconds: startUs / 1000, parameters: .init(speed: 1, skipSilence: false))
            defer { session.close() }
            try await session.prepare()
            try session.play()
            // Wait for the first audio, or stop as soon as the app has read more than the bound allows.
            _ = await playbackEventually(seconds: 60) {
                session.writtenFrames > 0 || session.failure != nil
                    || server.pacedBodyBytesSent - sent > bound() + Self.readAheadAllowance
            }
            let read = server.pacedBodyBytesSent - sent, made = server.requests.suffix(server.requests.count - requests)
            #expect(read <= bound(), "\(name) \(mode) from \(startUs) µs: \(read) bytes before the first audio over \(made.count) requests \(made.map { $0.headers["range"] ?? "whole" }); Media3's model \(media3) bytes of \(regions)")
            let label = "\(name) \(mode) from \(startUs) µs"
            try #require(session.failure == nil && session.writtenFrames > 0, "\(label): no audio after \(read) bytes")
            if !seekSession { durationMs = session.sourceDurationMilliseconds ?? 0; try #require(durationMs > 10_000) }
        }
    }

    enum HostFailure: String, CaseIterable, Sendable { case serverError, droppedConnection, stoppedServer }

    /// A WebM host that fails during cue discovery: its first response stops after 1 MiB, long before the Cues, and
    /// then every request fails (`once`: only the first one does). Returns the server and the failed requests' ranges.
    nonisolated static func failingHost(_ bytes: Data, _ failure: HostFailure, once: Bool) async throws
        -> (server: LoopbackHTTPServer, failed: @Sendable () -> [String]) {
        let failed = Mutex<[String]>([]), first = Mutex(true)
        let server = try await LoopbackHTTPServer.start { request in
            let range = request.headers["range"] ?? "whole"
            if first.withLock({ let value = $0; $0 = false; return value }) {
                return .init(headers: ["Content-Type": "audio/webm", "Content-Length": String(bytes.count), "Accept-Ranges": "bytes"],
                    body: Data(bytes.prefix(1 << 20)), keepConnectionOpen: true, includeAutomaticContentLength: false)
            }
            let offset = range == "whole" ? 0 : Int(range.dropFirst(6).prefix { $0 != "-" }) ?? 0
            let fails = failed.withLock { list in
                guard !once || list.isEmpty else { return false }
                list.append(range); return true
            }
            let partial = "bytes \(offset)-\(bytes.count - 1)/\(bytes.count)"
            guard fails else {
                return range == "whole" ? .init(headers: ["Content-Type": "audio/webm"], body: bytes)
                    : .init(status: 206, headers: ["Content-Type": "audio/webm", "Content-Range": partial], body: Data(bytes.suffix(from: offset)))
            }
            if failure == .droppedConnection {
                // The response starts, then the connection drops after 100 bytes.
                return .init(status: 206, headers: ["Content-Type": "audio/webm", "Content-Range": partial,
                    "Content-Length": String(bytes.count - offset)], body: Data(bytes.suffix(from: offset).prefix(100)))
            }
            return .init(status: 503, body: Data())
        }
        return (server, { failed.withLock { $0 } })
    }

    @Test(.timeLimit(.minutes(1))) func aHostThatKeepsFailingDuringCueDiscoveryEndsInTheLoadError() async {
        await sideBySide(HostFailure.allCases) { try await aHostThatKeepsFailingDuringCueDiscoveryEndsInTheLoadError(failure: $0) }
    }
    private func aHostThatKeepsFailingDuringCueDiscoveryEndsInTheLoadError(failure: HostFailure) async throws {
        let bytes = try Self.media("long-opus.webm")
        let (server, failed) = try await Self.failingHost(bytes, failure, once: false)
        defer { server.stop() }
        let root = URL.temporaryDirectory.appendingPathComponent("buffered-cue-failure-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let factories = PCMPlaybackFactory(cacheDirectory: root, makeTransport: { SampleBufferPCMOutputTests.Transport() })
        let factory = try await factories.selected(server.url)
        let began = ContinuousClock.now
        if failure == .stoppedServer { server.stop() }
        let outcome = Mutex<Result<Void, any Error>?>(nil)
        let preparing = Task { @MainActor in
            do {
                let session = try await factory.make(positionMilliseconds: 0, parameters: .init(speed: 1, skipSilence: false))
                defer { session.close() }
                try await session.prepare()
                outcome.withLock { $0 = .success(()) }
            } catch { outcome.withLock { $0 = .failure(error) } }
        }
        defer { preparing.cancel() }
        // Media3 reports the fourth failure after retry delays of 0, 1 and 2 s, here a tenth of them.
        let ended = await playbackEventually { outcome.withLock { $0 } != nil }
        let elapsed = began.duration(to: .now)
        try #require(ended, "\(failure): still preparing after \(elapsed); failed requests \(failed())")
        guard case .failure(let error) = try #require(outcome.withLock { $0 }) else {
            Issue.record("\(failure): prepared from a failing host"); return
        }
        #expect(!(error is CancellationError), "\(failure): \(error)")
        #expect(elapsed >= .milliseconds(300), "\(failure): failed after \(elapsed), before Media3's retries")
        #expect(PlaybackFailureExplanation(details: error.localizedDescription) == .generic)
        if failure != .stoppedServer {
            // The Cues' request fails four times: the first three are retried, the fourth is reported.
            let cues = try #require(try MatroskaTimeline.read(bytes: { Data(bytes[Int($0)..<min(bytes.count, Int($0) + $1)]) }).declaredCueOffset)
            #expect(failed() == Array(repeating: "bytes=\(cues)-", count: 4) || failed().count == 4 && failed().allSatisfy {
                Int($0.dropFirst(6).prefix { $0 != "-" }).map { $0 >= cues } == true }, "\(failure): failed requests \(failed())")
        }
    }

    /// One failure during cue discovery is retried, as Media3 retries the load at once, and the episode plays with its
    /// duration and seek map from the Cues.
    @Test(.timeLimit(.minutes(1)), arguments: [HostFailure.serverError, .droppedConnection])
    func aHostThatFailsOnceDuringCueDiscoveryPlays(failure: HostFailure) async throws {
        let bytes = try Self.media("long-opus.webm")
        let (server, failed) = try await Self.failingHost(bytes, failure, once: true)
        defer { server.stop() }
        let root = URL.temporaryDirectory.appendingPathComponent("buffered-cue-retry-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        var transports: [SampleBufferPCMOutputTests.Transport] = []
        let factories = PCMPlaybackFactory(cacheDirectory: root, makeTransport: {
            let transport = SampleBufferPCMOutputTests.Transport(); transports.append(transport); return transport
        })
        let factory = try await factories.selected(server.url)
        let session = try await factory.make(positionMilliseconds: 0, parameters: .init(speed: 1, skipSilence: false))
        defer { session.close() }
        try await session.prepare()
        try session.play()
        #expect(await playbackEventually { session.writtenFrames > 0 || session.failure != nil })
        #expect(session.failure == nil && session.writtenFrames > 0 && session.sourceSeekable == true)
        #expect(session.sourceDurationMilliseconds.map { $0 > 600_000 } == true)
        // The request that failed is the Cues' own, and its retry continues from where it stopped.
        let cues = try #require(try MatroskaTimeline.read(bytes: { Data(bytes[Int($0)..<min(bytes.count, Int($0) + $1)]) }).declaredCueOffset)
        #expect(failed() == ["bytes=\(cues)-"], "\(failure): failed \(failed())")
        let retried = server.requests.compactMap { $0.headers["range"].flatMap { Int64($0.dropFirst(6).prefix { $0 != "-" }) } }
            .filter { (cues...(cues + 100)).contains($0) }
        #expect(retried.count == 2, "\(failure): requests for the Cues \(retried)")
    }
}
