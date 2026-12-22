import UIKit
import Testing
@testable import NotTennaPod
@testable import NotTennaPodCore

private final class KeepSkippedEpisodesTestBundle {}

@MainActor @Suite(.serialized)
struct KeepSkippedEpisodesPreferenceViewTests {
    private func row(_ id: String, in view: UIView) throws -> UIControl {
        try #require(view.subviews.compactMap { $0 as? UIControl }.first { $0.accessibilityIdentifier == id })
    }
    private func settings(_ store: PlaybackQueuePreferenceStore, width: CGFloat = 402) -> NavigationSettingsView {
        NavigationSettingsView(navigation: nil, timeDisplay: nil, page: .playback,
            width: width, playbackQueue: store)
    }
    private func wait(_ condition: @MainActor () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while try await !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(try await condition())
    }

    @Test(arguments: [CGFloat(320), 402, 768])
    func settingPreservesSourceOrderWordingAndPersistsBothDirections(width: CGFloat) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("KeepSkippedView-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("queue.json")
        let store = try PlaybackQueuePreferenceStore(file: file)
        var initial = store.value; initial.followQueue = false; try store.update(initial)
        let view = settings(store, width: width)
        let keep = try row("prefSkipKeepsEpisode", in: view)
        let smart = try row("prefSmartMarkAsPlayedSecs", in: view)
        #expect(keep.accessibilityLabel == "Keep skipped episodes")
        #expect(keep.accessibilityHint == "Keep episodes when they are skipped")
        #expect(keep.accessibilityValue == "On" && keep.isEnabled)
        #expect(abs(keep.frame.minY - smart.frame.maxY) < 0.5, "Directly after Smart mark as played")
        let indicator = try #require(keep.subviews.compactMap { $0 as? PreferenceSwitchView }.first)
        let trailing = width - indicator.frame.maxX
        #expect(indicator.isOn && trailing > 0 && trailing <= 32, "Switch at the trailing edge")
        for label in keep.subviews.compactMap({ $0 as? UILabel }) {
            #expect(label.frame.minX > 0 && label.frame.minX <= 32 && label.frame.maxX <= indicator.frame.minX, "Text leads and never runs under the switch")
            #expect(label.frame.minY >= 0 && label.frame.maxY <= keep.bounds.height)
        }
        keep.sendActions(for: .touchUpInside)
        #expect(!store.value.skipKeepsEpisode && !store.value.followQueue)
        #expect(keep.accessibilityValue == "Off" && !indicator.isOn)
        let reopened = try PlaybackQueuePreferenceStore(file: file)
        let restoredView = settings(reopened, width: width)
        try withExtendedLifetime(restoredView) {
            let restored = try row("prefSkipKeepsEpisode", in: restoredView)
            #expect(restored.accessibilityValue == "Off")
            restored.sendActions(for: .touchUpInside)
            #expect(restored.accessibilityValue == "On")
            #expect(try PlaybackQueuePreferenceStore(file: file).value.skipKeepsEpisode)
            #expect(!reopened.value.followQueue)
        }
    }

    @Test func playbackRouteKeepsResizedContentScrollableAndSettingSaved() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("KeepSkippedScroll-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = try FeedLibraryStore(url: root.appendingPathComponent("library.sqlite"))
        let queue = try PlaybackQueuePreferenceStore(file: root.appendingPathComponent("queue.json"))
        let nav = try NavigationPreferenceStore(file: root.appendingPathComponent("navigation.json"))
        let controller = LibraryViewController(library: library, startupError: nil, downloads: nil, playback: nil,
            timeDisplayPreferences: nil, navigationPreferences: nav, speedPreferences: nil, mobileNetworkPreferences: nil,
            usage: nil, playbackQueuePreferences: queue)
        func descendants(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap(descendants) }
        do {
            try await withViewTestWindow { host, _ in
                host.addChild(controller); host.view.addSubview(controller.view); controller.didMove(toParent: host)
                controller.view.frame = host.view.bounds
                defer { controller.willMove(toParent: nil); controller.view.removeFromSuperview(); controller.removeFromParent() }
                await controller.reloadLibrary()?.value; controller.view.layoutIfNeeded()
                let more = try #require(descendants(controller.view).compactMap { $0 as? UIControl }.first { $0.accessibilityIdentifier == "navigationMore" })
                more.sendActions(for: .touchUpInside); controller.view.layoutIfNeeded()
                let settingsAction = try #require(descendants(controller.view).compactMap { $0 as? UIControl }.first { $0.accessibilityLabel == "Settings" })
                settingsAction.sendActions(for: .touchUpInside); controller.view.layoutIfNeeded()
                let playback = try #require(descendants(controller.view).compactMap { $0 as? UIControl }.first { $0.accessibilityIdentifier == "prefScreenPlayback" })
                playback.sendActions(for: .touchUpInside); controller.view.layoutIfNeeded()
                let firstView = try #require(descendants(controller.view).compactMap { $0 as? NavigationSettingsView }.first)
                try row("prefSkipKeepsEpisode", in: firstView).sendActions(for: .touchUpInside)
                for width in [CGFloat(320), host.view.bounds.width] {
                    controller.view.frame.size = CGSize(width: width, height: min(600, host.view.bounds.height))
                    controller.view.setNeedsLayout(); controller.view.layoutIfNeeded()
                    let view = try #require(descendants(controller.view).compactMap { $0 as? NavigationSettingsView }.first)
                    let scroll = try #require(view.superview as? UIScrollView)
                    let keep = try row("prefSkipKeepsEpisode", in: view)
                    #expect(keep.accessibilityValue == "Off" && !queue.value.skipKeepsEpisode)
                    #expect(scroll.contentSize == view.bounds.size)
                    #expect(scroll.contentSize.height > scroll.bounds.height)
                    let target = keep.convert(keep.bounds, to: scroll)
                    scroll.scrollRectToVisible(target, animated: false)
                    #expect(scroll.bounds.contains(target))
                    #expect(try PlaybackQueuePreferenceStore(file: root.appendingPathComponent("queue.json")).value.skipKeepsEpisode == false)
                }
            }
            try await library.close()
        } catch { try? await library.close(); throw error }
    }

    @Test func settingWriteFailureReportsErrorAndRetainsVisibleAndStoredState() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("KeepSkippedFailure-\(UUID())")
        let store = try PlaybackQueuePreferenceStore(file: file)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: file) }
        let view = settings(store)
        var failures = 0; view.onFailure = { _ in failures += 1 }
        let keep = try row("prefSkipKeepsEpisode", in: view)
        keep.sendActions(for: .touchUpInside)
        #expect(failures == 1 && store.value.skipKeepsEpisode)
        #expect(keep.accessibilityValue == "On")
        #expect(keep.subviews.compactMap { $0 as? PreferenceSwitchView }.first?.isOn == true)
    }

    /// Uses the application's actual coordinator and preference closure. The
    /// setting changes after media selection so a captured startup value fails.
    @Test(arguments: [true, false])
    func selectedApplicationReadsChangedKeepSettingAtSkipAndRetainsUnplayedPosition(keep: Bool) async throws {
        let arguments = ProcessInfo.processInfo.arguments
        let index = try #require(arguments.firstIndex(of: "-test-library-id"))
        try #require(index + 1 < arguments.count && UUID(uuidString: arguments[index + 1]) != nil)
        try #require(arguments.contains("-test-muted-playback"))
        let app = try #require(UIApplication.shared.delegate as? AppDelegate)
        try #require(app.libraryStartup.isStarted)
        let store = try #require(app.library), playback = try #require(app.playback)
        let queue = try #require(app.playbackQueuePreferences), downloads = try #require(app.downloadPreferences)
        let deletion = try #require(app.feedDeletion)
        try #require(playback.episode == nil, "Run in an isolated host with no selected media")
        let priorQueue = queue.value, priorDownloads = downloads.value
        defer { try? queue.update(priorQueue); try? downloads.update(priorDownloads) }
        var downloadValue = downloads.value
        downloadValue.smartMarkAsPlayedSeconds = 0; downloadValue.autoDelete = false
        try downloads.update(downloadValue)
        var queueValue = queue.value; queueValue.followQueue = true; queueValue.skipKeepsEpisode = !keep
        try queue.update(queueValue)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("KeepSkippedApp-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let audio = try #require(Bundle(for: KeepSkippedEpisodesTestBundle.self).url(forResource: "playback-30sec", withExtension: "mp3"))
        let source = URL(string: "https://example.invalid/keep-skipped/\(UUID())")!
        let feed = try await store.insert(.init(feed: .init(format: .rss, title: "Keep skipped test", episodes: (1...3).map {
            .init(identifier: "\($0)", title: "Skip item \($0)", media: .init(url: source.appendingPathComponent("\($0).mp3").absoluteString,
                size: 0, durationMilliseconds: 30_000))
        }), source: source.absoluteString, responseURL: source, validator: nil, permanentRedirectURL: nil))
        do {
            let ids = feed.episodes.map(\.id)
            for id in ids {
                let file = root.appendingPathComponent("\(id).mp3")
                try FileManager.default.copyItem(at: audio, to: file)
                try await store.updateEpisode(id: id) {
                    $0.userState.isDownloaded = true; $0.userState.localFileURL = file.path
                    $0.userState.downloadDate = Date()
                }
            }
            _ = try await store.enqueue(ids)
            try await playback.select(episodeID: ids[0], play: false)
            try await wait { playback.phase == .paused && app.playbackRoutes?.reading?.isPrepared == true }
            try await playback.seek(to: 4_000)
            try await wait { abs((app.playbackRoutes?.reading?.sample.positionMilliseconds ?? 0) - 4_000) < 100 }
            let view = settings(queue)
            let control = try row("prefSkipKeepsEpisode", in: view)
            control.sendActions(for: .touchUpInside)
            #expect(queue.value.skipKeepsEpisode == keep)
            try await playback.skip()
            try await wait { playback.episode?.id == ids[1] && playback.phase == .playing }
            try await playback.pause()
            let skipped = try #require(try await store.episode(id: ids[0]))
            #expect(skipped.userState.playState == .unplayed)
            #expect(abs(skipped.userState.positionMilliseconds - 4_000) < 100)
            #expect(skipped.userState.lastPlayedHistoryMilliseconds != nil)
            #expect(skipped.userState.isDownloaded)
            #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("\(ids[0]).mp3").path))
            #expect(try await store.queue().map(\.id) == (keep ? ids : Array(ids.dropFirst())))
            #expect(try await store.playbackSelectionEpisodeID() == ids[1])
            try await deletion.delete(feedID: feed.id).value
        } catch {
            try? await deletion.delete(feedID: feed.id).value
            throw error
        }
    }
}
