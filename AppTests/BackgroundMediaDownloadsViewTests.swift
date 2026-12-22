import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import NotTennaPodCore

/// The background download session inside the app process (a background URLSession needs an
/// app), against a loopback server. Checks what a person would notice: the saved episode is the exact
/// file, an interrupted download continues from its bytes, and a cut or failed response is never saved
/// as a finished download. Requests match the foreground engine's.
/// The system schedules background-session tasks: on a newly created Simulator its own asset downloads
/// held our first task for up to about 3.5 minutes (nsurlsessiond log), so waits are generous.
@Suite(.serialized)
struct BackgroundMediaDownloadsViewTests {
    static let media = Data((0..<2_500_000).map { UInt8(truncatingIfNeeded: $0 &* 131 &+ ($0 >> 9)) })
    static let tag = "\"background-v1\""

    /// Serves `media` with strong ETag and byte ranges, the way podcast hosts do.
    static func respond(_ request: LoopbackHTTPServer.Request, body: Data = media) -> LoopbackHTTPServer.Response {
        var response = LoopbackHTTPServer.Response(status: 200, headers: ["Content-Type": "audio/mpeg", "ETag": tag,
                                                                          "Accept-Ranges": "bytes"], body: body)
        if let range = request.headers["range"], range.hasPrefix("bytes="),
           request.headers["if-range"].map({ $0 == tag }) ?? true,
           let start = Int(range.dropFirst(6).split(separator: "-").first ?? "") {
            guard start < body.count else {
                return .init(status: 416, headers: ["Content-Range": "bytes */\(body.count)"], body: Data())
            }
            response.status = 206
            response.headers["Content-Range"] = "bytes \(start)-\(body.count - 1)/\(body.count)"
            response.body = body.suffix(from: start)
        }
        return response
    }

    private func environment(idleTimeout: TimeInterval = MediaDownloadRequest.idleTimeout,
                             _ body: (BackgroundMediaDownloads, URL) async throws -> Void) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("BackgroundDownloads-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let downloads = BackgroundMediaDownloads(identifier: "org.nottennapod.app.tests.\(UUID().uuidString)", idleTimeout: idleTimeout)
        defer { downloads.invalidate(); try? FileManager.default.removeItem(at: directory) }
        try await body(downloads, directory)
    }

    private func sha(_ file: URL) throws -> SHA256.Digest { SHA256.hash(data: try Data(contentsOf: file)) }

    @Test func downloadsExactFileWithSourceHeadersAndIdentity() async throws {
        let server = try await LoopbackHTTPServer.start { Self.respond($0) }
        defer { server.stop() }
        try await environment { downloads, directory in
            let destination = directory.appendingPathComponent("episode.media")
            try Data().write(to: destination)
            let accepted = Mutex<[MediaDownloadRepresentation?]>([])
            let progress = Mutex<[MediaDownloadProgress]>([])
            let result = try await downloads.download(.init(
                source: "http://127.0.0.1:\(server.url.port!)/episode.mp3", destination: destination, networkConstraint: .connected,
                acceptRepresentation: { identity in accepted.withLock { $0.append(identity) } }),
                userAgent: "AntennaPod/9.9.9", progress: { value in progress.withLock { $0.append(value) } })
            #expect(try sha(destination) == SHA256.hash(data: Self.media) && result.size == Int64(Self.media.count))
            #expect(result.representation?.entityTag == Self.tag && result.representation?.total == Int64(Self.media.count))
            #expect(accepted.withLock { $0.count } == 1)
            #expect(progress.withLock { $0.last } == .init(received: Int64(Self.media.count), expected: Int64(Self.media.count)))
            let headers = try #require(server.requests.last?.headers)
            #expect(headers["user-agent"] == "AntennaPod/9.9.9")
            #expect(headers["accept-encoding"] == "identity" && headers["cache-control"] == "no-cache")
            #expect(headers["upgrade-insecure-requests"] == "1")
            #expect(headers["range"] == nil && headers["authorization"] == nil)
        }
    }

    @Test func redirectedPartialResumesAtItsVerifiedResourceAndRecoversFromExpiredLinks() async throws {
        let server = try await LoopbackHTTPServer.start { request in
            if request.path == "/episode" { return .init(status: 302, headers: ["Location": "/cdn"], body: Data()) }
            if request.path == "/expired" { return .init(status: 403, body: Data()) }
            return Self.respond(request)
        }
        defer { server.stop() }
        try await environment { downloads, directory in
            let source = URL(string: "http://127.0.0.1:\(server.url.port!)/episode")!
            for path in ["/cdn", "/expired"] {
                let destination = directory.appendingPathComponent("episode.media")
                try Self.media.prefix(1_000_000).write(to: destination)
                let resource = try #require(URL(string: path, relativeTo: source)?.absoluteURL)
                let identity = MediaDownloadRepresentation(resource: resource, entityTag: Self.tag, total: Int64(Self.media.count))
                let before = server.requests.count
                _ = try await downloads.download(.init(source: source.absoluteString, destination: destination,
                                                       representation: identity), userAgent: "AntennaPod/9.9.9")
                #expect(try sha(destination) == SHA256.hash(data: Self.media))
                let requests = server.requests.dropFirst(before)
                #expect(requests.first?.path == path)
                #expect(requests.first?.headers["range"] == "bytes=1000000-" && requests.first?.headers["if-range"] == Self.tag)
                if path == "/expired" { #expect(requests.last?.path == "/cdn" && requests.last?.headers["range"] == nil) }
            }
        }
    }

    @Test func anUnansweredRequestTimesOutAndRetriesInTheForeground() async throws {
        let failureTime = Mutex<Duration?>(nil)
        // Even if iOS reconnects, the server stays silent until the worker reports the failure.
        let server = try await LoopbackHTTPServer.start { request in
            failureTime.withLock { $0 != nil } ? Self.respond(request) : nil
        }
        defer { server.stop() }
        try await environment(idleTimeout: 2) { downloads, directory in
            let store = try FeedLibraryStore(url: directory.appendingPathComponent("library.sqlite"))
            let episode = ParsedEpisode(identifier: "1", title: "Episode", media: .init(url: server.url.absoluteString, size: 0))
            _ = try await store.insert(.init(feed: .init(format: .rss, title: "Downloads", episodes: [episode]),
                source: server.url.absoluteString, responseURL: server.url, validator: nil, permanentRedirectURL: nil))
            let job = try #require(try await store.requestDownload(episodeID: 1, directory: directory))
            let monitor = DownloadNetworkMonitor(startMonitoring: false)
            monitor.update(.init(connected: true, metered: false, cellular: false))
            let router = MediaDownloadRouter(foreground: MediaDownloadTransfer(), background: downloads,
                                             userAgent: "AntennaPod/9.9.9", proxyConfigured: { false })
            // Advance only the retry delay. The idle timeout (30 s in the app, 2 s here) runs in real time.
            let clock = Mutex(Date())
            let worker = MediaDownloadWorker(store: store, transfer: router, clock: { clock.withLock { $0 } },
                wait: { delay in clock.withLock { $0.addTimeInterval(delay) } }, network: monitor,
                duration: { _ in nil }, artwork: { _ in false })
            let start = ContinuousClock.now
            let transfer = Task {
                try await worker.run(id: job.id, attemptFailed: { failed, failure in
                    #expect(failure == .connection && failed.retryAt != nil)
                    #expect(!server.requests.isEmpty)
                    failureTime.withLock { $0 = start.duration(to: .now) }
                })
            }
            let deadline = Task {
                try await Task.sleep(for: .seconds(48))
                transfer.cancel()
            }
            defer { deadline.cancel() }
            let outcome = try await transfer.value
            let saved = try await store.downloadJob(id: job.id)
            try await store.close()
            let elapsed = try #require(failureTime.withLock { $0 })
            #expect(elapsed >= .seconds(2))
            #expect(outcome == .completed && saved?.attempts == 2)
            #expect(try sha(job.destination) == SHA256.hash(data: Self.media))
        }
    }

    @Test func silentBackgroundTransferTimesOutAndRetriesFromItsPartialFile() async throws {
        let first = Mutex(true)
        let server = try await LoopbackHTTPServer.start { request in
            if first.withLock({ value in defer { value = false }; return value }) {
                return .init(headers: ["ETag": Self.tag, "Accept-Ranges": "bytes", "Content-Length": String(Self.media.count)],
                             body: Self.media.prefix(1_200_000), keepConnectionOpen: true, includeAutomaticContentLength: false)
            }
            return Self.respond(request)
        }
        defer { server.stop() }
        try await environment(idleTimeout: 2) { downloads, directory in
            let destination = directory.appendingPathComponent("episode.media")
            try Data().write(to: destination)
            let input = MediaDownloadRequest(source: server.url.absoluteString, destination: destination)
            let start = ContinuousClock.now
            let transfer = Task { try await downloads.download(input, userAgent: "AntennaPod/9.9.9") }
            let deadline = Task {
                try await Task.sleep(for: .seconds(48))
                transfer.cancel()
            }
            defer { deadline.cancel() }
            do {
                _ = try await transfer.value
                Issue.record("A silent attempt should report the connection failure before retrying")
            } catch {
                try #require(MediaDownloadFailure(error) == .connection)
                #expect(start.duration(to: .now) >= .seconds(2))
            }
            _ = try await downloads.download(input, userAgent: "AntennaPod/9.9.9")
            #expect(server.requests.last?.headers["range"] != nil)
            #expect(try sha(destination) == SHA256.hash(data: Self.media))
        }
    }

    @Test func aSlowTransferKeepsGoingPastTheIdleLimit() async throws {
        let server = try await LoopbackHTTPServer.start { _ in
            .init(headers: ["Content-Length": String(Self.media.count)], body: Self.media.prefix(1_200_000),
                  keepConnectionOpen: true, includeAutomaticContentLength: false)
        }
        defer { server.stop() }
        try await environment(idleTimeout: 2) { downloads, directory in
            let destination = directory.appendingPathComponent("episode.media")
            try Data().write(to: destination)
            let input = MediaDownloadRequest(source: server.url.absoluteString, destination: destination)
            let transfer = Task { try await downloads.download(input, userAgent: "AntennaPod/9.9.9") }
            defer { transfer.cancel() }
            let deadline = ContinuousClock.now + .seconds(300)
            while server.sentResponseCount == 0, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            try #require(server.sentResponseCount == 1)
            // The host trickles 500 bytes every 0.7 s. The response lasts longer than the idle timeout, with no gap long
            // enough to count as a stall.
            var sent = 1_200_000
            for part in 1...4 {
                try await Task.sleep(for: .milliseconds(700))
                let end = part == 4 ? Self.media.count : sent + 500
                try await server.appendResponseBody(Self.media.subdata(in: sent..<end), isFinal: part == 4)
                sent = end
            }
            _ = try await transfer.value
            #expect(server.requests.count == 1)
            #expect(try sha(destination) == SHA256.hash(data: Self.media))
        }
    }

    @Test func partialFileResumesWithRangeAndStrongValidator() async throws {
        let server = try await LoopbackHTTPServer.start { Self.respond($0) }
        defer { server.stop() }
        try await environment { downloads, directory in
            let destination = directory.appendingPathComponent("episode.media")
            try Self.media.prefix(1_000_000).write(to: destination)
            let source = "http://127.0.0.1:\(server.url.port!)/episode.mp3"
            let identity = MediaDownloadRepresentation(resource: URL(string: source)!, entityTag: Self.tag, total: Int64(Self.media.count))
            _ = try await downloads.download(.init(source: source, destination: destination, networkConstraint: .connected,
                                                   representation: identity), userAgent: "AntennaPod/9.9.9")
            #expect(try sha(destination) == SHA256.hash(data: Self.media))
            let headers = try #require(server.requests.last?.headers)
            #expect(headers["range"] == "bytes=1000000-" && headers["if-range"] == Self.tag)
        }
    }

    @Test func changedFileOnServerReplacesThePartialWithTheNewFile() async throws {
        let replacement = Data(Self.media.reversed())
        let server = try await LoopbackHTTPServer.start { request in
            // The episode was replaced: the server ignores the old validator and sends the new file.
            .init(status: 200, headers: ["Content-Type": "audio/mpeg", "ETag": "\"background-v2\""], body: replacement)
        }
        defer { server.stop() }
        try await environment { downloads, directory in
            let destination = directory.appendingPathComponent("episode.media")
            try Self.media.prefix(700_000).write(to: destination)
            let source = "http://127.0.0.1:\(server.url.port!)/episode.mp3"
            let identity = MediaDownloadRepresentation(resource: URL(string: source)!, entityTag: Self.tag, total: Int64(Self.media.count))
            _ = try await downloads.download(.init(source: source, destination: destination, networkConstraint: .connected,
                                                   representation: identity), userAgent: "AntennaPod/9.9.9")
            #expect(try sha(destination) == SHA256.hash(data: replacement), "no mix of old and new bytes")
        }
    }

    /// A server that drops the connection mid-transfer: the background session retries on its own with
    /// a Range request from the received bytes (no attempt used, no log row), and the saved file is exact.
    @Test func droppedConnectionResumesWithRangeAndSavesExactFile() async throws {
        let dropped = Mutex(false)
        let server = try await LoopbackHTTPServer.start { request in
            if !dropped.withLock({ let was = $0; $0 = true; return was }) {
                return .init(status: 200, headers: ["Content-Type": "audio/mpeg", "ETag": Self.tag, "Accept-Ranges": "bytes",
                                                    "Content-Length": String(Self.media.count)],
                             body: Self.media.prefix(900_000), includeAutomaticContentLength: false)
            }
            return Self.respond(request)
        }
        defer { server.stop() }
        try await environment { downloads, directory in
            let destination = directory.appendingPathComponent("episode.media")
            try Data().write(to: destination)
            _ = try await downloads.download(.init(source: "http://127.0.0.1:\(server.url.port!)/episode.mp3", destination: destination,
                                                   networkConstraint: .connected), userAgent: "AntennaPod/9.9.9")
            #expect(try sha(destination) == SHA256.hash(data: Self.media))
            #expect(server.requests.contains { $0.headers["range"].map { $0 != "bytes=0-" } ?? false }, "continued, not restarted")
        }
    }

    @Test func failedResponsesAreNeverSavedAsFinished() async throws {
        let server = try await LoopbackHTTPServer.start { request in
            switch request.path {
            case "/gone.mp3": return .init(status: 404, headers: ["Content-Type": "text/html"], body: Data("missing".utf8))
            case "/page.mp3": return .init(status: 200, headers: ["Content-Type": "text/html"], body: Data("<html>login</html>".utf8))
            default: return .init(status: 416, headers: ["Content-Range": "bytes */2500000"], body: Data())
            }
        }
        defer { server.stop() }
        try await environment { downloads, directory in
            for (path, expected) in [("gone.mp3", MediaDownloadFailure.http(404)), ("page.mp3", .fileType), ("range.mp3", .http(416))] {
                let destination = directory.appendingPathComponent(path + ".media")
                try Data().write(to: destination)
                var failure: (any Error)?
                do {
                    _ = try await downloads.download(.init(source: "http://127.0.0.1:\(server.url.port!)/\(path)", destination: destination,
                                                           networkConstraint: .connected), userAgent: "AntennaPod/9.9.9")
                } catch { failure = error }
                #expect(failure.map { MediaDownloadFailure($0) } == expected, "\(path)")
                #expect(BackgroundMediaDownloads.size(of: destination) == 0, "\(path): nothing saved")
            }
        }
    }

    /// Transfers left in the session by an earlier run or a replaced library (no job adopts them)
    /// hold the host's eight connections, so a new download never reaches the server. Reconciling with
    /// the library cancels them and keeps the active download's own task, which the job then adopts:
    /// the new download finishes with one request and the exact file.
    @Test func orphanedTransfersAreCancelledSoANewDownloadStarts() async throws {
        let disconnects = Mutex(0)
        let server = try await LoopbackHTTPServer.start(onClientDisconnect: { disconnects.withLock { $0 += 1 } }) { request in
            // An earlier library's episodes: the server never answers (a dead transfer).
            request.path.hasPrefix("/old-") ? nil : Self.respond(request)
        }
        defer { server.stop() }
        try await environment { downloads, directory in
            let session = downloads.activate()
            let port = server.url.port!
            for index in 0..<9 {
                let old = directory.appendingPathComponent("replaced-library/media/episode-\(index)-download-\(index).media")
                let task = session.downloadTask(with: URL(string: "http://127.0.0.1:\(port)/old-\(index).mp3")!)
                task.taskDescription = BackgroundMediaDownloads.describe(.init(destination: BackgroundMediaDownloads.Files(destination: old).key, base: 0))
                task.resume()
            }
            // The active download's task, issued by an earlier process of this library.
            let destination = directory.appendingPathComponent("episode.media")
            try Data().write(to: destination)
            let files = BackgroundMediaDownloads.Files(destination: destination)
            try FileManager.default.createDirectory(at: files.directory, withIntermediateDirectories: true)
            let record = BackgroundMediaDownloads.TaskRecord(destination: files.key, base: 0)
            try files.write(record)
            let source = "http://127.0.0.1:\(port)/episode.mp3"
            var request = URLRequest(url: URL(string: source)!)
            request.setValue("AntennaPod/9.9.9", forHTTPHeaderField: "User-Agent")
            let kept = session.downloadTask(with: request)
            kept.taskDescription = BackgroundMediaDownloads.describe(record)
            kept.resume()
            // The dead transfers fill the host's connections (system scheduling can delay the first).
            let deadline = ContinuousClock.now + .seconds(300)
            let oldRequests = { server.requests.filter { $0.path.hasPrefix("/old-") }.count }
            while oldRequests() < 8, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
            try #require(oldRequests() >= 8, "eight dead transfers hold the host")
            let cancelled = try await downloads.reconcile { .init(destinations: [destination]) }
            #expect(cancelled == 9, "every transfer of no current download goes")
            let result = try await downloads.download(.init(source: source, destination: destination, networkConstraint: .connected),
                                                      userAgent: "AntennaPod/9.9.9")
            #expect(try sha(destination) == SHA256.hash(data: Self.media) && result.size == Int64(Self.media.count))
            #expect(server.requests.filter { $0.path == "/episode.mp3" }.count == 1, "the kept task was adopted, not repeated")
            #expect(oldRequests() <= 8, "no dead transfer was issued again")
            let closed = ContinuousClock.now + .seconds(30)
            while disconnects.withLock({ $0 }) < 8, ContinuousClock.now < closed { try await Task.sleep(for: .milliseconds(50)) }
            #expect(disconnects.withLock { $0 } >= 8, "the dead transfers' connections were closed")
            // Their late events leave nothing a later download with the same path could adopt.
            let orphanFiles = directory.appendingPathComponent("replaced-library/media/background-transfers").path
            let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: orphanFiles)) ?? []
            #expect(leftovers.isEmpty, "\(leftovers)")
        }
    }

    /// An interruption (network constraint lost, app stopped) keeps what was received: the next attempt
    /// asks only for the rest and the saved file is exact.
    @Test func interruptedTransferContinuesFromReceivedBytes() async throws {
        let firstRequest = Mutex(true)
        let server = try await LoopbackHTTPServer.start { request in
            if firstRequest.withLock({ let first = $0; $0 = false; return first }) {
                // 1,200,000 bytes now, then the rest only as the test sends it; the connection stays open.
                return .init(status: 200, headers: ["Content-Type": "audio/mpeg", "ETag": Self.tag, "Accept-Ranges": "bytes",
                                                    "Content-Length": String(Self.media.count)],
                             body: Self.media.prefix(1_200_000), keepConnectionOpen: true, includeAutomaticContentLength: false)
            }
            return Self.respond(request)
        }
        defer { server.stop() }
        try await environment { downloads, directory in
            let destination = directory.appendingPathComponent("episode.media")
            try Data().write(to: destination)
            let source = "http://127.0.0.1:\(server.url.port!)/episode.mp3"
            let received = Mutex<Int64>(0)
            let first = Task {
                try await downloads.download(.init(source: source, destination: destination, networkConstraint: .connected),
                                             userAgent: "AntennaPod/9.9.9", progress: { value in received.withLock { $0 = value.received } })
            }
            let deadline = ContinuousClock.now + .seconds(300)
            // The transfer keeps running until it is interrupted: the file's next byte every quarter second, so the
            // system neither retries a silent connection on its own nor holds back its report of the last bytes.
            var next = 1_200_000, lastByte = ContinuousClock.now
            while received.withLock({ $0 }) < 1_200_000, ContinuousClock.now < deadline {
                if server.sentResponseCount > 0, ContinuousClock.now - lastByte >= .milliseconds(250) {
                    try await server.appendResponseBody(Self.media.subdata(in: next..<next + 1), toLatestRequestFor: "/episode.mp3", isFinal: false)
                    next += 1; lastByte = ContinuousClock.now
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            try #require(received.withLock { $0 } >= 1_200_000)
            first.cancel()
            await #expect(throws: CancellationError.self) { try await first.value }
            // A recovered connection can start the next attempt as soon as cancellation returns.
            _ = try await downloads.download(.init(source: source, destination: destination, networkConstraint: .connected),
                                             userAgent: "AntennaPod/9.9.9")
            #expect(try sha(destination) == SHA256.hash(data: Self.media))
            let range = try #require(server.requests.last?.headers["range"])
            #expect(range.hasPrefix("bytes=") && (Int(range.dropFirst(6).dropLast()) ?? 0) >= 1_000_000,
                    "asks only for the rest: \(range)")
        }
    }

    /// The same interruption of a file served without an entity tag, identified only by a strong Last-Modified date (as
    /// many hosts serve it): the session's own resume data continues it, so the next attempt asks only for the rest.
    @Test func interruptedTransferWithoutAnEntityTagContinuesFromReceivedBytes() async throws {
        let modified = "Fri, 11 Sep 2026 00:00:00 GMT", date = "Sat, 12 Sep 2026 00:00:00 GMT"
        let dated = { @Sendable (request: LoopbackHTTPServer.Request) -> LoopbackHTTPServer.Response in
            var response = LoopbackHTTPServer.Response(status: 200, headers: ["Content-Type": "audio/mpeg", "Last-Modified": modified,
                                                                              "Date": date, "Accept-Ranges": "bytes"], body: Self.media)
            if let range = request.headers["range"], range.hasPrefix("bytes="), request.headers["if-range"].map({ $0 == modified }) ?? true,
               let start = Int(range.dropFirst(6).split(separator: "-").first ?? ""), start < Self.media.count {
                response.status = 206
                response.headers["Content-Range"] = "bytes \(start)-\(Self.media.count - 1)/\(Self.media.count)"
                response.body = Self.media.suffix(from: start)
            }
            return response
        }
        let firstRequest = Mutex(true)
        let server = try await LoopbackHTTPServer.start { request in
            if firstRequest.withLock({ let first = $0; $0 = false; return first }) {
                // 1,200,000 bytes now, then the rest only as the test sends it; the connection stays open.
                return .init(status: 200, headers: ["Content-Type": "audio/mpeg", "Last-Modified": modified, "Date": date,
                                                    "Accept-Ranges": "bytes", "Content-Length": String(Self.media.count)],
                             body: Self.media.prefix(1_200_000), keepConnectionOpen: true, includeAutomaticContentLength: false)
            }
            return dated(request)
        }
        defer { server.stop() }
        try await environment { downloads, directory in
            let destination = directory.appendingPathComponent("episode.media")
            try Data().write(to: destination)
            let source = "http://127.0.0.1:\(server.url.port!)/episode.mp3"
            let received = Mutex<Int64>(0)
            let first = Task {
                try await downloads.download(.init(source: source, destination: destination, networkConstraint: .connected),
                                             userAgent: "AntennaPod/9.9.9", progress: { value in received.withLock { $0 = value.received } })
            }
            let deadline = ContinuousClock.now + .seconds(300)
            // The transfer keeps running until it is interrupted: the file's next byte every quarter second.
            var next = 1_200_000, lastByte = ContinuousClock.now
            while received.withLock({ $0 }) < 1_200_000, ContinuousClock.now < deadline {
                if server.sentResponseCount > 0, ContinuousClock.now - lastByte >= .milliseconds(250) {
                    try await server.appendResponseBody(Self.media.subdata(in: next..<next + 1), toLatestRequestFor: "/episode.mp3", isFinal: false)
                    next += 1; lastByte = ContinuousClock.now
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            try #require(received.withLock { $0 } >= 1_200_000)
            first.cancel()
            await #expect(throws: CancellationError.self) { try await first.value }
            let resumeFile = BackgroundMediaDownloads.Files(destination: destination).resumeFile
            let saved = ContinuousClock.now + .seconds(30)
            while !FileManager.default.fileExists(atPath: resumeFile.path), ContinuousClock.now < saved { try await Task.sleep(for: .milliseconds(20)) }
            _ = try await downloads.download(.init(source: source, destination: destination, networkConstraint: .connected),
                                             userAgent: "AntennaPod/9.9.9")
            #expect(try sha(destination) == SHA256.hash(data: Self.media))
            let last = try #require(server.requests.last)
            print("LAST_MODIFIED_RESUME range=\(last.headers["range"] ?? "none") if-range=\(last.headers["if-range"] ?? "none") requests=\(server.requests.count)")
            let range = try #require(last.headers["range"], "the session's resume data asks for the rest")
            #expect(range.hasPrefix("bytes=") && (Int(range.dropFirst(6).dropLast()) ?? 0) >= 1_000_000, "asks only for the rest: \(range)")
        }
    }
}
