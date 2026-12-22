import Foundation
import Testing
@testable import NotTennaPodCore

/// A direct unit's statements cost what the commit changes, not what the library holds (PROTOCOL §6.8: a direct unit holds the
/// live lock at most 20 ms): the removal of a large podcast, another podcast subscribed elsewhere and a queue edit cost
/// about the same in a library ten times larger. Counted in SQLite's virtual machine steps, not in time.
@Suite(.serialized) struct ServerDirectUnitCostTests {
    typealias Cutover = ServerBoundedCutoverTests

    /// On a library of 300 episodes of one podcast and on one of 3,000 (its first three queued, every other one queued once and left):
    /// another podcast subscribed elsewhere, a queue edit, the podcast's removal (hidden in its unit, its episodes never
    /// listed there) and one bounded transaction of the hidden removal each cost about the same.
    @Test func directUnitsDoNotGrowWithTheLibrary() async throws {
        let other = "p1:" + String(repeating: "9", count: 64)
        let units: [(label: String, records: [ServerRecord])] = [
            ("a subscription", [
                ServerRecord(entity: "podcast", id: other, fieldGroup: "identity", value: ["refresh_url": "https://example.test/queue.xml",
                    "aliases": [["url": "https://example.test/queue.xml", "normalized": "https://example.test/queue.xml"]]]),
                ServerRecord(entity: "podcast", id: other, fieldGroup: "subscription", value: ["state": "subscribed", "generation_id": .string("g1:" + String(repeating: "9", count: 64))]),
                ServerRecord(entity: "podcast", id: other, fieldGroup: "policy", value: ["keep_updated": true, "new_episodes_action": "global"])]),
            ("a queue edit", [
                ServerProjectionUnitTests.membership(Cutover.wire(250), Cutover.arrivingGeneration, true),
                ServerProjectionUnitTests.position(Cutover.wire(250), Cutover.arrivingGeneration, try QueueKey.between(nil, nil, positionWriteID: UUID()))]),
            ("a removal", [Cutover.removal(Cutover.arriving, Cutover.arrivingGeneration)])]
        func costs(_ episodes: Int) async throws -> [(label: String, steps: Int64)] {
            let fixture = try await ServerLibraryFixture()
            let store = fixture.store
            let applier = try await ServerProjectionUnitTests.Applier(fixture)
            try await applier.apply(try Cutover.arrivingRecords(count: episodes))
            try await applier.apply(stride(from: 4, through: episodes, by: 2).map {
                ServerProjectionUnitTests.membership(Cutover.wire($0), Cutover.arrivingGeneration, false)
            })
            var costs: [(label: String, steps: Int64)] = []
            for unit in units {
                let before = await store.statementStepsForTesting()
                let result = try await applier.apply(unit.records)
                costs.append((unit.label, await store.statementStepsForTesting() - before))
                #expect(!result.published && result.work < 250, "\(unit.label): a direct unit: \(result)")
            }
            let before = await store.statementStepsForTesting()
            #expect(try await store.deleteHiddenRemovalBatch().progressed)
            costs.append(("a batch of the hidden removal", await store.statementStepsForTesting() - before))
            await fixture.close()
            return costs
        }
        for (small, large) in zip(try await costs(300), try await costs(3_000)) {
            #expect(large.steps < small.steps + small.steps / 2 + 2_000, "\(small.label): \(small.steps) steps with 300 episodes, \(large.steps) with 3,000")
        }
    }

    /// Queue edits of twenty episodes: the projection reads and decodes each row once (the feed's and the twenty
    /// episodes', which nothing of the edit changes and which are not projected as rows), not again for every step, and
    /// reads the episodes' mappings, identities, queue records and overlays a few statements for all of them.
    @Test func aProjectionDecodesEachRowOnce() async throws {
        let fixture = try await ServerLibraryFixture()
        try await ServerProjectionUnitTests.Applier(fixture).apply(try Cutover.arrivingRecords(count: 600))
        var low: QueueKey?
        let records = try (100..<120).flatMap { number -> [ServerRecord] in
            let key = try QueueKey.between(low, nil, positionWriteID: UUID())
            low = key
            return [ServerProjectionUnitTests.membership(Cutover.wire(number), Cutover.arrivingGeneration, true),
                    ServerProjectionUnitTests.position(Cutover.wire(number), Cutover.arrivingGeneration, key)]
        }
        let connection = try LibrarySQLite(readingOnly: fixture.url)
        defer { try? connection.close() }
        let library = try #require(try connection.rows("SELECT namespace, account_id FROM ntp_library WHERE id = 1").first)
        let projector = ServerProjector(db: connection, namespace: try #require(library[0].text), accountID: try #require(library[1].text),
                                        now: 1_760_000_000_000) { _ in throw ServerApplyError.needsLocalIDs }
        var scope = ServerProjectionScope()
        for record in records {
            projector.delta[record.key] = record
            scope.add(record: record.entity, id: record.id, group: record.fieldGroup)
        }
        let before = connection.statementsRun
        try connection.transaction(write: false) { try projector.project(scope) }
        let statements = connection.statementsRun - before
        print("COST queue edits of twenty episodes: \(projector.rowDecodes) rows decoded, \(statements) statements")
        #expect(projector.rowDecodes <= 3 + 1 + 20, "the feed and the queued episodes once each: \(projector.rowDecodes)")
        #expect(statements <= 60, "a few statements for all twenty, not several each: \(statements)")
        #expect(projector.plan.queue?.count == 23, "the queue is projected: \(String(describing: projector.plan.queue?.count))")
        await fixture.close()
    }

    /// A direct unit prepares each distinct statement once and reuses it (its keyed statements run hundreds of times
    /// inside the lock): a unit of forty queue edits prepares exactly as many statements as one of twenty, and runs more.
    /// (Compared with each other, not as a ratio: the unit's fixed one-time statements, such as the tables it ensures,
    /// are not what this measures.)
    @Test func aDirectUnitReusesItsStatements() async throws {
        func counts(edits: Int) async throws -> (run: Int, prepared: Int) {
            let fixture = try await ServerLibraryFixture()
            let applier = try await ServerProjectionUnitTests.Applier(fixture)
            try await applier.apply(try Cutover.arrivingRecords(count: 600))
            var low: QueueKey?
            let records = try (100..<(100 + edits)).flatMap { number -> [ServerRecord] in
                let key = try QueueKey.between(low, nil, positionWriteID: UUID())
                low = key
                return [ServerProjectionUnitTests.membership(Cutover.wire(number), Cutover.arrivingGeneration, true),
                        ServerProjectionUnitTests.position(Cutover.wire(number), Cutover.arrivingGeneration, key),
                        ServerRecord(entity: "episode", id: Cutover.wire(number), fieldGroup: "play_state",
                                     value: ["generation_id": .string(Cutover.arrivingGeneration), "play_state": "unplayed"])]
            }
            let before = await fixture.store.statementCountsForTesting()
            try await applier.apply(records)
            let after = await fixture.store.statementCountsForTesting()
            await fixture.close()
            return (after.run - before.run, after.prepared - before.prepared)
        }
        let twenty = try await counts(edits: 20), forty = try await counts(edits: 40)
        print("COST a direct unit of twenty queue edits: \(twenty.run) statements run, \(twenty.prepared) prepared; forty: \(forty.run) run, \(forty.prepared) prepared")
        #expect(forty.prepared == twenty.prepared, "each distinct statement prepared once: \(twenty.prepared) and \(forty.prepared)")
        #expect(forty.run >= twenty.run + 40, "the keyed statements run again for every edit: \(twenty.run) and \(forty.run)")
    }

    /// A library from before the units' indexes opens without building them (on a large library that would hold its
    /// launch); its first exchange while nothing plays builds them, never one while audio plays.
    @Test func aLibraryFromBeforeTheIndexesGetsThemAtAnExchangeWhileNothingPlays() async throws {
        let fixture = try await ServerLibraryFixture()
        try await ServerProjectionUnitTests.Applier(fixture).apply(try Cutover.arrivingRecords(count: 300))
        try await fixture.store.close()
        let names = "('ntp_records_in_queue', 'ntp_episodes_by_podcast')"
        let raw = try LibrarySQLite(url: fixture.url)
        try raw.execute("DROP INDEX ntp_records_in_queue")
        try raw.execute("DROP INDEX ntp_episodes_by_podcast")
        try raw.close()
        let store = try FeedLibraryStore(url: fixture.url)
        let indexes = { try fixture.rows("SELECT count(*) FROM sqlite_master WHERE type = 'index' AND name IN \(names)") }
        #expect(try indexes() == [["0"]], "not built while it opens")
        let playing = PlayingFlag()
        playing.value = true
        let cursor = try #require(try await store.serverExchangeState().cursor)
        let engine = try ServerSyncEngine(store: store, database: fixture.url, syncDatabase: fixture.directory.appendingPathComponent("sync.sqlite"),
                                          staging: fixture.directory.appendingPathComponent("staging"), transport: ServerSyncEngineUnitTests.Transport { path, _ in
            path == "v1/pull" ? ["head": .string(cursor.encoded), "has_more": false, "items": [], "install_watermark": 0] : ["results": []]
        }, vault: fixture.vault, isPlaying: { playing.value })
        _ = await engine.exchange()
        #expect(try indexes() == [["0"]], "not while audio plays")
        playing.value = false
        _ = await engine.exchange()
        #expect(try indexes() == [["2"]], "built at an exchange while nothing plays")
        await engine.close()
        try await store.close()
        await fixture.close()
    }

    /// A staged catalog (a podcast another device subscribed): each staging transaction and the switch that reveals it
    /// cost the same for a catalog ten times larger. Staging examines a window of the shadow's records at a time, and
    /// the switch reads what it writes itself by its stage, never scanning what staging wrote ahead.
    @Test func aStagedCatalogsTransactionsDoNotGrowWithTheCatalog() async throws {
        func steps(_ episodes: Int) async throws -> (staging: Int64, switch: Int64, unit: ServerUnitResult) {
            let fixture = try await ServerLibraryFixture()
            let input = try await ServerRetainedPublicationTests.nextInput(fixture, try Cutover.arrivingRecords(count: episodes))
            let shadow = try await ServerRetainedPublicationTests.build(fixture, input)
            var cursor = ServerStagingCursor(), longest: Int64 = 0
            while true {
                let before = await fixture.store.statementStepsForTesting()
                let step = try await fixture.store.stageServerShadowBatch(shadow, seq: input.commit.seq, cursor: cursor)
                longest = max(longest, await fixture.store.statementStepsForTesting() - before)
                if step.rows == 0 { break }
                cursor = step.cursor
            }
            let before = await fixture.store.statementStepsForTesting()
            let unit = try await fixture.store.publishServerShadow(shadow, input: input, history: nil)
            let after = await fixture.store.statementStepsForTesting()
            #expect(try await Cutover.arrived(fixture.store)?.episodes.count == episodes)
            await fixture.close()
            return (longest, after - before, unit)
        }
        let small = try await steps(300), large = try await steps(3_000)
        print("COST staged catalog: longest staging transaction \(small.staging) steps for 300 episodes, \(large.staging) for 3,000; "
              + "switch \(small.switch) (\(small.unit.rowsWritten) rows) and \(large.switch) (\(large.unit.rowsWritten) rows)")
        #expect(large.staging < small.staging * 2 + 5_000, "staging: \(small.staging) steps for 300 episodes, \(large.staging) for 3,000")
        #expect(large.switch < small.switch * 2 + 5_000, "switch: \(small.switch) steps for 300 episodes, \(large.switch) for 3,000")
    }
}

extension FeedLibraryStore {
    func statementStepsForTesting() -> Int64 { database.statementSteps }
    func statementCountsForTesting() -> (run: Int, prepared: Int) { (database.statementsRun, database.statementsPrepared) }
}
