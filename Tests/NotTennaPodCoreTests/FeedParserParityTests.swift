import Foundation
import Synchronization
import Testing
@testable import NotTennaPodCore

/// The app's feed pipeline against the shared feed vectors (NotTennaPod-Server `contract/vectors/feeds`): Android
/// AntennaPod 3.12.1's own parser classes run on the emulator. Every corpus file goes through the real `FeedFetcher`
/// (the parse, the title checks, the generated cover, the conversion to the rows' model, the refusal labels and their
/// technical reasons) twice, as a standalone library's fetch and as a server library's, and the result mapped onto
/// the vectors' fields must equal the device's exactly, every field of every file, the hostile ones included. (The
/// value rules' own check is `ParityFeedVectorTests.feedValues`.)
@Suite(.serialized) struct FeedParserParityTests {
    static let vectors = ContractVectorTests.directory
    /// The corpus generation time: every date in it is a day before it or after 2100.
    static let corpusNow: Int64 = 1_791_227_192_000
    static let corpusSource = "https://feeds.example.invalid/"

    // MARK: Feed corpus

    private struct CorpusTransport: FeedHTTPTransport {
        let body: Data
        func send(_ request: URLRequest) async throws -> FeedHTTPResponse {
            FeedHTTPResponse(url: request.url ?? URL(fileURLWithPath: "/"), status: 200, body: body)
        }
    }

    /// The app's outcome for one corpus file in the vectors' schema (the server's `GoldenFeedExportTest` rows), as a
    /// standalone library's fetch or (`serverLibrary`) a server library's.
    static func corpusResult(file: String, data: Data, serverLibrary: Bool) async throws -> ContractJSON {
        let diagnostic = Mutex<String?>(nil)
        let fetcher = FeedFetcher(transport: CorpusTransport(body: data),
                                  clock: { Date(timeIntervalSince1970: Double(corpusNow) / 1000) })
        do {
            let result = try await fetcher.fetch(FeedFetchRequest(source: corpusSource + file, parity: serverLibrary)) { message in
                diagnostic.withLock { $0 = message }
            }
            guard case .updated(let fetched) = result else { return ["error": "not_modified", "detail": .null] }
            return feedObject(fetched.feed)
        } catch let error as FeedFetchError {
            let detail = diagnostic.withLock { $0 }
            switch error {
            // A refusal without a detail is worded for a person ("Malformed XML at line N, column M.", or plainly); the
            // export has none.
            case .parsing: return ["error": "parser_exception", "detail": .null]
            case .missingFeedTitle: return ["error": "parser_exception", "detail": "Feed has no title"]
            case .missingEpisodeTitle: return ["error": "parser_exception", "detail": "Item has no title"]
            case .websiteInsteadOfFeed: return ["error": "unsupported_type_html", "detail": detail.map(ContractJSON.string) ?? .null]
            case .unsupportedFeed: return ["error": "unsupported_type", "detail": detail.map(ContractJSON.string) ?? .null]
            default: return ["error": .string("fetch_error \(error)"), "detail": .null]
            }
        }
    }

    private static func text(_ value: String?) -> ContractJSON { value.map(ContractJSON.string) ?? .null }

    private static func milliseconds(_ date: Date) -> Int64 { Int64((date.timeIntervalSince1970 * 1000).rounded()) }

    /// The rows' model of a feed in the vectors' schema. Its type is the stored `Feeds.type` (rss or atom, which the
    /// backup writes): for RSS 0.91 and 0.92, which Android's TypeGetter leaves without a type, that is `rss`
    /// (`expectedType`).
    static func feedObject(_ feed: ParsedFeed) -> ContractJSON {
        var alternates = ContractObject()
        var alternateWithoutURL: ContractJSON?
        var hasAlternateWithoutURL = false
        for alternate in feed.alternateFeeds {
            if let url = alternate.url { alternates[url] = text(alternate.title) } else { alternateWithoutURL = text(alternate.title); hasAlternateWithoutURL = true }
        }
        var object: ContractObject = [
            "type": feed.format == .atom ? "atom" : "rss", "identifier": text(feed.identifier), "title": text(feed.title),
            "description": text(feed.description), "author": text(feed.author), "language": text(feed.language),
            "link": text(feed.link), "image_url": text(feed.imageURL),
            "funding": .array(feed.funding.map { ["url": text($0.url), "content": .string($0.content)] }),
            "paged": .bool(feed.isPaged), "next_page_url": text(feed.nextPageURL), "redirect_url": text(feed.redirectURL),
            "alternate_feed_urls": .object(alternates), "items": .array(feed.episodes.map(itemObject))
        ]
        if hasAlternateWithoutURL { object["alternate_feed_url_null"] = alternateWithoutURL ?? .null }
        return .object(object)
    }

    /// The device's row as the rows' model holds it: a feed Android leaves without a type (RSS 0.91 and 0.92) is stored
    /// as `rss`, the type the backup writes (`LibraryFeed`'s `Feeds.type`); a pre-existing interchange difference of its
    /// own, not a parse difference.
    static func expected(_ android: ContractJSON) -> ContractJSON {
        guard case .object(var object) = android, object["error"] == nil, object["type"] == .null else { return android }
        object["type"] = "rss"
        return .object(object)
    }

    static func itemObject(_ item: ParsedEpisode) -> ContractJSON {
        let media: ContractJSON = item.media.map { media in
            ["url": text(media.url), "size": .string(String(media.size)), "mime_type": text(media.mimeType),
             "duration": .integer(Int64(media.durationMilliseconds))]
        } ?? .null
        let chapters: ContractJSON = item.chapters.map { chapters in
            .array(chapters.map { ["start": .string(String($0.startMilliseconds)), "title": text($0.title),
                                   "link": text($0.link), "image_url": text($0.imageURL)] })
        } ?? .null
        return [
            "guid": text(item.identifier), "title": text(item.title), "description": text(item.description),
            "link": text(item.link), "pub_date": item.publicationDate.map { .integer(milliseconds($0)) } ?? .null,
            "image_url": text(item.imageURL), "payment_link": text(item.paymentLink), "media": media, "chapters": chapters,
            "chapter_url": text(item.chapterURL), "transcript_url": text(item.transcript?.url),
            "transcript_type": text(item.transcript?.format.rawValue), "social_interact_url": text(item.socialInteractionURL)
        ]
    }

    /// Where two results differ: objects by member, arrays by position when their lengths match, otherwise the whole
    /// array.
    static func differences(_ path: String, _ a: ContractJSON, _ b: ContractJSON, into output: inout [String]) {
        if case .object(let left) = a, case .object(let right) = b {
            for name in Set(left.names + right.names).sorted() {
                differences(path + "." + name, left[name] ?? .null, right[name] ?? .null, into: &output)
            }
            return
        }
        if case .array(let left) = a, case .array(let right) = b, left.count == right.count {
            for (index, pair) in zip(left, right).enumerated() { differences(path + "[\(index)]", pair.0, pair.1, into: &output) }
            return
        }
        if a != b { output.append(path) }
    }

    /// Every corpus file through a standalone library's fetch, and through a server library's (the same parse under the
    /// server's limits) every named file and a tenth of the generated ones, equals the device's row exactly.
    @Test(arguments: [false, true])
    func feedCorpus(serverLibrary: Bool) async throws {
        let lines = try String(contentsOf: Self.vectors.appendingPathComponent("feeds/expected.jsonl"), encoding: .utf8).split(separator: "\n")
        var differing: [String] = []
        for (number, line) in lines.enumerated() {
            let row = try ContractJSON.decode(String(line))
            let file = try #require(row["file"]?.stringValue)
            if serverLibrary, file.hasPrefix("gen-") || file.hasPrefix("mut-"), number % 10 != 0 { continue }
            let android = Self.expected(try #require(row["result"]))
            let app = try await Self.corpusResult(file: file, data: Data(contentsOf: Self.vectors.appendingPathComponent("feeds/" + file)),
                                                  serverLibrary: serverLibrary)
            var paths: [String] = []
            Self.differences("", app, android, into: &paths)
            if !paths.isEmpty { differing.append("\(file): \(paths.prefix(5).joined(separator: ", "))") }
        }
        #expect(lines.count > 2_000)
        #expect(differing.isEmpty, "\(differing.count) of \(lines.count) files differ: \(differing.prefix(20).joined(separator: "; "))")
    }
}
