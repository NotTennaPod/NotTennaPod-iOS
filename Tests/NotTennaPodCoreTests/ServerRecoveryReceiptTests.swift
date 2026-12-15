import Foundation
import Testing
@testable import NotTennaPodCore

/// A phone never loses a fact's original receipt to a later one (PROTOCOL §6.11), against the pinned server restored
/// with its own commands: the receipt that stands is the earliest, so a later receipt the server publishes (a
/// provisional one, kept beside the original it replaced) never takes the original's place in the phone's archive,
/// and a later recovery uploads the original.
@Suite(.serialized) struct ServerRecoveryReceiptTests {
    typealias Copies = ServerCopiesTests
    typealias Recovery = ServerRecoveryTests
    typealias PushPull = ServerExchangePushPullTests
    typealias Quarantine = ServerRecoveryQuarantineTests

    static func receipt(_ phone: DevicePhone, _ op: String) throws -> ContractJSON? {
        let archive = try ServerArchive(url: try #require(phone.location.syncDatabase))
        defer { try? archive.close() }
        return try archive.receipt(opID: op)
    }

    /// Opens a phone's archive beside its engine, for a test to read or rewrite it.
    static func withArchive<T>(_ phone: DevicePhone, _ body: (ServerArchive) throws -> T) throws -> T {
        let archive = try ServerArchive(url: try #require(phone.location.syncDatabase))
        defer { try? archive.close() }
        return try body(archive)
    }

    /// Rewrites a fact's archived receipt (its row's position, outcome and time with it).
    static func setReceipt(_ archive: ServerArchive, _ receipt: ContractJSON) throws {
        let entry = try ServerAcceptedEntry(["fact": try #require(try archive.fact(opID: receipt["op_id"]?.stringValue ?? "")), "receipt": receipt])
        try archive.database.execute("UPDATE archive_entries SET epoch = ?, seq = ?, idx = ?, outcome = ?, reason = ?, normalized_time = ?, receipt = ? WHERE op_id = ?",
                                     [.integer(entry.epoch), .integer(entry.seq), .integer(entry.index), .text(entry.outcome),
                                      entry.reason.map(LibrarySQLValue.text) ?? .null, .integer(entry.normalizedTime),
                                      .blob(try ServerArchive.compress(try receipt.canonicalBytes())), .text(entry.opID)])
    }

    /// The status a phone's recovery recorded for a fact.
    static func progress(_ phone: DevicePhone, _ op: String) throws -> String? {
        try withArchive(phone) { archive in
            try archive.database.rows("SELECT value FROM recovery_progress WHERE key LIKE ?", [.text("%/fact/" + op)]).first?[0].data
                .map { try JSONDecoder().decode(ServerArchive.RecoveryProgress.self, from: $0).status }
        }
    }

    /// A's favourite reaches the server but A never hears back; Y receives it with its original, admitting receipt.
    /// The server is restored to before it, and A comes back on an installation that does not declare favourites: its
    /// favourite is pushed again and rejected, a later receipt. Y's recovery uploads its original, which replaces the
    /// rejecting one, and the server's library it downloads next carries both receipts, the original first. Both speak protocol
    /// 1, whose recovery snapshot carries every receipt (a protocol-2 phone keeps the receipts it was sent, PROTOCOL §17.18).
    static func twoReceipts(_ world: ExchangeWorld) async throws
        -> (y: DevicePhone, op: String, wire: String, original: ContractJSON, later: ContractJSON, backup: URL) {
        let (a, ids) = try await Copies.subscribed(world, protocol1: true)
        let y = try await world.device("Y", protocol1: true)
        let backup = try await world.backUp()
        let wire = try #require(try await a.store.wireEpisodeForTesting(ids[0]))
        try await a.store.setFavorite(episodeID: ids[0], favorite: true)
        let op = try #require(try a.rows("SELECT op_id FROM ntp_outbox WHERE type = 'favorite.set'").first?.first ?? nil)
        a.transport.handler = { method, path, body, server in
            let answer = try await server.send(method, path, body: body)
            if path == "v1/push" { throw URLError(.networkConnectionLost) }
            return answer
        }
        _ = await a.engine.exchange()
        #expect(try a.rows("SELECT count(*) FROM ntp_outbox WHERE op_id = '\(op)' AND receipt IS NULL") == [["1"]], "A never heard back")
        await y.exchange()
        #expect(try await y.view().episodes[wire]?.favorite == true)
        let original = try #require(try Self.receipt(y, op))
        #expect(original["outcome"]?.stringValue == "applied")

        try await world.restore(backup)
        a.transport.handler = { method, path, body, server in
            guard path == "v1/installations/successor", var object = body?.objectValue, var device = object["device"]?.objectValue else {
                return try await server.send(method, path, body: body)
            }
            device["capabilities"] = ["history", "inbox", "queue", "statistics"]
            object["device"] = .object(device)
            return try await server.send(method, path, body: .object(object))
        }
        _ = await a.engine.exchange()
        _ = await a.engine.exchange()
        await a.close()
        let checking = try await ExchangePhone.attach(server: world.server, root: world.root, name: "after-A")
        #expect(try await checking.view().episodes[wire]?.favorite == false, "A's favourite pushed again and rejected")
        await checking.close()

        _ = try await Recovery.recover(y)
        #expect(try await Recovery.recovery(y)?.finished == true)
        #expect(try await y.view().episodes[wire]?.favorite == true, "Y's original restored it")
        #expect(try Self.receipt(y, op) == original, "the original stands in Y's archive after the server's library is downloaded")
        let later = try #require(try withArchive(y) { try $0.supersededReceipts(opID: op).first.map { try ContractJSON.decode($0) } })
        #expect(later["outcome"]?.stringValue == "rejected")
        return (y, op, wire, original, later, backup)
    }

    /// Y keeps the original: when the server is restored to before the favourite again and A never returns, Y's
    /// recovery restores it, and the favourite shows on every device.
    @Test func theOriginalReceiptOutlivesALaterRejectingOne() async throws {
        try await ExchangeWorld.run { world in
            let (y, _, wire, _, _, backup) = try await Self.twoReceipts(world)
            try await world.restore(backup)
            _ = try await Recovery.recoverSigningIn(y)
            let recovery = try await Recovery.recovery(y)
            #expect(recovery?.finished == true && recovery?.complete == true, "\(String(describing: recovery))")
            #expect(try await y.view().episodes[wire]?.favorite == true, "Y's original restored the favourite again")
            try await world.converge([y], "restored twice")
        }
    }

    /// Y's archive holds the later receipt with the original kept beside it, as an archive in which the last receipt to
    /// arrive stood did, when the server is restored to before the favourite again. Y's recovery uploads the later,
    /// rejecting receipt (the server takes it) and stops: before it caught up, or after, its finish not sent. Opened
    /// again, the archive puts the original back, and the recovery sends it: the favourite is restored on the server.
    @Test(arguments: [false, true]) func aRecoveryRunningWhenTheArchiveIsRepairedSendsTheOriginal(caughtUp: Bool) async throws {
        try await ExchangeWorld.run { world in
            let (y, op, wire, original, later, backup) = try await Self.twoReceipts(world)
            try Self.withArchive(y) { archive in
                try archive.database.transaction {
                    try Self.setReceipt(archive, later)
                    try archive.database.execute("DELETE FROM superseded_receipts WHERE op_id = ?", [.text(op)])
                    try archive.database.execute("INSERT INTO superseded_receipts(op_id, receipt, replaced_at) VALUES (?, ?, 0)",
                                                 [.text(op), .blob(try ServerArchive.compress(try original.canonicalBytes()))])
                }
            }
            try await world.restore(backup)
            // Y's login is newer than the backup: it presents it, and signs in only if the server refuses it (PROTOCOL §17.15).
            if caughtUp {
                y.transport.handler = { method, path, body, server in
                    if path == "v1/sync/recovery/finish" { throw URLError(.networkConnectionLost) }
                    return try await server.send(method, path, body: body)
                }
            } else {
                await y.engine.setCrashPoint(PushPull.crashOnce(at: "recovery.uploaded"))
            }
            if await y.engine.exchange().pause == .signIn {
                try await y.signInAgain()
                _ = await y.engine.exchange()
            }
            let stopped = try #require(try await Recovery.recovery(y))
            #expect(!stopped.finished && stopped.caughtUp == caughtUp, "\(stopped)")
            #expect(try Self.progress(y, op).map(ServerArchive.RecoveryProgress.recovered.contains) == true, "the later receipt was uploaded")
            if caughtUp { #expect(try await y.view().episodes[wire]?.favorite == false, "the server's library, as it took the later receipt") }

            try Self.withArchive(y) { archive in try archive.database.transaction { try archive.database.execute("PRAGMA user_version = 0") } }
            y.transport.handler = nil
            try await y.relaunch()
            #expect(try Self.receipt(y, op) == original)
            #expect(try Self.progress(y, op) == "need", "the original is sent")
            await y.exchange()
            let recovery = try await Recovery.recovery(y)
            #expect(recovery?.finished == true && recovery?.complete == true, "\(String(describing: recovery))")
            #expect(try await y.view().episodes[wire]?.favorite == true, "Y's original restored the favourite")
            #expect(try Self.receipt(y, op) == original)
            try await world.converge([y], "the original sent after the repair")
        }
    }

    // MARK: - A retained original beside a later archived receipt

    /// Y favourites an episode after the backup and hears back, but pulls nothing after it: its original receipt is
    /// in its retained entries once the server is restored. Its archive holds the same fact under a later receipt (as a
    /// receipt the server published after Y's original was lost would be), the original nowhere else.
    static func retainedOriginal(_ world: ExchangeWorld) async throws -> (y: DevicePhone, op: String, wire: String, original: ContractJSON) {
        let (a, ids) = try await Copies.subscribed(world)
        let y = try await world.device("Y")
        let onY = try await Recovery.same(ids[0], from: a, on: y)
        await a.close()
        let backup = try await world.backUp()
        try await y.store.setFavorite(episodeID: onY, favorite: true)
        let pushed = PlayingFlag()
        y.transport.handler = { method, path, body, server in
            if path == "v1/pull", pushed.value { throw URLError(.networkConnectionLost) }
            let answer = try await server.send(method, path, body: body)
            if path == "v1/push" { pushed.value = true }
            return answer
        }
        _ = await y.engine.exchange()
        y.transport.handler = nil
        let op = try #require(try y.rows("SELECT op_id FROM ntp_outbox WHERE type = 'favorite.set' AND receipt IS NOT NULL").first?.first ?? nil)
        let wire = try #require(try await y.store.wireEpisodeForTesting(onY))
        let original = try ContractJSON.decode(Data(try #require(try y.rows("SELECT CAST(receipt AS TEXT) FROM ntp_outbox WHERE op_id = '\(op)'").first?.first ?? nil).utf8))
        let fact = try ContractJSON.decode(Data(try #require(try y.rows("SELECT CAST(fact AS TEXT) FROM ntp_outbox WHERE op_id = '\(op)'").first?.first ?? nil).utf8))
        guard case .object(var later) = original else { throw FeedLibraryError.corruptRecord }
        later["seq"] = .integer((original["seq"]?.integerValue ?? 0) + 1_000)
        try Self.withArchive(y) { archive in
            #expect(try archive.receipt(opID: op) == nil, "nothing pulled after the push")
            try archive.archive(entries: [try ServerAcceptedEntry(["fact": fact, "receipt": .object(later)])], decisions: [], now: 0)
        }
        try await world.restore(backup)
        return (y, op, wire, original)
    }

    /// The recovery inventories and uploads the retained original, not the archive's later receipt: the favourite is
    /// restored, the original stands in the archive, and the retained entry retires.
    @Test func aRecoveryUploadsTheRetainedOriginalOverTheArchivesLaterReceipt() async throws {
        try await ExchangeWorld.run { world in
            let (y, op, wire, original) = try await Self.retainedOriginal(world)
            _ = try await Recovery.recover(y)
            let recovery = try await Recovery.recovery(y)
            #expect(recovery?.finished == true && recovery?.complete == true, "\(String(describing: recovery))")
            #expect(try await y.view().episodes[wire]?.favorite == true)
            #expect(try Self.receipt(y, op) == original)
            #expect(try y.rows("SELECT count(*) FROM ntp_retained") == [["0"]])
            try await world.converge([y], "the retained original")
        }
    }

    /// A recovery whose answer for the fact stood for the later receipt (recorded before the original was named) never
    /// retires the retained original while the archive holds only the later receipt: the original's only copy stays,
    /// through the finish and later exchanges.
    @Test func aRetainedOriginalIsNeverRetiredOverALaterArchivedReceipt() async throws {
        try await ExchangeWorld.run { world in
            let (y, op, _, original) = try await Self.retainedOriginal(world)
            await y.engine.setCrashPoint(PushPull.crashOnce(at: "recovery.inventoried"))
            _ = await y.engine.exchange()
            let recovery = try #require(try await Recovery.recovery(y))
            try Self.withArchive(y) { archive in
                try archive.setRecoveryProgress(recovery: recovery.recoveryID, epoch: try #require(recovery.epoch), [(.fact, op, .init(status: "have"))])
            }
            await y.exchange()
            await y.exchange()
            #expect(try await Recovery.recovery(y)?.finished == true)
            let kept = try y.rows("SELECT CAST(receipt AS TEXT) FROM ntp_retained WHERE op_id = '\(op)'")
            #expect(try kept.compactMap { try $0[0].map { try ContractJSON.decode(Data($0.utf8)) } } == [original], "the original is kept")
        }
    }

    /// Outside a recovery, a retained entry whose fact the archive holds only under a later receipt is kept, however
    /// far the live library has applied.
    @Test func aRetainedOriginalOutsideARecoveryIsKeptOverALaterArchivedReceipt() async throws {
        try await ExchangeWorld.run { world in
            let (a, ids) = try await Copies.subscribed(world)
            let y = try await world.device("Y")
            try await a.store.setFavorite(episodeID: ids[0], favorite: true)
            await a.exchange()
            await y.exchange()
            let op = try await Quarantine.favoriteFact(a, ids[0])
            let archived = try #require(try Self.receipt(y, op))
            let fact = try #require(try Self.withArchive(y) { try $0.fact(opID: op) })
            guard case .object(var earlier) = archived else { throw FeedLibraryError.corruptRecord }
            earlier["seq"] = .integer((archived["seq"]?.integerValue ?? 1) - 1)
            try await y.store.executeForTesting("INSERT INTO ntp_retained(op_id, transport, slot, fact, receipt) VALUES (?, ?, 1, ?, ?)",
                                                [.text(op), .text(ContractIdentity.randomUUID()), .blob(try fact.canonicalData()),
                                                 .blob(try ContractJSON.object(earlier).canonicalData())])
            await y.exchange()
            #expect(try y.rows("SELECT count(*) FROM ntp_retained WHERE op_id = '\(op)'") == [["1"]], "the original is kept")
        }
    }
}
