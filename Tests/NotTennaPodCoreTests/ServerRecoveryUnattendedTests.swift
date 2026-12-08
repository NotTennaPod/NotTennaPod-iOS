import Darwin
import Foundation
import Testing
@testable import NotTennaPodCore

/// Sync recovers by itself from what normal use of the server produces (a restart, a copied data folder, a slow
/// answer): nothing is asked of the person unless something genuinely needs them, every change reaches the server, and
/// the page names what holds sync back. Each request of a recovery is recorded (path, bytes each way, time).
@Suite(.serialized) struct ServerRecoveryUnattendedTests {
    typealias Agreement = ServerExchangeAgreementTests
    typealias Copies = ServerCopiesTests
    typealias PushPull = ServerExchangePushPullTests
    typealias Recovery = ServerRecoveryTests

    /// Every request through a phone's transport: what was sent and answered, and how long it took.
    final class Wire: @unchecked Sendable {
        struct Request {
            var path: String; var sent: Int; var received: Int; var milliseconds: Double; var outcome: String
            var operations = 0
        }
        private let lock = NSLock()
        private var list: [Request] = []
        var requests: [Request] { lock.withLock { list } }
        func reset() { lock.withLock { list = [] } }
        func add(_ request: Request) { lock.withLock { list.append(request) } }

        /// Forwards to the server, recording each request; `refuse` answers instead (nothing reaches the server).
        func install(on transport: ProxyTransport, refuse: (@Sendable (String, Int) -> ServerExchangeError?)? = nil) {
            transport.handler = { [self] method, path, body, server in
                let sent = (try? body?.canonicalData().count) ?? 0
                let operations = body?["operations"]?.arrayValue?.count ?? 0
                let clock = ContinuousClock(), started = clock.now
                func elapsed() -> Double { FeedLibraryStore.milliseconds(started.duration(to: clock.now)) }
                if let error = refuse?(path, sent) {
                    add(Request(path: path, sent: sent, received: 0, milliseconds: elapsed(), outcome: "\(error)", operations: operations))
                    throw error
                }
                do {
                    let answer = try await server.send(method, path, body: body)
                    add(Request(path: path, sent: sent, received: (try? answer.canonicalData().count) ?? 0, milliseconds: elapsed(), outcome: "ok",
                                operations: operations))
                    return answer
                } catch {
                    add(Request(path: path, sent: sent, received: 0, milliseconds: elapsed(), outcome: "\(error)", operations: operations))
                    throw error
                }
            }
        }

        func summary(_ label: String) -> String {
            let all = requests
            var lines = ["MEASURE \(label): \(all.count) requests, \(all.map(\.sent).reduce(0, +)) B sent, \(all.map(\.received).reduce(0, +)) B received"]
            var byPath: [String: (count: Int, sent: Int, received: Int, ms: Double)] = [:]
            for request in all {
                let key = request.path.hasPrefix("v1/secrets/") ? "v1/secrets/…" : request.path
                var value = byPath[key] ?? (0, 0, 0, 0)
                value.count += 1; value.sent += request.sent; value.received += request.received; value.ms += request.milliseconds
                byPath[key] = value
            }
            for (path, value) in byPath.sorted(by: { $0.key < $1.key }) {
                lines.append(String(format: "MEASURE   %@: %d requests, %d B sent, %d B received, %.0f ms", path, value.count, value.sent, value.received, value.ms))
            }
            return lines.joined(separator: "\n")
        }
    }

    /// The server's data folder copied as it is while the server is stopped (moved to another disk, a volume recreated,
    /// a backup tool's copy put back): the same content in new files.
    static func copyDataFolderInPlace(_ server: ExchangeServer) throws {
        let files = FileManager.default
        for name in ["nottennapod.db", "nottennapod.db-wal", "nottennapod.db-shm"] {
            let file = server.data.appendingPathComponent(name)
            guard files.fileExists(atPath: file.path) else { continue }
            let copy = server.data.appendingPathComponent(name + ".copy")
            try files.copyItem(at: file, to: copy)
            try files.removeItem(at: file)
            try files.moveItem(at: copy, to: file)
        }
    }

    static func unsent(_ phone: DevicePhone) async throws -> Int { try await phone.store.serverUnsentChanges() }

    /// One value from the running server's database, read through the `sqlite3` tool, read-only.
    static func serverQuery(_ server: ExchangeServer, _ sql: String) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        process.arguments = ["-readonly", server.data.appendingPathComponent("nottennapod.db").path, sql]
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The owner's case: the server starts on a database whose content is exactly what it served (a copy of the file,
    /// as a reboot's changed device number made it look), while the phone holds changes it made meanwhile. Nothing was
    /// lost, so nothing is asked of the person: no sign-in, no recovery to watch, every change sent. The server tells an
    /// identical copy from a restore by content (PROTOCOL §11.3).
    @Test func aServerStartedOnAnIdenticalCopyOfItsDatabaseNeedsNothingFromThePerson() async throws {
        try await ExchangeWorld.run { world in
            let (a, ids) = try await Copies.subscribed(world)
            await a.exchange()
            world.server.stop(keepingData: true)
            try Self.copyDataFolderInPlace(world.server)
            try await world.server.launch()
            try await a.store.setFavorite(episodeID: ids[0], favorite: true)
            try await a.store.markEpisodePlayed(episodeID: ids[1], played: true)
            _ = try await a.store.enqueue([ids[2]])
            let wire = Wire()
            wire.install(on: a.transport)
            let clock = ContinuousClock(), started = clock.now
            var pauses: [ServerPauseReason] = [], exchanges = 0
            for _ in 0..<6 {
                let report = await a.engine.exchange()
                exchanges += 1
                if let pause = report.pause { pauses.append(pause) }
                if report.pause == nil, report.recovery == nil, report.retryAfter == nil, try await Self.unsent(a) == 0 { break }
            }
            print(wire.summary("identical database copy, \(exchanges) exchanges, \(String(format: "%.1f", FeedLibraryStore.milliseconds(started.duration(to: clock.now)) / 1_000)) s"))
            let recovery = try await a.store.serverRecovery()
            print("MEASURE identical database copy: pauses \(pauses.map(\.rawValue)), recovery \(recovery.map { "prefix \($0.prefix == true), finished \($0.finished)" } ?? "none")")
            #expect(!pauses.contains(.signIn), "a server that lost nothing asks nobody to sign in again (paused for: \(pauses.map(\.rawValue)))")
            #expect(recovery == nil, "a server that lost nothing needs no recovery")
            let left = try await Self.unsent(a)
            #expect(left == 0, "every change made meanwhile reached the server (\(left) unsent)")
        }
    }

    /// A push body the server (or the path to it) cannot answer before the phone gives up: the old server's work is
    /// lost each time and nothing commits. The phone sends less at a time until it gets through, so its changes reach
    /// the server instead of the same body being sent again at every exchange, and pulls go on meanwhile.
    @Test func aPushThatTimesOutIsSentInSmallerPartsUntilEverythingIsSent() async throws {
        try await ExchangeWorld.run(feeds: ["/big.xml": ("Big", "big", 1_500)]) { world in
            let a = try await world.device("A")
            let feed = try await a.store.insert(Agreement.fetched(world.url("big.xml"), title: "Big", prefix: "big", count: 1_500))
            await a.exchange()
            // A day's worth of separate actions, one fact each.
            for episode in feed.episodes { try await a.store.setFavorite(episodeID: episode.id, favorite: true) }
            let facts = try a.rows("SELECT type, count(*), sum(length(fact)) FROM ntp_outbox GROUP BY type")
            print("MEASURE push batches: outbox \(facts)")
            // Above any single fact (the podcast's catalog observation is about 180 KB): only batches can be made smaller.
            let limit = 200_000
            let wire = Wire()
            wire.install(on: a.transport) { path, sent in path == "v1/push" && sent > limit ? .timedOut : nil }
            var exchanges = 0, starved = 0
            for _ in 0..<12 {
                let before = wire.requests.count
                _ = await a.engine.exchange()
                exchanges += 1
                // An exchange whose push got no answer in time still pulls.
                let these = wire.requests.dropFirst(before)
                if let stuck = these.firstIndex(where: { $0.path == "v1/push" && $0.outcome != "ok" }),
                   !these[stuck...].contains(where: { $0.path == "v1/pull" && $0.outcome == "ok" }) { starved += 1 }
                if try await Self.unsent(a) == 0 { break }
            }
            print("MEASURE push batches: left \(try a.rows("SELECT type, count(*), max(length(fact)) FROM ntp_outbox GROUP BY type"))")
            let pushes = wire.requests.filter { $0.path == "v1/push" }
            let refused = pushes.filter { $0.outcome != "ok" }
            print(wire.summary("push batches, \(exchanges) exchanges"))
            print("MEASURE push batches: \(refused.count) pushes over \(limit) B timed out, sizes \(refused.map(\.sent))")
            let left = try await Self.unsent(a), wasted = refused.map(\.sent).reduce(0, +)
            #expect(left == 0, "after \(exchanges) exchanges: \(left) changes unsent; \(refused.count) pushes of \(wasted) B timed out")
            // Each push after one that timed out carries at most half of it, or a single change: never the same body whole again.
            for (index, push) in pushes.enumerated().dropLast() where push.outcome != "ok" && push.operations > 1 {
                let next = pushes[index + 1]
                #expect(next.operations == 1 || next.sent <= push.sent / 2 + 1_024,
                        "after a push of \(push.sent) B (\(push.operations) changes) timed out, the next one carried \(next.sent) B (\(next.operations) changes)")
            }
            #expect(starved == 0, "a push that timed out held no pull back (\(starved) exchanges pulled nothing after it)")
            // What timed out is never sent at that size again: a push of several changes that timed out carried less than
            // every one before it (no small push in between grew the size back).
            let stalled = refused.filter { $0.operations > 1 }.map(\.sent)
            for (index, size) in stalled.enumerated().dropFirst() {
                #expect(size < stalled[..<index].min() ?? .max, "a push grew back to a size that had timed out: \(stalled)")
            }
        }
    }

    /// A server that took the whole request and is still working on it is not "unreachable", and the phone waits as
    /// long as the exchange asks (60 s) before it gives up.
    @Test func aServerStillWorkingOnARequestIsNotReportedUnreachable() async throws {
        let listener = try SilentListener()
        defer { listener.close() }
        let transport = HTTPServerExchangeTransport(base: URL(string: "http://127.0.0.1:\(listener.port)")!, token: { "token" })
        let clock = ContinuousClock(), started = clock.now
        var failure: ServerExchangeError?
        do { _ = try await transport.send("POST", "v1/push", body: ["operations": .array([])]) }
        catch let error as ServerExchangeError { failure = error }
        let seconds = FeedLibraryStore.milliseconds(started.duration(to: clock.now)) / 1_000
        print(String(format: "MEASURE a silent server: the request failed after %.1f s as %@ (%d bytes reached it)", seconds,
                     failure.map { "\($0)" } ?? "nothing", listener.received))
        #expect(listener.received > 0, "the request reached the server")
        #expect(failure == .timedOut, "a server that took the request is not reported unreachable (\(failure.map { "\($0)" } ?? "nothing"))")
        let waited = String(format: "%.1f", seconds)
        #expect(seconds >= 55, "the phone waits the exchange's own 60 s, not \(waited) s")
    }

    /// Exchanges as the scheduler would (waiting out a retry the server or the backoff asks for), until the recovery
    /// finished and nothing is unsent, or `limit` passes. Nothing here needs the person: a pause for signing in again fails
    /// the test.
    static func settle(_ phone: DevicePhone, _ label: String, _ wire: Wire, limit: Duration, playing: Bool = false, foreground: Bool = false,
                       exchanges: Int = 200, reset: Bool = true) async throws -> (seconds: Double, reports: [ServerExchangeReport]) {
        phone.playing.value = playing
        phone.foreground.value = foreground
        let clock = ContinuousClock(), started = clock.now
        var reports: [ServerExchangeReport] = []
        while clock.now < started.advanced(by: limit), reports.count < exchanges {
            let report = await phone.engine.exchange()
            reports.append(report)
            let unsent = try await Self.unsent(phone)
            let record = try await phone.store.serverRecovery()
            print(String(format: "MEASURE %@ exchange %d at %.1f s: pause %@, recovery %@, retry %@, waiting pause %@ background %@, unreachable %@, unsent %d, error %@",
                         label, reports.count, FeedLibraryStore.milliseconds(started.duration(to: clock.now)) / 1_000,
                         report.pause?.rawValue ?? "-", report.recovery?.rawValue ?? "-", report.retryAfter.map { String(format: "%.0f", $0) } ?? "-",
                         "\(report.waitingForPause)", "\(report.waitingForBackground)", "\(report.unreachable)", unsent, report.error ?? "-"))
            if report.pause == .signIn { Issue.record("\(label): asked to sign in again"); break }
            if report.pause == nil, record.map(\.finished) ?? true, unsent == 0, report.retryAfter == nil { break }
            if report.waitingForPause || report.waitingForBackground, exchanges <= 3 { continue }
            if let wait = report.retryAfter { try await Task.sleep(for: .milliseconds(Int(min(wait, 30) * 1_000))) }
        }
        let seconds = FeedLibraryStore.milliseconds(started.duration(to: clock.now)) / 1_000
        print(wire.summary(String(format: "%@: %d exchanges in %.1f s", label, reports.count, seconds)))
        if reset { wire.reset() }
        return (seconds, reports)
    }

    /// The cost of recovering at a library's size (`NTP_RECOVERY_MEASURE` episodes in one podcast, 80 % played): (a) a
    /// start on an identical copy of the database (nothing lost: the prefix path), and (b) a restore from a backup older
    /// than what the phone pushed since, with one change still unsent, first while audio plays, then with the app on
    /// screen, then in the background. Measurements only: they take minutes.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["NTP_RECOVERY_MEASURE"] != nil))
    func recoveryCostsAtALibrarysSize() async throws {
        let size = Int(ProcessInfo.processInfo.environment["NTP_RECOVERY_MEASURE"] ?? "") ?? 2_000
        try await ExchangeWorld.run(feeds: ["/big.xml": ("Big", "big", size)]) { world in
            let a = try await world.device("A")
            let feed = try await a.store.insert(Agreement.fetched(world.url("big.xml"), title: "Big", prefix: "big", count: size))
            let ids = feed.episodes.map(\.id).sorted()
            for chunk in stride(from: 0, to: size * 8 / 10, by: 500) {
                try await a.store.markEpisodesPlayed(episodeIDs: Array(ids[chunk..<min(chunk + 500, size * 8 / 10)]), played: true)
            }
            let wire = Wire()
            wire.install(on: a.transport)
            _ = try await Self.settle(a, "setup \(size)", wire, limit: .seconds(600))
            let setUp = try await Self.unsent(a)
            #expect(setUp == 0, "set up: \(setUp) unsent")

            // (a) Nothing lost: the server starts on an identical copy of its database.
            world.server.stop(keepingData: true)
            try Self.copyDataFolderInPlace(world.server)
            try await world.server.launch()
            try await a.store.setFavorite(episodeID: ids[0], favorite: true)
            _ = try await Self.settle(a, "(a) identical copy \(size)", wire, limit: .seconds(300))

            // (b) A restore from a backup older than what the phone pushed since, one change still unsent.
            let backup = try await world.backUp()
            try await a.store.setFavorite(episodeID: ids[1], favorite: true)
            try await a.store.markEpisodePlayed(episodeID: ids[size - 1], played: true)
            _ = try await Self.settle(a, "pushed after the backup \(size)", wire, limit: .seconds(300))
            _ = try await a.store.enqueue([ids[2]])
            try await world.restore(backup)
            _ = try await Self.settle(a, "(b) restore, audio playing \(size)", wire, limit: .seconds(300), playing: true, exchanges: 3)
            _ = try await Self.settle(a, "(b) restore, app on screen \(size)", wire, limit: .seconds(300), foreground: true, exchanges: 3)
            let done = try await Self.settle(a, "(b) restore, background \(size)", wire, limit: .seconds(900))
            let record = try await a.store.serverRecovery()
            print("MEASURE (b) \(size): recovery prefix \(record?.prefix == true), finished \(record?.finished == true), complete \(record?.complete == true), \(String(format: "%.0f", done.seconds)) s")
            let left = try await Self.unsent(a)
            #expect(record?.finished == true && left == 0, "finished \(record?.finished == true), \(left) unsent")
        }
    }

    /// While a recovery runs, what holds sync back (a change refused, no permitted network, a server that does not
    /// answer) is what the page says: "Restoring…" alone hides why nothing moves, and that a retry is needed.
    @Test func whileARecoveryRunsThePageNamesWhatHoldsItBack() {
        let id = ContractIdentity.randomUUID()
        let entry = LibraryRegistry.ServerLibrary(id: id, serverURL: "https://sync.example.test", serverID: "s",
                                                  accountID: ContractIdentity.randomUUID(), username: "alice", state: .active, createdAt: 0)
        var registry = LibraryRegistry(); registry.libraries = [entry]; registry.active = .server(id)
        func condition(_ signals: ServerSynchronizationSignals) -> ServerSynchronizationPage.Condition? {
            ServerSynchronizationPage.make(registry: registry, open: .server(id), otherProvider: false,
                                           summaries: [id: .init(entry: entry, unsentChanges: 1_232, hasUsableToken: true)], exchange: signals).condition
        }
        #expect(condition(.init(pause: .changeRefused, recovery: .running)) == .changeRefused, "a change waiting for Try again says so")
        #expect(condition(.init(pause: .changeTooLarge, recovery: .running)) == .changeTooLarge, "a change too large says so")
        #expect(condition(.init(recovery: .running, networkWait: .mobileDataOff)) == .waitingForNetwork(.mobileDataOff),
                "mobile data not allowed says so")
        #expect(condition(.init(recovery: .running, unreachable: true)) == .unreachable, "a server that cannot be reached is not shown as restoring")
        #expect(condition(.init(recovery: .running, timedOut: true)) == .noAnswer, "nor one that did not answer in time")
        #expect(condition(.init(recovery: .running)) == .recovering, "a recovery that nothing holds back says so")
    }

    /// "No connection" and "no answer in time" are told apart, and each has its status row under "Waiting for the server".
    @Test func noConnectionAndNoAnswerInTimeAreToldApart() {
        let id = ContractIdentity.randomUUID()
        let entry = LibraryRegistry.ServerLibrary(id: id, serverURL: "https://sync.example.test", serverID: "s",
                                                  accountID: ContractIdentity.randomUUID(), username: "alice", state: .active, createdAt: 0)
        var registry = LibraryRegistry(); registry.libraries = [entry]; registry.active = .server(id)
        func page(_ signals: ServerSynchronizationSignals) -> ServerSynchronizationPage {
            ServerSynchronizationPage.make(registry: registry, open: .server(id), otherProvider: false,
                                           summaries: [id: .init(entry: entry, unsentChanges: 3, hasUsableToken: true)], exchange: signals)
        }
        for (signals, condition) in [(ServerSynchronizationSignals(unreachable: true), ServerSynchronizationPage.Condition.unreachable),
                                     (ServerSynchronizationSignals(timedOut: true), .noAnswer)] {
            let shown = page(signals)
            #expect(shown.condition == condition && shown.subtitle == .waitingForServer, "\(condition)")
            #expect(shown.rows.contains(.status), "\(condition) has its status row")
        }
    }

    /// A restored server meets a small first push: nothing large is sent blind into its 409, and every change still
    /// reaches the server. (A refused login meets one too: `aRestoreAcrossAPasswordChangeMeetsOnlySmallPushes`.)
    @Test func aRestoredServerMeetsOnlySmallPushes() async throws {
        try await ExchangeWorld.run(feeds: ["/big.xml": ("Big", "big", 1_500)]) { world in
            let a = try await world.device("A")
            let feed = try await a.store.insert(Agreement.fetched(world.url("big.xml"), title: "Big", prefix: "big", count: 1_500))
            await a.exchange()
            let backup = try await world.backUp()
            await a.exchange()
            for episode in feed.episodes { try await a.store.setFavorite(episodeID: episode.id, favorite: true) }
            try await world.restore(backup)
            let wire = Wire()
            wire.install(on: a.transport)
            _ = try await Self.settle(a, "restore with a large outbox", wire, limit: .seconds(300), exchanges: 12, reset: false)
            let refused = wire.requests.filter { $0.path == "v1/push" && $0.outcome != "ok" }
            print("MEASURE restore with a large outbox: refused pushes \(refused.map { "\($0.sent) B \($0.outcome)" })")
            #expect(!refused.isEmpty, "the restore was met by a push")
            for push in refused {
                #expect(push.sent <= ServerSyncEngine.pushProbeBytes + 2_048, "a push of \(push.sent) B was sent blind into \(push.outcome)")
            }
            let left = try await Self.unsent(a)
            #expect(left == 0, "\(left) changes unsent")
        }
    }

    /// A restore across a password change signs the phone out (PROTOCOL §11.3): its large outbox meets the 401 with a small
    /// first push, then the 409 with another after the person signs in, and every change still reaches the server.
    @Test func aRestoreAcrossAPasswordChangeMeetsOnlySmallPushes() async throws {
        try await ExchangeWorld.run(feeds: ["/big.xml": ("Big", "big", 1_500)]) { world in
            let a = try await world.device("A")
            let feed = try await a.store.insert(Agreement.fetched(world.url("big.xml"), title: "Big", prefix: "big", count: 1_500))
            await a.exchange()
            let backup = try await world.backUp()
            await a.exchange()
            for episode in feed.episodes { try await a.store.setFavorite(episodeID: episode.id, favorite: true) }
            _ = try await world.send(as: a, "POST", "v1/account/password", ["current": "alice-password-1", "new": "alice-password-2"])
            try await world.restore(backup)
            let wire = Wire()
            wire.install(on: a.transport)
            #expect(await a.engine.exchange().pause == .signIn)
            try await a.signInAgain(password: "alice-password-2")
            _ = try await Self.settle(a, "restore across a password change with a large outbox", wire, limit: .seconds(300), exchanges: 12, reset: false)
            let refused = wire.requests.filter { $0.path == "v1/push" && $0.outcome != "ok" }
            print("MEASURE restore across a password change: refused pushes \(refused.map { "\($0.sent) B \($0.outcome)" })")
            #expect(refused.contains { $0.outcome.contains("401") }, "the sign-out was met by a push: \(refused.map(\.outcome))")
            for push in refused {
                #expect(push.sent <= ServerSyncEngine.pushProbeBytes + 2_048, "a push of \(push.sent) B was sent blind into \(push.outcome)")
            }
            let left = try await Self.unsent(a)
            #expect(left == 0, "\(left) changes unsent")
        }
    }

    /// The Synchronization page's status after `report`, as the app's server accounts show it.
    @MainActor static func page(after reports: ServerExchangeReport..., root: URL) async throws
        -> (condition: ServerSynchronizationPage.Condition?, subtitle: ServerSynchronizationPage.Subtitle?, last: ServerLibraryStatus?) {
        let accounts = try await ServerVersionPauseTests.accounts(root: root)
        // The open library's folder, as the app has it, so the last synchronization an exchange records is kept.
        if case .server(let id) = try LibraryRegistryFile(root: root).read().active {
            try FileManager.default.createDirectory(at: LibraryLocation(root: root, reference: .server(id)).folder,
                                                    withIntermediateDirectories: true)
        }
        for report in reports { accounts.exchangeReported(report) }
        let page = accounts.page(otherProvider: false)
        return (page.condition, page.subtitle, page.library?.lastSynchronization)
    }

    /// A full recovery on Wi-Fi in Low Data Mode, with synchronization over mobile data off: what needs no download goes
    /// (the opening, the inventory, the uploads), and the page says the server's library waits for Wi-Fi instead of
    /// "Restoring…" alone. Another exchange sends nothing of it again. On Wi-Fi it finishes, and nothing is lost.
    @Test func aFullRecoveryInLowDataModeSaysWhyItWaitsAndFinishesOnWiFi() async throws {
        try await ExchangeWorld.run { world in
            let (a, ids) = try await Copies.subscribed(world)
            let backup = try await world.backUp()
            try await a.store.setFavorite(episodeID: ids[0], favorite: true)
            await a.exchange()
            try await world.restore(backup)
            let transport = a.transport
            transport.bulkWait = .mobileDataOff
            // As the app's transport does: a whole-library download is refused on such a network before it is sent.
            transport.handler = { method, path, body, server in
                if path == "v1/snapshot", body?["limit"]?.integerValue != 1, transport.bulkWait != nil { throw ServerExchangeError.networkNotPermitted }
                return try await server.send(method, path, body: body)
            }
            let waiting = await a.engine.exchange()
            #expect(waiting.recoveryWaitsForNetwork == .mobileDataOff && waiting.recovery == .running && waiting.error == nil
                    && !waiting.completed, "\(waiting)")
            func sent(_ path: String) -> Int { transport.requests.filter { $0.path == path }.count }
            #expect(sent("v1/sync/recovery/upload") >= 1, "the uploads went")
            #expect(try await Recovery.recovery(a)?.prefix == false, "a full recovery")
            let root = world.root.appendingPathComponent("accounts-\(UUID().uuidString.prefix(8))")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let page = try await Self.page(after: waiting, root: root)
            #expect(page.condition == .recoveryWaitsForNetwork(.mobileDataOff) && page.subtitle == .restoring, "\(String(describing: page.condition))")
            let inventories = sent("v1/sync/recovery/inventory"), uploads = sent("v1/sync/recovery/upload")
            let again = await a.engine.exchange()
            #expect(again.recoveryWaitsForNetwork == .mobileDataOff)
            // A background app refresh task (no snapshot downloads in it) still says why it waits: the page keeps
            // "Waiting for Wi-Fi", and no successful synchronization is recorded while the recovery waits.
            let refresh = await a.engine.exchange(snapshots: false)
            #expect(refresh.recoveryWaitsForNetwork == .mobileDataOff && refresh.recovery == .running && !refresh.completed, "\(refresh)")
            let refreshed = try await Self.page(after: waiting, refresh, root: root)
            #expect(refreshed.condition == .recoveryWaitsForNetwork(.mobileDataOff) && refreshed.subtitle == .restoring
                    && refreshed.last?.successful != true, "\(String(describing: refreshed))")
            #expect(sent("v1/sync/recovery/inventory") == inventories && sent("v1/sync/recovery/upload") == uploads, "nothing sent again")
            transport.bulkWait = nil
            let finished = await a.exchange()
            #expect(finished.recovery == nil && finished.recoveryWaitsForNetwork == nil, "\(finished)")
            let record = try #require(try await Recovery.recovery(a))
            #expect(record.finished && record.complete == true)
            try await world.converge([a], "low data")
            #expect(try await a.view().episodes[try #require(try await a.store.wireEpisodeForTesting(ids[0]))]?.favorite == true)
        }
    }

    /// While a recovery runs, an exchange that leaves it running records no "Successful", on any network: the last
    /// synchronization stays what it was until the exchange that ends the recovery records it.
    @Test func anExchangeThatLeavesARecoveryRunningRecordsNoSuccess() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("accounts-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var running = ServerExchangeReport()
        running.recovery = .running
        #expect(running.completed, "nothing went wrong in the exchange itself")
        let during = try await Self.page(after: running, root: root)
        #expect(during.last?.successful != true, "\(String(describing: during))")
        let after = try await Self.page(after: running, ServerExchangeReport(), root: root)
        #expect(after.last?.successful == true, "\(String(describing: after))")
    }

    /// A recovery that caught up finishes at once, while its outbox cannot be pushed yet: the outbox is ordinary sync
    /// after that, and "Restoring…" does not wait for it.
    @Test func aCaughtUpRecoveryFinishesBeforeItsOutboxIsSent() async throws {
        try await ExchangeWorld.run(feeds: ["/big.xml": ("Big", "big", 60)]) { world in
            let a = try await world.device("A")
            let feed = try await a.store.insert(Agreement.fetched(world.url("big.xml"), title: "Big", prefix: "big", count: 60))
            await a.exchange()
            let backup = try await world.backUp()
            try await world.restore(backup)
            for episode in feed.episodes.prefix(50) { try await a.store.setFavorite(episodeID: episode.id, favorite: true) }
            // Once the recovery started, no push gets an answer in time.
            let started = TokenBox("")
            let wire = Wire()
            wire.install(on: a.transport) { path, _ in
                if path == "v1/installations/successor" { started.value = "yes" }
                return path == "v1/push" && started.value == "yes" ? .timedOut : nil
            }
            var last = ServerExchangeReport()
            for _ in 0..<8 {
                last = await a.engine.exchange()
                #expect(last.pause != .signIn, "nobody is asked to sign in again")
                if try await a.store.serverRecovery()?.finished == true { break }
            }
            print(wire.summary("caught-up recovery with a stuck outbox"))
            let record = try await a.store.serverRecovery()
            #expect(record?.prefix == true, "a prefix recovery ran")
            #expect(record?.finished == true && last.recovery == nil, "the recovery finished while its outbox waited")
            let finished = try Self.serverQuery(world.server, "SELECT count(*) FROM recoveries WHERE finished_at IS NOT NULL")
            #expect(finished == "1", "the server recorded the finish (\(finished) finished recoveries)")
            let waiting = try await Self.unsent(a)
            #expect(waiting >= 50, "the outbox still waits (\(waiting) unsent)")
            wire.install(on: a.transport)
            _ = try await Self.settle(a, "the outbox afterwards", wire, limit: .seconds(120))
            #expect(try await Self.unsent(a) == 0, "then it goes out as ordinary sync")
        }
    }

    /// A recovery that caught up and was killed at its finish finishes first at the next exchange, before its outbox,
    /// so the outbox being cut off again (the background time ending) leaves no "Restoring…" behind.
    @Test func aCaughtUpRecoveryKilledAtItsFinishFinishesBeforeItsOutboxNextTime() async throws {
        try await ExchangeWorld.run(feeds: ["/big.xml": ("Big", "big", 60)]) { world in
            let a = try await world.device("A")
            let feed = try await a.store.insert(Agreement.fetched(world.url("big.xml"), title: "Big", prefix: "big", count: 60))
            await a.exchange()
            let backup = try await world.backUp()
            try await world.restore(backup)
            for episode in feed.episodes.prefix(50) { try await a.store.setFavorite(episodeID: episode.id, favorite: true) }
            await a.engine.setCrashPoint(PushPull.crashOnce(at: "recovery.finish"))
            var killed = false
            for _ in 0..<8 {
                let report = await a.engine.exchange()
                #expect(report.pause != .signIn, "nobody is asked to sign in again")
                if report.error == "InjectedCrash()" { killed = true; break }
            }
            #expect(killed, "the app was killed at the recovery's finish")
            let caughtUp = try await a.store.serverRecovery()
            #expect(caughtUp?.caughtUp == true && caughtUp?.finished == false, "caught up, its finish not recorded on the phone")
            #expect(try await Self.unsent(a) >= 50)
            // Relaunched; this time the background time ends while the outbox goes out.
            try await a.relaunch()
            await a.engine.setCrashPoint(PushPull.crashOnce(at: "push.barrier"))
            let cut = await a.engine.exchange()
            #expect(cut.error == "InjectedCrash()", "the outbox was cut off: \(cut)")
            let record = try await a.store.serverRecovery()
            #expect(record?.finished == true, "the recovery finished before its outbox")
            let finished = try Self.serverQuery(world.server, "SELECT count(*) FROM recoveries WHERE finished_at IS NOT NULL")
            #expect(finished == "1", "\(finished) finished recoveries")
            await a.engine.setCrashPoint(nil)
            let wire = Wire()
            wire.install(on: a.transport)
            _ = try await Self.settle(a, "the outbox after the finish", wire, limit: .seconds(120))
            #expect(try await Self.unsent(a) == 0, "then it goes out as ordinary sync")
        }
    }
}

/// A server that accepts a connection, reads the whole request and never answers.
final class SilentListener: @unchecked Sendable {
    let port: UInt16
    private let socket: Int32
    private let lock = NSLock()
    private var count = 0
    private var clients: [Int32] = []
    var received: Int { lock.withLock { count } }

    init() throws {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw HarnessError.server("no socket") }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = 0
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, length) == 0 && getsockname(fd, $0, &length) == 0 }
        }
        guard bound, listen(fd, 4) == 0 else { Darwin.close(fd); throw HarnessError.server("no listener") }
        socket = fd
        port = UInt16(bigEndian: address.sin_port)
        let thread = Thread { [self] in serve() }
        thread.start()
    }

    private func serve() {
        while true {
            let client = accept(socket, nil, nil)
            guard client >= 0 else { return }
            lock.withLock { clients.append(client) }
            Thread { [self] in
                var buffer = [UInt8](repeating: 0, count: 65_536)
                while true {
                    let read = Darwin.read(client, &buffer, buffer.count)
                    guard read > 0 else { return }
                    lock.withLock { count += read }
                }
            }.start()
        }
    }

    func close() {
        Darwin.shutdown(socket, SHUT_RDWR)
        Darwin.close(socket)
        for client in lock.withLock({ clients }) { Darwin.shutdown(client, SHUT_RDWR); Darwin.close(client) }
    }
}
