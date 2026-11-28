import Foundation
import Testing
@testable import NotTennaPodCore

/// The client that transcripts, chapter JSON, artwork, podcast search and URL resolution use follows up a response
/// as Android's OkHttp client does (`RetryAndFollowUpInterceptor`), and as the app's own feed client already does:
/// a 300 with a `Location` is a redirect, and a 408 without `Retry-After` (or with `Retry-After: 0`) is asked again
/// once.
@Suite struct RedirectingProxyFollowUpTests {
    private static func path(_ request: LoopbackHTTPServer.Request) -> String { URL(string: request.path)?.path ?? request.path }

    /// `LoopbackHTTPServer.url` names its `/feed` path; these tests use their own paths on the same host and port.
    private static func url(_ server: LoopbackHTTPServer, _ path: String) -> URL { URL(string: path, relativeTo: server.url)!.absoluteURL }

    private static let transcript = Data("WEBVTT\n\n00:00.000 --> 00:01.000\nHello\n".utf8)

    @Test func aMultipleChoicesResponseWithALocationIsFollowedAsTheFeedClientFollowsIt() async throws {
        let server = try await LoopbackHTTPServer.start { request in
            switch Self.path(request) {
            case "/start": .init(status: 300, headers: ["Location": "/target"], body: Data())
            case "/target": .init(headers: ["Content-Type": "text/vtt"], body: Self.transcript)
            case "/feed-start": .init(status: 300, headers: ["Location": "/feed"], body: Data())
            case "/feed": .init()
            default: .init(status: 404, body: Data())
            }
        }
        defer { server.stop() }
        // The feed client follows it (`FeedFetcher.followingRedirects`).
        let feed = try await FeedFetcher(transport: URLSessionFeedTransport())
            .fetch(FeedFetchRequest(source: Self.url(server, "/feed-start").absoluteString))
        guard case .updated(let fetched) = feed else { Issue.record("the feed client must reach the feed"); return }
        #expect(fetched.feed.title == "Network podcast")
        let start = Self.url(server, "/start")
        // The auxiliary client must too.
        let response = try await RedirectingProxyTransport(transport: URLSessionFeedTransport()).send(URLRequest(url: start))
        #expect(response.status == 200)
        #expect(response.body == Self.transcript)
        #expect(server.requests.map { Self.path($0) }.suffix(2) == ["/start", "/target"])
    }

    @Test func aRequestTimeoutIsAskedAgainOnceAsTheFeedClientAsksIt() async throws {
        // Each path answers its first request with 408 and the next with its document.
        let transcripts = Counter(), feeds = Counter()
        let answers = try await LoopbackHTTPServer.start { request in
            switch Self.path(request) {
            case "/transcript":
                transcripts.next() == 0 ? .init(status: 408, body: Data()) : .init(headers: ["Content-Type": "text/vtt"], body: Self.transcript)
            case "/feed-timeout": feeds.next() == 0 ? .init(status: 408, body: Data()) : .init()
            default: .init(status: 404, body: Data())
            }
        }
        defer { answers.stop() }
        // The feed client asks again (`FeedFetcher.followingRedirects`).
        let feed = try await FeedFetcher(transport: URLSessionFeedTransport())
            .fetch(FeedFetchRequest(source: Self.url(answers, "/feed-timeout").absoluteString))
        guard case .updated(let fetched) = feed else { Issue.record("the feed client must reach the feed"); return }
        #expect(fetched.feed.title == "Network podcast")
        // The auxiliary client must too.
        let url = Self.url(answers, "/transcript")
        let response = try await RedirectingProxyTransport(transport: URLSessionFeedTransport()).send(URLRequest(url: url))
        #expect(response.status == 200)
        #expect(response.body == Self.transcript)
        #expect(answers.requests.filter { Self.path($0) == "/transcript" }.count == 2)
    }

    /// The shared rule itself, case by case, as OkHttp 4.12.0's `RetryAndFollowUpInterceptor` decides.
    @Test func theFollowUpRuleIsOkHttps() {
        let base = URL(string: "https://feeds.example/a/feed.xml")!
        func next(_ status: Int, location: String? = nil, retryAfter: String? = nil, previous: Int? = nil) -> HTTPFollowUp.Step? {
            HTTPFollowUp.next(status: status, location: location, retryAfter: retryAfter, responseURL: base, previousStatus: previous)
        }
        for status in [300, 301, 302, 303, 307, 308] {
            #expect(next(status, location: "../b?x=1#part") == .redirect(URL(string: "https://feeds.example/b?x=1")!), "\(status)")
            #expect(next(status) == nil, "\(status) without a Location is final")
        }
        #expect(next(304, location: "/b") == nil)
        #expect(next(305, location: "/b") == nil)
        #expect(next(302, location: "ftp://feeds.example/b") == nil)
        #expect(next(302, location: "https://user:secret@other.example/b") == .redirect(URL(string: "https://other.example/b")!))
        #expect(next(408) == .retry)
        #expect(next(408, retryAfter: "0") == .retry)
        #expect(next(408, retryAfter: "00") == .retry)
        #expect(next(408, retryAfter: "5") == nil)
        #expect(next(408, retryAfter: "soon") == nil)
        #expect(next(408, retryAfter: "") == nil)
        #expect(next(408, previous: 408) == nil)
        #expect(next(408, previous: 302) == .retry)
        #expect(next(503) == nil)
        #expect(next(503, retryAfter: "0") == .retry)
        #expect(next(503, retryAfter: "0", previous: 503) == nil)
        #expect(next(200, location: "/b") == nil)
        #expect(HTTPFollowUp.limit == 20)
        var request = URLRequest(url: base)
        request.httpMethod = "POST"; request.httpBody = Data("x".utf8)
        request.setValue("Basic secret", forHTTPHeaderField: "Authorization")
        request.setValue("text/plain", forHTTPHeaderField: "Content-Type")
        HTTPFollowUp.redirect(&request, to: URL(string: "https://feeds.example/c")!, status: 302, from: base)
        #expect(request.httpMethod == "GET" && request.httpBody == nil && request.value(forHTTPHeaderField: "Content-Type") == nil)
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Basic secret", "same origin keeps its login")
        HTTPFollowUp.redirect(&request, to: URL(string: "https://other.example/c")!, status: 307, from: request.url!)
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil, "another origin never receives it")
        var head = URLRequest(url: base); head.httpMethod = "HEAD"
        HTTPFollowUp.redirect(&head, to: URL(string: "https://feeds.example/d")!, status: 303, from: base)
        #expect(head.httpMethod == "HEAD")
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func next() -> Int { lock.lock(); defer { lock.unlock() }; defer { value += 1 }; return value }
    }
}
