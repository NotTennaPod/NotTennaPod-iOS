import Foundation

/// What a sync request can answer besides success (PROTOCOL §10, §6.4).
public enum ServerExchangeError: Error, Equatable, Sendable, CustomStringConvertible {
    /// No connection: no network, the host is unknown or refused the connection.
    case unreachable
    /// The server (or the path to it) took the request and gave no answer in time: it may still be working on it.
    case timedOut
    /// An answer that is not a NotTennaPod server's (not protocol JSON).
    case notAServer
    /// An error body `{error, message, retry_after?, missing?}` with its HTTP status.
    case server(status: Int, code: String, retryAfter: Int?)
    /// No usable token: sync waits for the person to sign in again (PROTOCOL §15.4).
    case noToken
    /// The network may not be used for sync now: mobile data while the "Synchronization" mobile-data preference does
    /// not allow it. Nothing was sent; sync waits for a permitted network.
    case networkNotPermitted

    public var description: String {
        switch self {
        case .unreachable: "the server is unreachable"
        case .timedOut: "the server did not answer in time"
        case .notAServer: "not a NotTennaPod server's answer"
        case .server(let status, let code, _): "HTTP \(status) \(code)"
        case .noToken: "no token"
        case .networkNotPermitted: "the network may not be used for sync now"
        }
    }

    public var code: String? { if case .server(_, let code, _) = self { code } else { nil } }
    public var status: Int? { if case .server(let status, _, _) = self { status } else { nil } }
    public var retryAfter: Int? { if case .server(_, _, let wait) = self { wait } else { nil } }
}

/// The exchange's requests (PROTOCOL §6.8): `POST /v1/push`, `POST /v1/pull`, `POST /v1/snapshot` and
/// `GET /v1/secrets/{id}`, each with the current installation's token. The account client and token
/// store are adapted to it; tests give it a server process directly.
public protocol ServerExchangeTransport: Sendable {
    /// Sends a protocol request (`body` canonical JSON, or no body for GET) and returns the decoded answer. Throws
    /// `ServerExchangeError` for anything else.
    func send(_ method: String, _ path: String, body: ContractJSON?) async throws -> ContractJSON
    /// Why a whole-library download may not use the network now (nil: it may, or the transport cannot tell).
    func bulkWaitReason() async -> ServerNetworkWait?
}

extension ServerExchangeTransport {
    public func bulkWaitReason() async -> ServerNetworkWait? { nil }
    func push(_ body: ContractJSON) async throws -> ContractJSON { try await send("POST", "v1/push", body: body) }
    func pull(_ body: ContractJSON) async throws -> ContractJSON { try await send("POST", "v1/pull", body: body) }
    func snapshot(_ body: ContractJSON) async throws -> ContractJSON { try await send("POST", "v1/snapshot", body: body) }
    func secret(_ id: String) async throws -> ContractJSON { try await send("GET", "v1/secrets/\(id)", body: nil) }
}

/// The app's transport: HTTP through the synchronization transport (so proxy settings apply as for gpodder.net),
/// with `NotTennaPod-Protocol: 1` and the token the provider gives at each request. Bodies are never logged.
public struct HTTPServerExchangeTransport: ServerExchangeTransport {
    /// How long a request waits for the server's answer (and between parts of it). Every sync write is answered within
    /// 20 seconds, with `server_busy` when its work goes on (PROTOCOL §6.4), so a working server always answers in time;
    /// the transport given must use it too (`URLSessionSynchronizationTransport(requestTimeout:)`).
    public static let requestTimeout: TimeInterval = 60
    public let base: URL
    private let transport: any SynchronizationHTTPTransport
    private let token: @Sendable () async throws -> String?
    private let userAgent: String
    private let network: (any ServerSyncNetworkGate)?

    /// `network`: every request first checks that sync may use the network now, and asks the system not to use an
    /// expensive (mobile) network unless the "Synchronization" mobile-data preference allows it.
    public init(base: URL, transport: any SynchronizationHTTPTransport = URLSessionSynchronizationTransport(requestTimeout: Self.requestTimeout),
                userAgent: String = HTTPUserAgent.unversioned, network: (any ServerSyncNetworkGate)? = nil,
                token: @escaping @Sendable () async throws -> String?) {
        self.base = base; self.transport = transport; self.token = token; self.userAgent = userAgent; self.network = network
    }

    public func send(_ method: String, _ path: String, body: ContractJSON?) async throws -> ContractJSON {
        // A snapshot page (a whole library, hundreds of megabytes) is bulk work: Low Data Mode counts as mobile data for
        // it, and each page asks the system again, so a network change during the download refuses the next page.
        let bulk = Self.isBulk(path, body)
        if let network, bulk ? await !network.permittedForBulk() : await !network.permitted() { throw ServerExchangeError.networkNotPermitted }
        guard let token = try await token() else { throw ServerExchangeError.noToken }
        var request = URLRequest(url: base.appendingPathComponent(path), cachePolicy: .reloadIgnoringLocalAndRemoteCacheData,
                                 timeoutInterval: Self.requestTimeout)
        if let network {
            let mobile = await network.allowsMobile()
            request.allowsExpensiveNetworkAccess = mobile
            if bulk { request.allowsConstrainedNetworkAccess = mobile }
        }
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("1", forHTTPHeaderField: "NotTennaPod-Protocol")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        if method == "GET" { request.setValue("no-store", forHTTPHeaderField: "Cache-Control") }
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try body.canonicalData()
        }
        let response: SynchronizationHTTPResponse
        do { response = try await transport.send(request) }
        catch is CancellationError { throw CancellationError() }
        catch {
            try Task.checkCancellation()
            throw (error as? URLError)?.code == .timedOut ? ServerExchangeError.timedOut : ServerExchangeError.unreachable
        }
        // The logout cut-off (PROTOCOL §15.4): a response that arrives after the exchange was stopped
        // is discarded without anything being written, so a change whose answer is lost stays unconfirmed.
        try Task.checkCancellation()
        return try Self.decode(status: response.status, body: response.body)
    }

    public func bulkWaitReason() async -> ServerNetworkWait? { await network?.bulkWaitReason() }

    /// A snapshot request for pages (not a recovery's one-item opening).
    static func isBulk(_ path: String, _ body: ContractJSON?) -> Bool {
        path == "v1/snapshot" && body?["limit"]?.integerValue != 1
    }

    /// A 2xx protocol JSON object, or the error its body names.
    static func decode(status: Int, body: Data) throws -> ContractJSON {
        let decoded = try? ContractJSON.decode(body)
        guard (200..<300).contains(status) else {
            // A proxy in front of the server (`tailscale serve`, a reverse proxy) that gave up waiting for it.
            if status == 504, decoded?["error"] == nil { throw ServerExchangeError.timedOut }
            guard let code = decoded?["error"]?.stringValue else { throw ServerExchangeError.notAServer }
            throw ServerExchangeError.server(status: status, code: code,
                                             retryAfter: decoded?["retry_after"]?.integerValue.map { Int(clamping: $0) })
        }
        guard let decoded, decoded.objectValue != nil else { throw ServerExchangeError.notAServer }
        return decoded
    }
}
