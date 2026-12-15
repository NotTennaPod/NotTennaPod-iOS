import Foundation
import Testing
@testable import NotTennaPodCore

/// Replace library on the phone (PROTOCOL §17.16) against the pinned server: libraries of one account are told apart by
/// their log; a phone whose library was replaced is told when, starts over keeping its library, and never sends that
/// library's changes to the new one; undoing the Replace by restoring the pre-replace backup hands the earlier library back
/// to the phone that switched, on its post-replace installation, without signing in, while a phone that was off meanwhile
/// stays signed in and recovers.
@MainActor @Suite(.serialized) struct ServerReplaceLibraryTests {
    typealias World = ServerAccountsTests.World
    static let password = "alice-password-1"

    /// The account's Android database the Replace imports.
    static var replacement: Data {
        get throws { try Data(contentsOf: ExchangeServer.repositoryRoot.appendingPathComponent("TestSupport/Data/subscriptions-screen/databases/mixed.db")) }
    }

    /// iOSLibrariesKeyedByLogID: after a Replace, the phone's next exchange meets `401`; signed in again, `lineage_unknown`
    /// names the account's new library and when it was replaced, which the page says, offering Start over; the change this
    /// library had not sent stays in it and never reaches the new library. Starting over attaches the new library under a
    /// fresh installation, keeping this one; logged out, signing in resumes the new library (its log is the account's), and
    /// the earlier library's own Log in starts a new attachment on a fresh installation instead of resuming a library of
    /// another log. Every sign-in, "Sign in again" too, carries the version both speak. The account deleted and made again,
    /// the kept library's Log in attaches the new account on a fresh installation, never the kept library's.
    @Test func aReplacedLibraryIsToldApartByItsLog() async throws {
        let http = RecordingHTTP()
        try await Self.world(http: http) { world, feeds, account in
            let old = try await world.attachEmpty(username: "alice", password: Self.password)
            let oldInstall = try #require(try StoreServerLibraryProvisioning().installID(of: world.location(old)))
            try await world.subscribe(old, "sent", feeds)
            #expect(try await world.exchange().pause == nil)
            let oldLog = try #require(try StoreServerLibraryProvisioning().logID(of: world.location(old)))
            // A change the Replace catches.
            try await world.subscribe(old, "unsent", feeds)

            let replaced = try await ServerAccountsTests.AdminSession(user: "alice", password: Self.password, server: world.server)
                .importLibrary(try Self.replacement, replace: "alice")
            let replacedAt = try #require(replaced["updated_at"] as? Int)
            #expect(try await world.exchange().pause == .signIn, "the Replace signed this phone out")
            try await world.accounts.signInAgain(password: Self.password)
            let unknown = try await world.exchange(resuming: true)
            #expect(http.versions("/v1/auth/device").count >= 2 && Set(http.versions("/v1/auth/device")) == ["2"], "\(http.versions("/v1/auth/device"))")
            #expect(unknown.pause == .lineageUnknown)
            let library = try #require(unknown.accountLibrary, "lineage_unknown names the account's library")
            #expect(library.logID != oldLog && library.replacedAt == Int64(replacedAt))
            var page = world.accounts.page(otherProvider: false)
            #expect(page.condition == .libraryReplaced(Date(timeIntervalSince1970: Double(replacedAt) / 1_000)), "\(String(describing: page.condition))")
            #expect(page.subtitle == .paused && page.rows.contains(.startOver))
            #expect(try StoreServerLibraryProvisioning().unsentChanges(of: world.location(old)) == 1, "the caught change stays here")

            // Start over: the account's library attaches under a fresh installation; this one is kept with its change.
            let info = try await world.accounts.info(world.address)
            let pending = try await world.accounts.signIn(world.address, info: info, username: "alice", password: Self.password)
            #expect(pending.kind == .firstAttachment && pending.installID != oldInstall)
            try await world.accounts.startOver(pending, scene: nil)
            let new = try await world.attached(besides: [old])
            #expect(try StoreServerLibraryProvisioning().logID(of: world.location(new)) == library.logID)
            #expect(try world.feeds(new).contains("sent") == false, "the new library is the replacing file's")
            #expect(try world.feeds(new).contains("unsent") == false, "nothing of the earlier library is sent to it")
            #expect(try StoreServerLibraryProvisioning().unsentChanges(of: world.location(old)) == 1)
            await world.accounts.refresh()
            page = world.accounts.page(otherProvider: false)
            #expect(page.mode == .server && page.keptLibraries.map(\.entry.id) == [old], "the earlier library is listed")
            #expect(page.rows.last == .keptLibraries)

            // Logged out, both are kept; signing in resumes the library of the account's log.
            try await world.accounts.logout(.goBack, scene: nil)
            let again = try await world.accounts.signIn(world.address, info: info, username: "alice", password: Self.password)
            #expect(again.kind == .resume(libraryID: new), "\(again.kind)")
            await world.accounts.discard(again)
            // The earlier library's own Log in: its log is not the account's, so it is not resumed, and its installation
            // stays its own.
            let earlier = try await world.accounts.signIn(world.address, info: info, username: "alice", password: Self.password, library: old)
            #expect(earlier.kind == .firstAttachment, "\(earlier.kind)")
            #expect(earlier.installID != oldInstall)
            await world.accounts.discard(earlier)

            // The account made again under the same name: the kept library of the earlier account lends nothing.
            let newInstall = try #require(try StoreServerLibraryProvisioning().installID(of: world.location(new)))
            try await world.admin.send("POST", "v1/admin/accounts/\(account)/delete", ["confirm_username": "alice"])
            _ = try await world.admin.account("alice", password: Self.password)
            let recreated = try await world.accounts.signIn(world.address, info: info, username: "alice", password: Self.password, library: new)
            #expect(recreated.kind == .firstAttachment && recreated.installID != newInstall, "\(recreated.kind)")
            await world.accounts.discard(recreated)
        }
    }

    /// JourneyUndoReplace (PROTOCOL §17.16 "Undo"), with the phone that switched and a phone that was off: A's change is
    /// caught by the Replace, A starts over and makes a change in the new library; B made no request meanwhile. The
    /// pre-replace backup is restored. A's new library meets `lineage_unknown` naming the earlier library, which A keeps: that
    /// library takes A's post-replace installation and recovers on a successor of it, sending its change; nobody signs in, and
    /// the new library is kept with its own change, which never reaches the restored library. B stays signed in, meets
    /// `lineage_mismatch`, recovers, and shows A's change.
    @Test func undoingAReplaceHandsTheEarlierLibraryBackWithoutSigningIn() async throws {
        try await Self.world { world, feeds, _ in
            let old = try await world.attachEmpty(username: "alice", password: Self.password)
            try await world.subscribe(old, "sent", feeds)
            #expect(try await world.exchange().pause == nil)
            let b = try await ExchangePhone.attach(server: world.server, root: world.root.appendingPathComponent("b"), name: "B",
                                                   password: Self.password, recoverable: true)
            await b.exchange()
            try await world.subscribe(old, "caught", feeds)

            let web = try await ServerAccountsTests.AdminSession(user: "alice", password: Self.password, server: world.server)
            let replaced = try await web.importLibrary(try Self.replacement, replace: "alice")
            let backup = try #require(replaced["pre_replace_backup"] as? String)
            #expect(try await world.exchange().pause == .signIn)
            try await world.accounts.signInAgain(password: Self.password)
            #expect(try await world.exchange(resuming: true).pause == .lineageUnknown)
            let info = try await world.accounts.info(world.address)
            try await world.accounts.startOver(try await world.accounts.signIn(world.address, info: info, username: "alice", password: Self.password),
                                               scene: nil)
            let new = try await world.attached(besides: [old])
            let newInstall = try #require(try StoreServerLibraryProvisioning().installID(of: world.location(new)))
            #expect(try await world.exchange().pause == nil)
            try await world.subscribe(new, "after-replace", feeds)
            // The earlier library had a recovery under way on its own installation (a restore before the Replace): the hand-over
            // starts it afresh on the new installation.
            let earlier = try LibrarySQLite(url: world.location(old).database)
            try earlier.transaction {
                try FeedLibraryStore.storeRecovery(ServerRecoveryRecord(cause: .lineageMismatch, from: nil, startedAt: 0), earlier)
            }
            try earlier.close()

            try await world.undo(backup)
            var signIns = 0
            world.accounts.onSignedInAgain = { signIns += 1 }
            let oldLog = try StoreServerLibraryProvisioning().logID(of: world.location(old))
            let met = try await world.exchange()
            #expect(met.pause == .lineageUnknown && met.accountLibrary?.logID == oldLog)
            try await world.waitFor("the earlier library back") { world.open == .server(old) }
            #expect(world.registry.library(old)?.state == .active && world.registry.library(new)?.state == .inactive)
            #expect(try world.secrets.installation(library: new, install: newInstall) == nil, "the installation is the earlier library's now")
            // It recovers on a successor of that installation, which it asks for before it sends anything, and sends its
            // change; nothing asks for a sign-in.
            var sent: [String] = []
            for _ in 0..<4 where try StoreServerLibraryProvisioning().unsentChanges(of: world.location(old)) > 0 {
                let report = try await world.exchange { sent.append($0) }
                #expect(report.pause != .signIn && report.error == nil, "\(String(describing: report.pause)) \(report.error ?? "")")
            }
            let recovered = try await world.exchange()
            #expect(recovered.pause == nil && recovered.error == nil, "\(String(describing: recovered.pause)) \(recovered.error ?? "")")
            #expect(sent.first == "v1/installations/successor", "\(sent)")
            #expect(signIns == 0 && world.accounts.page(otherProvider: false).condition != .needsSignIn, "nobody signs in")
            let install = try #require(try StoreServerLibraryProvisioning().installID(of: world.location(old)))
            #expect(install != newInstall, "a successor of the post-replace installation carries the earlier library")
            #expect(try StoreServerLibraryProvisioning().unsentChanges(of: world.location(old)) == 0, "its change was sent")
            #expect(try StoreServerLibraryProvisioning().unsentChanges(of: world.location(new)) == 1, "the new library keeps its own")

            // B made no request since the Replace: still signed in, it recovers on the restored library.
            var shown: [String] = []
            let deadline = ContinuousClock.now + .seconds(30)
            while !shown.contains("caught"), ContinuousClock.now < deadline {
                let report = await b.engine.exchange()
                #expect(report.pause != .signIn, "B stays signed in")
                shown = try b.rows("SELECT title FROM feeds").compactMap { $0[0] }
            }
            #expect(shown.contains("caught"), "the change the Replace caught arrived: \(shown)")
            #expect(!shown.contains("after-replace"), "the replaced library's change stays on A")
            let final = await b.engine.exchange()
            #expect(final.pause == nil && final.error == nil)
            await b.close()

            // Logged out, the replaced library's own Log in: it is not resumed (the account's library is the earlier one again),
            // and its installation, which the earlier library continues on, is not used again.
            try await world.accounts.logout(.goBack, scene: nil)
            let replacedLogIn = try await world.accounts.signIn(world.address, info: info, username: "alice", password: Self.password, library: new)
            #expect(replacedLogIn.kind == .firstAttachment && replacedLogIn.installID != newInstall, "\(replacedLogIn.kind)")
            await world.accounts.discard(replacedLogIn)
        }
    }

    /// A Replace undone while the app is not running: at the next launch the open library meets `lineage_unknown` before the
    /// account service has read anything, and the earlier library still takes over, without a "Synchronization failed".
    @Test func anUndoFoundAtLaunchHandsOver() async throws {
        try await Self.world { world, feeds, _ in
            let (old, _) = try await Self.replacedStartedOverAndUndone(world, feeds)
            world.relaunchAccounts()
            var told: [ServerSynchronizationPage.Condition?] = []
            world.accounts.onPersonNeeded = { told.append($0) }
            #expect(try await world.exchange().pause == .lineageUnknown)
            try await world.waitFor("the earlier library back") { world.open == .server(old) }
            #expect(!told.contains { $0 != nil }, "\(told)")
        }
    }

    /// Start over when the account's library is one this device keeps (the paused page reached before a hand-over, or a
    /// protocol-1 server): signing in resumes that library, and this one steps aside as for any resume.
    @Test func startingOverOntoAKeptLibraryResumesIt() async throws {
        try await Self.world { world, feeds, _ in
            let (old, new) = try await Self.replacedStartedOverAndUndone(world, feeds)
            let info = try await world.accounts.info(world.address)
            let pending = try await world.accounts.signIn(world.address, info: info, username: "alice", password: Self.password)
            #expect(pending.kind == .resume(libraryID: old), "\(pending.kind)")
            try await world.accounts.startOver(pending, scene: nil)
            try await world.waitFor("the earlier library back") { world.open == .server(old) }
            #expect(world.registry.library(old)?.state == .active && world.registry.library(new)?.state == .inactive)
        }
    }

    /// A phone behind the backup recovers once after a restore: the commits from before the restore it catches up with keep the
    /// server's epoch in its cursor, so its next request is ordinary (one successor, one restore line).
    @Test(arguments: [true, false]) nonisolated func aPhoneBehindTheBackupRecoversOnce(protocol1: Bool) async throws {
        try await ExchangeWorld.run { world in
            let b = try await world.device("B", protocol1: protocol1)
            let a = try await world.device("A", protocol1: protocol1)
            _ = try await a.store.insert(ServerLibraryFixture.fetched(world.url("one.xml")))
            await a.exchange()
            let backup = try await world.backUp()
            try await world.restore(backup)
            for _ in 0..<3 { _ = await b.engine.exchange() }
            let final = await b.engine.exchange()
            #expect(final.pause == nil && final.error == nil, "\(String(describing: final.pause)) \(final.error ?? "")")
            let successors = b.transport.requests.filter { $0.path == "v1/installations/successor" }.count
            #expect(successors == 1, "\(successors) successors")
            let started = try await b.log().filter { $0.detail == "the server was restored from a backup: recovery starts" }.count
            #expect(started == 1, "\(started) recoveries")
            await a.close(); await b.close()
        }
    }

    /// Protocol 1 unchanged: a `lineage_unknown` without a library (a protocol-1 server's) pauses as before, keeps nothing and
    /// names no library; a protocol-2 one keeps the library with its pause, reports it after a relaunch, and signing in
    /// again (`resume`) forgets it.
    @Test nonisolated func lineageUnknownKeepsTheLibraryItNames() async throws {
        try await ExchangeWorld.run { world in
            let a = try await world.attach("A")
            for library in [nil, ServerAccountLibrary(logID: ContractIdentity.randomUUID(), replacedAt: 1_700_000_000_000)] {
                let body: ContractJSON = library.map { ["error": "lineage_unknown", "library": $0.json] } ?? ["error": "lineage_unknown"]
                a.transport.handler = { _, _, _, _ in throw HTTPServerExchangeTransport.decodeError(status: 409, body: body) }
                let report = await a.engine.exchange()
                #expect(report.pause == .lineageUnknown)
                #expect(report.accountLibrary == library)
                let kept = try ServerLibraryFixture.rows(at: try #require(a.location.syncDatabase),
                                                         "SELECT count(*) FROM protocol2_state WHERE key = 'account_library'")
                #expect(kept == [[library == nil ? "0" : "1"]])
                a.transport.handler = nil
                try await a.relaunch()
                #expect(await a.engine.storedState().accountLibrary == library, "kept with the pause")
                try await a.engine.resume()
                #expect(await a.engine.storedState().accountLibrary == nil)
            }
        }
    }

    // MARK: - The world

    /// A library with a change the Replace catches; the Replace; Start over onto the new library, which makes a change of its
    /// own; then the Replace undone by restoring its pre-replace backup. Returns the earlier and the new library.
    static func replacedStartedOverAndUndone(_ world: World, _ feeds: URL) async throws -> (old: String, new: String) {
        let old = try await world.attachEmpty(username: "alice", password: password)
        try await world.subscribe(old, "caught", feeds)
        let replaced = try await ServerAccountsTests.AdminSession(user: "alice", password: password, server: world.server)
            .importLibrary(try replacement, replace: "alice")
        let backup = try #require(replaced["pre_replace_backup"] as? String)
        #expect(try await world.exchange().pause == .signIn)
        try await world.accounts.signInAgain(password: password)
        #expect(try await world.exchange(resuming: true).pause == .lineageUnknown)
        let info = try await world.accounts.info(world.address)
        try await world.accounts.startOver(try await world.accounts.signIn(world.address, info: info, username: "alice", password: password),
                                           scene: nil)
        let new = try await world.attached(besides: [old])
        try await world.subscribe(new, "after-replace", feeds)
        try await world.undo(backup)
        return (old, new)
    }

    /// The account client's requests through the system's transport, each with the version it carried.
    final class RecordingHTTP: SynchronizationHTTPTransport, @unchecked Sendable {
        private let inner = URLSessionSynchronizationTransport()
        private let lock = NSLock()
        private var seen: [(path: String, version: String?)] = []
        func send(_ request: URLRequest) async throws -> SynchronizationHTTPResponse {
            lock.withLock { seen.append((request.url?.path ?? "", request.value(forHTTPHeaderField: "NotTennaPod-Protocol"))) }
            return try await inner.send(request)
        }
        func versions(_ path: String) -> [String?] { lock.withLock { seen.filter { $0.path == path }.map(\.version) } }
    }

    /// The account service's world with the account "alice" (its ID passed on), and a loopback server of podcasts: `/<title>.xml` is the podcast
    /// titled so, which the server can fetch.
    static func world(http: (any SynchronizationHTTPTransport)? = nil, _ body: (World, URL, String) async throws -> Void) async throws {
        let server = try await ExchangeServer.start()
        let feeds: LoopbackHTTPServer
        let world: World
        let account: String
        do {
            feeds = try await LoopbackHTTPServer.start { request in
                let title = String((request.path.split(separator: "?").first ?? "").dropFirst().dropLast(4))
                return .init(headers: ["Content-Type": "application/rss+xml"],
                             body: Data(ServerAgreementTests.rss(title: title, prefix: title, count: 2).utf8))
            }
            world = try World(server: server, admin: try await ServerAccountsTests.AdminSession(server: server), http: http)
            account = try await world.admin.account("alice", password: password)
        } catch { server.stop(); throw error }
        let base = URL(string: "http://127.0.0.1:\(feeds.url.port!)")!
        do { try await body(world, base, account) } catch { world.cleanUp(); feeds.stop(); server.stop(); throw error }
        world.cleanUp(); feeds.stop(); server.stop()
    }
}

extension ServerAccountsTests.World {
    /// A subscription to the podcast titled `title` (served at `feeds`) made on library `id` (not open: written through its own store), not yet sent.
    func subscribe(_ id: String, _ title: String, _ feeds: URL) async throws {
        let store = try FeedLibraryStore(url: location(id).database)
        _ = try await store.insert(ServerLibraryFixture.fetched(feeds.appendingPathComponent("\(title).xml").absoluteString, title: title))
        try await store.close()
    }

    /// The titles of library `id`'s podcasts.
    func feeds(_ id: String) throws -> [String] {
        try ServerLibraryFixture.read(location(id).database, "SELECT title FROM feeds").compactMap { $0[0] }
    }

    /// The open library's exchange, as the app runs it (the token the Keychain holds for its installation, which recovery
    /// and the hand-over change), its report given to the account service as the app does.
    /// `requests`: the paths it sent, in order. `resuming`: the person signed in again, so the exchange resumes first
    /// (`onSignedInAgain`, the app's scheduler resuming its engine).
    func exchange(resuming: Bool = false, requests: ((String) -> Void)? = nil) async throws -> ServerExchangeReport {
        guard case .server(let id) = open else { throw HarnessError.server("no server library is open") }
        let store = try FeedLibraryStore(url: location(id).database)
        let secrets = secrets
        let transport = ProxyTransport(HTTPServerExchangeTransport(base: server.base, token: {
            guard let install = try await store.serverInstallationID() else { return nil }
            return try secrets.installation(library: id, install: install)?.usableToken
        }))
        let engine = try ServerSyncEngine(store: store, location: location(id), transport: transport, vault: feedVault,
                                          installations: ServerInstallationKeychain(libraryID: id, secrets: secrets, device: DevicePhone.device))
        if resuming { try await engine.resume() }
        let report = await engine.exchange()
        await engine.close()
        try await store.close()
        for request in transport.requests { requests?(request.path) }
        accounts.exchangeReported(report)
        return report
    }

    /// The library a first attachment made (not one of `known`), once the graph opened it.
    func attached(besides known: Set<String>) async throws -> String {
        try await waitFor("the attachment") { registry.libraries.contains { !known.contains($0.id) && $0.state == .active } && open != .standalone }
        let id = try #require(registry.libraries.first { !known.contains($0.id) && $0.state == .active }?.id)
        try await waitFor("the switch") { open == .server(id) }
        return id
    }

    /// Undo of Replace library (PROTOCOL §17.16): the server stopped, its key bundle exported, and the pre-replace backup
    /// restored with the restore command.
    func undo(_ backup: String) async throws {
        let keys = root.appendingPathComponent("keys.bundle"), passphrase = root.appendingPathComponent("passphrase")
        let copy = root.appendingPathComponent("pre-replace")
        try Data("a test passphrase\n".utf8).write(to: passphrase)
        server.stop(keepingData: true)
        _ = try server.command(["keys", "export", "--data-dir", server.data.path, "--out", keys.path, "--passphrase-file", passphrase.path])
        try FileManager.default.copyItem(at: server.data.appendingPathComponent("backups").appendingPathComponent(backup), to: copy)
        _ = try server.command(["restore", "--data-dir", server.data.path, "--from", copy.path, "--keys", keys.path,
                                "--passphrase-file", passphrase.path])
        try await server.launch()
    }
}
