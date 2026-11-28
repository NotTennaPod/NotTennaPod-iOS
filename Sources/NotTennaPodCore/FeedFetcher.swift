import Foundation

public struct FeedFetchRequest: Sendable {
    public var source: String
    public var validator: String?
    public var credentials: FeedCredentials?
    public var force: Bool
    /// Remote refresh creates fallback artwork; initial online preview preserves the parsed image.
    public var generateMissingArtwork: Bool
    /// The online feed page: documents that are not feeds throw `FeedDocumentError` with the
    /// body, so websites can be searched for feed links; parser failures carry their message.
    public var classifiesDocuments: Bool
    /// A server library's fetch: the server's body limit and fetch deadline, the parse under the server's budgets, and
    /// the record-level parse (`FetchedFeed.catalog`). A standalone library's otherwise: the same parse under Android's
    /// limits (none), within the standalone parse limit.
    public var parity: Bool

    public init(source: String, validator: String? = nil, credentials: FeedCredentials? = nil, force: Bool = false,
                generateMissingArtwork: Bool = true, classifiesDocuments: Bool = false, parity: Bool = false) {
        self.source = source
        self.validator = validator
        self.credentials = credentials
        self.force = force
        self.generateMissingArtwork = generateMissingArtwork
        self.classifiesDocuments = classifiesDocuments
        self.parity = parity
    }
}

public struct FetchedFeed: Sendable, Equatable {
    public var feed: ParsedFeed
    public var source: String
    public var responseURL: URL
    public var validator: String?
    public var permanentRedirectURL: String?
    /// The parse at record level, which a server library observes and identifies items by (PROTOCOL §9.4): the parity
    /// parse's, which every fetch for a server library makes; nil for a standalone library's fetch.
    public var catalog: ServerCatalogParse? = nil
    /// The parse's digest (`FeedLibraryStore.refreshParseDigest`), made outside the store by the refresh service; nil
    /// when not made (the store then makes it).
    var parseDigest: Data? = nil
    /// Each item's `ParityItem.titleEligible`, index for index with `feed.episodes` (empty: none is): the upgrade
    /// reconciliation's evidence, never stored.
    public var titleEligible: [Bool] = []

    public var proposedSourceUpdate: String? { permanentRedirectURL ?? feed.redirectURL }

    /// The record-level parse a server library merges by; a fetch without one is refused there.
    func serverCatalog() throws -> ServerCatalogParse {
        guard let catalog else { throw ServerRecordingError.missingRecordLevelParse }
        return catalog
    }
}

public enum FeedFetchResult: Sendable, Equatable {
    case notModified
    case updated(FetchedFeed)
}

public enum FeedFetchError: Error, Sendable, Equatable, Codable {
    case malformedURL
    case unauthorized
    case forbidden
    case notFound(status: Int)
    case httpStatus(Int)
    case tooManyRedirects
    case connection
    case unknownHost
    case certificate
    case blocked
    case io(code: Int?)
    case wrongSize(expected: Int64, received: Int64)
    case unsupportedFeed
    case websiteInsteadOfFeed
    case parsing(FeedParsingError)
    case missingFeedTitle
    case missingEpisodeTitle(index: Int)
}

/// Why a feed's document could not be read. Stored in refresh-log rows (`FeedFetchError` is `Codable`), so every case
/// stays decodable: today's parse gives `malformedXML` and `limitExceeded`; the others are in rows earlier versions
/// wrote.
public enum FeedParsingError: Error, Equatable, Codable, Sendable {
    case unsupportedRoot(String)
    case unsupportedRSSVersion(String)
    case malformedXML(line: Int, column: Int)
    case invalidText
    /// Android's `XmlStreamReader` cannot read the document (an unknown declared encoding); Android then
    /// classifies it as a website.
    case unreadableEncoding(String)
    /// A hostile structure or the parse time limit; shown as a broken feed.
    case limitExceeded(String)

    /// The technical reason shown for a feed that fails in the parser (the source shows the SAX message).
    public var message: String {
        switch self {
        case .malformedXML(let line, let column): "Malformed XML at line \(line), column \(column)."
        case .invalidText: "Invalid text content"
        case .unsupportedRoot(let root): "Server returned \(root)"
        case .unsupportedRSSVersion: "Unsupported rss version"
        case .unreadableEncoding(let name): name
        case .limitExceeded(let message): message
        }
    }
}

/// Failures of the online feed page that need the document or a parse refusal's wording.
public enum FeedDocumentError: Error, Equatable, Sendable {
    /// Not a feed: a website (`root` "html", whose body the page searches for feed links) or an unsupported type (nil),
    /// with the technical reason the error dialog shows.
    case unsupported(root: String?, message: String, body: Data)
    /// A feed that then fails to parse, with its technical reason.
    case broken(message: String)

    /// The online feed page's error for a refusal by its label: Android's website and unsupported wording, or a broken
    /// feed with the refusal's readable detail.
    init(_ refusal: ParityParseError, readable detail: String, body: Data) {
        switch refusal.label {
        case "unsupported_type_html": self = .unsupported(root: "html", message: detail, body: body)
        case "unsupported_type": self = .unsupported(root: nil, message: detail, body: body)
        default: self = .broken(message: detail)
        }
    }
}

public struct FeedFetcher: Sendable {
    private let transport: any FeedHTTPTransport
    private let userAgent: String
    private let clock: @Sendable () -> Date
    private let parityDeadline: Duration
    private let standaloneParseLimit: Duration
    /// For tests: told the parse's work so far and how far its XML reader has read, each time it asks whether to stop
    /// (the first time is the signal that it has started), and once more when it ends.
    private let parseWork: (@Sendable (_ total: Int, _ tokenized: Int) -> Void)?

    /// The server's fetch bounds (`S/internal/feed/fetch.go`), a server library's fetches' too: a body of at most
    /// 64 MiB, and one deadline for the fetch and its parse (`FetchLimit`, 120 s).
    public static let serverBodyLimit = 64 << 20
    public static let serverFetchLimit = Duration.seconds(120)
    /// A standalone library's parse ends within this time; a document still unparsed by then is reported as broken
    /// instead of holding up a refresh. Real feeds parse in well under a second.
    public static let standaloneParseLimit = Duration.seconds(60)

    public init(transport: any FeedHTTPTransport = URLSessionFeedTransport(), userAgent: String = HTTPUserAgent.unversioned,
                clock: @escaping @Sendable () -> Date = { Date() }, parityDeadline: Duration = FeedFetcher.serverFetchLimit) {
        self.init(transport: transport, userAgent: userAgent, clock: clock, parityDeadline: parityDeadline,
                  standaloneParseLimit: Self.standaloneParseLimit, parseWork: nil)
    }

    init(transport: any FeedHTTPTransport = URLSessionFeedTransport(), userAgent: String = HTTPUserAgent.unversioned,
         clock: @escaping @Sendable () -> Date = { Date() }, parityDeadline: Duration = FeedFetcher.serverFetchLimit,
         standaloneParseLimit: Duration, parseWork: (@Sendable (_ total: Int, _ tokenized: Int) -> Void)? = nil) {
        self.transport = transport
        self.userAgent = userAgent
        self.clock = clock
        self.parityDeadline = parityDeadline
        self.standaloneParseLimit = standaloneParseLimit
        self.parseWork = parseWork
    }

    public func fetch(_ input: FeedFetchRequest,
                      failureDiagnostic: @escaping @Sendable (String) -> Void = { _ in }) async throws -> FeedFetchResult {
        try Task.checkCancellation()
        guard input.parity else { return try await fetchOnce(input, failureDiagnostic: failureDiagnostic) }
        // A server library's fetch and parse share the server's deadline: cancellation reaches the parse when it
        // passes, whatever the feed (Task.isCancelled alone never fires on a slow feed).
        let deadline = parityDeadline
        return try await withThrowingTaskGroup(of: FeedFetchResult?.self) { group in
            group.addTask { try await fetchOnce(input, failureDiagnostic: failureDiagnostic) }
            group.addTask {
                try await Task.sleep(for: deadline)
                return nil
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw CancellationError() }
            guard let result = first else {
                failureDiagnostic(Self.timeLimit)
                throw FeedFetchError.parsing(.limitExceeded(Self.timeLimit))
            }
            return result
        }
    }

    static let timeLimit = "time_limit: the feed was not fetched and read within 120 seconds"
    static let sizeLimit = "size_limit: the feed is larger than 64 MiB"
    /// The standalone parse limit's technical reason.
    static let parseTimeLimit = "The feed took too long to read"

    private func fetchOnce(_ input: FeedFetchRequest, failureDiagnostic: @Sendable (String) -> Void) async throws -> FeedFetchResult {
        try Task.checkCancellation()
        let original: URL
        do { original = try FeedAddress.requestURL(input.source) }
        catch { throw FeedFetchError.malformedURL }
        let credentials = credentials(for: original, fallback: input.credentials)
        guard var components = URLComponents(url: original, resolvingAgainstBaseURL: false) else {
            throw FeedFetchError.malformedURL
        }
        components.user = nil
        components.password = nil
        // The feed's address as a redirect chain records it: without a login, with its fragment in its encoded spelling
        // unchanged; only the request on the wire leaves the fragment out.
        let address = components.url ?? original
        components.fragment = nil
        guard let url = components.url else { throw FeedFetchError.malformedURL }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.httpMethod = "GET"
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        // OkHttp (Android) asks only for gzip. URLSession would otherwise advertise `br`/`deflate`, and some
        // servers answer Brotli feeds that Android never receives.
        request.setValue("gzip", forHTTPHeaderField: "Accept-Encoding")
        if original.scheme == "http" { request.setValue("1", forHTTPHeaderField: "Upgrade-Insecure-Requests") }
        if !input.force, let validator = input.validator, !validator.isEmpty {
            // HttpDownloader reads Last-Modified with DateUtils.parse.
            let now = clock()
            if let milliseconds = (try? ParityDates.parse(validator, now: Int64((now.timeIntervalSince1970 * 1_000).rounded(.down)))) ?? nil {
                if Date(timeIntervalSince1970: Double(milliseconds) / 1_000) > now.addingTimeInterval(-3 * 24 * 60 * 60) {
                    request.setValue(validator, forHTTPHeaderField: "If-Modified-Since")
                }
            } else { request.setValue(validator, forHTTPHeaderField: "If-None-Match") }
        }
        let scopedTransport = try transport.requestScope()
        let bodyLimit = input.parity ? Self.serverBodyLimit : nil
        var chain = try await followingRedirects(request, address: address, transport: scopedTransport, bodyLimit: bodyLimit,
                                                 failureDiagnostic: failureDiagnostic)
        for utf8 in [false, true] {
            guard let challenge = chain.responses.last, challenge.status == 401, let credentials,
                  HTTPOrigin.matches(url, challenge.url) else { break }
            request.url = challenge.url
            request.setValue(credentials.authorization(utf8: utf8), forHTTPHeaderField: "Authorization")
            chain = try await followingRedirects(request, address: chain.addresses.last ?? challenge.url, transport: scopedTransport,
                                                 bodyLimit: bodyLimit, failureDiagnostic: failureDiagnostic)
        }
        let responses = chain.responses
        try Task.checkCancellation()
        let response = responses.last!
        if response.status == 304 { return .notModified }
        switch response.status {
        case 200..<300: break
        case 401: throw FeedFetchError.unauthorized
        case 403: throw FeedFetchError.forbidden
        case 404, 410: throw FeedFetchError.notFound(status: response.status)
        default: throw FeedFetchError.httpStatus(response.status)
        }
        // Content-Length counts the encoded bytes; URLSession hands over the decoded body, so only an
        // unencoded (identity) body can be compared with it.
        let encoding = response.header("Content-Encoding")?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
        if encoding.isEmpty || encoding == "identity",
           let expected = FeedValueParsing.integer(response.header("Content-Length")), expected >= 0,
           Int64(response.body.count) != expected {
            throw FeedFetchError.wrongSize(expected: expected, received: Int64(response.body.count))
        }
        // One parse for every library (Android's FeedParserTask: TypeGetter, the handlers, the title checks and the
        // generated cover): a server library's under the server's budgets, within its fetch deadline (`fetch`); a
        // standalone library's under Android's limits, within the standalone parse limit.
        let deadline = input.parity ? nil : ContinuousClock.now + standaloneParseLimit
        let feed: ParityFeed
        do {
            feed = try ParityFeedParser.parseLocating(response.body, source: input.source,
                                                      now: Int64((clock().timeIntervalSince1970 * 1_000).rounded(.down)),
                                                      limits: input.parity ? .server : .device,
                                                      isCancelled: { Task.isCancelled || deadline.map { ContinuousClock.now >= $0 } == true },
                                                      work: parseWork)
        } catch is CancellationError where !Task.isCancelled && deadline != nil {
            failureDiagnostic(Self.parseTimeLimit)
            throw FeedFetchError.parsing(.limitExceeded(Self.parseTimeLimit))
        } catch let refusal as ParityRefusal {
            try Task.checkCancellation()
            // Never the parse's internal label: a refusal without a detail says where the document stops being
            // well-formed XML, or plainly that it could not be parsed.
            let readable = refusal.error.readable(location: refusal.location)
            if input.classifiesDocuments { throw FeedDocumentError(refusal.error, readable: readable.detail, body: response.body) }
            failureDiagnostic(readable.detail)
            throw readable.error
        }
        try Task.checkCancellation()
        var parsed = ParsedFeed(parity: feed)
        // Android's online feed page runs FeedHandler without FeedParserTask's generated cover.
        if !input.generateMissingArtwork, feed.imageURL == ParityFeedParser.generativeCoverPrefix + input.source { parsed.imageURL = nil }
        var fetched = FetchedFeed(feed: parsed, source: input.source, responseURL: response.url,
                                  validator: response.header("Last-Modified") ?? response.header("ETag"),
                                  permanentRedirectURL: permanentRedirect(in: chain))
        fetched.titleEligible = feed.items.map(\.titleEligible)
        if input.parity { fetched.catalog = ServerCatalogParse(parity: feed) }
        return .updated(fetched)
    }

    private func credentials(for url: URL, fallback: FeedCredentials?) -> FeedCredentials? {
        let parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
        if let user = parts?.user, !user.isEmpty || parts?.password != nil {
            guard let password = parts?.password else { return nil }
            return FeedCredentials(username: user, password: password)
        }
        guard let fallback, fallback.username?.isEmpty == false || fallback.password?.isEmpty == false else { return nil }
        return fallback
    }

    /// The responses of one request and its follow-ups, with each request's address as the chain records it
    /// (`HTTPFollowUp.address`: a redirect's `Location` fragment kept).
    private struct Chain {
        var responses: [FeedHTTPResponse] = []
        var addresses: [URL] = []
    }

    private func followingRedirects(_ initial: URLRequest, address: URL, transport: any FeedHTTPTransport, bodyLimit: Int?,
                                    failureDiagnostic: @Sendable (String) -> Void) async throws -> Chain {
        var request = initial
        var responses: [FeedHTTPResponse] = [], addresses = [address]
        while true {
            try Task.checkCancellation()
            let response: FeedHTTPResponse
            do {
                if let bodyLimit { response = try await transport.send(request, bodyLimit: bodyLimit) }
                else { response = try await transport.send(request) }
            } catch is FeedBodyLimitExceeded {
                failureDiagnostic(Self.sizeLimit)
                throw FeedFetchError.parsing(.limitExceeded(Self.sizeLimit))
            } catch {
                if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled {
                    throw CancellationError()
                }
                failureDiagnostic(error.localizedDescription)
                guard let error = error as? URLError else { throw FeedFetchError.io(code: nil) }
                switch error.code {
                case .badURL, .unsupportedURL: throw FeedFetchError.malformedURL
                case .timedOut, .cannotConnectToHost: throw FeedFetchError.connection
                case .cannotFindHost, .dnsLookupFailed: throw FeedFetchError.unknownHost
                case .serverCertificateHasBadDate, .serverCertificateUntrusted, .serverCertificateHasUnknownRoot,
                     .serverCertificateNotYetValid: throw FeedFetchError.certificate
                case .appTransportSecurityRequiresSecureConnection: throw FeedFetchError.blocked
                default: throw FeedFetchError.io(code: error.errorCode)
                }
            }
            responses.append(response)
            if response.status == 407 { throw FeedFetchError.io(code: nil) }
            guard let step = HTTPFollowUp.next(status: response.status, location: response.header("Location"),
                                               retryAfter: response.header("Retry-After"), responseURL: response.url,
                                               previousStatus: responses.dropLast().last?.status) else {
                return Chain(responses: responses, addresses: addresses)
            }
            guard responses.count <= HTTPFollowUp.limit else { throw FeedFetchError.tooManyRedirects }
            switch step {
            case .redirect(let next):
                HTTPFollowUp.redirect(&request, to: next, status: response.status, from: response.url)
                addresses.append(HTTPFollowUp.address(next, location: response.header("Location"), responseURL: response.url))
            case .retry: addresses.append(addresses[addresses.count - 1])
            }
        }
    }

    /// Android's `RedirectChecker`: the second request's address, `Location` fragment included, after a 301 or 308
    /// first response, or after an exact http-to-https upgrade.
    private func permanentRedirect(in chain: Chain) -> String? {
        guard chain.responses.count > 1, chain.addresses.count > 1 else { return nil }
        let second = chain.addresses[1].absoluteString
        if [301, 308].contains(chain.responses[0].status)
            || second == chain.addresses[0].absoluteString.replacingOccurrences(of: "http://", with: "https://") {
            return second
        }
        return nil
    }
}

extension FeedFetchError {
    /// A parse refusal as the Download log shows a parse failure: Android's label, with its detail.
    /// `location`: where the document stops being well-formed XML, for a refusal without a detail
    /// (`ParityParseError.readable`).
    init(parity error: ParityParseError, location: (line: Int, column: Int)? = nil) {
        switch error.label {
        case "unsupported_type_html": self = .websiteInsteadOfFeed
        case "unsupported_type": self = .unsupportedFeed
        default:
            switch error.detail {
            case "Feed has no title": self = .missingFeedTitle
            case "Item has no title": self = .missingEpisodeTitle(index: 0)
            case let detail?: self = .parsing(.limitExceeded(detail))
            case nil:
                if let location { self = .parsing(.malformedXML(line: location.line, column: location.column)) }
                else { self = .parsing(.limitExceeded(ParityParseError.unreadableFeed)) }
            }
        }
    }
}

extension ParityParseError {
    /// The technical detail of a refusal with neither a detail of its own nor a location.
    static let unreadableFeed = "The feed could not be parsed."

    /// A refusal as a person reads it in the Download log, never with the parse's internal label: its own detail; for
    /// one without, where the document stops being well-formed XML as the parse that refused found it ("Malformed XML at
    /// line N, column M."), else a plain sentence. No second pass reads the document.
    func readable(location: (line: Int, column: Int)?) -> (error: FeedFetchError, detail: String) {
        if let detail, !detail.isEmpty { return (FeedFetchError(parity: self), detail) }
        let error = FeedFetchError(parity: self, location: location)
        guard let location else { return (error, Self.unreadableFeed) }
        return (error, FeedParsingError.malformedXML(line: location.line, column: location.column).message)
    }
}
