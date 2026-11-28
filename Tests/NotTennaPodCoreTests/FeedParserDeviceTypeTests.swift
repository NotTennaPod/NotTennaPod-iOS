import Foundation
import Synchronization
import Testing
@testable import NotTennaPodCore

/// What Android AntennaPod 3.12.1 does, on the device, with a downloaded document whose first content is text
/// rather than a tag: its TypeGetter cannot read it as XML, and jsoup (which always builds an `<html>` root) names it
/// a website, "Server returned html". Only a document with no content at all is an unknown type. The expected outcome
/// is read from the shared feed vectors (`vectors/feeds/expected.jsonl`, Android's own classes run on the emulator),
/// which the server's parse and the phone's parity parse follow.
struct FeedParserDeviceTypeTests {
    private struct Transport: FeedHTTPTransport {
        let body: Data
        func send(_ request: URLRequest) async throws -> FeedHTTPResponse {
            FeedHTTPResponse(url: request.url ?? URL(fileURLWithPath: "/"), status: 200, body: body)
        }
    }

    static func deviceRow(_ file: String) throws -> ContractJSON {
        let lines = try String(contentsOf: ContractVectorTests.directory.appendingPathComponent("feeds/expected.jsonl"), encoding: .utf8)
            .split(separator: "\n")
        // Only the row of this file is decoded (the corpus has 2,115).
        for line in lines where line.contains("\"file\":\"\(file)\"") {
            let row = try ContractJSON.decode(String(line))
            if row["file"]?.stringValue == file { return try #require(row["result"]) }
        }
        Issue.record("no device row for \(file)")
        return .null
    }

    /// Plain text, JSON, text before the root and a document whose declared encoding makes it unreadable text: the
    /// Download log shows a website with Android's technical reason, and Add podcast treats the page as a website.
    @Test(arguments: ["hostile-plain-text.xml", "hostile-json.xml", "hostile-garbage-before-root.xml",
                      "hostile-utf16-declared-utf8-bytes.xml", "ios-reject-not-xml.xml"])
    func textBeforeTheFirstTagIsAWebsiteAsOnTheDevice(file: String) async throws {
        let device = try Self.deviceRow(file)
        #expect(device["error"] == "unsupported_type_html" && device["detail"] == "Server returned html", "the device's outcome")
        let data = try Data(contentsOf: ContractVectorTests.directory.appendingPathComponent("feeds/" + file))

        // A refresh: the Download log's label and technical reason.
        let diagnostic = Mutex<String?>(nil)
        var refresh: FeedFetchError?
        do {
            _ = try await FeedFetcher(transport: Transport(body: data))
                .fetch(FeedFetchRequest(source: "https://feeds.example.invalid/" + file)) { message in diagnostic.withLock { $0 = message } }
        } catch let error as FeedFetchError { refresh = error }
        #expect(refresh == .websiteInsteadOfFeed, "\(file): refresh failed with \(String(describing: refresh))")
        #expect(diagnostic.withLock { $0 } == "Server returned html", "\(file): technical reason")

        // Add podcast: the page is a website (searched for feed links, then the website wording), not a broken feed.
        #expect(await Self.previewError(data) == .unsupported(root: "html", message: "Server returned html", body: data), "\(file)")
    }

    /// The boundary: a document with no content (empty, whitespace, a comment or a declaration only) stays an unknown
    /// type, as on the device.
    @Test(arguments: ["hostile-empty.xml", "hostile-whitespace.xml", "hostile-comment-only.xml", "hostile-declaration-only.xml"])
    func aDocumentWithoutContentStaysAnUnknownType(file: String) async throws {
        let device = try Self.deviceRow(file)
        #expect(device["error"] == "unsupported_type", "the device's outcome")
        let data = try Data(contentsOf: ContractVectorTests.directory.appendingPathComponent("feeds/" + file))
        #expect(await Self.previewError(data) == .unsupported(root: nil, message: Self.unknownTypeMessage, body: data), "\(file)")
        #expect(await Self.refreshKind(data) == .unknownType, "\(file)")
    }

    /// TypeGetter's technical reasons (UnsupportedFeedtypeException's messages).
    static let unknownTypeMessage = "Unknown problem when trying to determine feed type"
    static let unsupportedVersionMessage = "Unsupported rss version"

    /// A document's start as TypeGetter decides it.
    enum Kind: String, CaseIterable { case feed, website, unknownType, unsupportedVersion }

    /// The Add podcast preview's refusal of a document (nil: it read a feed, or a feed it then could not parse).
    static func previewError(_ data: Data) async -> FeedDocumentError? {
        do {
            _ = try await FeedFetcher(transport: Transport(body: data))
                .fetch(FeedFetchRequest(source: "https://feeds.example.invalid/boundary", classifiesDocuments: true))
            return nil
        } catch let error as FeedDocumentError {
            if case .broken = error { return nil }
            return error
        } catch { return nil }
    }

    /// The preview's outcome as a kind.
    static func previewKind(_ data: Data) async -> Kind {
        guard case .unsupported(let root, let message, _)? = await previewError(data) else { return .feed }
        return root == "html" ? .website : message == unsupportedVersionMessage ? .unsupportedVersion : .unknownType
    }

    /// A standalone refresh's outcome as a kind: its Download log label, and the technical reason for an unsupported type.
    static func refreshKind(_ data: Data) async -> Kind {
        let diagnostic = Mutex<String?>(nil)
        do {
            _ = try await FeedFetcher(transport: Transport(body: data))
                .fetch(FeedFetchRequest(source: "https://feeds.example.invalid/boundary")) { message in diagnostic.withLock { $0 = message } }
            return .feed
        } catch FeedFetchError.websiteInsteadOfFeed {
            return .website
        } catch FeedFetchError.unsupportedFeed {
            return diagnostic.withLock { $0 } == unsupportedVersionMessage ? .unsupportedVersion : .unknownType
        } catch { return .feed }  // TypeGetter accepted it; the feed parser refused it later
    }

    /// The parity parse's TypeGetter, which passes every device vector: its refusal label, or a feed when it read on.
    static func parityKind(_ data: Data) -> Kind {
        do {
            _ = try ParityFeedParser.parse(data, source: "https://feeds.example.invalid/boundary", now: 1_791_227_192_000)
            return .feed
        } catch let error as ParityParseError {
            if error.label == "unsupported_type_html" { return .website }
            if error.label == "unsupported_type" {
                return error.detail == unsupportedVersionMessage ? .unsupportedVersion : .unknownType
            }
            return .feed  // TypeGetter accepted it; the feed parser refused it later
        } catch { return .feed }
    }

    static let feedBody = "<channel><title>T</title></channel></rss>"

    /// The start of a document, malformed, truncated or unusual, before its first tag: the outcome Android's pull
    /// parser gives (markup it can read is skipped, a start tag decides, the end is an unknown type, anything it cannot
    /// read is a website). Each is Android's own verdict on the emulator: the documents are in the shared feed corpus
    /// as `rule-b01-…` to `rule-b25-…`, in this order. Checked against the parse, a standalone refresh and the Add
    /// podcast preview.
    static let boundaries: [(name: String, document: String, kind: Kind)] = [
        ("declaration then feed", "<?xml version=\"1.0\"?>\n<rss version=\"2.0\">" + feedBody, .feed),
        ("declaration only", "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n", .unknownType),
        ("white space only, no-break space included", " \n\t\u{00A0}\r\n", .website),
        ("unterminated comment", "<?xml version=\"1.0\"?><!-- never closed <rss version=\"2.0\">", .website),
        ("double hyphen inside a comment", "<!-- a -- b --><rss version=\"2.0\">" + feedBody, .website),
        ("comment then feed", "<!-- a - b --><rss version=\"2.0\">" + feedBody, .feed),
        ("quoted bracket in the internal subset", "<!DOCTYPE rss [<!ENTITY a \"x]>\">]><rss version=\"2.0\">" + feedBody, .feed),
        ("quoted angle bracket and comment in the internal subset",
         "<!DOCTYPE rss [<!ENTITY a 'y>z'><!-- ] > -->]><rss version=\"2.0\">" + feedBody, .feed),
        ("public doctype", "<!DOCTYPE rss PUBLIC \"-//Netscape Communications//DTD RSS 0.91//EN\" \"http://my.netscape.com/publish/formats/rss-0.91.dtd\"><rss version=\"0.91\">" + feedBody, .feed),
        ("truncated internal subset", "<!DOCTYPE rss [<!ENTITY a \"x\">", .website),
        ("end tag before the root", "</x><rss version=\"2.0\">" + feedBody, .website),
        ("blank CDATA before the root", "<![CDATA[ \n ]]><rss version=\"2.0\">" + feedBody, .website),
        ("CDATA with text before the root", "<![CDATA[x]]><rss version=\"2.0\">" + feedBody, .website),
        ("reference before the root", "&amp;<rss version=\"2.0\">" + feedBody, .website),
        ("processing instruction then feed", "<?pi data?><rss version=\"2.0\">" + feedBody, .feed),
        ("processing instruction without a target", "<? ?><rss version=\"2.0\">" + feedBody, .feed),
        ("empty brackets", "<>", .website),
        ("space after the bracket", "< rss version=\"2.0\">" + feedBody, .website),
        ("digit after the bracket", "<1rss>", .website),
        ("unquoted attribute value", "<rss version=2.0>" + feedBody, .website),
        ("truncated start tag", "<rss version=\"2.0\"", .website),
        ("attributes without white space between them", "<rss version=\"2.0\"xmlns:x=\"https://example.invalid/x\">" + feedBody, .feed),
        ("unsupported version", "<rss version=\"3.0\">" + feedBody, .unsupportedVersion),
        ("Atom", "<feed xmlns=\"http://www.w3.org/2005/Atom\"><title>T</title></feed>", .feed),
        ("HTML doctype", "<!DOCTYPE html><html><head><title>Site</title></head></html>", .website),
    ]

    @Test func prologBoundariesAreReadAsTheDevicesPullParserReadsThem() async {
        for boundary in Self.boundaries {
            let data = Data(boundary.document.utf8)
            #expect(Self.parityKind(data) == boundary.kind, "\(boundary.name): the parse")
            #expect(await Self.refreshKind(data) == boundary.kind, "\(boundary.name): a refresh")
            #expect(await Self.previewKind(data) == boundary.kind, "\(boundary.name): the preview")
        }
        #expect(Set(Self.boundaries.map(\.kind)) == Set(Kind.allCases))
    }

    /// Valid feeds whose root tag has names outside ASCII: XML's name characters (the middle dot, letters with
    /// diacritics, combining marks) in an attribute and in a namespace prefix. They stay feeds: classified as one, opened
    /// by the Add podcast preview and read by the parse.
    static let validNames: [(name: String, document: String)] = [
        ("middle dot in an attribute name", "<rss version='2.0' data\u{00B7}x='v'><channel><title>T</title></channel></rss>"),
        ("middle dot in a namespace prefix",
         "<rss version='2.0' xmlns:a\u{00B7}b='https://example.invalid/ns' a\u{00B7}b:x='1'><channel><title>T</title></channel></rss>"),
        ("letters with diacritics and a combining mark", "<rss version=\"2.0\" d\u{00E9}j\u{00E0}=\"1\" e\u{0301}x=\"2\">" + feedBody),
    ]

    @Test func validNonASCIINamesStayFeeds() async throws {
        for valid in Self.validNames {
            let data = Data(valid.document.utf8)
            #expect(Self.parityKind(data) == .feed, "\(valid.name): the parse")
            #expect(await Self.refreshKind(data) == .feed, "\(valid.name): a refresh")
            #expect((try? ParityFeedParser.parse(data, source: "https://feeds.example.invalid/names", now: 1_791_227_192_000)) != nil,
                    "\(valid.name): the parity parse reads it")
            do {
                let preview = try await FeedFetcher(transport: Transport(body: data))
                    .fetch(FeedFetchRequest(source: "https://feeds.example.invalid/names", classifiesDocuments: true))
                guard case .updated(let fetched) = preview else { Issue.record("\(valid.name): not updated"); continue }
                #expect(fetched.feed.title == "T", "\(valid.name)")
            } catch { Issue.record("\(valid.name): the preview refused it: \(error)") }
        }
    }
}
