import Foundation

/// A small remote document (a transcript, an external chapter list) fetched as AntennaPod fetches it: the app's
/// User-Agent, past any HTTP cache (`no-cache`), under the auxiliary network admission ("Cover images", or an
/// unrestricted network; `AuxiliaryNetworkAdmission`) and its byte budget, one budget across redirects and proxy-login
/// retries. Each address's budget outcome is kept for the session: over the restricted budget it waits for an
/// unrestricted network (no permission releases it); over the unrestricted budget it is not fetched again. Nothing is
/// cached for a refusal or a denial; an answer is cached unless it says `no-store`. The loaders keep their own
/// parsing, results and what they cache.
actor AuxiliaryMetadataFetch {
    enum Outcome: Sendable {
        case fetched(FeedHTTPResponse)
        /// Not fetched now; the condition it waits for.
        case deferred(AuxiliaryNetworkAdmission.Wake)
        /// Over the unrestricted budget, now or earlier this session.
        case refused
    }

    nonisolated let admission: AuxiliaryNetworkAdmission
    private let transport: RedirectingProxyTransport
    private nonisolated let cache: URLCache
    private nonisolated let userAgent: String
    /// Over the restricted budget: these wait for an unrestricted network.
    private var awaitingUnrestricted: Set<String> = []
    /// Over the unrestricted budget: not fetched again this session.
    private var refused: Set<String> = []

    init(transport: any FeedHTTPTransport, cache: URLCache, userAgent: String, admission: AuxiliaryNetworkAdmission) {
        self.transport = RedirectingProxyTransport(transport: transport)
        self.cache = cache; self.userAgent = userAgent; self.admission = admission
    }

    /// The request for an address: `http` or `https` with a host, else nil.
    nonisolated func request(_ address: String) -> URLRequest? {
        guard let url = URL(string: address), ["https", "http"].contains(url.scheme?.lowercased() ?? ""), url.host != nil else { return nil }
        var request = URLRequest(url: url)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.cachePolicy = .reloadIgnoringLocalCacheData
        return request
    }

    /// A cached answer to `request`, if it was a success.
    nonisolated func cached(_ request: URLRequest) -> (body: Data, contentType: String?)? {
        guard let cached = cache.cachedResponse(for: request), let response = cached.response as? HTTPURLResponse,
              (200..<300).contains(response.statusCode) else { return nil }
        return (cached.data, response.value(forHTTPHeaderField: "Content-Type"))
    }

    /// Keeps `response` as the answer to `request`, unless it says `no-store`.
    nonisolated func store(_ response: FeedHTTPResponse, for request: URLRequest) {
        guard !(response.header("Cache-Control") ?? "").lowercased().contains("no-store"),
              let http = HTTPURLResponse(url: response.url, statusCode: response.status, httpVersion: "HTTP/1.1",
                                         headerFields: response.headers) else { return }
        var key = request
        key.setValue(nil, forHTTPHeaderField: "Cache-Control")
        key.allowsExpensiveNetworkAccess = true; key.allowsConstrainedNetworkAccess = true
        cache.storeCachedResponse(CachedURLResponse(response: http, data: response.body), for: key)
    }

    /// The document at `key` when the admission lets it be fetched now. A network change that ends an admitted fetch is
    /// a denial (`DownloadNetworkInterruption`), never a result.
    func fetch(_ request: URLRequest, key: String) async throws -> Outcome {
        if refused.contains(key) { return .refused }
        if awaitingUnrestricted.contains(key) {
            guard let state = try await admission.allowance(.smallMetadata), !state.restricted else { return .deferred(.unrestricted) }
            awaitingUnrestricted.remove(key)
        }
        guard let allowance = try await admission.allowance(.smallMetadata) else { return .deferred(.permitted(.smallMetadata)) }
        var constrained = request
        allowance.constrain(&constrained)
        do {
            return .fetched(try await admission.perform(allowance) { [transport, constrained] in
                try await Self.send(constrained, through: transport, bytes: allowance.bytes)
            })
        } catch is DownloadNetworkInterruption {
            return .deferred(.permitted(.smallMetadata))
        } catch is FeedBodyLimitExceeded {
            return overBudget(key, restricted: allowance.restricted)
        }
    }

    /// The document at `key` under a download's own network constraint (a Wi-Fi-only download never fetches over
    /// mobile data) and the budget of the network it runs on, with the same budget memory.
    func fetch(_ request: URLRequest, key: String, under constraint: DownloadNetworkConstraint,
               network: DownloadNetworkMonitor) async throws -> Outcome {
        let restricted = network.current.map { !$0.connected || $0.restricted } ?? true
        let bytes = restricted ? AuxiliaryNetworkAdmission.restrictedByteLimit : AuxiliaryNetworkAdmission.smallMetadataByteLimit
        if refused.contains(key) { return .refused }
        if awaitingUnrestricted.contains(key) {
            if restricted { return .deferred(.unrestricted) }
            awaitingUnrestricted.remove(key)
        }
        var constrained = request
        AuxiliaryNetworkAdmission.Allowance(bytes: bytes, restricted: restricted, pathLocked: constraint == .unmetered).constrain(&constrained)
        do {
            return .fetched(try await network.perform(under: constraint) { [transport, constrained] in
                try await Self.send(constrained, through: transport, bytes: bytes)
            })
        } catch is FeedBodyLimitExceeded {
            return overBudget(key, restricted: restricted)
        }
    }

    private func overBudget(_ key: String, restricted: Bool) -> Outcome {
        if restricted { awaitingUnrestricted.insert(key); return .deferred(.unrestricted) }
        refused.insert(key); return .refused
    }

    private static func send(_ base: URLRequest, through transport: RedirectingProxyTransport, bytes: Int) async throws -> FeedHTTPResponse {
        try Task.checkCancellation()
        var request = base
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        let response = try await transport.send(request, bodyLimit: bytes)
        try Task.checkCancellation()
        return response
    }

    /// The document's text: UTF-16 by its byte-order mark, ISO-8859-1 when the `charset` says so, else UTF-8 without
    /// a leading byte-order mark.
    static func text(_ data: Data, contentType: String?) -> String? {
        if data.starts(with: [0xFF, 0xFE]) { return String(data: data.dropFirst(2), encoding: .utf16LittleEndian) }
        if data.starts(with: [0xFE, 0xFF]) { return String(data: data.dropFirst(2), encoding: .utf16BigEndian) }
        let charset = contentType?.split(separator: ";").dropFirst().map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            .first { $0.hasPrefix("charset=") }?.dropFirst(8).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        let encoding: String.Encoding = ["iso-8859-1", "latin1"].contains(charset ?? "") ? .isoLatin1 : .utf8
        guard var text = String(data: data, encoding: encoding) else { return nil }
        if text.first == "\u{FEFF}" { text.removeFirst() }
        return text
    }
}
