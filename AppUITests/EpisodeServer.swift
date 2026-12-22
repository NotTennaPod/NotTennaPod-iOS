import Foundation
import Synchronization

/// A podcast the test itself serves, for what depends on when the server answers. "Background episode" stays open after
/// 40 % of its file until the test sends the rest; "Failing episode" gets no answer until the test sends one; "New episode"
/// is in the feed once `publish()` was called.
nonisolated final class EpisodeServer: Sendable {
    static let media = Data((0..<3_000_000).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ ($0 >> 11)) })
    static let sent = 1_200_000
    let server: LoopbackHTTPServer
    private let published: Published

    private final class Published: Sendable { let value = Mutex(false) }

    private init(server: LoopbackHTTPServer, published: Published) { self.server = server; self.published = published }

    var feed: String { "http://127.0.0.1:\(server.url.port!)/feed.xml" }
    func publish() { published.value.withLock { $0 = true } }
    func count(_ path: String) -> Int { server.requests.count { $0.path == path } }
    func stop() { server.stop() }

    static func start() async throws -> EpisodeServer {
        let port = Mutex(0), first = Mutex(true), published = Published()
        let server = try await LoopbackHTTPServer.start { request in
            if request.path.hasPrefix("/feed.xml") {
                func item(_ title: String, _ file: String, day: Int) -> String {
                    """
                    <item><guid>\(file)</guid><title>\(title)</title><pubDate>Mon, \(day) Sep 2026 08:00:00 GMT</pubDate>
                    <enclosure url="http://127.0.0.1:\(port.withLock { $0 })/\(file).mp3" type="audio/mpeg" length="\(media.count)"/></item>
                    """
                }
                let items = (published.value.withLock { $0 } ? item("New episode", "new", day: 28) : "")
                    + item("Background episode", "episode", day: 21) + item("Failing episode", "failing", day: 14)
                let feed = """
                <rss version="2.0"><channel><title>Background podcast</title><link>https://example.test</link>\(items)</channel></rss>
                """
                return .init(status: 200, headers: ["Content-Type": "application/rss+xml"], body: Data(feed.utf8))
            }
            if request.path == "/failing.mp3" { return nil }
            guard request.path == "/episode.mp3" else { return .init(status: 404, headers: [:], body: Data()) }
            let tag = "\"episode-v1\"", headers = ["Content-Type": "audio/mpeg", "ETag": tag, "Accept-Ranges": "bytes"]
            if first.withLock({ let was = $0; $0 = false; return was }) {
                return .init(status: 200, headers: headers.merging(["Content-Length": String(media.count)]) { $1 },
                             body: media.prefix(sent), keepConnectionOpen: true, includeAutomaticContentLength: false)
            }
            var response = LoopbackHTTPServer.Response(status: 200, headers: headers, body: media)
            if let range = request.headers["range"], request.headers["if-range"].map({ $0 == tag }) ?? true,
               let start = Int(range.dropFirst("bytes=".count).split(separator: "-").first ?? ""), start < media.count {
                response.status = 206
                response.headers["Content-Range"] = "bytes \(start)-\(media.count - 1)/\(media.count)"
                response.body = media.suffix(from: start)
            }
            return response
        }
        port.withLock { $0 = server.url.port! }
        return EpisodeServer(server: server, published: published)
    }
}
