import UIKit
import Testing
@testable import NotTennaPod
@testable import NotTennaPodCore

/// A small engine for the player of an episode that is playing while a preview is open.
@MainActor private final class PreviewBoundaryEngine: PlaybackEngine {
    var reading: PlaybackEngineReading?
    var onEvent: (@MainActor (PlaybackEngineEvent) -> Void)?
    /// Every episode it was asked to load: what a screen started playing.
    private(set) var loaded: [Int64] = []
    func load(episode: LibraryEpisode, generation: UUID, positionMilliseconds: Int64) {
        loaded.append(episode.id)
        reading = .init(generation: generation,
            sample: .init(positionMilliseconds: Int32(clamping: positionMilliseconds), durationMilliseconds: 600_000, status: .paused))
        onEvent?(.ready(reading!))
    }
    private func change(_ commandID: UUID, _ body: (inout PlaybackEngineReading) -> Void) {
        guard var value = reading else { return }; value.commandID = commandID; body(&value)
        reading = value; onEvent?(.stateChanged(value))
    }
    func play(commandID: UUID) { change(commandID) { $0.sample.status = .playing } }
    func pause(commandID: UUID) { change(commandID) { $0.sample.status = .paused } }
    func seek(to positionMilliseconds: Int64, commandID: UUID) {
        change(commandID) { $0.sample.positionMilliseconds = Int32(clamping: positionMilliseconds) }
    }
    func setSpeed(_ speed: Float, commandID: UUID) throws { change(commandID) { $0.speed = speed } }
    func unload() { reading = nil }
}

/// A media transfer that records every download asked of it and transfers nothing.
private final class PreviewBoundaryTransfer: MediaTransferring, @unchecked Sendable {
    private let lock = NSLock()
    private var sources: [String] = []
    var requested: [String] { lock.withLock { sources } }
    func download(_ input: MediaDownloadRequest,
                  progress: @escaping @Sendable (MediaDownloadProgress) -> Void) async throws -> MediaDownloadResult {
        lock.withLock { sources.append(input.source) }
        throw CancellationError()
    }
}

/// What the connected owners were asked to do: retire playback or downloads for a feed deletion.
@MainActor private final class PreviewBoundaryRecord {
    var retiredPlayback: [Set<Int64>] = []
    var retiredDownloads: [Set<Int64>] = []
}

/// What a podcast preview may and may not do (the preview is a second screen of the same library): opening, reloading,
/// resizing and closing it writes nothing and starts nothing; a stale preview asks for its one refresh, which outlives
/// it; Subscribe subscribes once; once closed, nothing reaches it; the main screen's player keeps an episode of another
/// podcast; its information and statistics open inside it. In a standalone and a server library.
@MainActor @Suite(.serialized)
struct PreviewBoundaryTests {
    private func find<T: UIView>(_ id: String, in view: UIView) -> T? {
        if view.accessibilityIdentifier == id, let value = view as? T { return value }
        return view.subviews.lazy.compactMap { find(id, in: $0) as T? }.first
    }
    private func wait(_ message: String, _ condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(condition(), "\(message)", sourceLocation: sourceLocation)
    }

    struct Fixture {
        let root: URL, store: FeedLibraryStore, subscribed: LibraryFeed, preview: LibraryFeed
    }
    /// A library with one subscribed podcast and one previewed podcast (fetched now, or long ago: stale). `server`: a
    /// server library, provisioned as the graph opens it. Closed as the app closes it: readers first, then the store.
    private func withLibrary(server: Bool = false, stale: Bool = false, _ body: (Fixture) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("PreviewBoundary-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("library.sqlite")
        if server {
            let id = { ContractIdentity.randomUUID() }
            try FeedLibraryStore.initializeServerLibrary(at: url, ServerLibraryIdentity(
                libraryID: id(), serverURL: "http://127.0.0.1:1", serverID: nil, accountID: id(), namespace: id(), username: "alice",
                installID: id(), deviceMarker: nil))
        }
        let store = try FeedLibraryStore(url: url)
        do {
            func fetched(_ address: String, _ title: String, _ count: Int) -> FetchedFeed {
                let source = URL(string: address)!
                return FetchedFeed(feed: .init(format: .rss, title: title, episodes: (1...count).map {
                    ParsedEpisode(identifier: "\(title)-\($0)", title: "\(title) \($0)",
                                  media: ParsedMedia(url: "\(address)/\($0).mp3", size: 100, durationMilliseconds: 600_000))
                }), source: source.absoluteString, responseURL: source, validator: nil, permanentRedirectURL: nil)
            }
            let subscribed = server ? try await store.insert(await fetched("https://example.invalid/subscribed", "Subscribed", 3).asFetched(by: store))
                : try await store.insert(fetched("https://example.invalid/subscribed", "Subscribed", 3))
            let found = fetched("https://example.invalid/found", "Found", 4)
            let preview = try await store.preparePreview(server ? await found.asFetched(by: store) : found,
                                                        now: stale ? Date(timeIntervalSince1970: 1) : Date())
            try await body(Fixture(root: root, store: store, subscribed: subscribed, preview: preview))
            await store.closeReaders(); try await store.close()
        } catch { await store.closeReaders(); try? await store.close(); throw error }
    }

    /// Every row of every table, and every file beside the library: what the library and the settings hold.
    private func state(_ fixture: Fixture) throws -> [String: String] {
        let connection = try LibrarySQLite(url: fixture.root.appendingPathComponent("library.sqlite"))
        var result: [String: String] = [:]
        let tables = try connection.rows("SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name").compactMap { $0[0].text }
        for table in tables {
            result["table " + table] = try connection.rows("SELECT * FROM \"\(table)\"").map { "\($0)" }.sorted().joined(separator: "\n")
        }
        try connection.close()
        for name in try FileManager.default.contentsOfDirectory(atPath: fixture.root.path) where !name.hasPrefix("library.sqlite") {
            let file = fixture.root.appendingPathComponent(name)
            var directory: ObjCBool = false
            if FileManager.default.fileExists(atPath: file.path, isDirectory: &directory), !directory.boolValue {
                result["file " + name] = (try? Data(contentsOf: file)).map { $0.base64EncodedString() } ?? ""
            }
        }
        return result
    }

    private func mount(_ controller: LibraryViewController, in host: UIViewController) async {
        host.addChild(controller); host.view.addSubview(controller.view); controller.didMove(toParent: host)
        controller.view.frame = host.view.bounds; controller.view.layoutIfNeeded()
        await controller.reloadLibrary()?.value
    }
    private func openPreview(_ feedID: Int64, from controller: LibraryViewController) async throws -> (FeedPreviewController, LibraryViewController) {
        controller.showPreview(feedID, recoveredBySearch: false)
        try await wait("the preview is shown") {
            controller.presentedViewController is FeedPreviewController && controller.presentedViewController?.isBeingPresented == false
        }
        let card = try #require(controller.presentedViewController as? FeedPreviewController)
        let child = try #require(card.contentController as? LibraryViewController)
        try await wait("the preview lists its episodes") { !child.displayedEpisodeIDs.isEmpty }
        return (card, child)
    }
    private func close(_ card: FeedPreviewController) async {
        await withCheckedContinuation { done in card.dismiss(animated: false) { done.resume() } }
    }
    /// The refresh owner of the main screen; it records what it is asked and never runs a fetch.
    private func refreshOwner(_ store: FeedLibraryStore) -> (ManualFeedRefreshCoordinator, () -> [FeedRefreshRequest]) {
        let owner = ManualFeedRefreshCoordinator(store: store, execute: { _ in try await Task.sleep(for: .seconds(60)) })
        var accepted: [FeedRefreshRequest] = []
        owner.onChange = { if case .active(let request) = $0 { accepted.append(request) } }
        return (owner, { accepted })
    }

    /// The main screen with the owners the graph gives it, connected: a download coordinator on a connected network with a
    /// transfer that records what it is asked, a playback coordinator, the feed deletion queue (its `resume` runs when a
    /// screen opens), the refresh owner, the preference files, and the library's account policy as the graph chooses it
    /// (`AppDelegate.startLibraryGraph`): the standalone policy over the preference files, or a server library's account
    /// records. The library's queue placement is set from that policy, as the graph sets it.
    struct Connected {
        let controller: LibraryViewController
        let downloads: DownloadCoordinator, playback: PlaybackCoordinator
        fileprivate let transfer: PreviewBoundaryTransfer, engine: PreviewBoundaryEngine, record: PreviewBoundaryRecord
        let accepted: () -> [FeedRefreshRequest]
        let refresh: ManualFeedRefreshCoordinator
        let media: URL
    }
    private func connected(_ fixture: Fixture, server: Bool) async throws -> Connected {
        let file = { (name: String) in fixture.root.appendingPathComponent(name) }
        let network = DownloadNetworkMonitor(startMonitoring: false)
        network.update(.init(connected: true, metered: false, cellular: false))
        let transfer = PreviewBoundaryTransfer(), engine = PreviewBoundaryEngine(), record = PreviewBoundaryRecord()
        let downloadPreferences = try DownloadPreferenceStore(file: file("download-preferences.json"))
        let queuePreferences = try QueueInteractionPreferenceStore(file: file("queue-interaction.json"))
        let media = file("media")
        let downloads = DownloadCoordinator(store: fixture.store, directory: media, transfer: transfer, network: network,
                                            preferences: { downloadPreferences.value })
        let playback = PlaybackCoordinator(store: fixture.store, engine: engine)
        let deletion = FeedDeletionCoordinator(store: fixture.store, retirePlayback: { record.retiredPlayback.append($0) },
                                               retireDownloads: { record.retiredDownloads.append($0) })
        let policy = server ? AccountPolicy(backing: try await ServerAccountPolicyBacking.load(store: fixture.store))
            : AccountPolicy.standalone(download: downloadPreferences, queue: queuePreferences)
        fixture.store.setQueueInsertionSettings(policy.queueInsertionSettings())
        let (refresh, accepted) = refreshOwner(fixture.store)
        let controller = LibraryViewController(library: fixture.store, startupError: nil, downloads: downloads, playback: playback,
            timeDisplayPreferences: try TimeDisplayPreferenceStore(file: file("time.json")), navigationPreferences: nil,
            speedPreferences: try PlaybackSpeedPreferenceStore(file: file("speed.json")), mobileNetworkPreferences: nil, usage: nil,
            feedDeletion: deletion, manualRefresh: refresh,
            automaticDownloadPreferences: try AutomaticDownloadPreferenceStore(file: file("automatic-download.json")),
            downloadPreferences: downloadPreferences,
            intervalPreferences: try PlaybackIntervalPreferenceStore(file: file("intervals.json")),
            sleepTimerPreferences: try SleepTimerPreferenceStore(file: file("sleep-timer.json")),
            playbackQueuePreferences: try PlaybackQueuePreferenceStore(file: file("playback-queue.json")),
            queueInteractionPreferences: queuePreferences, accountPolicy: policy,
            refreshNetwork: { .init(connected: true, metered: false, cellular: false) })
        return Connected(controller: controller, downloads: downloads, playback: playback, transfer: transfer, engine: engine,
                         record: record, accepted: accepted, refresh: refresh, media: media)
    }
    /// Stops what the connected owners run, before the library closes.
    private func stop(_ owners: Connected) async {
        owners.refresh.suspend(); try? await owners.playback.stop(); await owners.downloads.stop()
    }
    /// A server library's recorded facts (`ntp_outbox`, in order) and drafts (`ntp_drafts`, in author order), by type;
    /// empty for a standalone library.
    struct ServerFacts: Equatable {
        var outbox: [String] = [], drafts: [String] = []
        /// What was recorded since `before`: the facts and the drafts each after their own earlier ones.
        func since(_ before: ServerFacts) -> [String] {
            Array(outbox.dropFirst(before.outbox.count)) + drafts.dropFirst(before.drafts.count).map { "draft " + $0 }
        }
    }
    private func serverFacts(_ fixture: Fixture) throws -> ServerFacts {
        let connection = try LibrarySQLite(url: fixture.root.appendingPathComponent("library.sqlite"))
        defer { try? connection.close() }
        let tables = Set(try connection.rows("SELECT name FROM sqlite_master WHERE type = 'table'").compactMap { $0[0].text })
        guard tables.contains("ntp_outbox") else { return ServerFacts() }
        let facts = try connection.rows("SELECT fact FROM ntp_outbox ORDER BY install_seq").map { row -> String in
            let data = row[0].data ?? Data((row[0].text ?? "").utf8)
            return try ContractJSON.decode(data)["type"]?.stringValue ?? "?"
        }
        let drafts = try connection.rows("SELECT kind FROM ntp_drafts ORDER BY author_id, author_seq").map { $0[0].text ?? "?" }
        return ServerFacts(outbox: facts, drafts: drafts)
    }

    @Test(arguments: [false, true])
    func openingReloadingResizingAndClosingAPreviewChangesNothing(server: Bool) async throws {
        try await withLibrary(server: server) { fixture in
            let downloads = try DownloadPreferenceStore(file: fixture.root.appendingPathComponent("download-preferences.json"))
            let (refresh, accepted) = refreshOwner(fixture.store)
            defer { refresh.suspend() }
            let controller = LibraryViewController(library: fixture.store, startupError: nil, downloads: nil, playback: nil,
                timeDisplayPreferences: nil, navigationPreferences: nil, speedPreferences: nil, mobileNetworkPreferences: nil,
                usage: nil, manualRefresh: refresh, downloadPreferences: downloads)
            try await withViewTestWindow { host, _ in
                await mount(controller, in: host)
                let before = try state(fixture)
                let (card, child) = try await openPreview(fixture.preview.id, from: controller)
                for direction in [UISemanticContentAttribute.forceLeftToRight, .forceRightToLeft] {
                    card.view.semanticContentAttribute = direction; child.view.semanticContentAttribute = direction
                    for width in [402.0, 720, 320] {
                        card.view.frame.size.width = width; card.view.setNeedsLayout(); card.view.layoutIfNeeded()
                        await child.reloadLibrary()?.value
                        await controller.reloadLibrary()?.value
                        child.view.layoutIfNeeded()
                        // Nothing hidden or clipped: Subscribe and every row on screen lie inside the preview.
                        let subscribe: UIButton = try #require(find("subscribeFeed", in: card.view))
                        let bounds = card.view.bounds.insetBy(dx: -0.5, dy: -0.5)
                        #expect(!subscribe.isHidden && bounds.contains(subscribe.convert(subscribe.bounds, to: card.view)),
                                "Subscribe inside the preview at \(width) \(direction == .forceRightToLeft ? "RTL" : "LTR")")
                        #expect(Set(child.displayedEpisodeIDs) == Set(fixture.preview.episodes.map(\.id)), "its own episodes at \(width)")
                    }
                }
                #expect(card.presentedViewController == nil && child.presentedViewController == nil)
                await close(card)
                await controller.reloadLibrary()?.value
                #expect(accepted().isEmpty, "a fresh preview asks for no refresh")
                #expect(try await fixture.store.downloadJobs(activeOnly: false).isEmpty)
                let after = try state(fixture)
                for key in before.keys.sorted() where before[key] != after[key] { Issue.record("\(key) changed while the preview was open") }
                #expect(Set(after.keys) == Set(before.keys), "no table or file added: \(Set(after.keys).symmetricDifference(before.keys))")
            }
        }
    }

    @Test func aStalePreviewAsksForOneRefreshThatOutlivesThePreview() async throws {
        try await withLibrary(stale: true) { fixture in
            let (refresh, accepted) = refreshOwner(fixture.store)
            defer { refresh.suspend() }
            let controller = LibraryViewController(library: fixture.store, startupError: nil, downloads: nil, playback: nil,
                timeDisplayPreferences: nil, navigationPreferences: nil, speedPreferences: nil, mobileNetworkPreferences: nil,
                usage: nil, manualRefresh: refresh, refreshNetwork: {
                    Issue.record("a stale preview's refresh does not ask the network admission")
                    return .init(connected: false, metered: true, cellular: true)
                })
            try await withViewTestWindow { host, _ in
                await mount(controller, in: host)
                let (card, child) = try await openPreview(fixture.preview.id, from: controller)
                try await wait("the refresh is asked for") { accepted().count == 1 }
                for width in [402.0, 720] {
                    card.view.frame.size.width = width; card.view.layoutIfNeeded(); await child.reloadLibrary()?.value
                }
                #expect(accepted().count == 1, "reloads and resizes ask for no second refresh")
                let request = try #require(accepted().first)
                #expect(request.feedID == fixture.preview.id && request.nextPage && request.force && request.requiresNetwork)
                await close(card)
                #expect(try await fixture.store.manualRefreshRequest() == request, "the refresh outlives the preview")
            }
        }
    }

    @Test func subscribeSubscribesOnceAndOpensThePodcast() async throws {
        try await withLibrary { fixture in
            // A synchronization account is chosen, so a subscription is recorded for it (gpodder.net's feed added).
            try await fixture.store.selectSynchronizationAccount(UUID())
            let queued = try await fixture.store.synchronizationQueue().count
            let controller = LibraryViewController(library: fixture.store, startupError: nil, downloads: nil, playback: nil,
                timeDisplayPreferences: nil, navigationPreferences: nil, speedPreferences: nil, mobileNetworkPreferences: nil, usage: nil)
            try await withViewTestWindow { host, _ in
                await mount(controller, in: host)
                let (card, _) = try await openPreview(fixture.preview.id, from: controller)
                let subscribe: UIButton = try #require(find("subscribeFeed", in: card.view))
                subscribe.sendActions(for: .touchUpInside)
                try await wait("the preview closes") { controller.presentedViewController == nil }
                let feed = try #require(try await fixture.store.feed(id: fixture.preview.id))
                #expect(feed.subscriptionState == .subscribed)
                let changes = try await fixture.store.synchronizationQueue().dropFirst(queued).map(\.value)
                #expect(changes == [.added(fixture.preview.source)], "one subscription is recorded, and nothing else: \(changes)")
                try await wait("the podcast opens") { if case .feed(fixture.preview.id)? = controller.path.last { true } else { false } }
            }
        }
    }

    @Test func nothingReachesAClosedPreview() async throws {
        try await withLibrary { fixture in
            let controller = LibraryViewController(library: fixture.store, startupError: nil, downloads: nil, playback: nil,
                timeDisplayPreferences: nil, navigationPreferences: nil, speedPreferences: nil, mobileNetworkPreferences: nil, usage: nil)
            weak var closed: LibraryViewController?
            try await withViewTestWindow { host, _ in
                await mount(controller, in: host)
                do {
                    let (card, child) = try await openPreview(fixture.preview.id, from: controller)
                    closed = child
                    await close(card)
                }
                // Changes after it closed: the main screen shows them; the closed preview is gone and opens nothing.
                try await fixture.store.markEpisodePlayed(episodeID: fixture.preview.episodes[0].id, played: true)
                try await fixture.store.markEpisodePlayed(episodeID: fixture.subscribed.episodes[0].id, played: true)
                await controller.reloadLibrary()?.value
                controller.updatePlayer()
                try await wait("the closed preview is released") { closed == nil }
                #expect(controller.presentedViewController == nil)
                #expect(try await fixture.store.feed(id: fixture.preview.id)?.subscriptionState == .notSubscribed)
            }
        }
    }

    /// An episode of another podcast is playing: the main screen's player keeps it, with its controls, while the preview is
    /// open and after it closes.
    @Test func anotherPodcastsEpisodeKeepsThePlayerWhileAPreviewIsOpen() async throws {
        try await withLibrary { fixture in
            let time = try TimeDisplayPreferenceStore(file: fixture.root.appendingPathComponent("time.json"))
            let engine = PreviewBoundaryEngine()
            let playback = PlaybackCoordinator(store: fixture.store, engine: engine)
            let controller = LibraryViewController(library: fixture.store, startupError: nil, downloads: nil, playback: playback,
                timeDisplayPreferences: time, navigationPreferences: nil, speedPreferences: nil, mobileNetworkPreferences: nil, usage: nil)
            do {
                try await withViewTestWindow { host, _ in
                    await mount(controller, in: host)
                    let playing = fixture.subscribed.episodes[0]
                    try await playback.select(episodeID: playing.id, play: true)
                    try await wait("it plays") { playback.phase == .playing }
                    controller.updatePlayer()
                    let player = try #require(controller.playerView)
                    #expect(!player.isHidden)
                    let (card, child) = try await openPreview(fixture.preview.id, from: controller)
                    controller.updatePlayer()
                    #expect(child.presentedViewController == nil, "the preview presents nothing for another podcast's episode")
                    #expect(controller.playerView === player && !player.isHidden && playback.episode?.id == playing.id)
                    try await playback.pause()
                    try await wait("its controls still work") { playback.phase == .paused }
                    await close(card)
                    controller.updatePlayer()
                    #expect(!player.isHidden && playback.episode?.id == playing.id)
                }
                try await playback.stop()
            } catch { try? await playback.stop(); throw error }
        }
    }

    /// The podcast's information page opens inside the preview from its description, as a person opens it, without the
    /// statistics a subscribed podcast's page shows; Back returns to the preview's episodes. The page's All podcasts action
    /// (whose button a preview's page hides) opens the statistics inside the preview, and the main screen stays where it was.
    @Test func informationOpensInsideThePreviewAndBackReturns() async throws {
        try await withLibrary { fixture in
            let controller = LibraryViewController(library: fixture.store, startupError: nil, downloads: nil, playback: nil,
                timeDisplayPreferences: nil, navigationPreferences: nil, speedPreferences: nil, mobileNetworkPreferences: nil, usage: nil)
            try await withViewTestWindow { host, _ in
                await mount(controller, in: host)
                let (card, child) = try await openPreview(fixture.preview.id, from: controller)
                let mainPath = "\(controller.path)"
                let description: UIButton = try #require(find("previewDescription", in: card.view))
                description.sendActions(for: .touchUpInside); child.view.layoutIfNeeded()
                try await wait("the information page") {
                    if case .feedInformation(fixture.preview.id)? = child.path.last { find("feedInformationScreen", in: card.view) as UIView? != nil } else { false }
                }
                let statistics: UIButton? = find("statisticsButton", in: card.view)
                #expect(statistics == nil || statistics?.isHidden == true, "a preview's page shows no statistics")
                #expect(find("subscribeFeed", in: card.view) as UIButton? != nil, "Subscribe stays on the page")
                let back: UIButton = try #require(find("toolbarBack", in: child.view))
                back.sendActions(for: .touchUpInside); child.view.layoutIfNeeded()
                try await wait("Back returns to the preview's episodes") {
                    if case .feed(fixture.preview.id)? = child.path.last { !child.displayedEpisodeIDs.isEmpty } else { false }
                }
                #expect(Set(child.displayedEpisodeIDs) == Set(fixture.preview.episodes.map(\.id)))
                #expect(controller.presentedViewController === card, "the preview stays open")
                child.push(.feedInformation(fixture.preview.id)); child.view.layoutIfNeeded()
                child.feedInformation?.onAction?(.allPodcasts); child.view.layoutIfNeeded()
                #expect({ if case .destination(.statistics)? = child.path.last { true } else { false } }())
                #expect("\(controller.path)" == mainPath, "the main screen stays where it was")
                await close(card)
            }
        }
    }

    /// With the owners the graph gives the main screen connected (downloads on a connected network, playback, the feed
    /// deletion queue, refresh, preference files and the library's own account policy), opening a preview, reloading it at
    /// three widths, resizing it and closing it subscribe, download, play, retire, refresh and record nothing: every table
    /// and file is unchanged, in a standalone and in a server library.
    @Test(arguments: [false, true])
    func connectedOwnersOpenReloadResizeAndCloseAPreviewWithoutWork(server: Bool) async throws {
        try await withLibrary(server: server) { fixture in
            let owners = try await connected(fixture, server: server)
            do {
                try await withViewTestWindow { host, _ in
                    await mount(owners.controller, in: host)
                    let before = try state(fixture), facts = try serverFacts(fixture)
                    let (card, child) = try await openPreview(fixture.preview.id, from: owners.controller)
                    for width in [402.0, 720, 320] {
                        card.view.frame.size.width = width; card.view.setNeedsLayout(); card.view.layoutIfNeeded()
                        await child.reloadLibrary()?.value
                        await owners.controller.reloadLibrary()?.value
                    }
                    await close(card)
                    await owners.controller.reloadLibrary()?.value
                    #expect(owners.transfer.requested.isEmpty, "nothing downloaded")
                    #expect(try await fixture.store.downloadJobs(activeOnly: false).isEmpty)
                    #expect(owners.engine.loaded.isEmpty && owners.playback.episode == nil, "nothing played")
                    #expect(owners.record.retiredPlayback.isEmpty && owners.record.retiredDownloads.isEmpty, "nothing retired")
                    #expect(owners.accepted().isEmpty, "a fresh preview asks for no refresh")
                    #expect(try await fixture.store.feed(id: fixture.preview.id)?.subscriptionState == .notSubscribed)
                    #expect(try serverFacts(fixture) == facts, "no fact recorded")
                    let after = try state(fixture)
                    for key in before.keys.sorted() where before[key] != after[key] { Issue.record("\(key) changed while the preview was open") }
                    #expect(Set(after.keys) == Set(before.keys), "no table or file added: \(Set(after.keys).symmetricDifference(before.keys))")
                    #expect(((try? FileManager.default.contentsOfDirectory(atPath: owners.media.path)) ?? []).isEmpty, "no media file")
                }
                await stop(owners)
            } catch { await stop(owners); throw error }
        }
    }

    /// What explicit actions record, wherever they are taken.
    struct ActionOutcome: Equatable {
        var queue: [Int64] = []
        var states: [Int64: String] = [:]
        var synchronization: [String] = []
        var effects: [String] = []
        var facts: [String] = []
    }
    private func outcome(_ fixture: Fixture, before: (sync: Int, effects: Int, facts: ServerFacts)) async throws -> ActionOutcome {
        var result = ActionOutcome()
        result.queue = try await fixture.store.queue().map(\.id)
        for episode in fixture.preview.episodes + fixture.subscribed.episodes {
            guard let stored = try await fixture.store.episode(id: episode.id) else { result.states[episode.id] = "gone"; continue }
            result.states[episode.id] = "\(stored.userState.playState) favorite \(stored.userState.isFavorite) position \(stored.userState.positionMilliseconds)"
        }
        result.synchronization = try await fixture.store.synchronizationQueue().dropFirst(before.sync).map { change in
            if case .episode(var action) = change.value { action.timestamp = nil; return "\(SynchronizationQueuedChange.Value.episode(action))" }
            return "\(change.value)"
        }
        result.effects = try await fixture.store.pendingEffects().dropFirst(before.effects).map(\.effect.kind.name)
        result.facts = try serverFacts(fixture).since(before.facts)
        return result
    }

    /// Add to queue, Favorite and Mark played taken in a preview have exactly the effects the same actions have when the
    /// main screen takes them: the queue, the episodes' states, what is sent to the synchronization account (standalone)
    /// and the facts recorded for the server (a server library: the first synced action registers the preview,
    /// PROTOCOL §15.2). Then Subscribe in the preview subscribes the podcast once.
    @Test(arguments: [false, true])
    func explicitActionsInAPreviewHaveTheMainScreensEffects(server: Bool) async throws {
        var outcomes: [Bool: ActionOutcome] = [:]
        for fromPreview in [false, true] {
            try await withLibrary(server: server) { fixture in
                if !server { try await fixture.store.selectSynchronizationAccount(UUID()) }
                let owners = try await connected(fixture, server: server)
                do {
                    try await withViewTestWindow { host, _ in
                        await mount(owners.controller, in: host)
                        let before = (sync: try await fixture.store.synchronizationQueue().count,
                                      effects: try await fixture.store.pendingEffects().count, facts: try serverFacts(fixture))
                        var opened: (FeedPreviewController, LibraryViewController)?
                        if fromPreview { opened = try await openPreview(fixture.preview.id, from: owners.controller) }
                        let screen = opened?.1 ?? owners.controller
                        let episodes = fixture.preview.episodes
                        await screen.performEpisodeListAction(.addQueue, ids: [episodes[0].id])?.value
                        await screen.performEpisodeListAction(.addFavorite, ids: [episodes[1].id])?.value
                        await screen.performEpisodeListAction(.markPlayed, ids: [episodes[2].id])?.value
                        let result = try await outcome(fixture, before: before)
                        outcomes[fromPreview] = result
                        #expect(result.states[episodes[1].id]?.hasSuffix("favorite true position 0") == true, "\(result.states)")
                        if server {
                            #expect(result.facts.first == "podcast.register_preview",
                                    "the first synced action registers the preview: \(result.facts)")
                        }
                        #expect(owners.transfer.requested.isEmpty && owners.engine.loaded.isEmpty, "nothing downloaded or played")
                        guard let card = opened?.0 else { return }
                        // Subscribe: once, and the podcast opens on the main screen.
                        let facts = try serverFacts(fixture), sync = try await fixture.store.synchronizationQueue().count
                        let subscribe: UIButton = try #require(find("subscribeFeed", in: card.view))
                        subscribe.sendActions(for: .touchUpInside); subscribe.sendActions(for: .touchUpInside)
                        try await wait("the preview closes") { owners.controller.presentedViewController == nil }
                        try await wait("the podcast opens") {
                            if case .feed(fixture.preview.id)? = owners.controller.path.last { true } else { false }
                        }
                        #expect(try await fixture.store.feed(id: fixture.preview.id)?.subscriptionState == .subscribed)
                        if server {
                            // One `podcast.subscribe` (PROTOCOL §15.2), and the episode marked played before is recorded for it.
                            let added = try serverFacts(fixture).since(facts)
                            #expect(added.filter { $0.hasSuffix("podcast.subscribe") }.count == 1, "one subscription is recorded: \(added)")
                            #expect(!added.contains { $0.hasSuffix("podcast.register_preview") }, "no second registration: \(added)")
                        } else {
                            // One subscription, and the episode marked played in the preview is sent as played
                            // (`DBWriter.setFeedState`'s subscription effects).
                            let added = try await fixture.store.synchronizationQueue().dropFirst(sync).map(\.value)
                            #expect(added.filter { if case .added = $0 { true } else { false } } == [.added(fixture.preview.source)],
                                    "one subscription is sent: \(added)")
                            let played = added.compactMap { if case .episode(let action) = $0 { action } else { nil } }
                            #expect(played.map(\.episode) == [fixture.preview.episodes[2].details.media?.url].compactMap { $0 }
                                    && played.allSatisfy { $0.action == .play }, "the played episode is sent as played: \(added)")
                        }
                        // The new subscription is refreshed once (the refresh owner records it and fetches nothing).
                        try await wait("the new subscription is refreshed") { !owners.accepted().isEmpty }
                        #expect(owners.accepted().map(\.feedID) == [Optional(fixture.preview.id)], "one refresh, of the new subscription")
                    }
                    await stop(owners)
                } catch { await stop(owners); throw error }
            }
        }
        #expect(outcomes[true] == outcomes[false], "preview \(String(describing: outcomes[true])) main \(String(describing: outcomes[false]))")
    }
}
