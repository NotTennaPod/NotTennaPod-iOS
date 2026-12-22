import Darwin
import UIKit
import AVFoundation
import Testing
@testable import NotTennaPod
@testable import NotTennaPodCore

/// A video engine that records seeks; it proves which interval a screen's skip asks for, not decoding.
@MainActor private final class PreviewWiringVideoEngine: PlaybackVideoPresenting {
    var reading: PlaybackEngineReading?
    var onEvent: (@MainActor (PlaybackEngineEvent) -> Void)?
    let videoDisplayLayer: AVSampleBufferDisplayLayer? = AVSampleBufferDisplayLayer()
    let videoPictureInPicture: PlaybackVideoPictureInPicture? = nil
    var seeks: [Int64] = []
    func load(episode: LibraryEpisode, generation: UUID, positionMilliseconds: Int64) {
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
        seeks.append(positionMilliseconds)
        change(commandID) { $0.sample.positionMilliseconds = Int32(clamping: positionMilliseconds) }
    }
    func setSpeed(_ speed: Float, commandID: UUID) throws { change(commandID) { $0.speed = speed } }
    func unload() { reading = nil }
}

/// A podcast opened as a preview (a search result, an added address) is a second screen built from the main
/// screen's owners. What a person set applies there too, and opening it changes nothing the main screen relies on.
@MainActor @Suite(.serialized)
struct PreviewWiringTests {
    private func find<T: UIView>(_ id: String, in view: UIView) -> T? {
        if view.accessibilityIdentifier == id, let value = view as? T { return value }
        return view.subviews.lazy.compactMap { find(id, in: $0) as T? }.first
    }
    private func wait(_ message: String, _ condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(condition(), "\(message)", sourceLocation: sourceLocation)
    }
    private func fetched(_ address: String, title: String, episodes: [ParsedEpisode]) -> FetchedFeed {
        let url = URL(string: address)!
        return FetchedFeed(feed: .init(format: .rss, title: title, episodes: episodes), source: url.absoluteString,
                           responseURL: url, validator: nil, permanentRedirectURL: nil)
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
        return (card, try #require(card.contentController as? LibraryViewController))
    }

    /// Queue → Sort → Keep sorted (Episode title A→Z): every addition is placed in that order (`DBWriter.applySortOrder`),
    /// also after the person has looked at a podcast they have not subscribed to.
    @Test func openingAPodcastPreviewKeepsTheQueueSorted() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("PreviewWiring-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try FeedLibraryStore(url: root.appendingPathComponent("library.sqlite"))
        do {
            let download = try DownloadPreferenceStore(file: root.appendingPathComponent("download-preferences.json"))
            let queue = try QueueInteractionPreferenceStore(file: root.appendingPathComponent("queue-interaction.json"))
            try queue.setKeepSorted(true, order: .episodeTitleAZ)
            let media = { (name: String) in ParsedMedia(url: "https://example.invalid/\(name).mp3", size: 100, durationMilliseconds: 60_000) }
            let subscribed = try await store.insert(fetched("https://example.invalid/sorted", title: "Sorted", episodes: [
                .init(identifier: "c", title: "C episode", media: media("c")),
                .init(identifier: "b", title: "B episode", media: media("b")),
                .init(identifier: "a", title: "A episode", media: media("a"))
            ]))
            let a = try #require(subscribed.episodes.first { $0.details.title == "A episode" })
            let b = try #require(subscribed.episodes.first { $0.details.title == "B episode" })
            let c = try #require(subscribed.episodes.first { $0.details.title == "C episode" })
            let found = try await store.preparePreview(fetched("https://example.invalid/found", title: "Found by search", episodes: [
                .init(identifier: "p", title: "Preview episode", media: media("p"))
            ]))
            // The library's account policy over the saved settings, applied to every addition from the library's start
            // (`AppDelegate.startLibraryGraph`), and the main screen as the scene builds it with that policy.
            let policy = AccountPolicy.standalone(download: download, queue: queue)
            store.setQueueInsertionSettings(policy.queueInsertionSettings())
            let controller = LibraryViewController(library: store, startupError: nil, downloads: nil, playback: nil,
                timeDisplayPreferences: nil, navigationPreferences: nil, speedPreferences: nil,
                mobileNetworkPreferences: nil, usage: nil, downloadPreferences: download, queueInteractionPreferences: queue,
                accountPolicy: policy)
            try await withViewTestWindow { host, _ in
                await mount(controller, in: host)
                // Add to queue on an episode, as the episode menu does: kept in title order.
                _ = try await store.enqueueUsingSettings([c.id])
                _ = try await store.enqueueUsingSettings([b.id])
                let before = try await store.queue().map(\.details.title)
                #expect(before == ["B episode", "C episode"], "before the preview")
                let (card, _) = try await openPreview(found.id, from: controller)
                _ = try await store.enqueueUsingSettings([a.id])
                let after = try await store.queue().map(\.details.title)
                #expect(after == ["A episode", "B episode", "C episode"],
                        "after the preview, Keep sorted still places the addition in title order")
                await withCheckedContinuation { done in card.dismiss(animated: false) { done.resume() } }
            }
            await store.closeReaders(); try await store.close()
        } catch { await store.closeReaders(); try? await store.close(); throw error }
    }

    /// Settings → Playback → Fast forward (45 s): the video player skips by it wherever it was opened, as Android's one
    /// video player does; a video episode of a podcast being previewed is no exception.
    @Test func aPreviewsVideoPlayerSkipsByTheChosenInterval() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("PreviewWiring-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try FeedLibraryStore(url: root.appendingPathComponent("library.sqlite"))
        do {
            let found = try await store.preparePreview(fetched("https://example.invalid/video", title: "Video podcast", episodes: [
                .init(identifier: "v", title: "Video episode",
                      media: .init(url: "https://example.invalid/video.mp4", size: 0, mimeType: "video/mp4", durationMilliseconds: 600_000))
            ]))
            let episode = try #require(found.episodes.first)
            let time = try TimeDisplayPreferenceStore(file: root.appendingPathComponent("time.json"))
            let intervals = try PlaybackIntervalPreferenceStore(file: root.appendingPathComponent("intervals.json"))
            var chosen = intervals.value; chosen.forwardSeconds = 45; try intervals.update(chosen)
            let engine = PreviewWiringVideoEngine()
            let playback = PlaybackCoordinator(store: store, engine: engine)
            let controller = LibraryViewController(library: store, startupError: nil, downloads: nil, playback: playback,
                timeDisplayPreferences: time, navigationPreferences: nil, speedPreferences: nil,
                mobileNetworkPreferences: nil, usage: nil, intervalPreferences: intervals)
            do {
                try await withViewTestWindow { host, _ in
                    await mount(controller, in: host)
                    try await playback.select(episodeID: episode.id, play: false)
                    try await wait("the episode is prepared") { playback.phase == .paused }
                    /// Opens the video player from `screen`, skips forward once and closes it.
                    @MainActor func skipForward(from screen: LibraryViewController) async throws {
                        let before = engine.seeks.count
                        screen.requestVideo()
                        try await wait("the video player is shown") {
                            (screen.presentedViewController as? PlaybackVideoViewController)?.isBeingPresented == false
                        }
                        let video = try #require(screen.presentedViewController as? PlaybackVideoViewController)
                        video.videoView.setControlsVisible(true)
                        let forward: UIButton = try #require(find("videoForward", in: video.view))
                        forward.sendActions(for: .touchUpInside)
                        try await wait("the skip reaches the player") { engine.seeks.count > before }
                        video.close()
                        try await wait("the video player closes") { screen.presentedViewController == nil }
                    }
                    // From the main screen: 45 s.
                    try await skipForward(from: controller)
                    #expect(engine.seeks.last == 45_000, "the main screen's video player skips the chosen 45 s")
                    // From the preview of the podcast: 45 s again.
                    let (card, child) = try await openPreview(found.id, from: controller)
                    try await skipForward(from: child)
                    #expect(engine.seeks.last == 90_000, "the preview's video player skips the chosen 45 s too")
                    await withCheckedContinuation { done in card.dismiss(animated: false) { done.resume() } }
                }
                try await playback.stop()
            } catch { try? await playback.stop(); throw error }
            await store.closeReaders(); try await store.close()
        } catch { await store.closeReaders(); try? await store.close(); throw error }
    }

    /// Settings → Playback's sleep timer and the skip intervals are reached from the video player wherever it was opened:
    /// its sleep timer button opens the sleep timer and VoiceOver's "Fast forward" action (as a long press) opens the
    /// interval dialog, from the main screen and from a preview alike; its controls lie inside it and apart, mirrored
    /// right to left.
    @Test func aPreviewsVideoPlayerOpensTheSleepTimerAndTheIntervalDialog() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("PreviewWiring-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try FeedLibraryStore(url: root.appendingPathComponent("library.sqlite"))
        do {
            let found = try await store.preparePreview(fetched("https://example.invalid/video", title: "Video podcast", episodes: [
                .init(identifier: "v", title: "Video episode",
                      media: .init(url: "https://example.invalid/video.mp4", size: 0, mimeType: "video/mp4", durationMilliseconds: 600_000))
            ]))
            let episode = try #require(found.episodes.first)
            let file = { (name: String) in root.appendingPathComponent(name) }
            let engine = PreviewWiringVideoEngine()
            let playback = PlaybackCoordinator(store: store, engine: engine)
            let controller = LibraryViewController(library: store, startupError: nil, downloads: nil, playback: playback,
                timeDisplayPreferences: try TimeDisplayPreferenceStore(file: file("time.json")), navigationPreferences: nil,
                speedPreferences: nil, mobileNetworkPreferences: nil, usage: nil,
                intervalPreferences: try PlaybackIntervalPreferenceStore(file: file("intervals.json")),
                sleepTimerPreferences: try SleepTimerPreferenceStore(file: file("sleep-timer.json")),
                playbackQueuePreferences: try PlaybackQueuePreferenceStore(file: file("playback-queue.json")))
            do {
                try await withViewTestWindow { host, _ in
                    await mount(controller, in: host)
                    try await playback.select(episodeID: episode.id, play: false)
                    try await wait("the episode is prepared") { playback.phase == .paused }
                    /// Opens the video player from `screen`, then its sleep timer and its interval dialog, and closes them.
                    @MainActor func dialogs(from screen: LibraryViewController, _ label: String) async throws {
                        screen.requestVideo()
                        try await wait("\(label): the video player is shown") {
                            (screen.presentedViewController as? PlaybackVideoViewController)?.isBeingPresented == false
                        }
                        let video = try #require(screen.presentedViewController as? PlaybackVideoViewController)
                        video.videoView.setControlsVisible(true)
                        // Its controls lie inside the player and apart, left to right and right to left.
                        let view = video.videoView
                        for direction in [UISemanticContentAttribute.forceRightToLeft, .forceLeftToRight] {
                            video.view.semanticContentAttribute = direction; view.semanticContentAttribute = direction
                            view.setNeedsLayout(); video.view.layoutIfNeeded()
                            let name = direction == .forceRightToLeft ? "RTL" : "LTR"
                            let controls = [view.backButton, view.favoriteButton, view.timerButton, view.shareButton, view.moreButton,
                                            view.rewindButton, view.playButton, view.forwardButton].filter { !$0.isHidden }
                            let frames = controls.map { $0.convert($0.bounds, to: video.view) }
                            for (control, frame) in zip(controls, frames) {
                                #expect(video.view.bounds.insetBy(dx: -0.5, dy: -0.5).contains(frame) && frame.width > 0,
                                        "\(label) \(name): \(control.accessibilityIdentifier ?? "?") inside the player")
                            }
                            let back = view.backButton.convert(view.backButton.bounds, to: video.view).midX
                            #expect((back > video.view.bounds.midX) == (direction == .forceRightToLeft),
                                    "\(label) \(name): Back at the leading edge")
                            for i in frames.indices { for j in frames.indices where j > i {
                                #expect(frames[i].insetBy(dx: 0.5, dy: 0.5).intersects(frames[j].insetBy(dx: 0.5, dy: 0.5)) == false,
                                        "\(label) \(name): \(controls[i].accessibilityIdentifier ?? "?") overlaps \(controls[j].accessibilityIdentifier ?? "?")")
                            } }
                        }
                        video.videoView.timerButton.sendActions(for: .touchUpInside)
                        try await wait("\(label): the sleep timer opens") { video.presentedViewController is SleepTimerController }
                        await withCheckedContinuation { done in video.presentedViewController?.dismiss(animated: false) { done.resume() } }
                        let action = try #require(video.videoView.forwardButton.accessibilityCustomActions?.first)
                        _ = action.actionHandler?(action)
                        try await wait("\(label): the interval dialog opens") { video.presentedViewController is PlaybackIntervalController }
                        await withCheckedContinuation { done in video.presentedViewController?.dismiss(animated: false) { done.resume() } }
                        video.close()
                        try await wait("\(label): the video player closes") { screen.presentedViewController == nil }
                    }
                    try await dialogs(from: controller, "main screen")
                    let (card, child) = try await openPreview(found.id, from: controller)
                    try await dialogs(from: child, "preview")
                    await withCheckedContinuation { done in card.dismiss(animated: false) { done.resume() } }
                }
                try await playback.stop()
            } catch { try? await playback.stop(); throw error }
            await store.closeReaders(); try await store.close()
        } catch { await store.closeReaders(); try? await store.close(); throw error }
    }

    /// Settings → Playback is reached from the video player of a preview's episode (its sleep timer's Settings, as Android's
    /// dialog offers it) inside the preview: the player closes, the page opens over the preview's episodes while the main
    /// screen stays where it was, and Back returns to the preview's episodes.
    @Test func aPreviewsVideoPlayerReachesPlaybackSettingsAndBackReturns() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("PreviewWiring-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try FeedLibraryStore(url: root.appendingPathComponent("library.sqlite"))
        do {
            let found = try await store.preparePreview(fetched("https://example.invalid/video", title: "Video podcast", episodes: [
                .init(identifier: "v", title: "Video episode",
                      media: .init(url: "https://example.invalid/video.mp4", size: 0, mimeType: "video/mp4", durationMilliseconds: 600_000))
            ]))
            let episode = try #require(found.episodes.first)
            let file = { (name: String) in root.appendingPathComponent(name) }
            let engine = PreviewWiringVideoEngine()
            let playback = PlaybackCoordinator(store: store, engine: engine)
            let controller = LibraryViewController(library: store, startupError: nil, downloads: nil, playback: playback,
                timeDisplayPreferences: try TimeDisplayPreferenceStore(file: file("time.json")), navigationPreferences: nil,
                speedPreferences: nil, mobileNetworkPreferences: nil, usage: nil,
                intervalPreferences: try PlaybackIntervalPreferenceStore(file: file("intervals.json")),
                sleepTimerPreferences: try SleepTimerPreferenceStore(file: file("sleep-timer.json")),
                playbackQueuePreferences: try PlaybackQueuePreferenceStore(file: file("playback-queue.json")))
            do {
                try await withViewTestWindow { host, _ in
                    await mount(controller, in: host)
                    try await playback.select(episodeID: episode.id, play: false)
                    try await wait("the episode is prepared") { playback.phase == .paused }
                    let mainPath = "\(controller.path)"
                    let (card, child) = try await openPreview(found.id, from: controller)
                    child.requestVideo()
                    try await wait("the video player is shown in the preview") {
                        (child.presentedViewController as? PlaybackVideoViewController)?.isBeingPresented == false
                    }
                    let video = try #require(child.presentedViewController as? PlaybackVideoViewController)
                    video.videoView.setControlsVisible(true)
                    video.videoView.timerButton.sendActions(for: .touchUpInside)
                    try await wait("the sleep timer opens") {
                        video.presentedViewController is SleepTimerController && video.presentedViewController?.isBeingPresented == false
                    }
                    let sleep = try #require(video.presentedViewController)
                    let settings: UIButton = try #require(find("sleepTimerPlaybackSettings", in: sleep.view))
                    settings.sendActions(for: .touchUpInside)
                    try await wait("Settings → Playback inside the preview, the player closed") {
                        if case .settings(.playback)? = child.path.last { child.presentedViewController == nil } else { false }
                    }
                    #expect(controller.presentedViewController === card, "the preview stays open")
                    #expect("\(controller.path)" == mainPath, "the main screen stays where it was")
                    let back: UIButton = try #require(find("toolbarBack", in: child.view))
                    back.sendActions(for: .touchUpInside); child.view.layoutIfNeeded()
                    try await wait("Back returns to the preview's episodes") {
                        if case .feed(found.id)? = child.path.last { !child.displayedEpisodeIDs.isEmpty } else { false }
                    }
                    #expect(child.displayedEpisodeIDs == [episode.id])
                    await withCheckedContinuation { done in card.dismiss(animated: false) { done.resume() } }
                }
                try await playback.stop()
            } catch { try? await playback.stop(); throw error }
            await store.closeReaders(); try await store.close()
        } catch { await store.closeReaders(); try? await store.close(); throw error }
    }

    /// The process's physical footprint in bytes (what iOS counts against the app), for the printed measurement.
    private static func footprint() -> Int64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return result == KERN_SUCCESS ? Int64(info.phys_footprint) : -1
    }

    /// Live heap bytes (the allocator's in-use total): what a screen keeps allocated, without a read's transient high water.
    private static func liveHeap() -> Int64 {
        var statistics = malloc_statistics_t()
        malloc_zone_statistics(nil, &statistics)
        return Int64(statistics.size_in_use)
    }

    /// Opens a preview of a one-episode podcast over the main screen of `store` and returns what it read and kept: the
    /// podcasts and episodes of its screen, the live heap it added while open (after its first read), and the heap left
    /// once it closed. Raw times and footprints are printed for the report.
    private func measurePreview(_ store: FeedLibraryStore, root: URL, label: String) async throws
        -> (feeds: Int, episodes: Int, keptWhileOpen: Int64, keptAfterClosing: Int64, closedReleased: Bool) {
        let found = try await store.preparePreview(fetched("https://example.invalid/found-\(label)", title: "Found by search", episodes: [
            .init(identifier: "p", title: "Preview episode",
                  media: .init(url: "https://example.invalid/p.mp3", size: 100, durationMilliseconds: 60_000))
        ]))
        let episode = try #require(found.episodes.first)
        let navigation = try NavigationPreferenceStore(file: root.appendingPathComponent("navigation-\(label).json"))
        var value = navigation.value; value.defaultPage = NavigationDestination.queue.rawValue; try navigation.update(value)
        let controller = LibraryViewController(library: store, startupError: nil, downloads: nil, playback: nil,
            timeDisplayPreferences: nil, navigationPreferences: navigation, speedPreferences: nil,
            mobileNetworkPreferences: nil, usage: nil)
        var result = (feeds: 0, episodes: 0, keptWhileOpen: Int64(0), keptAfterClosing: Int64(0), closedReleased: false)
        weak var closed: LibraryViewController?
        try await withViewTestWindow { host, _ in
            let launch = ContinuousClock.now
            await mount(controller, in: host)
            print("PREVIEW_WIRING \(label): main screen open \(ContinuousClock.now - launch) footprint \(Self.footprint())")
            let before = Self.liveHeap()
            let start = ContinuousClock.now
            do {
                let (card, child) = try await openPreview(found.id, from: controller)
                let deadline = ContinuousClock.now + .seconds(60)
                while !child.displayedEpisodeIDs.contains(episode.id), ContinuousClock.now < deadline {
                    child.view.layoutIfNeeded(); try await Task.sleep(for: .milliseconds(10))
                }
                try #require(child.displayedEpisodeIDs.contains(episode.id), "the preview lists its episode")
                let opened = ContinuousClock.now - start
                result.keptWhileOpen = Self.liveHeap() - before
                result.feeds = child.feeds.count; result.episodes = child.mirror.episodeCount
                print("PREVIEW_WIRING \(label): preview open \(opened) footprint \(Self.footprint()) heap +\(result.keptWhileOpen)")
                closed = child
                await withCheckedContinuation { done in card.dismiss(animated: false) { done.resume() } }
            }
            let deadline = ContinuousClock.now + .seconds(30)
            while closed != nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            result.closedReleased = closed == nil
            result.keptAfterClosing = Self.liveHeap() - before
            print("PREVIEW_WIRING \(label): closed heap +\(result.keptAfterClosing)")
        }
        return result
    }

    /// In a power user's library (50,000 episodes, `LargeAndroidLibrary`), a podcast found by search reads and keeps only
    /// that podcast, as Android's preview does: the same as the same preview opened over a library of one podcast (the
    /// matched control), and nothing once it is closed.
    @Test func aPreviewReadsAndKeepsOnlyItsPodcastInALargeLibrary() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("PreviewWiring-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        // The control: a library with one other podcast.
        let small = try FeedLibraryStore(url: root.appendingPathComponent("small.sqlite"))
        let control: (feeds: Int, episodes: Int, keptWhileOpen: Int64, keptAfterClosing: Int64, closedReleased: Bool)
        do {
            _ = try await small.insert(fetched("https://example.invalid/other", title: "Other", episodes: [
                .init(identifier: "o", title: "Other episode", media: .init(url: "https://example.invalid/o.mp3", size: 100, durationMilliseconds: 60_000))
            ]))
            control = try await measurePreview(small, root: root, label: "small library")
            await small.closeReaders(); try await small.close()
        } catch { await small.closeReaders(); try? await small.close(); throw error }
        let (store, _) = try await LargeLibrarySeed.open(in: root)
        do {
            let large = try await measurePreview(store, root: root, label: "large library")
            // Read scope: its podcast and that podcast's one episode, as in the control.
            #expect(control.feeds == 1 && control.episodes == 1, "control: \(control)")
            #expect(large.feeds == 1 && large.episodes == 1, "the preview read \(large.feeds) podcasts and \(large.episodes) episodes")
            // Retained memory: within 16 MB of the control's while open, and released once it closed.
            #expect(large.keptWhileOpen < control.keptWhileOpen + 16_000_000,
                    "the preview kept \(large.keptWhileOpen) bytes open, the control \(control.keptWhileOpen)")
            #expect(control.closedReleased && large.closedReleased, "a closed preview is released")
            #expect(large.keptAfterClosing < control.keptAfterClosing + 16_000_000,
                    "after closing \(large.keptAfterClosing) bytes stayed, the control \(control.keptAfterClosing)")
            await store.closeReaders(); try await store.close()
        } catch { await store.closeReaders(); try? await store.close(); throw error }
    }

}
