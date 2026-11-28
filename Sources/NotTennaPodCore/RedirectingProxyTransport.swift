import Foundation

/// Redirects and retries follow AntennaPod's client (`HTTPFollowUp`). Redirect handling remains outside the native session so every hop selects
/// the appropriate forward HTTP or HTTPS CONNECT configuration. Origin secrets
/// cannot be restored after a cross-origin hop, including a return to the origin. A bounded call has one budget
/// (`FeedTransferBudget`), which every hop and proxy-login retry draws on.
public struct RedirectingProxyTransport: FeedHTTPTransport {
    private let transport: any FeedHTTPTransport
    public init(transport: any FeedHTTPTransport) { self.transport = transport }
    public func send(_ input: URLRequest) async throws -> FeedHTTPResponse {
        try await send(input, limit: nil)
    }

    public func send(_ input: URLRequest, bodyLimit: Int) async throws -> FeedHTTPResponse {
        try await send(input, limit: FeedTransferBudget(limit: bodyLimit))
    }

    public func send(_ input: URLRequest, bodyLimit: Int, completeAfter: @escaping @Sendable (Int) -> Int?) async throws -> FeedHTTPResponse {
        try await send(input, limit: FeedTransferBudget(limit: bodyLimit), completeAfter: completeAfter)
    }

    public func send(_ input: URLRequest, budget: FeedTransferBudget, completeAfter: (@Sendable (Int) -> Int?)?) async throws -> FeedHTTPResponse {
        try await send(input, limit: budget, completeAfter: completeAfter)
    }

    private func send(_ input: URLRequest, limit budget: FeedTransferBudget?, completeAfter: (@Sendable (Int) -> Int?)? = nil) async throws -> FeedHTTPResponse {
        let transport = try transport.requestScope()
        var request = input
        var previousStatus: Int?
        for count in 0...HTTPFollowUp.limit {
            try Task.checkCancellation()
            let response: FeedHTTPResponse
            if let budget { response = try await transport.send(request, budget: budget, completeAfter: completeAfter) }
            else { response = try await transport.send(request) }
            guard let step = HTTPFollowUp.next(status: response.status, location: response.header("Location"),
                                               retryAfter: response.header("Retry-After"), responseURL: response.url,
                                               previousStatus: previousStatus) else { return response }
            guard count < HTTPFollowUp.limit else { throw URLError(.httpTooManyRedirects) }
            previousStatus = response.status
            if case .redirect(let next) = step { HTTPFollowUp.redirect(&request, to: next, status: response.status, from: response.url) }
        }
        throw URLError(.httpTooManyRedirects)
    }
}
