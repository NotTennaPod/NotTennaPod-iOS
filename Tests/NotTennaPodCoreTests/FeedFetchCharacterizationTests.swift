import Foundation
import Synchronization
import Testing
@testable import NotTennaPodCore

/// What a feed's fetch shows in a standalone library and in a server library. Expected values come from the device vectors (`TestSupport/Contract/vectors`), never from
/// either parser.
@Suite struct FeedFetchCharacterizationTests {
    private static let now = Date(timeIntervalSince1970: 1_700_000_000)

    private struct Transport: FeedHTTPTransport {
        let body: Data
        let served: (@Sendable () -> Void)?
        init(body: Data, served: (@Sendable () -> Void)? = nil) { self.body = body; self.served = served }
        func send(_ request: URLRequest) async throws -> FeedHTTPResponse {
            served?()
            return FeedHTTPResponse(url: request.url!, status: 200, body: body)
        }
    }

    /// A device value vector's output (`feed_values.json`): Android's own result for that input.
    static func deviceValue(kind: String, input: String) throws -> String? {
        let cases = try valueCases()
        let found = cases.first { $0.1?["kind"]?.stringValue == kind && $0.1?["input"]?.stringValue == input }
        let match = try #require(found, "no \(kind) vector for \(input)")
        return match.1?["output"]?.stringValue
    }

    /// The device's value vectors (`feed_values.json`), one case per line, in order: each line decoded on its own (nil
    /// for the few whose text holds a lone surrogate escape, which the strict decoder refuses).
    static func valueCases() throws -> [(String, ContractJSON?)] {
        try String(contentsOf: ContractVectorTests.directory.appendingPathComponent("feed_values.json"), encoding: .utf8)
            .split(separator: "\n").filter { $0.hasPrefix("{\"kind\"") }.map { line in
                let text = line.hasSuffix(",") ? String(line.dropLast()) : String(line)
                return (text, try? ContractJSON.decode(text))
            }
    }

    /// A shared-corpus document and the device's row for it, the input bound by `SHA256SUMS`.
    static func corpus(_ file: String) throws -> (body: Data, result: ContractJSON) {
        let vectors = ContractVectorTests.directory
        let body = try Data(contentsOf: vectors.appendingPathComponent("feeds/" + file))
        let sums = try String(contentsOf: vectors.deletingLastPathComponent().appendingPathComponent("SHA256SUMS"), encoding: .utf8)
        let digest = HostileFeedCorpusTests.sha256(body)
        let bound = sums.split(separator: "\n").contains { $0.hasSuffix(" feeds/" + file) && $0.hasPrefix(digest) }
        #expect(bound, "\(file): the input SHA256SUMS binds")
        let line = try #require(try String(contentsOf: vectors.appendingPathComponent("feeds/expected.jsonl"), encoding: .utf8)
            .split(separator: "\n").first { $0.hasPrefix("{\"file\":\"\(file)\"") })
        return (body, try #require(try ContractJSON.decode(String(line))["result"]))
    }

    // MARK: Standalone twins of the server library's parse

    /// The title a server library shows ("Tom & Jerry ": Android cuts it at the `<`) is a standalone library's too.
    @Test func aStandaloneRefreshShowsTheDevicesTitle() async throws {
        let expected = try #require(try Self.deviceValue(kind: "html_compact", input: "Tom & Jerry <3"))
        #expect(expected == "Tom & Jerry ")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("FetchTwin-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try FeedLibraryStore(url: root.appendingPathComponent("library.sqlite"))
        let feed = try await store.insert(FetchedFeed(feed: ParsedFeed(format: .rss, title: "Show", episodes: []), source: "https://example.test/feed",
                                                      responseURL: URL(string: "https://example.test/feed")!, validator: nil, permanentRedirectURL: nil))
        let extra = "<item><guid>g4</guid><title>Tom &amp; Jerry &lt;3</title>"
            + "<enclosure url=\"https://media.example.test/g4.mp3\" length=\"1000\" type=\"audio/mpeg\"/></item>"
        let service = FeedRefreshService(store: store, fetcher: FeedFetcher(transport: Transport(body: ServerDiscoveryTests.rss(extra))),
                                         clock: { Self.now })
        guard case .updated = try await service.refresh(feedID: feed.id, force: true) else { Issue.record("not updated"); try await store.close(); return }
        let four = try #require(try await store.feed(id: feed.id)?.episodes.first { $0.details.identifier == "g4" })
        #expect(four.details.title == expected)
        try await store.close()
    }

    /// A feed refused without a detail (a mismatched tag), in a standalone library: the Download log, its details and
    /// the clipboard say where the document stops being well-formed XML, never a parse label; the refusal stands.
    @Test func aStandaloneRefusalSaysWhereTheFeedBreaks() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("FetchTwin-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try FeedLibraryStore(url: root.appendingPathComponent("library.sqlite"))
        let feed = try await store.insert(FetchedFeed(feed: ParsedFeed(format: .rss, title: "Show", episodes: []), source: "https://example.test/feed",
                                                      responseURL: URL(string: "https://example.test/feed")!, validator: nil, permanentRedirectURL: nil))
        let body = Data("<?xml version=\"1.0\"?>\n<rss version=\"2.0\"><channel><title>Show</title>\n<item><title>One</item>\n</channel></rss>".utf8)
        let (_, device) = try Self.corpus("ios-reject-mismatched.xml")
        #expect(device["error"]?.stringValue == "parser_exception" && device["detail"] == .null, "the device refuses a mismatched tag, without a detail")
        let service = FeedRefreshService(store: store, fetcher: FeedFetcher(transport: Transport(body: body)), clock: { Self.now })
        guard case .failed(let error) = try await service.refresh(feedID: feed.id, force: true) else { Issue.record("not refused"); try await store.close(); return }
        guard case .parsing(.malformedXML(let line, let column)) = error else { Issue.record("\(error)"); try await store.close(); return }
        let log = try #require(try await store.logs(feedID: feed.id).first)
        let details = FeedLogDetails(log: log, feed: try await store.feed(id: feed.id), text: { $0 })
        #expect(details.statusKey == "download_error_parser_exception")
        #expect(details.technical == "Malformed XML at line \(line), column \(column).", "\(details.technical)")
        #expect(!details.technical.contains("parser_exception") && !(log.detail ?? "").contains("parser_exception"))
        #expect(details.clipboard.contains(details.technical))
        #expect(try await store.feed(id: feed.id)?.lastUpdateFailed == true, "the refusal stands")
        try await store.close()
    }

    // MARK: The preview keeps a missing image missing

    /// Android's online feed page runs FeedHandler without FeedParserTask's generated cover: a feed without an image
    /// previews without one, in both kinds of library.
    @Test(arguments: [false, true])
    func thePreviewOfAFeedWithoutAnImageHasNoCover(serverLibrary: Bool) async throws {
        let (body, device) = try Self.corpus("android-feed-rss-testUnsupportedElements.xml")
        #expect(device["image_url"]?.stringValue?.hasPrefix(ParityFeedParser.generativeCoverPrefix) == true,
                "the device's refresh gives this feed the generated cover; the preview is FeedHandler alone")
        let fetched = try await FeedFetcher(transport: Transport(body: body))
            .fetch(FeedFetchRequest(source: "https://feeds.example.invalid/android-feed-rss-testUnsupportedElements.xml", force: true,
                                    generateMissingArtwork: false, parity: serverLibrary))
        guard case .updated(let result) = fetched else { Issue.record("not updated"); return }
        #expect(result.feed.imageURL == nil)
    }

    // MARK: Refusals during the parse

    /// A server-library document over the depth budget in its first kilobyte, followed by megabytes of well-formed items:
    /// refused with the plain sentence (a budget refusal has no location).
    @Test func anEarlyBudgetRefusalIsWordedPlainly() async throws {
        let body = Self.deepThenItems(tail: "</channel></rss>")
        let diagnostic = Mutex<String?>(nil)
        await #expect(throws: FeedFetchError.parsing(.limitExceeded(ParityParseError.unreadableFeed))) {
            _ = try await FeedFetcher(transport: Transport(body: body))
                .fetch(FeedFetchRequest(source: "https://example.test/feed", force: true, parity: true),
                       failureDiagnostic: { message in diagnostic.withLock { $0 = message } })
        }
        let detail = diagnostic.withLock { $0 }
        #expect(detail == ParityParseError.unreadableFeed)
    }

    /// The same early budget refusal with a malformed tail megabytes later: still the plain sentence, never the tail's
    /// location. This checks the wording; `anEarlyBudgetRefusalDoesNoWorkAfterIt` checks the work.
    @Test func anEarlyBudgetRefusalIsNeverWordedFromTheTail() async throws {
        let body = Self.deepThenItems(tail: "<item><title>One</item></channel></rss>")
        let diagnostic = Mutex<String?>(nil)
        do {
            _ = try await FeedFetcher(transport: Transport(body: body))
                .fetch(FeedFetchRequest(source: "https://example.test/feed", force: true, parity: true),
                       failureDiagnostic: { message in diagnostic.withLock { $0 = message } })
            Issue.record("not refused")
        } catch let error as FeedFetchError {
            #expect(error == .parsing(.limitExceeded(ParityParseError.unreadableFeed)), "\(error)")
            let detail = diagnostic.withLock { $0 }
            #expect(detail == ParityParseError.unreadableFeed)
        }
    }

    /// An early budget refusal does no work after it: a server library's document over the depth budget in its first
    /// kilobyte, followed by tens of megabytes of well-formed items (within the server's other budgets), is refused with
    /// the plain sentence; the XML reader stops at the refusal, inside the deep prefix; the parse's whole work (every
    /// pass's counted units, the decoder's bytes included) is the passes before the reader over the document (decoding's
    /// validity check and the entity pass's two searches, a unit a byte each), plus the reader's kilobyte; and the whole
    /// fetch takes less time than a full parse of the same items.
    @Test func anEarlyBudgetRefusalDoesNoWorkAfterIt() async throws {
        let deep = String(repeating: "<x>", count: 300) + String(repeating: "</x>", count: 300)
        let item = "<item><guid>g</guid><title>Episode</title><description>" + String(repeating: "word ", count: 60) + "</description></item>"
        let items = String(repeating: item, count: 90_000)
        let head = "<?xml version=\"1.0\"?><rss version=\"2.0\"><channel><title>Deep</title>"
        let refused = Data((head + deep + items + "</channel></rss>").utf8)
        let wellFormed = Data((head + items + "</channel></rss>").utf8)
        #expect(refused.count > 30_000_000)
        let passes = 3
        /// The fetch's error, the parse's last work count and reader offset, and how long the fetch took.
        func fetch(_ body: Data) async -> (error: Error?, total: Int, tokenized: Int, seconds: Double) {
            let work = Mutex((0, 0))
            let fetcher = FeedFetcher(transport: Transport(body: body), standaloneParseLimit: FeedFetcher.standaloneParseLimit,
                                      parseWork: { total, tokenized in work.withLock { $0 = (total, tokenized) } })
            let start = ContinuousClock.now
            var error: Error?
            do { _ = try await fetcher.fetch(FeedFetchRequest(source: "https://example.test/feed", force: true, parity: true)) } catch let thrown { error = thrown }
            let elapsed = ContinuousClock.now - start
            let (total, tokenized) = work.withLock { $0 }
            return (error, total, tokenized, Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18)
        }
        let refusal = await fetch(refused)
        #expect(refusal.error as? FeedFetchError == .parsing(.limitExceeded(ParityParseError.unreadableFeed)), "\(String(describing: refusal.error))")
        let full = await fetch(wellFormed)
        #expect(full.error == nil, "\(String(describing: full.error))")
        // The reader stops at the element over the depth budget, inside the deep prefix.
        #expect(refusal.tokenized > head.utf8.count + 250 * 3 && refusal.tokenized < head.utf8.count + deep.utf8.count,
                "the reader read \(refusal.tokenized) bytes")
        #expect(full.tokenized == wellFormed.count)
        // The passes before the reader read each byte once, counted; anything after the refusal would add the reader's
        // work over the remainder, which the full parse shows is more than a unit per byte.
        #expect(refusal.total - passes * refused.count < 1 << 17, "work \(refusal.total) for \(refused.count) bytes")
        #expect(full.total - passes * wellFormed.count > wellFormed.count, "a full parse reads the items: \(full.total) for \(wellFormed.count) bytes")
        #expect(refusal.seconds < full.seconds, "the refused fetch took \(refusal.seconds) s, a full parse \(full.seconds) s")
    }

    /// 300 nested elements in the first kilobyte (the server's depth budget is 256), then about 8 MB of items.
    static func deepThenItems(tail: String) -> Data {
        var text = "<?xml version=\"1.0\"?><rss version=\"2.0\"><channel><title>Deep</title>"
        text += String(repeating: "<x>", count: 300) + String(repeating: "</x>", count: 300)
        let item = "<item><guid>g</guid><title>Episode</title><description>" + String(repeating: "word ", count: 30) + "</description></item>"
        text += String(repeating: item, count: 40_000)
        return Data((text + tail).utf8)
    }

    /// A large document malformed at its end: about 8 MB of items, then a mismatched tag.
    static let largeMalformed: Data = {
        let item = "<item><guid>g</guid><title>Episode</title><description>" + String(repeating: "word ", count: 30) + "</description></item>"
        return Data(("<?xml version=\"1.0\"?><rss version=\"2.0\"><channel><title>Large</title>" + String(repeating: item, count: 40_000)
            + "<item><title>One</item></channel></rss>").utf8)
    }()

    /// Cancellation during the parse: the fetch of a large malformed document is cancelled once the parse has started
    /// (the first time it asks whether to stop) and ends as a cancellation, never as the document's location, in both
    /// kinds of library; the parse stops there, well before the document's end.
    @Test(arguments: [false, true])
    func cancellingDuringTheParseIsACancellation(serverLibrary: Bool) async throws {
        let task = Mutex<Task<FeedFetchResult, Error>?>(nil)
        let asked = Mutex<[Int]>([])
        let fetcher = FeedFetcher(transport: Transport(body: Self.largeMalformed), standaloneParseLimit: FeedFetcher.standaloneParseLimit,
                                  parseWork: { _, tokenized in
            let first = asked.withLock { $0.append(tokenized); return $0.count == 1 }
            if first { task.withLock { $0?.cancel() } }
        })
        let started = Mutex(false)
        let running = Task {
            while !started.withLock({ $0 }) { await Task.yield() }
            return try await fetcher.fetch(FeedFetchRequest(source: "https://example.test/feed", force: true, parity: serverLibrary))
        }
        task.withLock { $0 = running }
        started.withLock { $0 = true }
        let result = await running.result
        let cancelled: Bool
        if case .failure(let error) = result { cancelled = error is CancellationError } else { cancelled = false }
        #expect(cancelled, "\(result)")
        let read = asked.withLock { $0 }
        #expect(!read.isEmpty, "the parse started")
        #expect((read.last ?? .max) < Self.largeMalformed.count / 2, "the reader stopped at the cancellation, at byte \(read.last ?? -1)")
    }

    /// Cancelling the fetch of a large malformed document once its body is served (before or during the parse) ends it as
    /// a cancellation, never as the document's location, in both kinds of library.
    @Test(arguments: [false, true])
    func cancellingTheFetchOfALargeMalformedDocumentIsACancellation(serverLibrary: Bool) async throws {
        let served = Mutex(false)
        let task = Task {
            try await FeedFetcher(transport: Transport(body: Self.largeMalformed, served: { served.withLock { $0 = true } }))
                .fetch(FeedFetchRequest(source: "https://example.test/feed", force: true, parity: serverLibrary))
        }
        while !served.withLock({ $0 }) { await Task.yield() }
        task.cancel()
        let result = await task.result
        let cancelled: Bool
        if case .failure(let error) = result { cancelled = error is CancellationError } else { cancelled = false }
        #expect(cancelled, "\(result)")
    }

    /// The standalone parse limit arriving while a large malformed document is being parsed (an injected short limit
    /// through `FeedFetcher`) ends the fetch as the time limit, never as the document's location.
    @Test func theStandaloneLimitDuringALargeMalformedParseIsTheTimeLimit() async throws {
        let diagnostic = Mutex<String?>(nil)
        await #expect(throws: FeedFetchError.parsing(.limitExceeded(FeedFetcher.parseTimeLimit))) {
            _ = try await FeedFetcher(transport: Transport(body: Self.largeMalformed), standaloneParseLimit: .milliseconds(1))
                .fetch(FeedFetchRequest(source: "https://example.test/feed", force: true),
                       failureDiagnostic: { message in diagnostic.withLock { $0 = message } })
        }
        let detail = diagnostic.withLock { $0 }
        #expect(detail == FeedFetcher.parseTimeLimit)
    }

    /// The server library's fetch deadline arriving while a large malformed document is being parsed ends the fetch as
    /// the time limit, never as the document's location.
    @Test func theDeadlineDuringALargeMalformedParseIsTheTimeLimit() async throws {
        let diagnostic = Mutex<String?>(nil)
        await #expect(throws: FeedFetchError.parsing(.limitExceeded(FeedFetcher.timeLimit))) {
            _ = try await FeedFetcher(transport: Transport(body: Self.largeMalformed), parityDeadline: .milliseconds(1))
                .fetch(FeedFetchRequest(source: "https://example.test/feed", force: true, parity: true),
                       failureDiagnostic: { message in diagnostic.withLock { $0 = message } })
        }
        let detail = diagnostic.withLock { $0 }
        #expect(detail == FeedFetcher.timeLimit)
    }
}
