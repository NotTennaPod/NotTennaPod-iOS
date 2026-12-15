import Foundation
import Synchronization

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
    /// `410 history_expired` (PROTOCOL §17.9): a checked request of a library away longer than the server's window. The
    /// library reconnects by itself.
    case historyExpired(ServerHistoryExpired)
    /// `409 lineage_unknown` (PROTOCOL §6.3): the account's log is not this library's; a protocol-2 server names the account's
    /// current library (PROTOCOL §17.16).
    case lineageUnknown(ServerAccountLibrary?)

    public var description: String {
        switch self {
        case .unreachable: "the server is unreachable"
        case .timedOut: "the server did not answer in time"
        case .notAServer: "not a NotTennaPod server's answer"
        case .server(let status, let code, _): "HTTP \(status) \(code)"
        case .noToken: "no token"
        case .networkNotPermitted: "the network may not be used for sync now"
        case .historyExpired(let expired): "HTTP 410 history_expired \(expired.reason.rawValue)"
        case .lineageUnknown: "HTTP 409 lineage_unknown"
        }
    }

    /// `503 server_busy` answered to a recovering device's catch-up while the server derives its recovered changes, with its
    /// progress (PROTOCOL §17.10, §17.11): a busy server that is working for this device.
    public static let deriving = "server_busy_deriving"

    public var code: String? {
        switch self {
        case .server(_, let code, _): code
        case .historyExpired: "history_expired"
        case .lineageUnknown: "lineage_unknown"
        default: nil
        }
    }
    public var status: Int? {
        switch self {
        case .server(let status, _, _): status
        case .historyExpired: 410
        case .lineageUnknown: 409
        default: nil
        }
    }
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
    /// The protocol version the requests carry (PROTOCOL §17.1): the highest both this app and the server speak.
    func protocolVersion() async throws -> Int
}

extension ServerExchangeTransport {
    public func bulkWaitReason() async -> ServerNetworkWait? { nil }
    public func protocolVersion() async throws -> Int { 1 }
    func push(_ body: ContractJSON) async throws -> ContractJSON { try await send("POST", "v1/push", body: body) }
    func pull(_ body: ContractJSON) async throws -> ContractJSON { try await waitingOut { try await send("POST", "v1/pull", body: body) } }
    /// A protocol-2 snapshot whose view the server is still building answers `202` (PROTOCOL §17.11).
    func snapshot(_ body: ContractJSON) async throws -> ContractJSON { try await waitingOut { try await send("POST", "v1/snapshot", body: body) } }

    /// A recovery request (`POST /v1/sync/recovery/<step>`, PROTOCOL §6.11, §17.14): one the server answers `server_busy` while
    /// it derives the account's recovered changes (seconds) is waited out too.
    func recovery(_ step: String, body: ContractJSON) async throws -> ContractJSON {
        try await waitingOut(busy: true) { try await send("POST", "v1/sync/recovery/\(step)", body: body) }
    }

    /// Work the server is doing for this very request is waited for as a slow answer is: a protocol-2 snapshot's view being
    /// built (`202`, PROTOCOL §17.11), a recovering device's catch-up while the server derives its recovered changes
    /// (`503 server_busy {derivation}`, PROTOCOL §17.10), and with `busy` any `server_busy`. The same request is repeated after
    /// each `retry_after`, exactly (PROTOCOL §17.20), up to a minute; then the server counts as busy (the exchange comes back
    /// later, nothing failed).
    private func waitingOut(busy: Bool = false, _ request: () async throws -> ContractJSON) async throws -> ContractJSON {
        var waited = 0
        while true {
            do { return try await request() }
            catch let error as ServerExchangeError where (error.status == 202 || error.code == ServerExchangeError.deriving
                                                         || busy && error.code == "server_busy" && error.retryAfter != nil) && waited < Self.snapshotBuildWait {
                let wait = max(1, error.retryAfter ?? 1)
                waited += wait
                try await Task.sleep(for: .seconds(wait))
            }
        }
    }

    /// How long a snapshot request waits for the server to build its view, in seconds (the client's answer wait, §17.20).
    static var snapshotBuildWait: Int { 60 }
    func secret(_ id: String) async throws -> ContractJSON { try await send("GET", "v1/secrets/\(id)", body: nil) }
}

/// The app's transport: HTTP through the synchronization transport (so proxy settings apply as for gpodder.net),
/// with the token the provider gives at each request and `NotTennaPod-Protocol` naming the version both sides speak: asked
/// with `GET /v1/info` before the first request that needs it (whoever sends it: the exchange, a first attachment's snapshot
/// or its catch-up), and again after the server refused a request's version (`426`, after an update of either side). Bodies are never logged.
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
    /// The version both sides speak; nil until asked.
    private final class Negotiated: Sendable { let version = Mutex<Int?>(nil) }
    private let negotiated = Negotiated()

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
        // `GET /v1/info` needs no login: a library waiting for one still learns the server's version.
        let token = path == "v1/info" ? nil : try await token()
        guard token != nil || path == "v1/info" else { throw ServerExchangeError.noToken }
        var request = URLRequest(url: base.appendingPathComponent(path), cachePolicy: .reloadIgnoringLocalAndRemoteCacheData,
                                 timeoutInterval: Self.requestTimeout)
        if let network {
            let mobile = await network.allowsMobile()
            request.allowsExpensiveNetworkAccess = mobile
            if bulk { request.allowsConstrainedNetworkAccess = mobile }
        }
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        // Every request but the question itself carries the version both sides speak, asked first when not known.
        let version = path == "v1/info" ? negotiated.version.withLock { $0 } ?? 1 : try await protocolVersion()
        request.setValue(String(version), forHTTPHeaderField: "NotTennaPod-Protocol")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        if let token { request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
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
        // The server refused this version (one side was updated): the next request asks again.
        if response.status == 426 { negotiated.version.withLock { $0 = nil } }
        return try Self.decode(status: response.status, body: response.body)
    }

    public func bulkWaitReason() async -> ServerNetworkWait? { await network?.bulkWaitReason() }

    public func protocolVersion() async throws -> Int {
        if let known = negotiated.version.withLock({ $0 }) { return known }
        let info = try await send("GET", "v1/info", body: nil)
        guard let range = ServerClient.protocolRange(info) else { throw ServerExchangeError.notAServer }
        // None in common: the version of this app nearest the server's, which the server refuses (`426`), and the version pause
        // names the side that needs updating.
        let version = ServerClient.commonVersion(range)
            ?? (range.upperBound < ServerClient.protocolVersions.lowerBound ? ServerClient.protocolVersions.lowerBound : ServerClient.protocolVersions.upperBound)
        negotiated.version.withLock { $0 = version }
        return version
    }

    /// A snapshot request for pages (not a recovery's one-item opening).
    static func isBulk(_ path: String, _ body: ContractJSON?) -> Bool {
        path == "v1/snapshot" && body?["limit"]?.integerValue != 1
    }

    /// A 2xx protocol JSON object, or the error its body names.
    static func decode(status: Int, body: Data) throws -> ContractJSON {
        let decoded = try? ContractJSON.decode(body)
        guard (200..<300).contains(status) else { throw decodeError(status: status, body: decoded) }
        guard let decoded, decoded.objectValue != nil else { throw ServerExchangeError.notAServer }
        // A protocol-2 snapshot whose view is still being built (PROTOCOL §17.11): the same request again after `retry_after`,
        // as for a busy server.
        if status == 202, decoded["building"] != nil {
            throw ServerExchangeError.server(status: 202, code: "building", retryAfter: decoded["retry_after"]?.integerValue.map { Int(clamping: $0) })
        }
        return decoded
    }

    /// The error a non-2xx answer names.
    static func decodeError(status: Int, body decoded: ContractJSON?) -> ServerExchangeError {
        // A proxy in front of the server (`tailscale serve`, a reverse proxy) that gave up waiting for it.
        if status == 504, decoded?["error"] == nil { return .timedOut }
        guard let code = decoded?["error"]?.stringValue else { return .notAServer }
        if status == 410, let decoded, let expired = ServerHistoryExpired(body: decoded) { return .historyExpired(expired) }
        if status == 409, code == "lineage_unknown" { return .lineageUnknown(ServerAccountLibrary(decoded?["library"])) }
        // A recovering device's catch-up while the server derives its recovered changes (PROTOCOL §17.10).
        let deriving = status == 503 && code == "server_busy" && decoded?["derivation"] != nil
        return .server(status: status, code: deriving ? ServerExchangeError.deriving : code,
                       retryAfter: decoded?["retry_after"]?.integerValue.map { Int(clamping: $0) })
    }
}
