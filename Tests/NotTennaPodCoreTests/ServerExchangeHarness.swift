import Foundation
import Darwin
import SQLite3
import Synchronization
import Testing
@testable import NotTennaPodCore

/// The exchange's world for host tests against the pinned server: a server process, a loopback feed server,
/// and phone libraries in the real library layout, each attached by the real attach applier and exchanging
/// through the real engine.
final class ExchangeWorld: @unchecked Sendable {
    typealias Feed = (title: String, prefix: String, count: Int)
    let server: ExchangeServer
    let feeds: LoopbackHTTPServer
    let root: URL
    private let registry: FeedRegistry
    private(set) var phones: [ExchangePhone] = []

    static func start(feeds: [String: Feed] = ExchangeWorld.defaultFeeds) async throws -> ExchangeWorld {
        let server = try await SpareServer.take()
        let registry = FeedRegistry(feeds)
        let loopback = try await LoopbackHTTPServer.start { request in
            let path = request.path.split(separator: "?").first.map(String.init) ?? request.path
            if let responder = registry.responder(path) { return responder(request) }
            if let response = registry.response(path) { return response }
            guard let feed = registry[path] else { return .init(status: 404, body: Data()) }
            return .init(headers: ["Content-Type": "application/rss+xml"],
                         body: Data(ServerAgreementTests.rss(title: feed.title, prefix: feed.prefix, count: feed.count).utf8))
        }
        let root = ExchangeServer.throwaway.appendingPathComponent("ExchangeWorld-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return ExchangeWorld(server: server, feeds: loopback, root: root, registry: registry)
    }

    static let defaultFeeds: [String: Feed] = [
        "/one.xml": ("One", "one", 5), "/one-moved.xml": ("One", "one", 5), "/two.xml": ("Two", "two", 3),
        "/three.xml": ("Three", "three", 3),
    ]

    private init(server: ExchangeServer, feeds: LoopbackHTTPServer, root: URL, registry: FeedRegistry) {
        self.server = server; self.feeds = feeds; self.root = root; self.registry = registry
    }

    /// Changes what a loopback feed serves (a publisher adding episodes).
    func setFeed(_ path: String, _ feed: Feed) { registry[path] = feed }

    /// Serves `response` at `path` instead (a feed document of the test's own, a redirect); nil restores the feed.
    func setResponse(_ path: String, _ response: LoopbackHTTPServer.Response?) { registry.setResponse(path, response) }

    /// Answers each request for `path` with `responder` (a response that depends on the request, such as its
    /// User-Agent); nil removes it.
    func setResponder(_ path: String, _ responder: (@Sendable (LoopbackHTTPServer.Request) -> LoopbackHTTPServer.Response)?) {
        registry.setResponder(path, responder)
    }

    func url(_ path: String) -> String { "http://127.0.0.1:\(feeds.url.port!)/\(path)" }

    /// A new phone: an installation signed in, its library provisioned and attached to the account's snapshot.
    /// `network`: the app's network gate in its HTTP transport (nil: none, every request may go). `protocol1`: the server it
    /// sees speaks protocol 1 only (`Protocol1Server`). `stateAttach`: the server answers the first attachment as it answers
    /// it for a compacted account, by a full `state` snapshot and refuses protocol 1 (`CompactedServer`).
    func attach(_ name: String, recoverable: Bool = false, network: (any ServerSyncNetworkGate)? = nil,
                protocol1: Bool = false, stateAttach: Bool = false) async throws -> ExchangePhone {
        let phone = try await ExchangePhone.attach(self, name: name, recoverable: recoverable, network: network, protocol1: protocol1,
                                                   stateAttach: stateAttach)
        phones.append(phone)
        return phone
    }

    func stop() async {
        for phone in phones { await phone.close() }
        feeds.stop()
        server.stop()
        try? FileManager.default.removeItem(at: root)
    }

    /// Runs `body` in a fresh world and always stops it.
    static func run(feeds: [String: Feed] = ExchangeWorld.defaultFeeds,
                    _ body: (ExchangeWorld) async throws -> Void) async throws {
        let world = try await start(feeds: feeds)
        do { try await body(world) } catch { await world.stop(); throw error }
        await world.stop()
    }
}

final class FeedRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var feeds: [String: ExchangeWorld.Feed]
    private var responses: [String: LoopbackHTTPServer.Response] = [:]
    private var responders: [String: @Sendable (LoopbackHTTPServer.Request) -> LoopbackHTTPServer.Response] = [:]
    init(_ feeds: [String: ExchangeWorld.Feed]) { self.feeds = feeds }
    func responder(_ path: String) -> (@Sendable (LoopbackHTTPServer.Request) -> LoopbackHTTPServer.Response)? { lock.withLock { responders[path] } }
    func setResponder(_ path: String, _ responder: (@Sendable (LoopbackHTTPServer.Request) -> LoopbackHTTPServer.Response)?) {
        lock.withLock { responders[path] = responder }
    }
    func response(_ path: String) -> LoopbackHTTPServer.Response? { lock.withLock { responses[path] } }
    func setResponse(_ path: String, _ response: LoopbackHTTPServer.Response?) { lock.withLock { responses[path] = response } }
    subscript(path: String) -> ExchangeWorld.Feed? {
        get { lock.withLock { feeds[path] } }
        set { lock.withLock { feeds[path] = newValue } }
    }
}

/// The pinned server for the host tests: the NotTennaPod server pinned in `TestSupport/Server/server-version.txt`, built by
/// `Tools/ntp-server.sh` from an archived copy of the sibling checkout, started with a fresh data directory on a free
/// loopback port. It can be stopped and started again on the same data directory and port (an outage, a restart), or
/// replaced by an empty server. A missing checkout or toolchain fails the test loudly; nothing is skipped.
final class ExchangeServer: @unchecked Sendable {
    let port: UInt16
    let directory: URL
    private var process: Process?
    private(set) var setupCode = ""

    var base: URL { URL(string: "http://127.0.0.1:\(port)")! }
    var data: URL { directory.appendingPathComponent("data") }

    /// How far the server's clock runs ahead of this Mac's (`--dev-clock-offset`), kept across launches: the days a test lets
    /// pass on the server (`comeBack`). It only ever moves forward.
    private(set) var clockOffset: TimeInterval = 0

    private let offline: Bool

    private init(port: UInt16, directory: URL, offline: Bool) {
        self.port = port; self.directory = directory; self.offline = offline
    }

    static var repositoryRoot: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    /// Builds the pinned server once (the script caches it in `.work/ntp-server/<commit>/`). `NTP_SERVER_BINARY` names a
    /// prebuilt one instead: PROTOCOL §16 release candidate (`Tools/acceptance.sh`), as the web's suites take it.
    static func binary() throws -> URL { try built.get() }

    private static let built = Result { try build() }

    private static func build() throws -> URL {
        if let candidate = ProcessInfo.processInfo.environment["NTP_SERVER_BINARY"], !candidate.isEmpty {
            guard FileManager.default.isExecutableFile(atPath: candidate) else {
                throw HarnessError.server("NTP_SERVER_BINARY=\(candidate) is not an executable server binary")
            }
            return URL(fileURLWithPath: candidate)
        }
        let script = Process()
        script.executableURL = URL(fileURLWithPath: "/bin/zsh")
        script.arguments = [repositoryRoot.appendingPathComponent("Tools/ntp-server.sh").path]
        let output = Pipe(), errors = Pipe()
        script.standardOutput = output; script.standardError = errors
        try script.run()
        let path = output.fileHandleForReading.readDataToEndOfFile()
        let failure = errors.fileHandleForReading.readDataToEndOfFile()
        script.waitUntilExit()
        guard script.terminationStatus == 0 else {
            throw HarnessError.server("Tools/ntp-server.sh failed: " + String(decoding: failure, as: UTF8.self))
        }
        return URL(fileURLWithPath: String(decoding: path, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// This process's own hundred ports, below the range the system gives connections out of. The lock lasts as long as the
    /// process, so test processes side by side never start two servers on one port.
    private static let ports = Result { () throws -> Range<UInt16> in
        for block in (0..<290).shuffled() {
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("ntp-test-ports-\(block)")
            if open(file.path, O_CREAT | O_RDWR | O_EXLOCK | O_NONBLOCK | O_CLOEXEC, 0o600) >= 0 {
                let first = UInt16(20_000 + block * 100)
                return first..<first + 100
            }
        }
        throw HarnessError.server("no free ports")
    }
    private static let portsUsed = Mutex(0)

    /// The next of this process's ports that nobody listens on.
    static func freePort() throws -> UInt16 {
        let ports = try ports.get()
        for _ in ports {
            let next = portsUsed.withLock { used in defer { used += 1 }; return used % ports.count }
            let port = ports.lowerBound + UInt16(next), socket = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            guard socket >= 0 else { throw HarnessError.server("no socket") }
            defer { close(socket) }
            var address = sockaddr_in()
            address.sin_family = sa_family_t(AF_INET)
            address.sin_addr.s_addr = inet_addr("127.0.0.1")
            address.sin_port = port.bigEndian
            let bound = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(socket, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
            if bound == 0 { return port }
        }
        throw HarnessError.server("no free port")
    }

    /// Where a world keeps its throwaway server data and phone libraries: the test run's RAM-backed folder when there is
    /// one (`NTP_TEST_TMP`, set by `Tools/test-host.sh`), otherwise the system's temporary folder. A server asks the drive
    /// to write out its cache at every commit, and worlds running side by side queue behind each other's flushes.
    static let throwaway: URL = ProcessInfo.processInfo.environment["NTP_TEST_TMP"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
        ?? FileManager.default.temporaryDirectory

    /// An empty server, or one that starts on a copy of `template`'s data (its account set up).
    static func start(offline: Bool = false, from template: ServerTemplate? = nil) async throws -> ExchangeServer {
        let directory = throwaway.appendingPathComponent("ntp-exchange-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let server = ExchangeServer(port: try freePort(), directory: directory, offline: offline)
        if let template {
            try FileManager.default.copyItem(at: template.data, to: server.data)
            server.signedIn = template.signedIn
        }
        try await server.launch()
        return server
    }

    /// Starts the process on the data directory (kept across `stop(keepingData: true)`).
    func launch() async throws {
        let process = Process()
        process.executableURL = Self.repositoryRoot.appendingPathComponent("TestSupport/Servers/local-server.sh")
        // Without ffmpeg: a starting server tries out every media conversion it offers browsers, two seconds of a whole core.
        process.arguments = (offline ? ["--offline"] : [])
            + [try Self.binary().path, "--listen", "127.0.0.1:\(port)", "--data-dir", data.path,
               "--dev-allow-loopback-feeds", "--refresh-interval", "24h", "--ffmpeg", "/usr/bin/false"]
            + (clockOffset > 0 ? ["--dev-clock-offset", "\(Int(clockOffset))s"] : [])
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        _ = Self.stopsLeftServers
        try Self.running.withLock { running in
            guard running != nil else { throw HarnessError.server("the tests ended") }
            try process.run()
            running?[process.processIdentifier] = directory
        }
        self.process = process
        let clock = ContinuousClock(), deadline = clock.now.advanced(by: .seconds(30))
        while clock.now < deadline {
            if let (_, response) = try? await URLSession.shared.data(from: base.appendingPathComponent("healthz")),
               (response as? HTTPURLResponse)?.statusCode == 200 {
                setupCode = (try? String(contentsOf: data.appendingPathComponent("setup-code"), encoding: .utf8))?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                return
            }
            guard process.isRunning else { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        process.terminate()
        throw HarnessError.server("the server did not start")
    }

    /// The servers running now, by process: those left when the tests end (the spare one, a failed test's) are stopped with
    /// their data. Nil once the tests ended: none starts any more.
    private static let running = Mutex<[pid_t: URL]?>([:])
    private static let stopsLeftServers: Void = {
        atexit {
            let left = ExchangeServer.running.withLock { running in defer { running = nil }; return running ?? [:] }
            for (process, folder) in left { kill(process, SIGKILL); try? FileManager.default.removeItem(at: folder) }
        }
    }()

    /// Stops the process; the data stays unless `keepingData` is false.
    func stop(keepingData: Bool = false) {
        if let process, process.isRunning {
            process.terminate()
            // Wait for the process to end (a condition), but never forever: `waitUntilExit` can miss the exit.
            let deadline = Date().addingTimeInterval(10)
            while process.isRunning, Date() < deadline { usleep(5_000) }
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
        if let process { Self.running.withLock { _ = $0?.removeValue(forKey: process.processIdentifier) } }
        process = nil
        if !keepingData { try? FileManager.default.removeItem(at: directory) }
    }

    /// Replaces the data directory with an empty one (a server lost without a backup, scenario 21).
    func wipe() throws {
        stop(keepingData: true)
        try FileManager.default.removeItem(at: data)
        signedIn = []
    }

    /// Runs the server binary's own command with the server stopped (`backup`, `restore`).
    func command(_ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = try Self.binary()
        process.arguments = arguments
        let output = Pipe()
        process.standardOutput = output; process.standardError = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self)
        guard process.terminationStatus == 0 else { throw HarnessError.server("\(arguments.first ?? ""): \(text)") }
        return text
    }

    /// The server comes back `days` days later by its clock (PROTOCOL §17.4, §17.17): its daily job, overdue by then, takes the
    /// daily backup, advances the replay base and compacts every account its gate lets through, and this waits until each
    /// such account's compaction has run (its service-page line, read as the owner). The horizon is then 30 days before the
    /// server's now, and the log floor and the recovery floor are the server's own. `running`: the server ran all along, so
    /// its running record covers the days (PROTOCOL §17.8; the record a server that kept running writes every five minutes,
    /// written here at once) and a phone's absence is `away`; otherwise it was stopped, an outage.
    func comeBack(afterDays days: Int, running: Bool) async throws {
        let before = try await compactions()
        stop(keepingData: true)
        clockOffset += TimeInterval(days) * 86_400
        if running { try recordRunning(until: Date().addingTimeInterval(clockOffset)) }
        try await launch()
        let clock = ContinuousClock(), deadline = clock.now.advanced(by: .seconds(60))
        while true {
            let now = try await compactions()
            if !now.isEmpty, now.allSatisfy({ $0.value > (before[$0.key] ?? 0) }) { return }
            guard clock.now < deadline else { throw HarnessError.server("the daily job compacted nothing within a minute: \(now)") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    /// Each account's last compaction time on the service page (absent: never compacted, or held by its gate).
    func compactions() async throws -> [String: Int64] {
        let service = try await owner("GET", "v1/admin/service")
        var last: [String: Int64] = [:]
        for account in service["compaction"]?["accounts"]?.arrayValue ?? [] {
            if let id = account["account_id"]?.stringValue, let at = account["last_at"]?.integerValue, at > 0 { last[id] = at }
        }
        return last
    }

    /// The owner's web session (its cookie), signed in again when the server refuses it (a moved clock ends sessions).
    private var ownerCookie: String?

    /// A request of the owner (the administrator `setUp` made) from a web session of its own.
    func owner(_ method: String, _ path: String, _ body: ContractJSON? = nil, username: String = "alice",
               password: String = "alice-password-1") async throws -> ContractJSON {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        func send(_ method: String, _ path: String, _ body: ContractJSON?) async throws -> (ContractJSON, HTTPURLResponse) {
            var request = URLRequest(url: base.appendingPathComponent(path))
            request.httpMethod = method
            request.setValue(base.absoluteString, forHTTPHeaderField: "Origin")
            if let body { request.setValue("application/json", forHTTPHeaderField: "Content-Type"); request.httpBody = try body.canonicalData() }
            if let ownerCookie { request.setValue(ownerCookie, forHTTPHeaderField: "Cookie") }
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw HarnessError.server("\(path): no HTTP answer") }
            guard (200..<300).contains(http.statusCode) else { throw HarnessError.http(http.statusCode, String(decoding: data, as: UTF8.self)) }
            return (try ContractJSON.decode(data), http)
        }
        func signIn() async throws {
            ownerCookie = nil
            let (_, signedIn) = try await send("POST", "v1/auth/web", ["username": .string(username), "password": .string(password)])
            ownerCookie = (signedIn.value(forHTTPHeaderField: "Set-Cookie") ?? "").components(separatedBy: ";").first
        }
        if ownerCookie == nil { try await signIn() }
        do { return try await send(method, path, body).0 } catch HarnessError.http(401, _) {
            try await signIn()
            return try await send(method, path, body).0
        }
    }

    /// The server's running record extended to `end` (PROTOCOL §17.8), the server stopped: it ran until then.
    private func recordRunning(until end: Date) throws {
        var database: OpaquePointer?
        guard sqlite3_open(data.appendingPathComponent("nottennapod.db").path, &database) == SQLITE_OK else {
            sqlite3_close(database)
            throw HarnessError.server("the server's database does not open")
        }
        defer { sqlite3_close(database) }
        let sql = "UPDATE server_alive SET end = \(Int64(end.timeIntervalSince1970 * 1_000)) WHERE start = (SELECT MAX(start) FROM server_alive)"
        guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK, sqlite3_changes(database) == 1 else {
            throw HarnessError.server("the running record: \(String(cString: sqlite3_errmsg(database)))")
        }
    }

    func setUp(username: String = "alice", password: String = "alice-password-1") async throws {
        _ = try await NTPClient(base: base).send("POST", "v1/setup",
            ["username": .string(username), "password": .string(password), "setup_code": .string(setupCode)], origin: true)
    }

    /// The installations its template signed in, not handed out yet.
    fileprivate var signedIn: [ServerTemplate.Installation] = []

    /// A new installation of `username`: one the template signed in while it has any, otherwise a sign-in of its own.
    func newInstallation(username: String = "alice", password: String = "alice-password-1") async throws -> NTPInstallation {
        guard username == "alice", password == "alice-password-1", let next = signedIn.popLast() else { return try await signIn(username: username, password: password) }
        return NTPInstallation(client: NTPClient(base: base, token: next.token), installID: next.installID, nonce: next.nonce,
                               accountID: next.accountID, namespace: next.namespace)
    }

    func signIn(username: String = "alice", password: String = "alice-password-1", installID: String = ContractIdentity.randomUUID(),
                nonce: String = ContractIdentity.randomUUID()) async throws -> NTPInstallation {
        let answer = try await NTPClient(base: base).send("POST", "v1/auth/device", [
            "username": .string(username), "password": .string(password), "install_id": .string(installID),
            "instance_nonce": .string(nonce),
            "device": ["name": "NotTennaPod on iPhone", "platform": "ios", "app_version": "test",
                       "capabilities": ["favorites", "history", "inbox", "queue", "statistics"]]])
        guard let token = answer["token"]?.stringValue, let account = answer["account"]?["account_id"]?.stringValue,
              let namespace = answer["account"]?["namespace"]?.stringValue else { throw HarnessError.server("sign-in answer \(answer)") }
        return NTPInstallation(client: NTPClient(base: base, token: token), installID: installID, nonce: nonce,
                               accountID: account, namespace: namespace)
    }
}

/// A server's data with the account set up, phones signed in and its keys exported, made once in a test run and copied for each world: the server
/// hashes passwords slowly on purpose, so signing in anew for every world would take most of a short test.
struct ServerTemplate {
    struct Installation { var installID, nonce, token, accountID, namespace: String }
    var folder: URL
    var signedIn: [Installation] = []
    var data: URL { folder.appendingPathComponent("data") }
    var keys: URL { folder.appendingPathComponent("keys.bundle") }
    var passphraseFile: URL { folder.appendingPathComponent("passphrase") }

    private static let made = Task { try await make() }
    static func shared() async throws -> ServerTemplate { try await made.value }

    private static func make() async throws -> ServerTemplate {
        let files = FileManager.default
        var template = ServerTemplate(folder: ExchangeServer.throwaway.appendingPathComponent("ntp-template-\(UUID())"))
        try files.createDirectory(at: template.folder, withIntermediateDirectories: true)
        let server = try await ExchangeServer.start()
        try await server.setUp()
        for _ in 0..<4 {
            let phone = try await server.signIn()
            // It speaks protocol 2: one no world hands out must not hold back its account's compaction (PROTOCOL §17.1).
            _ = try await NTPClient(base: server.base, token: phone.client.token, protocolVersion: 2).send("GET", "v1/installations")
            template.signedIn.append(.init(installID: phone.installID, nonce: phone.nonce, token: phone.client.token ?? "",
                                           accountID: phone.accountID, namespace: phone.namespace))
        }
        server.stop(keepingData: true)
        try Data("a test passphrase\n".utf8).write(to: template.passphraseFile)
        _ = try server.command(["keys", "export", "--data-dir", server.data.path, "--out", template.keys.path, "--passphrase-file", template.passphraseFile.path])
        try files.moveItem(at: server.data, to: template.data)
        server.stop()
        return template
    }
}

/// The next world's server, started from the template while the test before it runs, so a test does not wait for a launch.
/// Only one waits at a time.
enum SpareServer {
    private static let spare = Mutex<Task<ExchangeServer, any Error>?>(nil)
    static func take() async throws -> ExchangeServer {
        let ready = spare.withLock { spare in defer { spare = nil }; return spare }
        let server = try await (ready ?? start()).value
        spare.withLock { $0 = start() }
        return server
    }

    private static func start() -> Task<ExchangeServer, any Error> {
        Task { try await ExchangeServer.start(from: try await ServerTemplate.shared()) }
    }
}

/// One phone library in server mode.
final class ExchangePhone: @unchecked Sendable {
    let name: String
    let location: LibraryLocation
    let installation: NTPInstallation
    /// The library's feed credentials (the Keychain in the app): the engine sends and stores secrets here.
    let vault: MemoryCredentialVault
    /// The engine's transport: the server over HTTP, through a proxy a test can make lose, delay or alter answers.
    let transport: ProxyTransport
    private(set) var store: FeedLibraryStore
    private(set) var engine: ServerSyncEngine
    let token: String
    /// Whether the phone's player is playing (PROTOCOL §6.8 pacing and publication budget).
    let playing = PlayingFlag()
    /// Whether the phone's app is in the foreground (a publication over the budget waits until it is not).
    let foreground = PlayingFlag()

    private init(name: String, location: LibraryLocation, installation: NTPInstallation, token: String, transport: ProxyTransport,
                 vault: MemoryCredentialVault) throws {
        self.name = name; self.location = location; self.installation = installation; self.token = token
        self.transport = transport; self.vault = vault
        store = try FeedLibraryStore(url: location.database)
        let playing = playing, foreground = foreground
        engine = try ServerSyncEngine(store: store, location: location, transport: transport, vault: vault, isPlaying: { playing.value },
                                      isForeground: { foreground.value })
    }

    /// A device Keychain (a recoverable phone, as recovery's phones have): the engine takes successor installations and
    /// recovers after a server restore (PROTOCOL §6.11). Nil: the plain test phone, which pauses for recovery instead.
    private(set) var secrets: MemoryServerSecrets?
    private(set) var libraryID = ""

    private func makeEngine() throws -> ServerSyncEngine {
        let playing = playing, foreground = foreground
        return try ServerSyncEngine(store: store, location: location, transport: transport, vault: vault, isPlaying: { playing.value },
                                    isForeground: { foreground.value },
                                    installations: secrets.map { ServerInstallationKeychain(libraryID: libraryID, secrets: $0, device: DevicePhone.device) })
    }

    static func attach(_ world: ExchangeWorld, name: String, recoverable: Bool = false,
                       network: (any ServerSyncNetworkGate)? = nil, protocol1: Bool = false, stateAttach: Bool = false) async throws -> ExchangePhone {
        try await attach(server: world.server, root: world.root, name: name, recoverable: recoverable, network: network, protocol1: protocol1,
                         stateAttach: stateAttach)
    }

    /// A new phone of `username` on `server`, its library under `root`.
    static func attach(server: ExchangeServer, root: URL, name: String, username: String = "alice", password: String = "alice-password-1",
                       recoverable: Bool = false, network: (any ServerSyncNetworkGate)? = nil, protocol1: Bool = false,
                       stateAttach: Bool = false) async throws -> ExchangePhone {
        let secrets = recoverable ? MemoryServerSecrets() : nil
        let installation = try await server.newInstallation(username: username, password: password)
        let nonce = installation.nonce
        let token = installation.client.token ?? ""
        let libraryID = ContractIdentity.randomUUID()
        let location = LibraryLocation(root: root, reference: .server(libraryID))
        // Provisioning: the library's database as a server library, its store closed.
        try location.prepare()
        try FeedLibraryStore.initializeServerLibrary(at: location.database, ServerLibraryIdentity(
            libraryID: libraryID, serverURL: server.base.absoluteString, serverID: "test", accountID: installation.accountID,
            namespace: installation.namespace, username: username, installID: installation.installID,
            deviceMarker: try secrets?.deviceMarker() ?? ContractIdentity.randomUUID()))
        try secrets?.saveInstallation(.init(transportNonce: nonce, token: token, device: DevicePhone.device), library: libraryID, install: installation.installID)
        let address = ServerAddress(entered: server.base.absoluteString)!
        let client = stateAttach ? ServerClient(address: address, transport: CompactedServer())
            : protocol1 ? ServerClient(address: address, transport: Protocol1Server(URLSessionSynchronizationTransport())) : ServerClient(address: address)
        let snapshot = try await ServerAttachSnapshotDownload(client: client, token: token, installID: installation.installID,
                                                              folder: location.staging!.appendingPathComponent("attach")).run()
        let box = TokenBox(token)
        let http: any SynchronizationHTTPTransport = URLSessionSynchronizationTransport(requestTimeout: HTTPServerExchangeTransport.requestTimeout)
        let transport = ProxyTransport(HTTPServerExchangeTransport(base: server.base, transport: protocol1 ? Protocol1Server(http) : http,
                                                                   network: network, token: { try await box.current() }))
        let vault = MemoryCredentialVault()
        // A compacted account's attachment goes through the applier as the app builds it, on the client's own transport.
        let applier = stateAttach ? ServerExchangeAttachApplier(vault: { vault })
            : ServerExchangeAttachApplier(vault: { vault }, transport: { _ in transport })
        try await applier.apply(snapshot, to: ServerAttachmentTarget(location: location, libraryID: libraryID, installID: installation.installID,
                                                                     token: token, client: client))
        let phone = try ExchangePhone(name: name, location: location, installation: installation, token: token, transport: transport, vault: vault)
        phone.tokenBox = box
        phone.nonce = nonce
        if let secrets {
            // The token is the Keychain's, for whichever installation the library holds now (a successor after recovery).
            phone.secrets = secrets; phone.libraryID = libraryID
            box.resolver = { [weak phone] in
                guard let phone, let install = try await phone.store.serverInstallationID() else { return nil }
                return try secrets.installation(library: libraryID, install: install)?.usableToken
            }
            await phone.engine.close()
            phone.engine = try phone.makeEngine()
        }
        await ChangeOracleRegistry.install(phone.store)
        return phone
    }

    /// The installation's transport nonce (PROTOCOL §15.4): signing in again with it resumes the installation.
    var nonce = ""

    /// The token the engine sends (signing in again replaces it, PROTOCOL §15.4).
    var tokenBox = TokenBox("")

    /// Signs in again with this library's installation (PROTOCOL §5 "Sign in again"), on `server`.
    func signInAgain(_ server: ExchangeServer) async throws {
        let installation = try await server.signIn(installID: self.installation.installID, nonce: nonce)
        tokenBox.value = installation.client.token ?? ""
        try await engine.resume()
    }

    /// A full exchange; fails the test on a pause or an unexpected error.
    @discardableResult
    func exchange(sourceLocation: SourceLocation = #_sourceLocation) async -> ServerExchangeReport {
        let report = await engine.exchange()
        #expect(report.error == nil, "\(name): \(report.error ?? "")", sourceLocation: sourceLocation)
        #expect(report.pause == nil, "\(name): paused \(String(describing: report.pause))", sourceLocation: sourceLocation)
        return report
    }

    @discardableResult
    func run(_ steps: [ServerSyncEngine.Step], sourceLocation: SourceLocation = #_sourceLocation) async -> ServerExchangeReport {
        let report = await engine.run(steps)
        #expect(report.error == nil, "\(name): \(report.error ?? "")", sourceLocation: sourceLocation)
        return report
    }

    /// Closes and reopens the store and engine (a relaunch).
    func relaunch() async throws {
        await engine.close()
        ChangeOracleRegistry.verify(store, name)
        try await store.close()
        store = try FeedLibraryStore(url: location.database)
        await ChangeOracleRegistry.install(store)
        engine = try makeEngine()
    }

    func close() async {
        await engine.close()
        ChangeOracleRegistry.verify(store, name)
        try? await store.close()
    }

    func rows(_ sql: String) throws -> [[String?]] {
        try ServerLibraryFixture.read(location.database, sql)
    }

    /// What this phone shows of the account, keyed by wire IDs (the synced fields of PROTOCOL §15.2).
    func view() async throws -> SyncedView { try await store.syncedViewForTesting() }
}

/// A phone whose process can die: its engine, and a relaunch.
protocol RelaunchingPhone: Sendable {
    var name: String { get }
    var engine: ServerSyncEngine { get }
    func relaunch() async throws
}
extension ExchangePhone: RelaunchingPhone {}
extension DevicePhone: RelaunchingPhone {}

extension RelaunchingPhone {
    /// Exchanges while the process dies once at each of `points` (engine steps, in whatever order the exchanges reach them; one
    /// named twice dies at its first two occurrences), relaunching after each death: what was persisted at every step carries on
    /// from there, whatever steps came before it. `meanwhile`: what the person does before each relaunch.
    @discardableResult
    func exchange(dyingAt points: [String], meanwhile: () async throws -> Void = {},
                  sourceLocation: SourceLocation = #_sourceLocation) async throws -> [ServerExchangeReport] {
        let left = Mutex(points)
        var reports: [ServerExchangeReport] = []
        while !left.withLock({ $0.isEmpty }), reports.count < points.count + 8 {
            await engine.setCrashPoint { name in
                let dies = left.withLock { left in left.firstIndex(of: name).map { left.remove(at: $0) } != nil }
                if dies { throw ServerExchangePushPullTests.InjectedCrash() }
            }
            let report = await engine.exchange()
            reports.append(report)
            if report.error == "InjectedCrash()" {
                try await meanwhile()
                try await relaunch()
            } else if let wait = report.retryAfter { try await Task.sleep(for: .milliseconds(min(wait, 2) * 50)) }
        }
        await engine.setCrashPoint(nil)
        let missed = left.withLock { $0 }
        #expect(missed.isEmpty, "\(name) never reached \(missed): \(reports.last?.error ?? "no error")", sourceLocation: sourceLocation)
        return reports
    }
}

/// A transport in front of the server: `handler` may answer instead, alter an answer, or fail.
final class ProxyTransport: ServerExchangeTransport, @unchecked Sendable {
    typealias Handler = @Sendable (_ method: String, _ path: String, _ body: ContractJSON?, _ server: any ServerExchangeTransport) async throws -> ContractJSON
    let server: any ServerExchangeTransport
    private let lock = NSLock()
    private var current: Handler?
    private var log: [(path: String, body: ContractJSON?)] = []

    init(_ server: any ServerExchangeTransport) { self.server = server }

    private var bulk: ServerNetworkWait?
    /// What the network gate says about whole-library downloads (nil: what the server transport's gate says).
    var bulkWait: ServerNetworkWait? {
        get { lock.withLock { bulk } }
        set { lock.withLock { bulk = newValue } }
    }
    func bulkWaitReason() async -> ServerNetworkWait? {
        if let bulkWait { return bulkWait }
        return await server.bulkWaitReason()
    }

    var handler: Handler? {
        get { lock.withLock { current } }
        set { lock.withLock { current = newValue } }
    }

    func protocolVersion() async throws -> Int { try await server.protocolVersion() }

    /// Every request sent, in order.
    var requests: [(path: String, body: ContractJSON?)] { lock.withLock { log } }

    func send(_ method: String, _ path: String, body: ContractJSON?) async throws -> ContractJSON {
        lock.withLock { log.append((path, body)) }
        if let handler { return try await handler(method, path, body, server) }
        return try await server.send(method, path, body: body)
    }
}

/// A protocol-1 server in front of the pinned one: its `GET /v1/info` says it speaks protocol 1 only, so the phone speaks
/// protocol 1 and the server serves a protocol-1 request by protocol 1's rules (PROTOCOL §17.1).
struct Protocol1Server: SynchronizationHTTPTransport {
    let inner: any SynchronizationHTTPTransport
    init(_ inner: any SynchronizationHTTPTransport) { self.inner = inner }

    func send(_ request: URLRequest) async throws -> SynchronizationHTTPResponse {
        let response = try await inner.send(request)
        guard request.url?.path.hasSuffix("/v1/info") == true, case .object(var info) = try ContractJSON.decode(response.body),
              case .object(var versions) = info["protocol"] ?? .null else { return response }
        versions["max"] = 1
        info["protocol"] = .object(versions)
        return SynchronizationHTTPResponse(status: response.status, body: try ContractJSON.object(info).canonicalData())
    }
}

/// The pinned server answering as it does for a compacted account (PROTOCOL §17.11): a first attachment's `attach` request
/// is asked as a full `state` snapshot, which the server serves in the state form (frontier pages, evidence, seals, floor),
/// and a synchronization request in protocol 1 is refused with `426 version_unsupported`, as a compacted account refuses it.
struct CompactedServer: SynchronizationHTTPTransport {
    let inner: any SynchronizationHTTPTransport = URLSessionSynchronizationTransport(requestTimeout: HTTPServerExchangeTransport.requestTimeout)

    func send(_ request: URLRequest) async throws -> SynchronizationHTTPResponse {
        let path = request.url?.path ?? ""
        if request.value(forHTTPHeaderField: "NotTennaPod-Protocol") == "1",
           ["/v1/pull", "/v1/push", "/v1/snapshot", "/v1/secrets"].contains(where: path.contains) {
            return SynchronizationHTTPResponse(status: 426, body: try ContractJSON.object(["error": "version_unsupported"]).canonicalData())
        }
        guard path.hasSuffix("/v1/snapshot"), let data = request.httpBody, case .object(var body) = try ContractJSON.decode(data),
              body["mode"] == "attach" else { return try await inner.send(request) }
        body["mode"] = "state"
        var changed = request
        changed.httpBody = try ContractJSON.object(body).canonicalData()
        return try await inner.send(changed)
    }
}

final class TokenBox: @unchecked Sendable {
    private let lock = NSLock()
    private var token: String
    private var resolve: (@Sendable () async throws -> String?)?
    init(_ token: String) { self.token = token }
    var value: String {
        get { lock.withLock { token } }
        set { lock.withLock { token = newValue } }
    }
    /// Where a recoverable phone's token comes from (its Keychain), instead of `value`.
    var resolver: (@Sendable () async throws -> String?)? {
        get { lock.withLock { resolve } }
        set { lock.withLock { resolve = newValue } }
    }
    func current() async throws -> String? {
        if let resolver { return try await resolver() }
        return value
    }
}

final class PlayingFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    var value: Bool {
        get { lock.withLock { flag } }
        set { lock.withLock { flag = newValue } }
    }
}

/// A phone's synced state by wire IDs, comparable across phones.
struct SyncedView: Equatable, CustomStringConvertible {
    struct Podcast: Equatable {
        var subscription: FeedSubscriptionState
        var keepUpdated: Bool
        var newEpisodesAction: NewEpisodesAction
        var source: String
        var title: String?
        var credentials: String?
    }
    struct Episode: Equatable {
        var playState: EpisodePlayState
        var favorite: Bool
        var position: Int32
        var lastPlayed: Int64
        var history: Int64?
        var playedTime: Int64
        var title: String?
    }
    var podcasts: [String: Podcast] = [:]
    var episodes: [String: Episode] = [:]
    var queue: [String] = []
    var policies: ServerAccountPolicyValues?

    var description: String {
        var lines: [String] = []
        for (id, podcast) in podcasts.sorted(by: { $0.key < $1.key }) { lines.append("podcast \(id.prefix(10)) \(podcast)") }
        for (id, episode) in episodes.sorted(by: { $0.key < $1.key }) { lines.append("episode \(id.prefix(10)) \(episode)") }
        lines.append("queue \(queue.map { $0.prefix(10) })")
        lines.append("policies \(String(describing: policies))")
        return lines.joined(separator: "\n")
    }

    var withoutTitles: SyncedView {
        var copy = self
        for key in copy.podcasts.keys { copy.podcasts[key]?.title = nil }
        for key in copy.episodes.keys { copy.episodes[key]?.title = nil }
        return copy
    }

    /// The differences, field by field.
    func differences(from other: SyncedView) -> [String] {
        var result: [String] = []
        for id in Set(podcasts.keys).union(other.podcasts.keys).sorted() where podcasts[id] != other.podcasts[id] {
            result.append("podcast \(id.prefix(12)): \(String(describing: podcasts[id])) vs \(String(describing: other.podcasts[id]))")
        }
        for id in Set(episodes.keys).union(other.episodes.keys).sorted() where episodes[id] != other.episodes[id] {
            result.append("episode \(id.prefix(12)): \(String(describing: episodes[id])) vs \(String(describing: other.episodes[id]))")
        }
        if queue != other.queue { result.append("queue \(queue.map { $0.prefix(8) }) vs \(other.queue.map { $0.prefix(8) })") }
        if policies != other.policies { result.append("policies \(String(describing: policies)) vs \(String(describing: other.policies))") }
        return result
    }
}

extension ServerLibraryFixture {
    /// Rows of a library database, read through its own read-only connection.
    static func read(_ url: URL, _ sql: String) throws -> [[String?]] {
        let connection = try LibrarySQLite(readingOnly: url)
        defer { try? connection.close() }
        return try connection.rows(sql).map { row in
            row.map { value in
                switch value {
                case .integer(let number): String(number)
                case .real(let number): String(number)
                case .text(let text): text
                case .blob(let data): data.base64EncodedString()
                case .null: nil
                }
            }
        }
    }
}

extension FeedLibraryStore {
    /// The synced view of the account this library shows (wire IDs; local folders and unregistered previews left out).
    func syncedViewForTesting() throws -> SyncedView {
        var view = SyncedView()
        try database.transaction(write: false) {
            var podcastOfFeed: [Int64: String] = [:]
            for row in try database.rows("SELECT podcast_id, feed_id FROM ntp_podcasts WHERE feed_id IS NOT NULL AND pinned_removal = 0") {
                if let podcast = row[0].text, let feed = row[1].integer { podcastOfFeed[feed] = podcast }
            }
            var wireOfEpisode: [Int64: String] = [:]
            for row in try database.rows("SELECT episode_id, local_id FROM ntp_episodes WHERE local_id IS NOT NULL") {
                if let wire = row[0].text, let local = row[1].integer { wireOfEpisode[local] = wire }
            }
            var credentials: [Int64: String] = [:]
            for row in try database.rows("SELECT f.feed_id, s.secret_id FROM feed_credentials f LEFT JOIN ntp_secrets s ON s.credential_id = f.credential_id") {
                // A credential no secret maps is one the server never held: cleared (empty) credentials.
                if let feed = row[0].integer, let secret = row[1].text { credentials[feed] = secret }
            }
            for feed in try loadFeeds() {
                guard let podcast = podcastOfFeed[feed.id] else { continue }
                view.podcasts[podcast] = .init(subscription: feed.subscriptionState, keepUpdated: feed.keepUpdated,
                                               newEpisodesAction: feed.newEpisodesAction,
                                               source: ContractURL.normalize(ContractURL.stripUserinfo(feed.source)),
                                               title: feed.metadata.title, credentials: credentials[feed.id])
                for episode in feed.episodes {
                    guard let wire = wireOfEpisode[episode.id] else { continue }
                    let state = episode.userState
                    view.episodes[wire] = .init(playState: state.playState, favorite: state.isFavorite, position: state.positionMilliseconds,
                                                lastPlayed: state.lastPlayedTimeMilliseconds, history: state.lastPlayedHistoryMilliseconds,
                                                playedTime: state.playedDurationMilliseconds, title: episode.details.title)
                }
            }
            view.queue = try queueEpisodeIDs().compactMap { wireOfEpisode[$0] }
        }
        view.policies = try serverAccountPolicies()
        return view
    }

    /// Appends a fact to the outbox as a device's recorder would, without changing rows (a test stand-in for
    /// another device's recording, or for a fact the server refuses).
    @discardableResult
    func appendFactForTesting(type: String, targets: [ServerFactTarget], payload: ContractObject, dependencies: [String] = [],
                              overlays: [ServerOverlay] = [], now: Date = Date()) throws -> String {
        let context = try serverLibraryContext()
        let time = try milliseconds(now)
        return try database.transaction {
            try ServerOutboxWriter(database: database, context: context)
                .appendFact(type: type, targets: targets, payload: payload, dependencies: dependencies, overlays: overlays,
                            clientTime: time, now: time)
        }
    }

    /// An episode reference `{episode_id, podcast_id, generation_id, occurrence}` of a local episode, from its records.
    func episodeRefForTesting(_ localID: Int64) throws -> (ref: ContractJSON, target: ServerFactTarget)? {
        guard let row = try database.rows("SELECT n.episode_id, n.podcast_id, p.live_generation, n.occurrence FROM ntp_episodes n JOIN ntp_podcasts p ON p.podcast_id = n.podcast_id WHERE n.local_id = ?",
                                          [.integer(localID)]).first,
              let episode = row[0].text, let podcast = row[1].text, let generation = row[2].text else { return nil }
        let occurrence = try row[3].data.map { try ContractJSON.decode($0) } ?? ["k": "none", "v": ""]
        return (["episode_id": .string(episode), "podcast_id": .string(podcast), "generation_id": .string(generation), "occurrence": occurrence],
                ServerFactTarget(entity: "episode", id: episode, generation: generation))
    }

    func localEpisodeForTesting(wire: String) throws -> Int64? {
        try database.rows("SELECT local_id FROM ntp_episodes WHERE episode_id = ?", [.text(wire)]).first?.first?.integer
    }

    func wireEpisodeForTesting(_ local: Int64) throws -> String? {
        try database.rows("SELECT episode_id FROM ntp_episodes WHERE local_id = ?", [.integer(local)]).first?.first?.text
    }

    func feedOfPodcastForTesting(_ podcast: String) throws -> Int64? {
        try database.rows("SELECT feed_id FROM ntp_podcasts WHERE podcast_id = ?", [.text(podcast)]).first?.first?.integer
    }

    func podcastOfFeedForTesting(_ feed: Int64) throws -> String? {
        try database.rows("SELECT podcast_id FROM ntp_podcasts WHERE feed_id = ?", [.integer(feed)]).first?.first?.text
    }
}

/// Listening facts as a device records them (here they are written to a library's
/// outbox directly, so two phones can be made to listen to the same episode): one session of an episode.
struct RemoteSession {
    let store: FeedLibraryStore
    let episode: Int64
    let session = ContractIdentity.randomUUID()
    let baseline = ContractIdentity.randomUUID()
    var ordinal: Int64 = 0
    /// The op ID of the session's start: its claim.
    private(set) var startOp: String?

    init(store: FeedLibraryStore, episode: Int64) { self.store = store; self.episode = episode }

    private func reference() async throws -> (ref: ContractJSON, target: ServerFactTarget) {
        guard let ref = try await store.episodeRefForTesting(episode) else { throw HarnessError.server("no reference for \(episode)") }
        return ref
    }

    mutating func start(at position: Int64, now: Date = Date(), dependencies: [String] = []) async throws {
        let ref = try await reference()
        startOp = try await store.appendFactForTesting(type: "session.start", targets: [ref.target], payload: [
            "episode": ref.ref, "session_id": .string(session), "start_position": .integer(position), "activity": true,
            "baseline": .string(baseline)], dependencies: dependencies, now: now)
    }

    mutating func checkpoint(position: Int64, contribution: Int64, now: Date = Date()) async throws {
        let ref = try await reference()
        ordinal += 1
        try await store.appendFactForTesting(type: "session.checkpoint", targets: [ref.target], payload: [
            "episode": ref.ref, "session_id": .string(session), "ordinal": .integer(ordinal), "position": .integer(position),
            "contribution": .integer(contribution), "activity": true], now: now)
    }

    /// The session's end; `duration` is the duration the player measured, reported to the server (PROTOCOL §8).
    mutating func end(position: Int64, contribution: Int64, completed: Bool, duration: Int64? = nil, now: Date = Date()) async throws {
        let ref = try await reference()
        ordinal += 1
        var payload: ContractObject = [
            "episode": ref.ref, "session_id": .string(session), "ordinal": .integer(ordinal), "position": .integer(position),
            "contribution": .integer(contribution), "activity": true, "reason": completed ? "ended" : "switched",
            "completed": .bool(completed), "threshold_ms": 30_000, "remove_from_queue": false, "history": true]
        if let duration { payload["duration"] = .integer(duration) }
        try await store.appendFactForTesting(type: "session.end", targets: [ref.target], payload: payload, now: now)
    }

    /// The lazy finalization of a paused session (PROTOCOL §8): completes only if its claim still owns the position.
    func finalize(completed: Bool, now: Date = Date()) async throws {
        let ref = try await reference()
        try await store.appendFactForTesting(type: "session.finalize", targets: [ref.target], payload: [
            "episode": ref.ref, "session_id": .string(session), "ordinal": .integer(ordinal), "claim_id": .string(startOp ?? ""),
            "completed": .bool(completed), "threshold_ms": 30_000, "remove_from_queue": false, "history": true], now: now)
    }
}
