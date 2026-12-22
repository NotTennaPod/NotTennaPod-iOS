import Foundation
import Synchronization
import Testing
@testable import NotTennaPodCore

@Suite @MainActor
struct RemovedEpisodeEffectsTests {
    private let now = Date(timeIntervalSince1970: 1_700_000_000)
    private enum Failure: Error { case injected }

    private func fetched(_ names: [String], source: String = "https://example.test/feed") -> FetchedFeed {
        .init(feed: .init(format: .rss, title: "Removal", episodes: names.map {
            .init(identifier: $0, title: $0, publicationDate: now,
                  media: .init(url: "https://example.test/\($0).mp3", size: 3, durationMilliseconds: 30_000))
        }), source: source, responseURL: URL(string: source)!, validator: nil, permanentRedirectURL: nil)
    }

    private func fixture(_ body: @MainActor (FeedLibraryStore, URL) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("RemovedEpisodes-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try FeedLibraryStore(url: root.appendingPathComponent("library.sqlite"))
        do { try await body(store, root); try await store.close() }
        catch { try? await store.close(); throw error }
    }

    private func remove(_ names: [String] = [], from feed: LibraryFeed, store: FeedLibraryStore) async throws -> FeedRefreshResult {
        var options = FeedRefreshOptions(now: now); options.removeUnlistedItems = true
        return try await store.applyRefresh(fetched(names, source: feed.source), feedID: feed.id, options: options)
    }

    private func pending(_ store: FeedLibraryStore) async throws -> [PendingFeedLibraryEffect] {
        try await store.pendingEffects().filter { if case .removeEpisodes = $0.effect.kind { true } else { false } }
    }

    private func owner(_ store: FeedLibraryStore) -> FeedDeletionCoordinator {
        .init(store: store, retirePlayback: { _ in }, retireDownloads: { _ in })
    }

    private func download(_ id: Int64, store: FeedLibraryStore, root: URL) async throws -> LibraryDownloadJob {
        let queued = try #require(try await store.requestDownload(episodeID: id, directory: root, now: now))
        let active = try #require(try await store.beginDownloadAttempt(id: queued.id, now: now))
        try Data([1, 2, 3]).write(to: active.destination)
        #expect(try await store.attachDownloadFile(id: active.id, attempt: active.attempts))
        #expect(try await store.completeDownload(id: active.id, attempt: active.attempts, now: now))
        return active
    }

    private func makeLegacy(_ effect: PendingFeedLibraryEffect, root: URL) throws {
        var object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(effect.effect)) as? [String: Any])
        object.removeValue(forKey: "removedEpisodeCleanup")
        let data = try JSONSerialization.data(withJSONObject: object)
        let decoded = try JSONDecoder().decode(FeedLibraryEffect.self, from: data)
        #expect(decoded.removedEpisodeCleanup == nil && decoded.kind == effect.effect.kind)
        let db = try LibrarySQLite(url: root.appendingPathComponent("library.sqlite"))
        defer { try? db.close() }
        try db.execute("UPDATE pending_effects SET record = ? WHERE id = ?", [.blob(data), .integer(effect.id)])
    }

    /// A removed episode's file that another episode's job names stays, whatever its name: one SQL reads from the stored
    /// URL as is, or one with an escape, which the jobs' by-name read treats as any name.
    @Test(arguments: ["episode-file.media", "episode file \u{FC}.media"])
    func aFileAnotherJobNamesStaysWhenItsEpisodeIsRemoved(name: String) async throws {
        try await fixture { store, root in
            let feed = try await store.insert(fetched(["a", "b"]))
            let a = feed.episodes[0], b = feed.episodes[1]
            let file = root.appendingPathComponent(name)
            try Data([1, 2, 3]).write(to: file)
            try await store.updateEpisode(id: a.id) { $0.userState.localFileURL = file.path; $0.userState.isDownloaded = true }
            let other = try #require(try await store.requestDownload(episodeID: b.id, directory: root, now: now))
            let named = LibraryDownloadJob(id: other.id, episodeID: other.episodeID, source: other.source, destination: file,
                                           enqueuedByDownload: other.enqueuedByDownload, createdAt: other.createdAt, state: other.state,
                                           attempts: other.attempts, updatedAt: other.updatedAt, networkConstraint: other.networkConstraint)
            let db = try LibrarySQLite(url: root.appendingPathComponent("library.sqlite"))
            try db.execute("UPDATE download_jobs SET record = ? WHERE id = ?", [.blob(try JSONEncoder().encode(named)), .integer(other.id)])
            try db.close()
            #expect(try await store.downloadJob(id: other.id)?.destination == file)
            let result = try await remove(["b"], from: feed, store: store)
            #expect(result.removedEpisodes.map(\.id) == [a.id])
            try await owner(store).resume().value
            #expect(try await pending(store).isEmpty)
            #expect(FileManager.default.fileExists(atPath: file.path), "the file another job names was deleted")
        }
    }

    @Test(arguments: [true, false])
    func pruningKeepsFileIdentityUntilTheFileIsDetached(clear: Bool) async throws {
        try await fixture { store, root in
            let feed = try await store.insert(fetched(["a"]))
            let job = try await download(feed.episodes[0].id, store: store, root: root)
            if clear { try await store.clearDownloadLog() }
            try await store.pruneDownloadLog(beforeMilliseconds: .max)
            #expect(try await store.downloadJob(id: job.id)?.destination == job.destination)
            try await store.requestMediaDeletion(episodeID: job.episodeID)
            try await store.pruneDownloadLog(beforeMilliseconds: 0)
            #expect(try await store.downloadJob(id: job.id) != nil)
            try await store.pruneDownloadLog(beforeMilliseconds: .max)
            #expect(try await store.downloadJob(id: job.id) == nil)
        }
    }

    @Test func schema25AddsOnlyIndexesAndKeepsEveryRow() async throws {
        try await fixture { store, root in
            let feed = try await store.insert(fetched(["done", "waiting", "failed"]))
            _ = try await download(feed.episodes[0].id, store: store, root: root)
            _ = try await store.requestDownload(episodeID: feed.episodes[1].id, directory: root)
            let job = try #require(try await store.requestDownload(episodeID: feed.episodes[2].id, directory: root))
            _ = try await store.beginDownloadAttempt(id: job.id)
            _ = try await store.recordDownloadFailure(id: job.id, attempt: 1, failure: .http(404))
            let log = try await store.downloadLog()
            let jobs = try await store.downloadJobs(activeOnly: false)
            try await store.close()
            let url = root.appendingPathComponent("library.sqlite")
            try RawLibrary.execute(url, """
                DROP INDEX download_jobs_logged; DROP INDEX download_jobs_reset;
                DROP INDEX download_jobs_file; PRAGMA user_version = 24;
                """)
            let before = try DerivedDataOracle.canonicalHashes(url, includingDerived: true)
            let reader = try FeedLibraryStore(readingOnly: url)
            #expect(try await reader.exportContents().downloadLog == log)
            try await reader.close()
            let schema = try DerivedSchema23Tests.schema(url)
            // Block the last index. The earlier indexes and the version must roll back together.
            try RawLibrary.execute(url, "CREATE TABLE download_jobs_file(id INTEGER)")
            #expect(throws: FeedLibraryError.self) { try LibrarySQLite(url: url) }
            try RawLibrary.execute(url, "DROP TABLE download_jobs_file")
            #expect(try RawLibrary.rows(url, "PRAGMA user_version") == [["24"]])
            #expect(try DerivedSchema23Tests.schema(url) == schema)
            let upgraded = try FeedLibraryStore(url: url)
            #expect(try RawLibrary.rows(url, "PRAGMA user_version") == [["25"]])
            #expect(try DerivedDataOracle.canonicalHashes(url, includingDerived: true) == before)
            #expect(try await upgraded.downloadJobs(activeOnly: false) == jobs)
            #expect(try await upgraded.downloadLog() == log)
            try await upgraded.close()
        }
    }

    @Test func removalSurvivesRestartAndRetiresQueuePlaybackLogsMediaTranscriptAndSyncOnce() async throws {
        try await fixture { store, root in
            let feed = try await store.insert(fetched(["a", "b", "c"]))
            let a = feed.episodes[0], b = feed.episodes[1], c = feed.episodes[2]
            let job = try await download(a.id, store: store, root: root)
            let transcript = URL(fileURLWithPath: job.destination.path + ".transcript")
            try Data([7]).write(to: transcript)
            _ = try await store.enqueue([c.id, b.id])
            _ = try await store.beginPlayback(episodeID: a.id)
            try await store.selectSynchronizationAccount(UUID())
            let result = try await remove(["b", "c"], from: feed, store: store)
            #expect(result.removedEpisodes.map(\.id) == [a.id])
            #expect(try await store.playbackSelectionEpisodeID() == nil)
            #expect(try await store.playbackSession() == nil)
            #expect(try await store.queue().map(\.id) == [c.id, b.id])
            #expect(try await store.downloadJobs(activeOnly: false).isEmpty)
            #expect(try await store.downloadLog().allSatisfy { $0.episodeID != a.id })
            #expect(try await store.synchronizationQueue().isEmpty)
            let effect = try #require(try await pending(store).first)
            #expect(effect.effect.kind == .removeEpisodes(result.removedEpisodes))
            #expect(effect.effect.removedEpisodeCleanup?.downloadJobIDs == [job.id])
            #expect(FileManager.default.fileExists(atPath: job.destination.path))
            try await store.close()
            let reopened = try FeedLibraryStore(url: root.appendingPathComponent("library.sqlite"))
            let events = Mutex<[String]>([])
            let recipient = FeedDeletionCoordinator(store: reopened, retirePlayback: { ids in
                #expect(ids == [a.id]); events.withLock { $0.append("playback") }
            }, retireDownloads: { ids in
                #expect(ids == [job.id]); events.withLock { $0.append("downloads") }
            }, removeFile: { file in
                events.withLock { $0.append("file") }; try FeedDeletionCoordinator.unlinkDownload(file)
            })
            try await recipient.resume().value; try await recipient.resume().value
            #expect(events.withLock { $0 } == ["playback", "downloads", "file"])
            #expect(!FileManager.default.fileExists(atPath: job.destination.path))
            #expect(!FileManager.default.fileExists(atPath: transcript.path))
            #expect(try await pending(reopened).isEmpty)
            let changes = try await reopened.synchronizationQueue()
            #expect(changes.count == 1)
            if case .episode(let action) = changes.first?.value {
                #expect(action.action == .delete && action.guid == a.details.identifier && action.podcast == feed.source)
            } else { Issue.record("Expected one DELETE action") }
            let db = try LibrarySQLite(url: root.appendingPathComponent("library.sqlite"))
            #expect(try db.rows("SELECT position FROM queue ORDER BY position").compactMap { $0[0].integer } == [0, 1])
            try db.close(); try await reopened.close()
        }
    }

    @Test func partialPendingQueueIntentKeepsSurvivorsAndCannotResurrectRemovedEpisode() async throws {
        try await fixture { store, _ in
            let feed = try await store.insert(fetched(["a"]))
            try await store.updatePreferences(feedID: feed.id) { $0.newEpisodesAction = .queue }
            _ = try await store.applyRefresh(fetched(["a", "b", "c"]), feedID: feed.id)
            _ = try await remove(["a", "c"], from: feed, store: store)
            _ = try await store.consumeFeedRefreshQueueEffects()
            #expect(try await store.queue().map(\.details.identifier) == ["c"])
            try await owner(store).resume().value
            #expect(try await pending(store).isEmpty)
        }
    }

    @Test func localScanStopsPlaybackAndPreservesProviderDocumentsWithNoDeleteSync() async throws {
        try await fixture { store, root in
            let file = root.appendingPathComponent("provider.mp3"); try Data([4]).write(to: file)
            let context = try await store.registerLocalFolder(title: "Folder", directoryIdentity: "provider", bookmark: Data([1]))
            let snapshot = ParsedFeed(format: .rss, episodes: [.init(identifier: "local", title: "provider.mp3", link: "provider.mp3",
                publicationDate: now, media: .init(url: file.absoluteString, size: 1))])
            let feed = try await store.applyLocalFolderScan(snapshot, context: context).feed
            let id = try #require(feed.episodes.first?.id)
            try await store.updateEpisode(id: id) { $0.userState.isDownloaded = true; $0.userState.localFileURL = file.path }
            let engine = Engine(), playback = PlaybackCoordinator(store: store, engine: engine)
            try await playback.select(episodeID: id)
            try await store.selectSynchronizationAccount(UUID())
            let scan = try await store.beginLocalFolderScan(feedID: feed.id)
            _ = try await store.applyLocalFolderScan(.init(format: .rss), context: scan)
            let removal = try #require(try await pending(store).first?.effect.removedEpisodeCleanup)
            #expect(removal.files.isEmpty && removal.downloadedEpisodes.isEmpty && !removal.synchronize)
            let recipient = FeedDeletionCoordinator(store: store, retirePlayback: { try await playback.retireDeletedEpisodes($0) },
                retireDownloads: { #expect($0.isEmpty) }, removeFile: { _ in Issue.record("Provider document must never be unlinked") })
            try await recipient.resume().value
            #expect(playback.episode == nil && playback.phase == .idle && engine.loadedID == nil)
            #expect(try await store.playbackSelectionEpisodeID() == nil)
            #expect(try await store.synchronizationQueue().isEmpty)
            #expect(try Data(contentsOf: file) == Data([4]))
            #expect(try await pending(store).isEmpty)
        }
    }

    @Test(arguments: [false, true])
    func remotePlaybackRetiresOnlyTheRemovedCurrentIdentity(replaced: Bool) async throws {
        try await fixture { store, _ in
            let feed = try await store.insert(fetched(["a", "b"]))
            let engine = Engine(), playback = PlaybackCoordinator(store: store, engine: engine)
            let first = feed.episodes[0], other = feed.episodes[1]
            try await playback.select(episodeID: first.id)
            _ = try await remove(["b"], from: feed, store: store)
            if replaced { try await playback.select(episodeID: other.id) }
            let unloads = engine.unloads
            let recipient = FeedDeletionCoordinator(store: store,
                retirePlayback: { try await playback.retireDeletedEpisodes($0) }, retireDownloads: { _ in })
            try await recipient.resume().value
            #expect(playback.episode?.id == (replaced ? other.id : nil))
            #expect(engine.loadedID == (replaced ? other.id : nil))
            #expect(engine.unloads == unloads + (replaced ? 0 : 1))
            #expect(try await store.playbackSelectionEpisodeID() == (replaced ? other.id : nil))
        }
    }

    @Test func failedSwitchStillReportsStorageFailureWhenOldEpisodeExists() async throws {
        try await fixture { store, root in
            let feed = try await store.insert(fetched(["a", "b"]))
            let playback = PlaybackCoordinator(store: store, engine: Engine())
            try await playback.select(episodeID: feed.episodes[0].id)
            let session = try await store.playbackSession()
            let db = try LibrarySQLite(url: root.appendingPathComponent("library.sqlite"))
            try db.execute("CREATE TRIGGER fail_switch BEFORE DELETE ON playback_session BEGIN SELECT RAISE(ABORT, 'fixture'); END")
            await #expect(throws: FeedLibraryError.self) { try await playback.select(episodeID: feed.episodes[1].id) }
            #expect(playback.episode?.id == feed.episodes[0].id && playback.phase == .failed)
            #expect(try await store.playbackSession() == session)
            #expect(try await store.episode(id: feed.episodes[0].id) != nil)
            try db.execute("DROP TRIGGER fail_switch"); try db.close()
        }
    }

    @Test func cancelledSwitchDoesNotTreatMissingOldEpisodeAsSuccessfulReplacement() async throws {
        try await fixture { store, _ in
            let feed = try await store.insert(fetched(["a", "b"]))
            let cancel = Mutex(false), first = feed.episodes[0], other = feed.episodes[1]
            let playback = PlaybackCoordinator(store: store, engine: Engine(), preferences: { episode in
                if episode.id == first.id && cancel.withLock({ $0 }) { withUnsafeCurrentTask { $0?.cancel() } }
                return .init()
            })
            try await playback.select(episodeID: first.id)
            _ = try await remove(["b"], from: feed, store: store)
            cancel.withLock { $0 = true }
            await #expect(throws: CancellationError.self) { try await playback.select(episodeID: other.id) }
            #expect(playback.episode?.id == first.id)
            #expect(try await store.playbackSelectionEpisodeID() == nil)
            #expect(try await pending(store).count == 1)
        }
    }

    @Test func sharedURLCancelsCapturedJobButReplacementGetsAnotherFileAndSurvives() async throws {
        try await fixture { store, root in
            let removed = try await store.insert(fetched(["a"]))
            let other = try await store.insert(fetched(["a"], source: "https://example.test/other"))
            let id = other.episodes[0].id
            let job = try #require(try await store.requestDownload(episodeID: id, directory: root))
            let active = try #require(try await store.beginDownloadAttempt(id: job.id))
            try Data([1]).write(to: job.destination)
            #expect(try await store.attachDownloadFile(id: job.id, attempt: active.attempts))
            _ = try await remove(from: removed, store: store)
            #expect(try await store.downloadJob(id: job.id)?.state == .cancelled)
            #expect(try await store.completeDownload(id: job.id, attempt: active.attempts) == false)
            let replacement = try #require(try await store.requestDownload(episodeID: id, directory: root))
            #expect(replacement.id != job.id && replacement.destination != job.destination)
            try Data([9]).write(to: replacement.destination)
            let recipient = FeedDeletionCoordinator(store: store, retirePlayback: { _ in }, retireDownloads: { ids in
                #expect(ids == [job.id] && !ids.contains(replacement.id))
            })
            try await recipient.resume().value
            #expect(!FileManager.default.fileExists(atPath: job.destination.path))
            #expect(try Data(contentsOf: replacement.destination) == Data([9]))
            #expect(try await store.downloadJob(id: replacement.id)?.state == .waiting)
            #expect(try await store.episode(id: id) != nil)
        }
    }

    @Test func staleCleanupDoesNotUnlinkAFileNowOwnedByAnotherDownloadedEpisode() async throws {
        try await fixture { store, root in
            let feed = try await store.insert(fetched(["a", "b"]))
            let file = try await download(feed.episodes[0].id, store: store, root: root).destination
            _ = try await remove(["b"], from: feed, store: store)
            try await store.updateEpisode(id: feed.episodes[1].id) { $0.userState.isDownloaded = true; $0.userState.localFileURL = file.path }
            try await owner(store).resume().value
            #expect(try Data(contentsOf: file) == Data([1, 2, 3]))
            #expect(try await pending(store).isEmpty)
        }
    }

    @Test(arguments: ["playback", "downloads", "file"])
    func failureRetainsWorkAndRestartRetriesWithoutDuplicatingSync(stage: String) async throws {
        try await fixture { store, root in
            let feed = try await store.insert(fetched(["a"]))
            let file = try await download(feed.episodes[0].id, store: store, root: root).destination
            try await store.selectSynchronizationAccount(UUID())
            _ = try await remove(from: feed, store: store)
            let recipient = FeedDeletionCoordinator(store: store, retirePlayback: { _ in if stage == "playback" { throw Failure.injected } },
                retireDownloads: { _ in if stage == "downloads" { throw Failure.injected } },
                removeFile: { _ in throw Failure.injected })
            await #expect(throws: RemovedEpisodeEffectsError.self) { try await recipient.resume().value }
            #expect(FileManager.default.fileExists(atPath: file.path))
            #expect(try await pending(store).count == 1)
            #expect(try await store.synchronizationQueue().isEmpty)
            try await store.close()
            let reopened = try FeedLibraryStore(url: root.appendingPathComponent("library.sqlite"))
            try await owner(reopened).resume().value; try await owner(reopened).resume().value
            #expect(try await reopened.synchronizationQueue().count == 1)
            #expect(try await pending(reopened).isEmpty)
            try await reopened.close()
        }
    }

    @Test(arguments: ["replacement", "logout", "connectedLater", "archived", "notSubscribed"])
    func synchronizationUsesCommittedAccountAndSubscriptionContext(scenario: String) async throws {
        try await fixture { store, root in
            let feed = try await store.insert(fetched(["a"]))
            _ = try await download(feed.episodes[0].id, store: store, root: root)
            if scenario != "connectedLater" { try await store.selectSynchronizationAccount(UUID()) }
            if scenario == "archived" { try await store.updatePreferences(feedID: feed.id) { $0.subscriptionState = .archived } }
            if scenario == "notSubscribed" { try await store.updatePreferences(feedID: feed.id) { $0.subscriptionState = .notSubscribed } }
            _ = try await remove(from: feed, store: store)
            if scenario == "replacement" || scenario == "connectedLater" { try await store.selectSynchronizationAccount(UUID()) }
            if scenario == "logout" { try await store.selectSynchronizationAccount(nil) }
            try await owner(store).resume().value
            #expect(try await store.synchronizationQueue().count == (scenario == "archived" ? 1 : 0))
            #expect(try await pending(store).isEmpty)
        }
    }

    @Test func sidecarWriteFailureRollsBackRemovalJobsQueueAndPlayback() async throws {
        try await fixture { store, root in
            let feed = try await store.insert(fetched(["a", "b"]))
            let job = try #require(try await store.requestDownload(episodeID: feed.episodes[0].id, directory: root))
            _ = try await store.beginPlayback(episodeID: feed.episodes[0].id)
            let before = try await store.snapshot(), effects = try await store.pendingEffects(), session = try await store.playbackSession()
            let db = try LibrarySQLite(url: root.appendingPathComponent("library.sqlite"))
            try db.execute("CREATE TRIGGER fail_removal BEFORE INSERT ON pending_effects BEGIN SELECT RAISE(ABORT, 'fixture'); END")
            await #expect(throws: FeedLibraryError.self) { _ = try await remove(["b"], from: feed, store: store) }
            #expect(try await store.snapshot() == before)
            #expect(try await store.pendingEffects() == effects)
            #expect(try await store.playbackSession() == session)
            #expect(try await store.downloadJob(id: job.id) == job)
            try db.execute("DROP TRIGGER fail_removal"); try db.close()
        }
    }

    @Test func syncCommitFailureRetainsEffectAfterUnlinkAndRetryCommitsExactlyOnce() async throws {
        try await fixture { store, root in
            let feed = try await store.insert(fetched(["a"]))
            let file = try await download(feed.episodes[0].id, store: store, root: root).destination
            try await store.selectSynchronizationAccount(UUID())
            _ = try await remove(from: feed, store: store)
            let db = try LibrarySQLite(url: root.appendingPathComponent("library.sqlite"))
            try db.execute("CREATE TRIGGER fail_sync BEFORE INSERT ON synchronization_outbox BEGIN SELECT RAISE(ABORT, 'fixture'); END")
            await #expect(throws: RemovedEpisodeEffectsError.self) { try await owner(store).resume().value }
            #expect(!FileManager.default.fileExists(atPath: file.path))
            #expect(try await pending(store).count == 1)
            #expect(try await store.synchronizationQueue().isEmpty)
            try db.execute("DROP TRIGGER fail_sync"); try db.close()
            try await owner(store).resume().value; try await owner(store).resume().value
            #expect(try await store.synchronizationQueue().count == 1)
            #expect(try await pending(store).isEmpty)
        }
    }

    @Test func legacyMissingSidecarDoesNotAssignOldDeleteToCurrentAccount() async throws {
        try await fixture { store, root in
            let feed = try await store.insert(fetched(["a"]))
            let file = try await download(feed.episodes[0].id, store: store, root: root).destination
            _ = try await remove(from: feed, store: store)
            try makeLegacy(try #require(try await pending(store).first), root: root)
            try await store.selectSynchronizationAccount(UUID())
            try await owner(store).resume().value
            #expect(!FileManager.default.fileExists(atPath: file.path))
            #expect(try await pending(store).isEmpty)
            #expect(try await store.synchronizationQueue().isEmpty)
        }
    }

    @Test(arguments: [false, true])
    func legacyOrphanUsesRecordedFeedContextOrRemainsDiagnosableWithoutBlockingOtherEffects(hasContext: Bool) async throws {
        try await fixture { store, root in
            let feed = try await store.insert(fetched(["a"]))
            let file = try await download(feed.episodes[0].id, store: store, root: root).destination
            _ = try await remove(from: feed, store: store)
            let orphan = try #require(try await pending(store).first)
            try makeLegacy(orphan, root: root)
            _ = try await store.requestFeedDeletion(feedID: feed.id)
            if !hasContext {
                for effect in try await store.pendingEffects() {
                    if case .deleteFeed = effect.effect.kind { try await store.acknowledgeEffect(id: effect.id) }
                }
            }
            let other = try await store.insert(fetched(["b"], source: "https://example.test/other"))
            let otherFile = try await download(other.episodes[0].id, store: store, root: root).destination
            _ = try await remove(from: other, store: store)
            if hasContext { try await owner(store).resume().value }
            else {
                await #expect(throws: RemovedEpisodeEffectsError.incomplete([.init(effectID: orphan.id, reason: .missingLegacyContext)])) {
                    try await owner(store).resume().value
                }
            }
            #expect(FileManager.default.fileExists(atPath: file.path) == !hasContext)
            #expect(!FileManager.default.fileExists(atPath: otherFile.path))
            #expect(try await pending(store).map(\.id) == (hasContext ? [] : [orphan.id]))
        }
    }

    @Test func cancellationBeforeUnlinkKeepsAcceptedEffectForNextResume() async throws {
        try await fixture { store, root in
            let feed = try await store.insert(fetched(["a"]))
            let file = try await download(feed.episodes[0].id, store: store, root: root).destination
            _ = try await remove(from: feed, store: store)
            let cancelOnce = Mutex(true)
            let recipient = FeedDeletionCoordinator(store: store, retirePlayback: { _ in
                if cancelOnce.withLock({ let cancel = $0; $0 = false; return cancel }) {
                    withUnsafeCurrentTask { $0?.cancel() }
                }
            }, retireDownloads: { _ in })
            await #expect(throws: CancellationError.self) { try await recipient.resume().value }
            #expect(FileManager.default.fileExists(atPath: file.path))
            #expect(try await pending(store).count == 1)
            try await recipient.resume().value
            #expect(!FileManager.default.fileExists(atPath: file.path))
            #expect(try await pending(store).isEmpty)
        }
    }

    @Test func recipientWaitsForActualDownloadWriterToRetireBeforeUnlink() async throws {
        try await fixture { store, root in
            let feed = try await store.insert(fetched(["a"]))
            let job = try #require(try await store.requestDownload(episodeID: feed.episodes[0].id, directory: root))
            let network = DownloadNetworkMonitor(startMonitoring: false)
            network.update(.init(connected: true, metered: false, cellular: false))
            let transfer = HeldTransfer()
            let worker = MediaDownloadWorker(store: store, transfer: transfer, network: network)
            let download = Task { try await worker.run(id: job.id) }
            defer { transfer.release(); download.cancel() }
            for await _ in transfer.started { break }
            _ = try await remove(from: feed, store: store)
            let unlinked = Mutex(false)
            let recipient = FeedDeletionCoordinator(store: store, retirePlayback: { _ in },
                retireDownloads: { try await worker.retireDeletedJobs($0) }, removeFile: { file in
                    unlinked.withLock { $0 = true }; try FeedDeletionCoordinator.unlinkDownload(file)
                })
            let removal = recipient.resume()
            for await _ in transfer.cancelled { break }
            #expect(!unlinked.withLock { $0 })
            #expect(FileManager.default.fileExists(atPath: job.destination.path))
            #expect(try await pending(store).count == 1)
            transfer.release()
            try await removal.value
            #expect(try await download.value == .interrupted)
            #expect(unlinked.withLock { $0 })
            #expect(!FileManager.default.fileExists(atPath: job.destination.path))
            #expect(try await store.downloadJob(id: job.id) == nil)
            #expect(try await pending(store).isEmpty)
        }
    }

    private final class HeldTransfer: MediaTransferring {
        private let continuation = Mutex<CheckedContinuation<MediaDownloadResult, any Error>?>(nil)
        private let start = AsyncStream<Void>.makeStream()
        private let cancellation = AsyncStream<Void>.makeStream()
        var started: AsyncStream<Void> { start.stream }
        var cancelled: AsyncStream<Void> { cancellation.stream }
        func download(_ input: MediaDownloadRequest,
                      progress: @escaping @Sendable (MediaDownloadProgress) -> Void) async throws -> MediaDownloadResult {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { pending in
                    continuation.withLock { $0 = pending }
                    start.continuation.yield(())
                }
            } onCancel: { cancellation.continuation.yield(()) }
        }
        func release() {
            let pending = continuation.withLock { let pending = $0; $0 = nil; return pending }
            pending?.resume(throwing: CancellationError())
        }
    }

    private final class Engine: PlaybackEngine {
        var reading: PlaybackEngineReading?
        var onEvent: (@MainActor (PlaybackEngineEvent) -> Void)?
        var loadedID: Int64?
        var unloads = 0
        func load(episode: LibraryEpisode, generation: UUID, positionMilliseconds: Int64) { loadedID = episode.id }
        func play(commandID: UUID) {}
        func pause(commandID: UUID) {}
        func seek(to positionMilliseconds: Int64, commandID: UUID) {}
        func setSpeed(_ speed: Float, commandID: UUID) throws {}
        func unload() { loadedID = nil; reading = nil; unloads += 1 }
    }
}

#if NTP_TEST_SEAMS
extension RemovedEpisodeEffectsTests {
    private final class HeldDownload: MediaTransferring {
        let started = AsyncStream<Void>.makeStream()
        let finish = AsyncStream<Void>.makeStream()

        func download(_ input: MediaDownloadRequest,
                      progress: @escaping @Sendable (MediaDownloadProgress) -> Void) async throws -> MediaDownloadResult {
            started.continuation.yield(())
            for await _ in finish.stream { break }
            try Task.checkCancellation()
            try Data([1, 2, 3]).write(to: input.destination)
            return .init(destination: input.destination, size: 3, validator: nil)
        }
    }

    /// Measure the same actions in the same library with and without jobs kept for their files.
    /// Observe transfers at the engine so waiting for them adds no database reads.
    private func routineWork(retaining count: Int) async throws -> [String: StoreWork] {
        var results: [String: StoreWork] = [:]
        try await fixture { store, root in
            let feed = try await store.insert(fetched(["tap", "batch"]))
            let other = try await store.insert(fetched((1...512).map(String.init), source: "https://example.test/other"))
            try await store.seedRetainedJobs(Array(other.episodes.prefix(count)), in: root, now: now)
            let network = DownloadNetworkMonitor(startMonitoring: false)
            network.update(.init(connected: true, metered: false, cellular: false))
            let transfer = HeldDownload()
            let coordinator = DownloadCoordinator(store: store, directory: root, transfer: transfer, network: network)
            var starts = transfer.started.stream.makeAsyncIterator()
            @MainActor func measure(_ name: String, _ action: @MainActor () async throws -> Void) async rethrows {
                let before = await store.work
                try await action()
                results[name] = await store.work - before
            }
            let tap = feed.episodes[0], batch = feed.episodes[1]
            try await measure("startup") { try await coordinator.start() }
            try await measure("tap") {
                _ = try await coordinator.request(episodeID: tap.id)
                _ = await starts.next(isolation: MainActor.shared)
            }
            try await measure("poll") { try await coordinator.refresh() }
            #expect(coordinator.jobs.count == 1)
            let running = try #require(coordinator.activeJob(source: tap.details.media?.url))
            await measure("completion") {
                transfer.finish.continuation.yield(())
                await coordinator.waitForRun(running.id)
            }
            #expect(try await store.downloadJob(id: running.id)?.state == .completed)
            let file = try #require(try await store.episode(id: tap.id)?.userState.localFileURL)
            try await measure("enqueue") {
                try await coordinator.requestBatch(episodeID: batch.id)
                _ = await starts.next(isolation: MainActor.shared)
            }
            try await measure("cancel") {
                try await coordinator.cancel(episodeID: batch.id)
                await coordinator.stop()
            }
            try await measure("log") { _ = try await store.downloadLog() }
            // Maintenance reads every finished job, once every few days: outside the budget.
            _ = try await store.pruneDownloadLog(beforeMilliseconds: .max)
            try await measure("clear") { try await store.clearDownloadLog() }
            #expect(try await store.downloadJobs(activeOnly: false).count == count + 1)
            try await measure("remove") { _ = try await remove([batch.details.title!], from: feed, store: store) }
            try await measure("cleanup") { try await owner(store).resume().value }
            #expect(!FileManager.default.fileExists(atPath: file))
        }
        return results
    }

    @Test(.timeLimit(.minutes(1))) func routineDownloadHistoryBudget() async throws {
        let base = try await routineWork(retaining: 0)
        for (name, work) in try await routineWork(retaining: 512) {
            let small = try #require(base[name])
            print("Download work \(name) with 0 and 512 retained jobs: \(small) / \(work)")
            #expect(work.recordsDecoded <= small.recordsDecoded + 8, "\(name): \(work) vs \(small)")
            #expect(work.steps <= small.steps + 256, "\(name): \(work) vs \(small)")
        }
    }
}

private extension FeedLibraryStore {
    func seedRetainedJobs(_ episodes: [LibraryEpisode], in root: URL, now: Date) throws {
        try write(.local) {
            for var episode in episodes {
                let file = root.appendingPathComponent("episode-\(episode.id).media")
                episode.userState.localFileURL = file.path
                episode.userState.isDownloaded = true
                try saveEpisode(episode, feedID: feedID(forEpisode: episode.id))
                let job = LibraryDownloadJob(id: episode.id, episodeID: episode.id, source: episode.details.media!.url!,
                    destination: file, enqueuedByDownload: true, createdAt: now, state: .completed, attempts: 1,
                    updatedAt: now, logs: [])
                try database.execute("INSERT INTO download_jobs(id,episode_id,source,active,record) VALUES (?,?,?,0,?)",
                    [.integer(job.id), .integer(job.episodeID), .text(job.source), .blob(try JSONEncoder().encode(job))])
            }
        }
    }
}
#endif
