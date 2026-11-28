import UIKit
import NotTennaPodCore

/// What a library's screens are built from: the application graph's stores, coordinators and hooks for that library
/// (`AppDelegate.screenOwners`). The main screen of each window and a podcast preview over it take the same value, so a
/// preview's player, queue additions, settings and pages follow the person's settings exactly as the main screen's do.
/// A screen made without the application (view tests) gives what it uses; the rest stays absent.
@MainActor struct LibraryScreenOwners {
    var library: FeedLibraryStore?
    var downloads: DownloadCoordinator?
    var playback: PlaybackCoordinator?
    var timeDisplayPreferences: TimeDisplayPreferenceStore?
    var navigationPreferences: NavigationPreferenceStore?
    var speedPreferences: PlaybackSpeedPreferenceStore?
    var mobileNetworkPreferences: MobileNetworkPreferenceStore?
    var usage: StreamDownloadUsageStore?
    var feedDeletion: FeedDeletionCoordinator?
    var manualRefresh: ManualFeedRefreshCoordinator?
    var podcastSearch = PodcastSearchClient()
    var feedAuthentication: FeedAuthentication?
    var automaticDownloadPreferences: AutomaticDownloadPreferenceStore?
    var downloadPreferences: DownloadPreferenceStore?
    var inboxSwipePreferences: SwipePreferenceStore?
    var allEpisodesFilterPreferences: AllEpisodesFilterPreferenceStore?
    var proxyPreferences: ProxyPreferenceStore?
    var proxyTransport: any FeedHTTPTransport = URLSessionFeedTransport()
    var transcriptLoader: TranscriptLoader
    var chapterAccess: EpisodeChapterAccess?
    var intervalPreferences: PlaybackIntervalPreferenceStore?
    var sleepTimerPreferences: SleepTimerPreferenceStore?
    var shownotesScroll: ShownotesScrollStore?
    var shownotesNetwork: ShownotesNetworkPolicy = .unrestricted
    var playbackQueuePreferences: PlaybackQueuePreferenceStore?
    var playbackHardwarePreferences: PlaybackHardwarePreferenceStore?
    var queueInteractionPreferences: QueueInteractionPreferenceStore?
    var queueEffects: (@MainActor @Sendable () async throws -> Void)?
    var castRuntime: CastApplicationRuntime?
    var synchronizationAccounts: SynchronizationAccounts?
    var synchronization: SynchronizationCoordinator?
    var synchronizationDelivery: SynchronizationDelivery?
    var statisticsPreferences: StatisticsPreferenceStore?
    /// The library's account-level policies; the graph applies them to the library's queue placement
    /// (`AppDelegate.startLibraryGraph`), a screen only reads and changes them.
    var accountPolicy: AccountPolicy
    var refreshNetwork: @Sendable () async throws -> DownloadNetworkState = { try await DownloadNetworkMonitor.shared.observedState() }
    var serverAccounts: ServerAccounts?
    var automaticBackup: AutomaticDatabaseExportRuntime?
    var homePreferences: HomeSectionPreferenceStore?
    var discoveryPreferences: DiscoveryPreferenceStore?
    var subscriptionPreferences: SubscriptionDisplayPreferenceStore?
    var episodeListPreferences: EpisodeListPreferenceStore?
    var notificationPreferences: NotificationPreferenceStore?
    var settingsSearchHistory: SettingsSearchHistoryStore?
    var interfacePreferences: InterfacePreferenceStore?
    /// The application's database import, its outcome acknowledgement and its restart (Backup & restore).
    var importDatabase: (@MainActor (URL) async throws -> Void)?
    var importOutcomeShown: (() -> Void)?
    var restartApplication: (() -> Void)?
    /// Where manual exports record their attempts and the background grant they hold while they write; nil in screens
    /// made without the app (tests), which record nothing.
    var exportEnvironment: (journal: ExportAttemptJournal, grant: BackgroundWorkGrant)?

    /// The owners a screen made without the application gives, with the defaults it would otherwise read: a feed
    /// authentication and a transcript loader over the given library and transport, and the standalone account policy over
    /// the given preference files.
    init(library: FeedLibraryStore?, downloads: DownloadCoordinator?, playback: PlaybackCoordinator?,
         timeDisplayPreferences: TimeDisplayPreferenceStore?, navigationPreferences: NavigationPreferenceStore?,
         speedPreferences: PlaybackSpeedPreferenceStore?, mobileNetworkPreferences: MobileNetworkPreferenceStore?,
         usage: StreamDownloadUsageStore?, feedDeletion: FeedDeletionCoordinator? = nil,
         manualRefresh: ManualFeedRefreshCoordinator? = nil, podcastSearch: PodcastSearchClient = .init(),
         feedAuthentication: FeedAuthentication? = nil, automaticDownloadPreferences: AutomaticDownloadPreferenceStore? = nil,
         downloadPreferences: DownloadPreferenceStore? = nil, inboxSwipePreferences: SwipePreferenceStore? = nil,
         allEpisodesFilterPreferences: AllEpisodesFilterPreferenceStore? = nil, proxyPreferences: ProxyPreferenceStore? = nil,
         proxyTransport: (any FeedHTTPTransport)? = nil, transcriptLoader: TranscriptLoader? = nil,
         chapterAccess: EpisodeChapterAccess? = nil, intervalPreferences: PlaybackIntervalPreferenceStore? = nil,
         sleepTimerPreferences: SleepTimerPreferenceStore? = nil, shownotesScroll: ShownotesScrollStore? = nil,
         shownotesNetwork: ShownotesNetworkPolicy = .unrestricted, playbackQueuePreferences: PlaybackQueuePreferenceStore? = nil,
         playbackHardwarePreferences: PlaybackHardwarePreferenceStore? = nil,
         queueInteractionPreferences: QueueInteractionPreferenceStore? = nil,
         queueEffects: (@MainActor @Sendable () async throws -> Void)? = nil, castRuntime: CastApplicationRuntime? = nil,
         synchronizationAccounts: SynchronizationAccounts? = nil, synchronization: SynchronizationCoordinator? = nil,
         synchronizationDelivery: SynchronizationDelivery? = nil, statisticsPreferences: StatisticsPreferenceStore? = nil,
         accountPolicy: AccountPolicy? = nil,
         refreshNetwork: @escaping @Sendable () async throws -> DownloadNetworkState = { try await DownloadNetworkMonitor.shared.observedState() },
         serverAccounts: ServerAccounts? = (UIApplication.shared.delegate as? AppDelegate)?.serverAccounts) {
        self.library = library; self.downloads = downloads; self.playback = playback
        self.timeDisplayPreferences = timeDisplayPreferences; self.navigationPreferences = navigationPreferences
        self.speedPreferences = speedPreferences; self.mobileNetworkPreferences = mobileNetworkPreferences; self.usage = usage
        self.feedDeletion = feedDeletion; self.manualRefresh = manualRefresh; self.podcastSearch = podcastSearch
        self.feedAuthentication = feedAuthentication ?? library.map { FeedAuthentication(store: $0) }
        self.automaticDownloadPreferences = automaticDownloadPreferences; self.downloadPreferences = downloadPreferences
        self.inboxSwipePreferences = inboxSwipePreferences; self.allEpisodesFilterPreferences = allEpisodesFilterPreferences
        self.proxyPreferences = proxyPreferences
        let transport = proxyTransport ?? URLSessionFeedTransport()
        self.proxyTransport = transport
        self.transcriptLoader = transcriptLoader ?? TranscriptLoader(transport: transport,
            cache: URLCache(memoryCapacity: 8 * 1024 * 1024, diskCapacity: 0), userAgent: HTTPUserAgent.current, admission: .unrestricted)
        self.chapterAccess = chapterAccess; self.intervalPreferences = intervalPreferences
        self.sleepTimerPreferences = sleepTimerPreferences; self.shownotesScroll = shownotesScroll
        self.shownotesNetwork = shownotesNetwork; self.playbackQueuePreferences = playbackQueuePreferences
        self.playbackHardwarePreferences = playbackHardwarePreferences; self.queueInteractionPreferences = queueInteractionPreferences
        self.queueEffects = queueEffects; self.castRuntime = castRuntime
        self.synchronizationAccounts = synchronizationAccounts; self.synchronization = synchronization
        self.synchronizationDelivery = synchronizationDelivery; self.statisticsPreferences = statisticsPreferences
        self.accountPolicy = accountPolicy ?? .standalone(download: downloadPreferences, queue: queueInteractionPreferences)
        self.refreshNetwork = refreshNetwork; self.serverAccounts = serverAccounts
    }
}
