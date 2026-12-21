import Foundation

/// What the phone tells the server about itself at sign-in and after an app update (PROTOCOL §15.4).
public struct ServerDevice: Codable, Equatable, Sendable {
    public var name: String
    public var platform: String
    public var appVersion: String
    public var capabilities: [String]

    /// Every capability ships at once (PROTOCOL §15.4).
    public static let capabilities = ["favorites", "history", "inbox", "queue", "statistics"]

    public init(name: String, platform: String = "ios", appVersion: String, capabilities: [String] = ServerDevice.capabilities) {
        self.name = name; self.platform = platform; self.appVersion = appVersion; self.capabilities = capabilities
    }

    /// "NotTennaPod on iPhone" or "NotTennaPod on iPad", with the bundle's version.
    public static func current(model: String, bundle: Bundle = .main) -> ServerDevice {
        let short = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
        let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        return ServerDevice(name: "NotTennaPod on " + model, appVersion: build.map { "\(short) (\($0))" } ?? short)
    }

    var json: ContractJSON {
        ["name": .string(name), "platform": .string(platform), "app_version": .string(appVersion),
         "capabilities": .array(capabilities.map(ContractJSON.string))]
    }

    private enum CodingKeys: String, CodingKey { case name, platform, capabilities, appVersion = "app_version" }
}

/// `GET /v1/info`: the server's identity, the protocol version both sides speak and the advertised bounds.
public struct ServerInfo: Equatable, Sendable {
    public var serverID: String
    public var protocolVersion: Int
    public var bounds: ContractJSON?
    public var version: String?
}

/// `POST /v1/auth/device`'s answer.
public struct ServerSignIn: Equatable, Sendable {
    public var token: String
    public var installID: String
    public var accountID: String
    public var namespace: String
    public var username: String
    /// The account's current library, named by a protocol-2 server (PROTOCOL §17.16); nil from protocol 1.
    public var library: ServerAccountLibrary? = nil
}

/// The account's current library as a protocol-2 server names it at sign-in and on `409 lineage_unknown` (PROTOCOL §17.16):
/// its log, and when a Replace published it.
public struct ServerAccountLibrary: Equatable, Sendable {
    public var logID: String
    /// Milliseconds since 1970: when Replace library published it (nil: the account's own first library).
    public var replacedAt: Int64?

    public init(logID: String, replacedAt: Int64? = nil) { self.logID = logID; self.replacedAt = replacedAt }

    /// The wire's `{log_id, created_at, replaced_at?}`; nil for anything else.
    public init?(_ json: ContractJSON?) {
        guard let logID = json?["log_id"]?.stringValue, !logID.isEmpty else { return nil }
        self.init(logID: logID, replacedAt: json?["replaced_at"]?.integerValue)
    }

    var json: ContractJSON {
        var value: ContractObject = ["log_id": .string(logID)]
        if let replacedAt { value["replaced_at"] = .integer(replacedAt) }
        return .object(value)
    }

    public var replacedDate: Date? { replacedAt.map { Date(timeIntervalSince1970: Double($0) / 1_000) } }
}

/// Every outcome a person can be told about in plain words (PROTOCOL §15.5), plus the protocol answers the flows act on.
public enum ServerClientError: Error, Equatable, Sendable {
    case invalidAddress
    /// No answer: no network, the host is unknown, refused, timed out, or TLS failed.
    case unreachable
    /// An answer that is not a NotTennaPod server's (not JSON, or not its shape).
    case notAServer
    case serverNeedsUpdate
    case appNeedsUpdate
    /// 401 on sign-in: the username or password is wrong.
    case wrongCredentials
    /// 401 on an authenticated request: the token is no longer accepted (revoked, expired, the server restored).
    case unauthorized
    /// 403: the account is disabled or may not do this.
    case forbidden
    /// 429 `rate_limited`; the server's wait in seconds.
    case rateLimited(retryAfter: Int?)
    /// 503 `server_busy`; the server's wait in seconds.
    case busy(retryAfter: Int?)
    /// 409 `installation_conflict`: the installation ID is held by another physical install (PROTOCOL §6.10).
    case installationConflict
    /// 409 `installation_superseded`.
    case installationSuperseded
    /// 410 `view_expired`: a snapshot page of a view that no longer exists.
    case viewExpired
    /// Any other answer, with the server's error code.
    case server(status: Int, code: String?)

    /// The token is no longer usable: sync pauses and the page asks to sign in again (PROTOCOL §5, §15.4).
    public var rejectsCredentials: Bool { self == .unauthorized || self == .forbidden }
}

/// The phone's HTTP client for the account endpoints (PROTOCOL §15.4): `/v1/info`, `/v1/auth/device`,
/// sign-out and `/v1/installations`. Requests are JSON with `NotTennaPod-Protocol: 1`, except the sign-in, which carries the
/// version both sides speak (a first attachment's snapshot and catch-up are sync requests, in that version too:
/// `exchangeTransport`); it uses
/// the synchronization transport, so proxy settings apply as for gpodder.net. Never logs bodies: they hold passwords
/// and tokens.
public struct ServerClient: Sendable {
    public static let protocolVersions = 1...2
    public let address: ServerAddress
    private let transport: any SynchronizationHTTPTransport
    private let userAgent: String
    private var timeout: TimeInterval = 30

    /// A settings check must return promptly, even while ordinary exchanges back off.
    var checkingStatus: Self {
        var client = self
        client.timeout = 5
        return client
    }

    public init(address: ServerAddress, transport: any SynchronizationHTTPTransport = URLSessionSynchronizationTransport(),
                userAgent: String = HTTPUserAgent.unversioned) {
        self.address = address; self.transport = transport; self.userAgent = userAgent
    }

    // MARK: - Endpoints

    public func info() async throws -> ServerInfo {
        let answer = try await send("GET", "v1/info")
        guard let id = answer["server_id"]?.stringValue, !id.isEmpty, let range = Self.protocolRange(answer) else {
            throw ServerClientError.notAServer
        }
        // None in common: whichever side is older needs updating (PROTOCOL §10).
        guard let common = Self.commonVersion(range) else {
            throw range.upperBound < Self.protocolVersions.lowerBound ? ServerClientError.serverNeedsUpdate : ServerClientError.appNeedsUpdate
        }
        return ServerInfo(serverID: id, protocolVersion: common, bounds: answer["bounds"], version: answer["version"]?.stringValue)
    }

    /// The versions a server's `GET /v1/info` says it speaks (`protocol: {min, max}`); nil when it says none.
    static func protocolRange(_ info: ContractJSON) -> ClosedRange<Int>? {
        guard let low = info["protocol"]?["min"]?.integerValue, let high = info["protocol"]?["max"]?.integerValue, low <= high else { return nil }
        return Int(clamping: low)...Int(clamping: high)
    }

    /// The version every request carries (PROTOCOL §17.1): the highest both this app and the server speak; nil when none.
    static func commonVersion(_ server: ClosedRange<Int>) -> Int? {
        let common = min(server.upperBound, protocolVersions.upperBound)
        return common >= max(server.lowerBound, protocolVersions.lowerBound) ? common : nil
    }

    /// `protocolVersion`: the version both speak (`info()`); a protocol-2 answer names the account's library.
    public func signIn(username: String, password: String, installID: String, transportNonce: String,
                       device: ServerDevice, protocolVersion: Int) async throws -> ServerSignIn {
        let body: ContractJSON = ["username": .string(username), "password": .string(password),
                                  "install_id": .string(installID), "instance_nonce": .string(transportNonce),
                                  "device": device.json]
        let answer = try await send("POST", "v1/auth/device", body: body, signingIn: true, protocolVersion: protocolVersion)
        guard let token = answer["token"]?.stringValue, !token.isEmpty,
              let install = answer["install_id"]?.stringValue, install == installID,
              let account = answer["account"]?["account_id"]?.stringValue, ContractIdentity.isUUID(account),
              let namespace = answer["account"]?["namespace"]?.stringValue, ContractIdentity.isUUID(namespace) else {
            throw ServerClientError.notAServer
        }
        return ServerSignIn(token: token, installID: install, accountID: account, namespace: namespace,
                            username: answer["account"]?["username"]?.stringValue ?? username,
                            library: ServerAccountLibrary(answer["library"]))
    }

    /// Best effort: the caller forgets the token whatever happens.
    public func signOut(token: String) async throws {
        _ = try await send("POST", "v1/auth/device/sign-out", body: .object(ContractObject()), token: token)
    }

    /// The installations of the account: a read that also checks that the token is still accepted.
    public func installations(token: String) async throws -> [ContractJSON] {
        try await send("GET", "v1/installations", token: token)["installations"]?.arrayValue ?? []
    }

    /// `PUT /v1/installations/self` after the app version or capabilities changed (PROTOCOL §15.4).
    public func updateInstallation(token: String, device: ServerDevice) async throws {
        _ = try await send("PUT", "v1/installations/self", body: [
            "app_version": .string(device.appVersion), "capabilities": .array(device.capabilities.map(ContractJSON.string))],
            token: token)
    }

    /// The synchronization transport for an installation's token, on this client's HTTP transport and user agent: every request
    /// in the version both sides speak (`HTTPServerExchangeTransport`). A first attachment downloads its snapshot and catches
    /// up through it, as the exchange does. `network`: sync's network gate.
    public func exchangeTransport(token: String, network: (any ServerSyncNetworkGate)? = nil) -> HTTPServerExchangeTransport {
        HTTPServerExchangeTransport(base: URL(string: address.string)!, transport: transport, userAgent: userAgent, network: network, token: { token })
    }

    // MARK: - Transport

    func send(_ method: String, _ path: String, body: ContractJSON? = nil, token: String? = nil,
              signingIn: Bool = false, protocolVersion: Int = 1) async throws -> ContractJSON {
        var request = URLRequest(url: address.endpoint(path), cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: timeout)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(String(protocolVersion), forHTTPHeaderField: "NotTennaPod-Protocol")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try body.canonicalData()
        }
        if let token { request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        let response: SynchronizationHTTPResponse
        do { response = try await transport.send(request) }
        catch is CancellationError { throw CancellationError() }
        catch {
            try Task.checkCancellation()
            throw ServerClientError.unreachable
        }
        let decoded = try? ContractJSON.decode(response.body)
        guard (200..<300).contains(response.status) else {
            throw Self.failure(status: response.status, body: decoded, signingIn: signingIn)
        }
        guard let decoded, decoded.objectValue != nil else { throw ServerClientError.notAServer }
        return decoded
    }

    static func failure(status: Int, body: ContractJSON?, signingIn: Bool) -> ServerClientError {
        // A NotTennaPod server answers every error as `{error, message}`; anything else is another server.
        guard let code = body?["error"]?.stringValue else { return .notAServer }
        let wait = body?["retry_after"]?.integerValue.map { Int(clamping: $0) }
        switch (status, code) {
        case (401, _): return signingIn ? .wrongCredentials : .unauthorized
        case (403, _): return .forbidden
        case (429, _): return .rateLimited(retryAfter: wait)
        case (503, _): return .busy(retryAfter: wait)
        case (409, "installation_conflict"): return .installationConflict
        case (409, "installation_superseded"): return .installationSuperseded
        case (410, "view_expired"): return .viewExpired
        case (_, "version_unsupported"): return .appNeedsUpdate
        default: return .server(status: status, code: code)
        }
    }
}
