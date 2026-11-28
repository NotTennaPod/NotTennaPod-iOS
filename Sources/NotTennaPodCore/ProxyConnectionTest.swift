import Foundation

/// The dialog's HEAD probe has its own transport; testing never changes the
/// saved configuration or the requests already owned by the application.
public struct ProxyConnectionTest: Sendable {
    private let endpoint: URL
    private let makeTransport: @Sendable (PodcastProxy) throws -> any FeedHTTPTransport
    public init(endpoint: URL = URL(string: "https://www.example.com")!,
                makeTransport: @escaping @Sendable (PodcastProxy) throws -> any FeedHTTPTransport = { try URLSessionFeedTransport(proxy: $0) }) {
        self.endpoint = endpoint; self.makeTransport = makeTransport
    }
    public func run(_ proxy: PodcastProxy) async throws {
        let transport = try makeTransport(proxy)
        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.httpMethod = "HEAD"
        request.setValue(HTTPUserAgent.proxyTest, forHTTPHeaderField: "User-Agent")
        var previousStatus: Int?
        for count in 0...HTTPFollowUp.limit {
            try Task.checkCancellation()
            let response = try await transport.send(request)
            if (200..<300).contains(response.status) { return }
            guard let step = HTTPFollowUp.next(status: response.status, location: response.header("Location"),
                                               retryAfter: response.header("Retry-After"), responseURL: response.url,
                                               previousStatus: previousStatus) else { throw Failure.status(response.status) }
            guard count < HTTPFollowUp.limit else { throw URLError(.httpTooManyRedirects) }
            previousStatus = response.status
            if case .redirect(let next) = step { HTTPFollowUp.redirect(&request, to: next, status: response.status, from: response.url) }
        }
    }
    public enum Failure: Error, LocalizedError { case status(Int)
        public var errorDescription: String? {
            switch self { case .status(let code): HTTPURLResponse.localizedString(forStatusCode: code) }
        }
    }
}
