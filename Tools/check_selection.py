"""Selection shared by the change and release checks. Paths are relative to the repository root."""
from __future__ import annotations

from collections import defaultdict
from fnmatch import fnmatchcase
from functools import lru_cache
from pathlib import Path
import re
import shlex
import subprocess
import sys

# Each suite runs in its own process after the worker pool has drained. The acceptance
# rows use these same selections to reserve a quiet machine.
QUIET_ROWS = {
    "playback": ("HeardPlaybackRateTests", "NativePresentationLoadingTests", "PCMPresentationLoadingTests",
                 "AVPlayerPlaybackEngineTests", "NativeStreamingRelayTests", "AuthenticatedPlaybackTests",
                 "NativeSampleBufferTransportTests", "PlaybackVideoPresentationTests"),
    "corpus": ("HostileFeedCorpusTests",),
    "audio": ("PCMRealTimeStarvationTests",),
    "parser": ("ParityLatencyTests",),
    "starvation": ("SyncLoadStarvationTests",),
}

# A path can have several consumers. Names are the filters in TESTING, the edges
# in its cross-repository table, or the additional checks below. E8 has no iOS input.
RULES = {
    r"^docs/|^(README|AGENTS|NOTICE)\.md$|^Licenses/|^LICENSE$": "docs",
    r"^Tools/|^TestSupport/Servers/|^UITestFixtures/": "test_infra",
    r"^TestSupport/Server/.*\.txt$|^Tools/(ntp-server|acceptance)\.sh$|^TestSupport/Servers/hub/": "E7 test_infra hub",
    r"^TestSupport/Contract/|^Tools/sync-contract-vectors\.sh$": "E2",
    r"/(CanonicalQueueSort|QueueKey|Contract\w*|CausalOrder|FetchEpisodeIdentity|ServerEpisodeIdentity)\.swift": "E3",
    r"/Sync/Parity/|^Tools/parity-tables\.sh|/Fixtures/Parity": "E4 feed_parser corpus parser",
    r"^TestSupport/Data/(database-restore/|add-podcast-discovery/pages/)|/Fixtures/(OPMLFixtures|Feeds|HostileFeeds)/": "E5 corpus",
    r"/(AndroidDatabaseRestore|AndroidDatabaseUpgrader|OPMLReader|AndroidMIMEMap)\.swift": "E6 interchange",
    r"^App/Resources/en\.lproj/Localizable\.strings": "E9 extensions",
    r"^App/Resources/": "app_ui layout all_views",
    # A screen can change a journey without changing the engine or its timing.
    r"^App/(Player(?!Widget)|Playback|Chapters|SleepTimer|Transcript|LibraryViewController\+Player)": "views:playback",
    r"^App/(Server(Authentication|Synchronization)|LibraryViewController\+ServerSynchronization)": "views:sync_server",
    r"^App/(EpisodeDownload|LibraryViewController\+(Downloads|Notifications))": "views:downloads_refresh",
    r"^App/LibraryViewController\+(Queue|Episode|Home|Subscriptions|Search|ScreenPatch)": "views:library",
    r"^App/(FeedPreview|LibraryViewController\+AddPodcast)": "views:discovery_search",
    r"^App/LibraryViewController\+LibraryExport": "views:interchange",
    r"^App/LibraryViewController\+ExternalEntry": "views:extensions",
    r"^Sources/.*/(Sync/(?!Parity/|Discovery/ServerDiscoveryRecording)|Accounts/)|^Sources/SQLiteBudget/": "sync_server",
    r"/(Sync/Client/|ServerWire|ServerExchangeTransport|ServerSyncEngine|Accounts/)|^App/AppDelegate\+ServerAccounts": "E1 sync_server",
    r"/Sync/Discovery/ServerDiscoveryRecording\.swift": "recording views:sync_server",
    r"/ExactText\.swift": "library sync_server downloads_refresh interchange",
    r"/(LibraryChange(Capture|Set)|SQLWorkMeter|SQLiteWriteBudget)": "library sync_server",
    r"/(LibrarySQLite|EpisodeListKeys|ServerLibrarySchema|LibrarySchema|DatabaseMaintenance)": "schema library sync_server libraries interchange",
    r"/(LibraryScreen|HomeScreenModel|LibrarySearch|EpisodeList|ChunkedOrderedList|LibraryChange|LibrarySQLite|LibraryReader|FeedLatestDates|SubscriptionListQueries|FeedLibraryStore\+Derived)": "screens scale-screens",
    r"/(LibrarySQLite|LibrarySchema|EpisodeListKeys|Derived|FeedLibraryStore\+Derived|ServerLibrarySchema)": "derived",
    r"/(LibrarySQLite|LibraryScreenMirror|LibraryMemoryBudget|LibraryReader|LibraryFeed|EpisodeListKeys)": "memory",
    r"/(LibrarySQLite|FeedRefresh|FeedLibraryStore\+(Refresh|Reconciliation)|RefreshWorkerCold)": "refresh",
    r"/(LibrarySQLite|LibraryChange|ServerChangeSet|ServerLibrarySchema|Sync/(Apply/|Archive/|Exchange/|Server(Recording|FactRecorder|Queue|Playback|Outbox)))": "capture",
    r"/(ServerSyncEngine|ServerProject|ServerStaging|ServerApplyUnit|ServerAttachApplier|LibrarySQLite|SyncLoadStarvation)": "starvation",
    r"/(ServerKeychain|FeedAuthentication|KeychainSynchronizationCredentials|ProxyPreferenceStore|NextcloudAuthenticationRestoration)": "keychain playback-clock",
    r"/(Synchronization|Gpodder|Nextcloud|EpisodeStateSyncAction|KeychainSynchronization|NativeSynchronization)": "sync_other",
    r"/(Libraries/|Library(Gate|Graph|Identity|Keep|Location|Registry|Startup|Switch|Transfer|DownloadReuse|ExportSource)|AccountPolicy|PlaybackLibraryFile|SavedState|JSONPreferenceStore|AppDelegate\+(Keep|Startup))": "libraries",
    r"/(FeedLibraryStore|Library(Reader|Visibility|Feed|Snapshot|Queue|Playback|Screen|Search)|Home(ScreenModel|Sections)|Episode(List|History|MediaDeletion)|ChunkedOrderedList|Feed(Episode|Deletion|Statistics|Latest|Tags|TagOrder|Bulk)|DownloadsList|Queue|Statistics|YearsStatistics|Subscription|AllEpisodesFilter|RemovedEpisodeEffects)": "library",
    r"/(Download(?!sList)|MediaDownload|LibraryDownload|AutomaticDownload|Background|Mobile|Periodic|Feed(AutoDelete|Refresh|Fetcher|HTTP|Auth|Credentials|PullRefresh)|Local(Feed|Folder)|ManualFeedRefresh|.*Notification|EpisodeDuplicate|Auxiliary|HTTP(FollowUp|Origin|UserAgent)|FeedLibraryStore\+(Downloads|AutomaticDownload|Refresh|LocalFolders))": "downloads_refresh",
    r"/(MediaDownload|Download(Coordinator|Network)|BackgroundMedia|Feed(HTTP|Fetcher|Auth)|AuxiliaryNetwork|HTTP|Proxy|PodcastProxy|RedirectingProxy|OPMLReader|SynchronizationHTTP|ServerExchangeTransport|ServerClient)": "iphone-host",
    r"/(HTTPFollowUp|HTTPOrigin|HTTPUserAgent|PodcastProxy|Proxy|RedirectingProxy|AuxiliaryNetworkAdmission)": "downloads_refresh playback discovery_search sync_other transport",
    r"/(ParsedFeed|ParityLimits|FeedFetcher|FeedValueParsing|HTMLHead|HTMLNesting|AndroidMIMEMap|GenerativeCoverPattern|FeedRefreshMerger|FeedLibraryStore\+Reconciliation)": "feed_parser corpus parser",
    r"/(FeedDiscovery|Podcast(Discovery|Search|IndexApplication)|Online|AddPodcast|ExternalEntry|Feed(Address|Information)|ReleaseSchedule)": "discovery_search",
    r"/(CodecLocal|Local(Media|Metadata|Pending|EpisodeArtwork)|ID3Comment|VorbisDescription|EpisodeArtwork)": "local_metadata iphone-host",
    r"/(AndroidDatabase|DatabaseImport|LibraryReplacement|FeedLibraryStore\+Restore|ServerLibraryExport|LibraryExportSource|OPML|HTMLExport|AutomaticDatabase|Export|JavaCompatibility|PendingNotices|BackupRestore|DocumentExport)|^TestSupport/BackupChecker/": "interchange",
    r"^(Widget|WidgetShared|ShareExtension)/|/(PlayerWidget|ShareHandoff|EntryIntents)": "extensions layout",
    r"^Sources/[^/]+/(AAC|ADTS|AVPlayer|ApplicationPlayback|Audio|Elementary|Encoded|EmbeddedChapter|Episode(Chapter|Transcript)|FFmpeg|FeedVolume|HLS|HTTP(Codec|Media)|ID3Frame|Local(Audio|PCM|Playback)|MP[34]|Matroska|Media(Byte|Timestamp)|Native(?!Episode|Notification|Synchronization)|Ogg|PCM|Playback(?!SpeedDialog)|Podcast(IndexChapter|Loudness)|Progressive|Receiver|RemoteChapter|Routed|SampleBuffer|Shared|Silence|Sleep|Stream|Transcript|Volume)|^App/(Cast|GoogleCast|PlaybackSystem|SleepTimerFeedback)|/FeedLibraryStore\+Playback|^Tools/(build-codec|package-codecs|playback-codec-profile)|^Vendor/": "playback iphone-host playback-clock audio",
    r"^Sources/[^/]+/(Proxy|PodcastProxy|RedirectingProxy)": "playback-clock",
    r"/(PCM(Playback|Buffer|Sample|Speed)|SampleBuffer|NativeSampleBuffer|VolumeControlledPCM)": "starvation",
    r"^App/.*\.swift$|^Sources/[^/]+/(.*Layout|Episode(Action|Detail|Mark|Menu|Pager|Queue|Row|Share|Swipe|Website)|Feed(Artwork|Filter|Log|PlaybackSpeed|Share|Skip|Sort|URL)|Interface|Navigation|Paced|PlaybackSpeedDialog|Player(?!Widget)|Scene|Search|Settings|Shownotes|Source|Swipe|TimeDisplay|Usage)": "app_ui layout",
    r"^App/(Info\.plist|.*\.entitlements)": "libraries extensions app_ui",
}

# Run only the methods which add a different experiment at scale. CPU and live
# heap limits depend on optimization. The counter tests measure growth. Debug
# checks installed SQLite triggers once per write at the same cost at every size.
SCALE = {
    "screens": r"\.(LibraryScreenBudgetTests/routineChangesAreFlatAtPowerUserScale|LibraryScreenOtherScreensTests/otherScreensAreFlatAtPowerUserScale|ProjectedTextChangeTests/aCancelledQueryInterruptsItsScan)",
    "derived": r"\.(DerivedSequenceTests/aSeededSequenceAtPowerUserScale|KeyedReadsTests/ledgerReadsAreFlatInSettledReleases)",
    "refresh": r"\.RefreshWorkerColdTests/aRefreshDecodesOnlyTheChangedFeedsSameOpenAndCold",
    "capture": r"\.(ServerChangeSetBudgetTests/routine(Units|LocalWrites)AreFlatInTheLibrarySize|ServerChangeSetScaleTests/)",
}
OPTIMIZED = {"derived": r"\.DerivedScaleTests/", "memory": r"\.LibraryMemoryBudgetTests/residentMemoryAtPowerUserScale"}
SCREEN_FILTERS = {
    "scale-screens": r"\.LibraryScreenOtherScreensTests/boundedPowerUserScreensStayEqualToAFreshRead",
    "scale-long": r"\.LibraryScreen(ModelEquivalence|OtherScreens)Tests/powerUser",
}
EXTRA = {
    "recording": r"\.(ServerDiscoveryTests/|ServerRecording|ServerPlaybackScenarioTests/aRefusedDraftChainEndsWithLocalRemoval)",
    "E1": r"\.HubProxySmokeTests/",
    "E2": r"\.(ContractVector|Protocol2Vector|Protocol2Client|ContractVectorScript|ContractProperty|ServerRuleVectorProjection|ServerExportVector|CanonicalBytes|CanonicalBytesMutation|ServerQueuePlace|ServerQueueReplayAgreement|FetchEpisodeIdentity)Tests/",
    "E4": r"\.Parity",
    "E5": r"\.(AndroidDatabaseRestore|AndroidBackupRoundTripOracle|NavigationCountersOracle|AndroidDatabaseBackup|OPMLReader|OPMLImport|AddPodcastDiscovery|FeedParser|FeedFetcher|ServerLibraryFetch)Tests/",
    "E6": r"\.(LocalMIME|ParityFeedVector)Tests/",
    "E9": r"\.NotTennaPodNamingTests/",
    "keychain": r"\.(ServerAccounts|ServerLogout|LibraryKeep|FeedAuthentication|SynchronizationAccount)Tests/",
    "transport": r"\.(ServerClient|ServerExchangePushPull|ServerExchangeConcurrency)Tests/",
    "downloads_refresh": r"\.(LibraryDownload|LibraryQueue|QueueSort)Tests/",
    "schema": r"\.CanonicalBytesTests/",
}


def git_paths(ref):
    if not ref or ref.startswith("-") or "..." in ref:
        sys.exit("give a Git ref or a base..tip range")
    paths = subprocess.check_output(["git", "diff", "--name-only", "--no-renames", "-z", ref, "--"])
    if ".." not in ref:
        paths += subprocess.check_output(["git", "ls-files", "-z", "--others", "--exclude-standard"])
    return set(paths.decode().split("\0")) - {""}


def declarations(path):
    if not path.is_file():
        return set()
    return set(re.findall(r"\b(?:struct|class|extension)\s+(\w+Tests)\b", path.read_text()))


TEST_ROOTS = ("Tests/NotTennaPodCoreTests/", "AppTests/", "AppUITests/")
FIXTURES = tuple(root + "Fixtures/" for root in TEST_ROOTS) + ("TestSupport/Data/", "TestSupport/Media/")


@lru_cache(maxsize=1)
def test_references():
    """Index Swift references once, only for diffs that touch test support."""
    users = defaultdict(set)
    fixtures = defaultdict(set)
    helpers = {}
    for root in TEST_ROOTS:
        for file in Path(root).rglob("*.swift"):
            source = re.sub(r"^\s*//.*$", "", file.read_text(), flags=re.M)
            if not declarations(file):
                # Include free functions and members added by helper extensions.
                names = set(re.findall(r"^(?:@\w+ |final )*(?:class|struct|actor|enum|protocol|typealias|func) (\w+)", source, re.M))
                for body in re.findall(r"^extension \w+[^\n]*\{(.*?)^\}", source, re.M | re.S):
                    names.update(re.findall(r"^    (?:static )?(?:func|var|let) (\w+)", body, re.M))
                helpers[file] = names
            for word in set(re.findall(r"\w+", source)):
                users[word].add(file)
            for literal in re.findall(r'"([^"\n]+)"', source):
                for component in literal.split("/"):
                    fixtures[component].add(file)
    return users, fixtures, helpers


@lru_cache(maxsize=1)
def script_words():
    """Names in fixture servers, the hub and tools, which read fixtures without a Swift string."""
    scripts = [*Path("TestSupport/Servers").rglob("*.py"), *Path("TestSupport/Servers").rglob("*.sh"),
               *(file for file in Path("Tools").glob("*") if file.suffix in {".py", ".sh"})]
    return {word for file in scripts if file.name != "check_selection.py"
            for word in re.findall(r"[\w.-]+", file.read_text(errors="ignore"))}


def test_consumers(file, fixture):
    users, fixtures, helpers = test_references()
    if fixture:
        group = file.relative_to(fixture).parts[0]
        # A fixture group often has a manifest or dynamically generated file names.
        keys = {group} if group != file.name else {file.name, file.stem}
        if fixture == "AppUITests/Fixtures/":
            keys.add(re.sub(r"(?<!^)([A-Z])", r"-\1", group).lower())
        pending = set().union(*(fixtures.get(key, ()) for key in keys))
    else:
        pending = {file}
    seen, suites = set(), set()
    while pending:
        source = pending.pop()
        if source in seen:
            continue
        seen.add(source)
        if source in helpers:
            for name in helpers[source]:
                pending.update(user for user in users.get(name, ())
                               if source.parts[0] == user.parts[0] or
                               (source.parts[0] == "Tests" and user.parts[0] == "AppTests"))
        elif declarations(source):
            suites.add(source)
    return suites


def all_journeys():
    return {line.split()[0] for line in Path("Tools/journey-seconds.txt").read_text().splitlines()}


def select(phase, paths):
    docs = Path("docs/TESTING.md").read_text()
    filters = dict(re.findall(r"^(\w+)='([^']+)'$", docs, re.M))
    area_views = {}
    for line in docs.splitlines():
        if line.startswith("| **") and (area := re.search(r"\$(\w+)", line)):
            area_views[area[1]] = set(re.findall(r"`(\w+Tests)`", line.split("|")[4]))
    marks, direct, views, journeys, unknown = set(), set(), set(), set(), set()
    tests = set()
    boundary = re.search(r"^ios_boundary_host=\((.+)\)$", docs, re.M)
    iphone_suites = set(boundary[1].split()) if boundary else set()
    for path in sorted(paths):
        file = Path(path)
        # The UI bundle installs these for every journey, even without a Swift reference.
        if path in {"AppUITests/OrientationGuard.swift", "AppUITests/FixtureRunGate.swift"}:
            journeys.update(all_journeys())
            continue
        if path.startswith(TEST_ROOTS) and path.endswith(".swift"):
            related = {file} if declarations(file) else test_consumers(file, None)
            if not related:
                unknown.add(path)
            tests.update(related)
            continue
        matches = {word for pattern, tags in RULES.items() if re.search(pattern, path) for word in tags.split()}
        fixture = next((root for root in FIXTURES if path.startswith(root)), None)
        related = test_consumers(file, fixture) if fixture else set()
        tests.update(related)
        # A fixture that a script reads reaches journeys and hub tests no Swift string names.
        if not matches and not related or fixture and file.relative_to(fixture).parts[0] in script_words():
            unknown.add(path)
        marks.update(matches)
        if "app_ui" in matches:
            # Screen-specific names supplement the area lists. Shared containers,
            # fonts, strings and unrecognised screens affect every mounted view.
            screen = file.stem.split("+")[-1]
            prefix = re.match(r"AddPodcast|Cast|Chapter|DefaultPage|Download|Entry|Episode|Feed|Home|Interface|LibrarySearch|Navigation|Notification|OPML|OnlineSearch|Playback|Player|Proxy|Queue|Server|Settings|Shownotes|SleepTimer|Statistics|Subscription|Swipe|Synchronization|Transcript|Usage", screen)
            related = set()
            if prefix:
                for source in Path("AppTests").glob(prefix[0] + "*.swift"):
                    related.update(declarations(source))
            if screen == "EpisodeShareController":
                related.update(["PlayerShareViewTests", "EpisodeSelectionTests", "EpisodeDetailsMenuViewTests"])
            if "Preview" in screen or screen in {"AddPodcast", "LibraryScreenOwners"}:
                related.update(["PreviewWiringTests", "PreviewBoundaryTests", "FeedPreviewLifecycleTests",
                                "NavigationCountersViewTests", "SceneRestorationViewTests"])
            if not related:
                marks.add("all_views")
            views.update(related)
    for file in tests:
        suites = declarations(file)
        if file.parts[0] == "AppTests":
            views.update(suites)
            marks.add("layout")
        elif file.parts[0] == "AppUITests":
            journeys.update(suites)
        else:
            direct.update(r"\." + suite + "/" for suite in suites)
            if suites.intersection(iphone_suites):
                marks.add("iphone-host")
            for name, quiet in QUIET_ROWS.items():
                if suites.intersection(quiet):
                    marks.add("playback-clock" if name == "playback" else name)
            for name, pattern in [*SCALE.items(), *OPTIMIZED.items()]:
                if any(suite + "/" in pattern for suite in suites):
                    marks.add(name)
            if suites.intersection({"LibraryScreenModelEquivalenceTests", "LibraryScreenOtherScreensTests"}):
                marks.add("scale-screens")
    if "App/Info.plist" in paths or any(Path(path).name.startswith("PlaybackVideo") for path in paths):
        marks.add("layout")
        views.add("PlaybackVideoPresentationTests")
    if "E3" in marks:
        marks.add("E2")
    if "keychain" in marks:
        views.update("ServerKeychainTests SynchronizationKeychainTests ProxySettingsViewTests NextcloudAuthenticationViewTests FeedAuthenticationViewTests".split())
    # Cross-repository journeys are named in the iOS column of E1–E9.
    for line in docs.splitlines():
        if line.startswith("| E") and line.split()[1] in marks:
            journeys.update(re.findall(r"`(\w+(?:Journey|HubSmoke)Tests)`", line.split("|")[3]))
    if "E9" in marks:
        marks.add("all_views")
    areas = marks.intersection(filters)
    consumers = areas | {mark.split(":")[1] for mark in marks if mark.startswith("views:")}
    for area in consumers - {"app_ui"}:
        views.update(area_views[area])
    for line in docs.splitlines():
        if line.startswith("core_journey "):
            _, suite, *inputs = line.split()
            if consumers.intersection(inputs):
                journeys.add(suite)
        elif phase == "change" and line.startswith("screen_journey "):
            _, suite, *globs = line.split()
            if any(fnmatchcase(path, glob) for path in paths for glob in globs):
                journeys.add(suite)
    if "sync_server" in areas:
        areas.add("short")
    host = direct | {EXTRA[name] for name in marks.intersection(EXTRA)}
    if phase == "change" or areas or host or views or journeys:
        areas.add("core")
    host.update(filters[name] for name in areas)
    rows = marks.intersection({"hub", "iphone-host", "scale-screens", "audio", "parser", "corpus", "starvation"})
    if "playback-clock" in marks:
        rows.add("playback")
    if phase == "release":
        if "interchange" in areas:
            host.add(r"\.LargeLibraryScaleTests/")
        rows.update(["candidate", "release", "journeys", "witness"])
        smoke = re.search(r"^smoke_journeys=\((.+)\)$", docs, re.M)
        if not smoke:
            sys.exit("missing smoke_journeys in docs/TESTING.md")
        journeys.update(smoke[1].split())
    if host:
        rows.add("host")
    if views or "all_views" in marks:
        rows.add("views")
    if marks.intersection(SCALE):
        rows.add("scale-3")
    if marks.intersection(OPTIMIZED):
        rows.add("scale-optimized")
    if unknown:
        marks.update(["layout", "all_views"])
        rows.update(["host", "hub", "iphone-host", "views", "journeys", "scale-screens", "scale-3", "scale-optimized", *QUIET_ROWS])
        host = {r"\."}
        journeys = all_journeys()
        marks.update(SCALE)
        marks.update(OPTIMIZED)
        marks.update("E1 E2 E3 E4 E5 E6 E7 E9".split())
    journeys = {j for j in journeys if "/" not in j or j.split("/")[0] not in journeys}
    layout_views = set(re.findall(r"^layout_view (\w+)$", docs, re.M))
    layout = "layout" in marks and ("all_views" in marks or not layout_views or not views.isdisjoint(layout_views))
    return dict(planned=rows, planned_views=views, planned_journeys=journeys,
                areas=areas, edges={name for name in marks if name.startswith("E")},
                unmapped=unknown, host_filters=host, scale_filters={SCALE[k] for k in marks.intersection(SCALE)},
                optimized_filters={OPTIMIZED[k] for k in marks.intersection(OPTIMIZED)},
                layout=int(layout), all_views=int("all_views" in marks))


def exact(identifier):
    """Find the destination of a single test. A row prefix disambiguates host and device copies."""
    row = ""
    test = identifier
    if ":" in identifier.split("/")[0]:
        row, _, test = identifier.partition(":")
    if not re.fullmatch(r"\w+(?:/\w+(?:\((?:\w+:)*\))?)?", test):
        sys.exit(f"expected Suite or Suite/method, got {test!r}")
    suite, _, method = test.partition("/")
    journeys = all_journeys()
    views = set().union(*(declarations(file) for file in Path("AppTests").glob("*.swift")))
    if not row:
        if suite in journeys:
            row = "journeys"
        elif suite in views:
            row = "views"
        else:
            row = next((name for name, tests in QUIET_ROWS.items() if suite in tests), "host")
            for name, pattern in SCREEN_FILTERS.items():
                if re.search(pattern, "." + test):
                    row = name
            if any(re.search(pattern, "." + test) for pattern in OPTIMIZED.values()):
                row = "scale-optimized"
            elif any(re.search(pattern, "." + test) for pattern in SCALE.values()):
                row = "scale-3"
    if row in QUIET_ROWS and suite not in QUIET_ROWS[row]:
        sys.exit(f"{suite} is not in {row}")
    pattern = r"\." + suite + "/"
    if method:
        pattern += re.escape(method) if "(" in method else method + r"\("
    return dict(exact_row={row}, exact_test={test}, exact_filter={pattern})


if __name__ == "__main__":
    phase, ref = sys.argv[1:]
    if phase == "only":
        result = exact(ref)
    elif not ref:
        result = dict(scale_filters=set(SCALE.values()), optimized_filters=set(OPTIMIZED.values()))
    else:
        result = select(phase, git_paths(ref))
    if phase != "only":
        result.update({name.replace("-", "_") + "_filter": {pattern} for name, pattern in SCREEN_FILTERS.items()})
    for key, value in result.items():
        print(f"{key}={value}" if isinstance(value, int) else f"{key}=({shlex.join(sorted(value))})")
