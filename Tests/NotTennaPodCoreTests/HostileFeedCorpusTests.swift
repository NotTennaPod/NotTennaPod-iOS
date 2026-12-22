import Foundation
import Synchronization
import Testing
@testable import NotTennaPodCore

/// Hostile and huge feed documents never crash or stall a refresh. (What a person sees for a malformed one is Android's
/// own answer, in the shared corpus: `FeedParserParityTests`.) The documents are generated here, with expectations from
/// the Android source, cited per test.
@Suite(.serialized) struct HostileFeedCorpusTests {
    private struct Body: FeedHTTPTransport {
        let body: Data
        func send(_ request: URLRequest) async throws -> FeedHTTPResponse {
            FeedHTTPResponse(url: request.url!, status: 200, body: body)
        }
    }

    struct Outcome {
        var label: String
        var feed: ParsedFeed?
        var seconds: Double
    }

    /// The refresh path a person's library uses: the real fetcher, parser and validation.
    static func refresh(_ body: Data) async -> Outcome {
        let start = ContinuousClock.now
        let label: String
        var feed: ParsedFeed?
        do {
            let result = try await FeedFetcher(transport: Body(body: body))
                .fetch(FeedFetchRequest(source: "https://hostile.test/feed.xml", generateMissingArtwork: false))
            guard case .updated(let fetched) = result else { return Outcome(label: "not modified", seconds: 0) }
            feed = fetched.feed; label = "success"
        } catch let error as FeedFetchError {
            label = FeedLogDetails.statusKey(for: .failure(error))
        } catch {
            label = "unexpected \(error)"
        }
        let elapsed = ContinuousClock.now - start
        return Outcome(label: label, feed: feed, seconds: Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18)
    }

    static func rss(title: String = "Hostile Lab", items: String = "", prolog: String = "<?xml version=\"1.0\"?>",
                    rootExtra: String = "") -> Data {
        Data((prolog + "<rss version=\"2.0\"\(rootExtra)><channel><title>\(title)</title>\(items)</channel></rss>").utf8)
    }
    static let item = "<item><title>Episode</title><guid>g</guid><enclosure url=\"https://hostile.test/e.mp3\" length=\"99999\" type=\"audio/mpeg\"/></item>"

    /// Entity expansion attacks: Android's Expat refuses both (amplification limit), a broken feed; Apple's
    /// parser spent over ten seconds on the quadratic one before the app guarded against it.
    @Test func entityExpansionAttacksAreBrokenFeedsWithinASecond() async {
        var laughs = "<?xml version=\"1.0\"?><!DOCTYPE rss [<!ENTITY a0 \"lollollollollol\">"
        for level in 1...10 { laughs += "<!ENTITY a\(level) \"" + String(repeating: "&a\(level - 1);", count: 10) + "\">" }
        laughs += "]>"
        let billion = await Self.refresh(Self.rss(title: "&a10;", prolog: laughs))
        let quadratic = await Self.refresh(Self.rss(title: String(repeating: "&a;", count: 50_000),
            prolog: "<?xml version=\"1.0\"?><!DOCTYPE rss [<!ENTITY a \"" + String(repeating: "x", count: 100_000) + "\">]>"))
        for (name, outcome) in [("billion laughs", billion), ("quadratic blow-up", quadratic)] {
            #expect(outcome.label == "download_error_parser_exception", "\(name)")
            #expect(outcome.seconds < 1, "\(name) took \(outcome.seconds) s")
        }
        // An ordinary use of declared entities stays well below the limit.
        let modest = await Self.refresh(Self.rss(title: String(repeating: "&a;", count: 20) + " Lab", items: Self.item,
            prolog: "<?xml version=\"1.0\"?><!DOCTYPE rss [<!ENTITY a \"" + String(repeating: "x", count: 1_000) + "\">]>"))
        #expect(modest.label == "success")
    }

    /// 50,000 attributes on one element: read, as Android's parser reads them, without a quadratic duplicate check.
    @Test func thousandsOfAttributesDoNotStallTheParser() async {
        let attributes = (0..<50_000).map { "a\($0)=\"1\"" }.joined(separator: " ")
        let outcome = await Self.refresh(Self.rss(items: "<item \(attributes)><title>Episode</title></item>"))
        #expect(outcome.label == "success" && outcome.feed?.episodes.count == 1)
        #expect(outcome.seconds < 2, "took \(outcome.seconds) s")
        let ordinary = (0..<500).map { "a\($0)=\"1\"" }.joined(separator: " ")
        #expect(await Self.refresh(Self.rss(items: "<item \(ordinary)><title>Episode</title></item>")).label == "success")
    }

    /// Deep nesting: well-formed unknown elements are ignored (Expat has no depth limit); an unclosed
    /// pyramid is a broken feed. Neither may exhaust the stack.
    @Test func deepNestingNeitherCrashesNorStalls() async {
        let depth = 50_000
        let nested = await Self.refresh(Self.rss(items: String(repeating: "<x>", count: depth) + String(repeating: "</x>", count: depth) + Self.item))
        #expect(nested.label == "success" && nested.feed?.episodes.count == 1)
        #expect(nested.seconds < 3, "took \(nested.seconds) s")
        let unclosed = await Self.refresh(Self.rss(items: String(repeating: "<x>", count: depth)))
        #expect(unclosed.label == "download_error_parser_exception")
        #expect(unclosed.seconds < 3, "took \(unclosed.seconds) s")
        // Markup nested deep inside a title is converted to text without recursion.
        let title = "<![CDATA[" + String(repeating: "<b>", count: depth) + "Deep" + "]]>"
        let deepTitle = await Self.refresh(Self.rss(title: title, items: Self.item))
        #expect(deepTitle.label == "success" && deepTitle.feed?.title == "Deep")
        #expect(deepTitle.seconds < 5, "took \(deepTitle.seconds) s")
    }

    /// A standalone library's parse has a time limit; past it the feed is reported as broken instead of holding the
    /// refresh (an injected short limit through `FeedFetcher`).
    @Test func parseStopsAtItsTimeLimit() async throws {
        let data = Self.rss(items: String(repeating: Self.item, count: 4_000))
        await #expect(throws: FeedFetchError.parsing(.limitExceeded("The feed took too long to read"))) {
            _ = try await FeedFetcher(transport: Body(body: data), standaloneParseLimit: .milliseconds(1))
                .fetch(FeedFetchRequest(source: "https://hostile.test/feed.xml"))
        }
        #expect(await Self.refresh(data).feed?.episodes.count == 4_000)
    }

    /// Runs `body` on a thread with the 512 KB stack iOS gives secondary threads, where the recursive HTML
    /// parser overflowed at about a thousand nesting levels.
    static func onSmallStack<T: Sendable>(_ body: @escaping @Sendable () throws -> T) throws -> T {
        let box = Mutex<Result<T, any Error>?>(nil), done = DispatchSemaphore(value: 0)
        let thread = Thread { box.withLock { $0 = Result { try body() } }; done.signal() }
        thread.stackSize = 512 * 1024
        thread.start(); done.wait()
        return try box.withLock { $0! }.get()
    }

    /// A feed's text nested 5,000 levels deep (title, show notes, podcast description, transcript cue)
    /// shows as its text instead of ending the app.
    @Test func deeplyNestedMarkupInFeedTextNeverCrashes() throws {
        let deep = String(repeating: "<div><b>", count: 2_500) + "Deep notes &amp; more"
        let style = ShownotesFormatter.Style(foreground: "#000", accent: "#00f", padding: 8)
        let notes = try Self.onSmallStack { try ShownotesFormatter.format(deep, durationMilliseconds: 0, noShownotesLabel: "", style: style) }
        #expect(notes.contains("Deep notes &amp; more"))
        #expect(try Self.onSmallStack { try FeedDescriptionText.format(deep) } == "Deep notes & more")
        // The feed parse's HTML text (TagSoup's, as Android's fromHtml): as deep as it is, the text of the shallow markup.
        let never = ParityCancellation { false }
        let shallowText = try ParityHTMLText.text("<div><b>Deep notes &amp; more", compact: true, cancellation: never)
        #expect(shallowText.hasPrefix("Deep notes & more"))
        #expect(try Self.onSmallStack { try ParityHTMLText.text(deep, compact: true, cancellation: ParityCancellation { false }) } == shallowText)
        let vtt = "WEBVTT\n\n00:00:01.000 --> 00:00:02.000\n" + deep + "\n"
        let transcript = try Self.onSmallStack { try TranscriptParser.parse(vtt, format: .vtt) }
        #expect(transcript.segments.first?.words == "Deep notes & more")
        // Ordinary markup still goes through the HTML parser (links survive in show notes).
        let shallow = try ShownotesFormatter.format("<p>See <a href=\"https://hostile.test\">this</a></p>", durationMilliseconds: 0,
                                                    noShownotesLabel: "", style: style)
        #expect(shallow.contains("<a href=\"https://hostile.test\">this</a>"))
    }
}
