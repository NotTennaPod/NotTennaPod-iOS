import Foundation

/// What a response asks of an HTTP client next, as AntennaPod's client follows it up (OkHttp 4.12.0,
/// `RetryAndFollowUpInterceptor`): a 300, 301, 302, 303, 307 or 308 with an http or https `Location` is followed; a 408
/// is asked again unless its `Retry-After` is positive, a 503 only with `Retry-After: 0`, and neither twice in a row; at
/// most `limit` follow-ups (authentication retries included, where a client makes them). The clients that loop
/// themselves use it: feeds (`FeedFetcher`), foreground downloads (`MediaDownloadTransfer`), the auxiliary client of
/// transcripts, chapters, pictures and search (`RedirectingProxyTransport`) and the proxy dialog's probe. Each keeps
/// what is its own: request scope, proxy and origin logins, byte budgets, and a download's verified range continuations.
enum HTTPFollowUp {
    /// Follow-ups allowed after the first request.
    static let limit = 20

    enum Step: Equatable, Sendable {
        /// Ask again at this address (without user, password or fragment).
        case redirect(URL)
        /// Ask the same request again.
        case retry
    }

    /// The step `status` asks for, or nil when the response is the final one. `previousStatus` is the status of the
    /// response this request followed up, if any.
    static func next(status: Int, location: String?, retryAfter: String?, responseURL: URL?, previousStatus: Int?) -> Step? {
        if status == 408 || status == 503, previousStatus != status {
            // OkHttp's retryAfter: a missing header counts as 0 for a 408 and as never for a 503; a value of zero asks again.
            let immediate = retryAfter.map { !$0.isEmpty && $0.allSatisfy { $0 == "0" } } ?? (status == 408)
            return immediate ? .retry : nil
        }
        guard [300, 301, 302, 303, 307, 308].contains(status), let location,
              let target = URL(string: location, relativeTo: responseURL)?.absoluteURL,
              ["http", "https"].contains(target.scheme?.lowercased() ?? ""),
              var parts = URLComponents(url: target, resolvingAgainstBaseURL: false) else { return nil }
        parts.user = nil; parts.password = nil; parts.fragment = nil
        return parts.url.map(Step.redirect)
    }

    /// The address a redirect leads to as OkHttp records it (`HttpUrl.resolve` keeps the `Location`'s fragment): the
    /// redirect's `target` (`next`, what is asked for) with that fragment. Only the request on the wire leaves it out;
    /// an address a client keeps or compares (a feed's permanent redirect, the sync subscription check) has it, in
    /// its encoded spelling unchanged (`HttpUrl` keeps an already encoded fragment): never decoded and encoded again.
    static func address(_ target: URL, location: String?, responseURL: URL) -> URL {
        guard let resolved = location.flatMap({ URL(string: $0, relativeTo: responseURL) }),
              let fragment = URLComponents(url: resolved, resolvingAgainstBaseURL: true)?.percentEncodedFragment,
              var parts = URLComponents(url: target, resolvingAgainstBaseURL: false) else { return target }
        parts.percentEncodedFragment = fragment
        return parts.url ?? target
    }

    /// Points `request` at a redirect's `target`: an origin's `Authorization` never follows it to another origin, and a
    /// 303 (or a 301 or 302 answering a POST) asks with GET and no body.
    static func redirect(_ request: inout URLRequest, to target: URL, status: Int, from responseURL: URL) {
        if !HTTPOrigin.matches(responseURL, target) { request.setValue(nil, forHTTPHeaderField: "Authorization") }
        if (status == 303 && request.httpMethod != "HEAD") || ([301, 302].contains(status) && request.httpMethod == "POST") {
            request.httpMethod = "GET"; request.httpBody = nil; request.httpBodyStream = nil
            for field in ["Content-Type", "Content-Length", "Transfer-Encoding"] { request.setValue(nil, forHTTPHeaderField: field) }
        }
        request.url = target
    }
}
