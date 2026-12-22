# Testing

The [README](../README.md#testing) lists the test suites and how to run them. This page covers which tests a change runs and the wider runs made on request (the [test tiers](#test-tiers)), the framework probes, acceptance runs, the hub that runs the release candidate for the integration tests, and where the test data comes from.

## Prerequisites

[Test prerequisites](../README.md#test-prerequisites) lists the dependencies and build caches. Server-backed tests need the pinned server checkout and Go. The hub and UI journeys also need the pinned web checkout with Node and its dependencies. Install Chromium for the hub tests and open Files once on each journey Simulator.

## Test tiers

Test the tree you intend to merge. Use `--list` to preview either selection. [check_selection.py](../Tools/check_selection.py) maps changed files to the area filters, additional consumers and deep checks. Both commands compare a Git ref to the working tree, including staged and untracked files. Give `base..tip` for a committed diff. A rename checks both paths. A test helper selects suites that use its declarations, including through other helpers. Fixture paths select suites that name the fixture group or file; a fixture group that a fixture server, the hub or a tool reads selects everything, since those consumers aren't traced. An unmapped path selects everything in that check.

| When | Command | What to check |
| --- | --- | --- |
| Change | `Tools/test-host.sh --changed <base-ref>` | Core, affected host suites with short seeds and relevant quiet rows. Check the listed screens and changed flows separately. Aim for 2–5 minutes warm, 5–10 for data, sync and audio. |
| Merge | Reuse the change check | Repeat affected areas after conflict resolution or overlapping changes. Test both ends of changed [dependencies](#other-repositories). |
| Release | `Tools/acceptance.sh release --since <last-shipped-ref>` | Candidate smoke plus affected areas, core journeys, scale and timing checks. Run the server and web checks alongside it against the same pins. |
| On request | `Tools/acceptance.sh medium` or `full` | Wider sweeps, never scheduled. |

Use a normal shell and keep it open through completion. Under `launchd`, video playback can miss the end and Firefox can fail to open its profile. On a shared Mac set `NTP_RUNNER` to the absolute path of the shared `run.py`. Start either command directly so each row takes its own processor slots, Simulators or quiet window. On a dedicated Mac keep the machine free during timing tests. Logs, result bundles and the summary with skipped rows, durations and load averages live in `.work/acceptance/<run>/`. Run `python3 -m unittest discover -s Tools/tests` when changing the tools.

### Per change

1. **Host suites.** Build and see the new regression fail before fixing it. The change command builds with four workers by default (`--shards N` adjusts this). It runs the core and the union of the [affected filters](#area--suites) once. The core covers saved data, migrations, recovery, playback saves, the queue, downloads and interchange. Direct host runs also accept repeated `--filter` and `--skip` options. The acceptance driver and the change check enable the change-set oracle for selected `$sync_server` tests except work measurements, whose counters would include the oracle's own reads.

```sh
core='\.(LibrarySchema20|CanonicalPreservation|UnreadableSettingsFile|SavedStateRecovery|DatabaseImportRecovery|LibraryGateCancellation|ExportAttemptJournal|AutomaticDatabaseExport|LibraryOwnedPaths|LibraryTransferOwnership|LibraryKeepRecovery|MissingLibraryNotice|PlaybackPositionSave|PlaybackPersistenceOrder|LibraryQueue|FeedLibraryStore|MediaDownloadWorker|ServerRecordingStorage|LibraryStartup|AndroidDatabaseBackup|AndroidDatabaseRestore|AndroidBackupRoundTripOracle|NavigationCountersOracle|LibraryExport|HTMLExportWriter|OPMLReader|OPMLImport|OPMLExportWriter)Tests/'
short='\.(ContractVector|ContractProperty|ServerRuleVectorProjection|FullReloadReferencePin|LibraryScreenModelEquivalence|ServerChangeSetCapture|ServerExchangeCrash|DownloadNetworkDecision|DownloadNetworkExecution|AuxiliaryNetworkAdmission|MobileImageLimit|MobileImagePathChange)Tests/'
quiet=$(python3 Tools/host-shards.py --quiet-filter all)
```

   Each worker runs one test at a time in its own clone of the Swift build folder. The longest suites start first using timings in `.work/host-times.json`. Group logs are under `.work/host-shards/`. Exchange servers and phone libraries use a shared 16 GiB RAM volume when available (`Tools/test-tmp.sh`), falling back to the ordinary temporary directory. The last iOS, server or browser run to finish ejects the volume. Scale and load measurements stay on disk. The fixture server can reach only local publishers. For the export comparison, even local refreshes are blocked so imported Android backups keep their original contents.

2. **Real-time audio and parser rows.** The change command skips timing suites in ordinary shards, then reserves a quiet window per affected row. It builds once outside those windows. Playback engine and audio changes select both `playback` and `audio`. Feed parser changes use `parser` and `corpus`. Changes to output, transports, refill, queue depth, producers or speed processing require `audio` (`PCMRealTimeStarvationTests`) and the [listening check](#audio-changes).
3. **iPhone views.** Use the listed views and the affected [iOS boundary suites](#host-suites-in-the-view-target). For example,

   ```sh
   TEST_RUNNER_NTP_SEEDS=short xcodebuild test -collect-test-diagnostics never -test-timeouts-enabled YES -maximum-test-execution-time-allowance 900 -project NotTennaPod.xcodeproj -scheme NotTennaPodViewTests \
     -destination 'platform=iOS Simulator,name=<iPhone>' -parallel-testing-enabled NO -derivedDataPath .work/view \
     -only-testing:NotTennaPodViewTests/<touched view suite> -only-testing:NotTennaPodViewTests/<touched host suite>
   ```

   A suite's name is its type name; a file may declare more than one suite (for example `ArtworkCacheTests.swift` also declares `ArtworkCacheTrimViewTests`), and each is listed.
4. **iPad and Duo**, when the change affects layout: the same command with `name=<iPad>` and `name=<Duo>` and only the touched view suites.
5. **Journeys**: the touched areas' journey classes whose flows the change can break. Every invocation names its own run with a new `TEST_RUNNER_NTP_FIXTURE_RUN` ([UI journey fixtures](#ui-journey-fixtures)); without one no journey runs:

   ```sh
   TEST_RUNNER_NTP_FIXTURE_RUN=$(uuidgen) xcodebuild test -collect-test-diagnostics never -test-timeouts-enabled YES -maximum-test-execution-time-allowance 900 -project NotTennaPod.xcodeproj -scheme NotTennaPod \
     -destination 'platform=iOS Simulator,name=<iPhone>' -parallel-testing-enabled NO -derivedDataPath .work/journeys \
     -only-testing:NotTennaPodUITests/<JourneyClass>
   ```

   The same holds for `xcodebuild test-without-building -scheme NotTennaPod`. Journeys do not run from Xcode's Test action or from `-xctestrun` alone: neither runs this command's pre-action for a named run.

### Release

A release always builds the pinned candidate and the unsigned Release app, runs these smoke journeys and checks the stopped hub with the witness.

```sh
smoke_journeys=(LaunchTests/testCleanLaunchAndRSSNavigation ApplicationPlaybackTests/testDownloadedMP3ProcessingSeekAndRelaunch ServerAcceptanceHubSmokeTests)
```

The release adds the changed areas' host tests, iPhone views and core journeys. Server sync runs the oracle witnesses. Library and interchange changes, including restore, run the 50,000-episode library checks. Video presentation and scene configuration changes include iPad and Duo. A whole journey class includes its smoke method once. Layout changes add iPad and Duo checks of layout, idiom, RTL and VoiceOver in the same view run. The hub's own tests run when the hub or pins change. Hub launcher tests and host suites take the same checkout lock and run in sequence. Independent builds and views can run alongside them. Journey fixtures start after the host releases the lock. Timing suites run last.

- `scale-screens` drives the lists, Home, Subscriptions, drawer and search together on a restored 54,000-episode library. One seed covers the mandatory operations and 25 more steps. Every patch applies, with fresh reads every fifth step and at the end.
- `scale-3` runs the affected counter and equivalence tests on disk in Debug, up to 100,000 episodes. Compare growth across sizes. Debug also checks installed SQLite triggers on each write, so absolute step and read counts can be higher than in Release. `scale-optimized` retains Release for derived fill CPU limits and live heap measurements.
- `starvation` plays at 1.75× during a 20,000-episode sync when staging, publication or PCM output changed. `audio` also tests normal speed and 3×.
- Check changed audio on a real iPhone, compare changed screens with Android and import an app-written backup (`DATABASE_BACKUP_KEEP`) into Android 3.12.1 when the format changes.

### After a failure

Keep passing results. Investigate the cause even if a test passes alone. Run the fix's change check and just the failed test with its original seed. Use `--only` with a test or comma-separated rows. For example,

```sh
Tools/acceptance.sh release --only ServerPlaybackScenarioTests/aRefusedDraftChainEndsWithLocalRemoval --seed 123
Tools/acceptance.sh release --only ipad-views:InterfaceSettingsViewTests --seed 123
Tools/acceptance.sh release --since <last-shipped-ref> --only scale-3
```

A row prefix such as `iphone-host:`, `views:`, `ipad-views:` or `duo-views:` disambiguates destinations. Quote Swift signatures that include parentheses. Without `--since`, selecting a row selects its entire contents. Include `--keep` when a stopped hub will be needed again. When pins move, run the smoke again against the new candidate.

### On request

`medium` runs ordinary host suites with short seeds, iPhone views, six journeys, the Release build, playback timing and the hostile feed corpus. Add `--layout` for iPad and Duo, `--playback` for iPhone boundary and real-time PCM tests, or `--journey ClassName` for another journey.

```sh
medium_journeys=(ApplicationPlaybackTests DatabaseImportJourneyTests DatabaseExportJourneyTests OPMLExportJourneyTests EpisodeListsJourneyTests LibrarySwitchJourneyTests)
```

`full` runs all areas, all ordinary host seeds, every journey, all three view destinations, the candidate, hub tests, witness and every timing and scale row. `full --only scale-long` selects the extended 54,000- and 100,000-episode histories alone.

### The short seeds

Changes and medium use `NTP_SEEDS=short`. Releases use `NTP_SEEDS=release` for the same sampled seeds plus every oracle witness and large-library case in the selected suites. The iPhone boundary row always uses short seeds. With the variable unset, every seed and case runs, as in FULL. Each short set keeps every step kind and every coverage label its suite asserts.

| Suite | Full (FULL) | Short | What the short set keeps |
| --- | --- | --- | --- |
| `LibraryScreenModelEquivalenceTests` | standalone seeds 1–12, server staging 101–104 | 1–2 and 101 | every operation (the mandatory prefix), both library kinds, each seed's coverage labels |
| `LibraryScreenOtherScreensTests` | seeds 21–26, staging 121–123 | 21–24 and 121–123 | all four Inbox sorts (`seed % 4`) and the three staging contexts |
| `ServerChangeSetCaptureTests` | 6 seeds (`NTP_CHANGESET_SEEDS` sets another count) | 2 | every operation, relation, path, family and named crash point of the coverage manifest: each seed takes enough crash points (three for six seeds, seven for two) that the seeds together reach all fourteen |
| `ServerLargeUnitTests.aCatalogItsObservationAndLaterSmallCommitsAllApplyWhilePlaying`, `ServerStagedPublicationTests.aLargeCatalogAppliesWhilePlayingWithMinuteExports` | a 20,000-episode catalog | 2,000 episodes | every assertion: the units in order while playing, each within its budget, staged in bounded transactions, the rows shown ahead, the exports and checkpoints meanwhile |
| The oracle witnesses: `ServerChangeSetMutationTests.everyWitnessPassesWithoutItsFault` and `everyFaultIsCaughtByItsWitness`, `ServerChangeSetSemanticTests.theReadOracleReportsAWrongCanonicalField` and `goOracleMustCompareDescriptionAndLocalStatistics`, and the `mutated: true` and fault cases of `ServerAdoptionBaselineTests`, `ServerJournalListeningTests`, `ServerChangeSetMutationTests`, `ServerChangeSetDeliveryTests` and `ServerChangeSetBudgetTests`; on the iPhone, the view tests' witnesses `IncrementalScreenViewTests.patchMutationsAreCaught`, `theOracleCatchesStaleRows` and `aHeldRemovalPatchedAsAHeaderChangeIsCaught`, and `OtherScreensIncrementalViewTests.otherScreenMutationsAreCaught` | every case | none (`TestSeeds.full`, `.mutated`, `.faults`) | every product case beside them |
| `ServerReferencePhoneTests.theReferenceFollowsPendingWritesAndReportsAWrongLocalValue` | 4 fields | `favorite` | the register rule through pending writes and deliveries, and one wrong value reported |
| `EpisodeListIndexTests` | seeds 1–20 | 1–5 | every list spec in every seed |
| `ChunkedOrderedListTests.randomOperationsMatchASortedArray` | 100,000 operations at each of capacities 4, 16 and 256 | the first 20,000 of the same operations | every assertion (ranks, absent and duplicate elements, ranges, elements, the chunks' bounds); the splits at every capacity, the merges at 16 and the emptied chunks at 4, which it counts (`aSmallChunkMergesWithItsNeighbour` merges at 16 and 256 in both sets) |
| `LargeLibraryScaleTests` | both tests (a 50,000-episode library: restore, the lists, search, exports and refresh merges, within their bounds) | none | the interchange oracles and the lists' and screens' suites at ordinary size |
| `SleepFadeVolumeTests.fadesFollowAndroidThroughExpiry` | 2 rates × 6 speed and skip-silence modes | 8 kHz at 3× with skip silence | one fade through expiry on the test's clock, every timer and volume setting |
| `MediaStreamingTimeoutTests.stalledMediaFailsAfterEightSecondsAndReleasesItsRequest` | relay and progressive × headers received or not | relay and progressive, each stalled after its headers | one real wait for Android's eight-second timeout per route, in the default configuration |
| `PCMRemoteRoutingTests.capturedConnectionPlaysCompleteAudioAndSavesCompletion` | 12 files × 4 network configurations (direct or proxy × length declared or unknown) | each file once, the configurations rotated | every file played completely and saved as completed; every format family with an unknown length; the proxy with five families; the episode's login on every request |
| `NativeAACProfileTests.capturedStreamingPreservesFullProfileAndFiniteOfflineReplay` | 6 files × 4 network configurations | each file once, the configurations rotated | every profile (LC, HE, HEv2) through the proxy and with an unknown length; ADTS in all four configurations, MP4 with both lengths |
| `NativeMP3PlaybackSourceTests.seekAfterServerFileChangedNeverMixesOldAndNewAudio`, `seekPastEndEndsEpisodeAndLaterPlaybackIsComplete` | every response or file, direct and through the proxy | each response or file once, the proxy alternating | every server response and file, both routes |

The screen-model sequences of `LibraryScreenModelEquivalenceTests` and `LibraryScreenOtherScreensTests` have one driver (`LibraryScreenOtherScreensTests.drive`) and one coverage table: the episode lists' sequences draw from the store operations only (`.world`), the other screens' also from the held-detach, tag and title steps (`.all`), and both check Home, Subscriptions, the drawer and search beside the lists at every step, except the episode lists' sequences in the short set, which check the lists only (the other screens' short sequences check those screens).

### Stored data and contract checks

- **Contracts and vectors** (`TestSupport/Contract/`, `Tools/sync-contract-vectors.sh`): every vector suite, `--filter '\.(ContractVector|Protocol2Vector|Protocol2Client|ContractVectorScript|ContractProperty|ServerRuleVectorProjection|ServerExportVector|CanonicalBytes|CanonicalBytesMutation|ServerQueuePlace|ServerQueueReplayAgreement|FetchEpisodeIdentity)Tests/'`, and the server's and web's vector suites against the same commit.
- **Schema and migrations** (`LibrarySQLite.swift`, `EpisodeListKeys.swift`, `Sync/ServerLibrarySchema.swift`, and anything that builds SQL for the library): the library and server sync rows, `DerivedSequenceTests`, `DerivedDataMutationTests`, `DerivedFillReadersTests`, `DerivedSchema23Tests`, `EpisodeListKeysTests`, `EpisodeListKeysRandomTests`, `KeyedReadsTests`, `CanonicalBytesTests`, the interchange row and the incremental view suites (`IncrementalScreenViewTests`, `OtherScreensIncrementalViewTests`, `LibraryReloadViewTests`, `LiveRowTimeViewTests`, `LargeLibraryViewTests`). The reader set is built conservatively: SQL is built dynamically, so follow the schema definitions, fragments and helpers to their callers (`rg -l '<table or column>' Sources App`), and the resulting models to their consumers, not only literal table names.
- **Keychain services** (`Accounts/ServerKeychain.swift`, `FeedAuthentication.swift`, `KeychainSynchronizationCredentials.swift`, `ProxyPreferenceStore.swift`, `App/NextcloudAuthenticationRestoration.swift`, or any Keychain wrapper): `ServerKeychainTests` on the iPhone (it reads the items under the literal service names), and `--filter '\.(ServerAccounts|ServerLogout|LibraryKeep|FeedAuthentication|AuthenticatedPlayback|SynchronizationAccount)Tests/'`, with the view suites `SynchronizationKeychainTests`, `ProxySettingsViewTests`, `NextcloudAuthenticationViewTests`, `FeedAuthenticationViewTests`.
- **The database `application_id` and library opening** (`LibrarySQLite.swift` and its callers): `ServerRecordingStorageTests` (it asserts the literal value), `LibraryStartupTests`, `LibrarySwitchingTests`, `LibraryKeepTests`, `DatabaseImportRecoveryTests`, `LibraryGateCancellationTests`, `AndroidDatabaseRestoreTests`, `LibrarySchema20Tests`.
- **Saved-data identifiers** (the [AGENTS](../AGENTS.md) list, settings file names and keys, `App/Info.plist`, the entitlements): the tests that assert the identifier's value, `rg -lF '<identifier>' Tests AppTests AppUITests`, and the never-rename rule applies whatever they say.

#### Other repositories

At integration, check both ends of a changed cross-repository dependency against the candidate commits together (the server's and the browser client's own TESTING pages give their commands; `<web>` and `<server>` are their checkouts):

| Edge | iOS end | iOS suites | Other end |
| --- | --- | --- | --- |
| E1 Sync protocol | `Sync/Client/`, `ServerWire`, `ServerExchangeTransport`, `ServerSyncEngine*`, `Accounts/` | the server sync row, `HubProxySmokeTests`, journeys `ServerSynchronizationJourneyTests`, `ServerAcceptanceHubSmokeTests`, `LibrarySwitchJourneyTests` | the server's `internal/api` sync and auth routes and `internal/protocol` tests; against a server candidate, the server-backed host suites with `NTP_SERVER_BINARY` (the hub-based suites and journeys run only the pinned server, so they need a pin bump); acceptance A before a release |
| E2 Contract vectors | `TestSupport/Contract/` | the contracts and vectors rule above | the server's `internal/contract`, `contract/reference` and `cmd/contract-vectors` checks, and its rule vectors, `go test -count=1 -run '^TestRuleVectors$' ./internal/ops`; in `<web>`, `NTP_SERVER=<candidate server checkout> node --test --experimental-strip-types test/contract.test.ts test/queue.test.ts`, where a skipped test is a failure (with `NTP_SERVER` set, missing vectors fail rather than skip); `Tools/sync-contract-vectors.sh --check` against the server commit |
| E3 Rules on several sides | `CanonicalQueueSort`, `QueueKey`, `Contract*`, `CausalOrder`, `FetchEpisodeIdentity`, `ServerEpisodeIdentity` | E2's, `ServerQueuePlaceTests`, `ServerQueueReplayAgreementTests`, `FetchEpisodeIdentityTests` | the server's `internal/queue`, `internal/contract`, `internal/protocol`, and `go test -count=1 -run '^TestRuleVectors$' ./internal/ops` (the record projections bound by the `rules_*.json` vectors, `episode.leave` among them); the browser client's `test/queue.test.ts` |
| E4 Feed parser parity | `Sync/Parity/` (every library's parse), `Tools/parity-tables.sh` | `--filter '\.(Parity|FeedParserParity|FeedParser|HostileFeedCorpus)'` (`ParityLatencyTests` and `HostileFeedCorpusTests` on a quiet Mac) | the server's `internal/feed`; when the server's parser changes, regenerate the tables with `Tools/parity-tables.sh` and copy `internal/feed/testdata/dates_golden.json` to `Fixtures/ParityDatesGolden.json` unchanged |
| E5 Fixtures the server copies from iOS | `TestSupport/Data/database-restore/`, `Fixtures/OPMLFixtures/`, `TestSupport/Data/add-podcast-discovery/pages/`, `Fixtures/Feeds/`, `Fixtures/HostileFeeds/` | `AndroidDatabaseRestoreTests`, `AndroidBackupRoundTripOracleTests`, `NavigationCountersOracleTests`, `AndroidDatabaseBackupTests`, `OPMLReaderTests`, `OPMLImportTests`, `AddPodcastDiscoveryTests`, `FeedParserTests`, `HostileFeedCorpusTests`, `FeedFetcherTests`, `ServerLibraryFetchTests`; journeys `DatabaseImportJourneyTests`, `AddPodcastJourneyTests` | refresh the server's byte-identical copies (`internal/importer/androiddb/testdata/`, `internal/importer/testdata/opml/`, `internal/feed/testdata/discovery/`, `contract/vectors/feeds/` through the corpus generator) in a server commit, and run the server's `internal/importer/...` and `internal/feed` tests; the parity library is also read by the browser client's `e2e/journeys.spec.ts`, `layout.spec.ts` and the actor's `e2e/acceptance/actor.spec.ts`, so a change to it also runs `npm run journeys`, `npm run layout` and `npm run acceptance` there |
| E6 Android formats shared with the server's importer | `AndroidDatabaseRestore`, `AndroidDatabaseUpgrader`, `OPMLReader`, `AndroidMIMEMap` | the interchange row, `LocalMIMETests`, `ParityFeedVectorTests` | the server's `internal/importer/...` and `internal/feed` (`mimemap.go`) tests |
| E7 Release-candidate pins and the web actor | `TestSupport/Server/*.txt`, `Tools/ntp-server.sh`, `TestSupport/Servers/hub/`, `Tools/acceptance.sh` | `HubProxySmokeTests`, `ServerAcceptanceHubSmokeTests`, the hub's own tests (`python3 -m unittest discover -s TestSupport/Servers/hub/tests -t TestSupport/Servers`) | acceptance A; the server's `Dockerfile` `WEB_COMMIT` follows the same web commit |
| E8 Media | none: the app plays publishers' media directly | — | — |
| E9 Wording for the browser | `App/Resources/en.lproj/Localizable.strings`, `Localizable.stringsdict` | the affected views, widget suites and `NotTennaPodNamingTests` | first confirm both candidate files exist and export them for every step: `export NTP_IOS_STRINGS=<candidate>/App/Resources/en.lproj/Localizable.strings NTP_IOS_PLURALS=<candidate>/App/Resources/en.lproj/Localizable.stringsdict`; then in `<web>`, `node scripts/strings.mjs --check` (it fails when either file is missing; `npm run check` does not run it); when it reports a difference, regenerate with `npm run strings` in the same shell, so it reads the same candidate, commit the result in the web repository, and run `node scripts/strings.mjs --check` again, which must now pass; then the selection the browser client's README gives for a change to these files (the wording check, then as `src/generated`): `npm run check` (which includes `test/i18n.test.ts`), the player, journeys and layout configs and `npm run acceptance` (the actor finds controls by their wording), each in Chromium, Firefox and WebKit |

### Area → suites

Use each touched area's filter. Add new suites to the filter when needed. The view column supplies the area selections. Include any additional callers of a shared rule.

| Area | Product files | Own host suites | View suites (iPhone) | Journeys |
| --- | --- | --- | --- | --- |
| **Library** | `FeedLibraryStore*`, `LibrarySQLite*`, `LibraryReader`, `LibrarySnapshot`, derived data, `EpisodeList*`, `ChunkedOrderedList`, the screen models (`LibraryScreen*`, `HomeScreenModel`, `LibrarySearch*`), lists, filters and sorts (`EpisodeLists`, `FeedEpisodeFilter`, `FeedEpisodeSortOrder`, `DownloadsList`), queue rules, statistics reads | `$library` | `IncrementalScreenViewTests`, `OtherScreensIncrementalViewTests`, `LargeLibraryViewTests`, `LibraryReloadViewTests`, `LiveRowTimeViewTests`, `ListInboxActionViewTests`, `SubscriptionsScreenViewTests`, `HomeSectionsViewTests`, `DownloadsScreenViewTests`, `QueueInteractionViewTests`, `QueueSortClearViewTests`, `StatisticsTabsViewTests`, `StatisticsPeriodViewTests`, `SubscriptionTagsViewTests`, `NavigationCountersViewTests`, `EpisodeListMenusViewTests`, `LibrarySearchViewTests`, `InboxSwipeViewTests`, `InboxSwipeAppViewTests`, `SwipeSettingsViewTests` | `EpisodeListsJourneyTests`, `HomeSectionsJourneyTests`, `QueueSortJourneyTests`, `QueueGestureTests`, `SubscriptionsJourneyTests`, `NavigationBadgeJourneyTests`, `ListInboxActionTests`, `InboxSwipeJourneyTests`, `StatisticsTabsJourneyTests`, `StatisticsPeriodJourneyTests`, `StatisticsResetJourneyTests`, `SubscriptionTagsJourneyTests`, `FeedListActionTests`, `FeedSettingsTagsTests`, `FeedRemovalTests`, `SearchEpisodeActionTests`, `SearchFeedMenuTests`, `SwipeSettingsJourneyTests`, `ArchivedFeedTests`, `FeedEpisodeSelectionTests`, `EpisodePagerJourneyTests`, `PlayerFavoriteTests`, `FeedNewEpisodesTests` |
| **Server sync** | `Sync/`, `Accounts/`, `LibraryChangeCapture`, `LibraryChangeSet`, `Contract*`, `Parity*`, `CanonicalQueueSort`, `QueueKey`, `SQLiteWriteBudget`, `Sources/SQLiteBudget/`, `App/AppDelegate+ServerAccounts.swift` | `$sync_server` | `IncrementalScreenViewTests`, `OtherScreensIncrementalViewTests`, `ServerSynchronizationSettingsViewTests`, `PlayerDetachedEpisodeViewTests`, `ServerKeychainTests`, `KeepLogoutViewTests` | `ServerSynchronizationJourneyTests`, `ServerAcceptanceHubSmokeTests`, `LibrarySwitchJourneyTests` |
| **Change capture** (shared, owned by server sync) | `LibraryChangeCapture`, `LibraryChangeSet` | the server sync row | `IncrementalScreenViewTests`, `OtherScreensIncrementalViewTests`, `LibraryReloadViewTests`, `LiveRowTimeViewTests`, `LargeLibraryViewTests`, `PlayerWidgetViewTests` | the library row's journeys of the screens the change can break |
| **Other sync** | gpodder.net and Nextcloud (`Synchronization*`, `Gpodder*`, `Nextcloud*`, `EpisodeStateSyncAction`, `KeychainSynchronizationCredentials`) | `$sync_other` | `SynchronizationSettingsViewTests`, `SynchronizationDeliveryViewTests`, `SynchronizationKeychainTests`, `CredentialKeychainServicesTests`, `NextcloudAuthenticationViewTests`, `ServerSynchronizationSettingsViewTests`, `SceneRestorationViewTests` | `SynchronizationSettingsTests`, `NextcloudAuthenticationTests` |
| **Libraries** | the library graph's lifecycle: `Library{Gate,GraphStart,Identity,Keep,Location,Registry,Startup,Switcher,TransferOwnership,DownloadReuse,ExportSource}`, `AccountPolicy`, `PlaybackLibraryFile`, `App/AppDelegate+Keep.swift`, `+Startup.swift` | `$libraries` | `ServerSynchronizationSettingsViewTests`, `ServerKeychainTests`, `InterruptedWorkNoticeViewTests`, `SettingsSetAsideNoticeViewTests`, `MissingLibraryNoticeViewTests`, `KeepLogoutViewTests`, `SceneRestorationViewTests` | `LibrarySwitchJourneyTests`, `LaunchTests`, `FeedNavigationTests` |
| **Downloads and refresh** | `Download*`, `Automatic*` downloads, `Background*`, `Mobile*`, `Periodic*`, feed refresh (`FeedRefresh*`, `FeedFetcher`, `FeedHTTPTransport`, `LocalFeed*`, `LocalFolder*`), notifications, `Proxy*`, `PodcastProxy`, network admission, `HTTPFollowUp` and `RedirectingProxyTransport` (also used by the transcript, chapter, picture, online search, add-podcast, playback-address and synchronization clients), `App/AppDelegate+Notifications.swift`, `BackgroundWorkGrant`, `PeriodicFeedRefreshRuntime` | `$downloads_refresh`, `RemovedEpisodeEffectsTests` (including the download history budget and schema 25 migration) | `FeedRefreshFlowTests`, `FeedInformationFlowTests`, `PeriodicFeedRefreshRuntimeTests`, `BackgroundMediaDownloadsViewTests`, `DownloadsScreenViewTests`, `GlobalDownloadSettingsViewTests`, `ProxySettingsViewTests`, `NotificationsViewTests`, `ListInboxActionViewTests`, `CastMediaAccessTests`, `ArtworkCacheTests`, `ArtworkCacheTrimViewTests`, `TranscriptViewTests`, `SharedDownloadCancellationViewTests`, `OnlineSearchViewTests`, `AddPodcastViewTests` | `BackgroundWorkJourneyTests`, `DownloadsControlsTests`, `DownloadLogTests`, `DownloadLogGestureTests`, `FeedAutoDownloadTests`, `FeedAutoDeleteTests`, `FeedRefreshTests`, `FeedPullRefreshTests`, `FeedPaginationTests`, `FeedAuthenticationTests`, `NotificationsJourneyTests`, `EpisodeNotificationTests`, `ProxySettingsTests`, `RemovedEpisodeRefreshTests`, `FeedNewEpisodesTests`, `LocalEpisodeRowPlaybackTests` |
| **Feed parser** | the feed parse every library uses (`Sync/Parity/`, `ParsedFeed` and its conversion, `ParityLimits`, the parse section of `FeedFetcher`), the upgrade reconciliation (`FeedRefreshMerger.reconcile`, `FeedLibraryStore+Reconciliation.swift`, schema 24), `FeedValueParsing`, `AndroidMIMEMap`, `HTMLHead`, `HTMLNesting`, `GenerativeCoverPattern` | `$feed_parser` and `ParityLatencyTests` (step 2) | `AddPodcastViewTests`, `DownloadLogViewTests`, `FeedLogDetailsViewTests`, `FeedAppBarViewTests`, `EpisodeHeaderViewTests`, `IncrementalScreenViewTests`, `LibraryReloadViewTests`, `LiveRowTimeViewTests`, `HomeSectionsViewTests`, `LocalArtworkViewTests`, `ArtworkCacheTests`, `PlayerWidgetViewTests` | `AddPodcastJourneyTests`, `FeedPreviewTests` |
| **Discovery, search and feed information** | discovery and search (`FeedDiscovery`, `PodcastDiscovery`, `PodcastSearch`, `OnlineSearchSession`, `OnlineFeedFailure`, `AddPodcastInput`, `ExternalEntry`, `FeedAddress`, `PodcastIndexApplicationCredentials`), the preview's subscription, feed information (`FeedInformation*`, `ReleaseSchedule`) | `$discovery_search` | `AddPodcastViewTests`, `OnlineSearchViewTests`, `FeedInformationBodyViewTests`, `FeedInformationFlowTests`, `FeedStatisticsCardsViewTests`, `EntryPointsViewTests`, `SceneRestorationViewTests` | `AddPodcastJourneyTests`, `OnlineSearchTests`, `FeedPreviewTests`, `FeedInformationTests`, `EntryPointsJourneyTests` |
| **Local media metadata** | local files' metadata and embedded artwork (`CodecLocalMetadataReader`, `LocalMediaMetadataReader`, `LocalMediaDescriptionReader`, `LocalMetadataDateParser`, `LocalPendingMetadata`, `ID3CommentReader`, `VorbisDescriptionReader`, `EpisodeArtworkReader`, `LocalEpisodeArtworkReader`, `EpisodeArtworkSelection`) | `$local_metadata` | `LocalArtworkViewTests`, `ArtworkCacheTests`, `ArtworkCacheTrimViewTests`, `EpisodeHeaderViewTests`, `PlayerWidgetViewTests` | the touched screens' journeys |
| **Playback** | playback, PCM and native sources, streaming, codecs, sleep timer, chapters, transcripts, Cast (`App/Cast*`, `GoogleCast*`), `App/PlaybackSystemControlsRuntime.swift`, `SleepTimerFeedbackRuntime.swift`; the codec build (`Tools/build-codec.py`, `package-codecs.py`, `playback-codec-profile.json`) | `$playback` | the Cast suites (`CastApplicationRuntimeTests`, `CastRelayAdmissionJourneyTests`, `CastReceiverAdoptionTests`, `CastPlaybackEngineTests`, `CastMediaAccessTests`, `CastDeviceChooserTests`, `CastMediaItemCodecTests`, `CastSessionRouteTests`, `CastRippleFeedbackTests`), `PCPlaybackIntegrationTests`, `NowPlayingViewTests`, `PlayerChaptersTests`, `PlayerChapterSeekBarTests`, `SleepTimerViewTests`, `SleepTimerAccessibilityTests`, `SleepTimerFeedbackTests`, `TranscriptViewTests`, `PlaybackVideoControllerTests`, `PlaybackVideoSurfaceTests`, `PlaybackIntervalViewTests`, `PlayerWidgetViewTests`, `IncrementalScreenViewTests`, `LibraryReloadViewTests`, `LiveRowTimeViewTests`, and the touched platform- and device-dependent host suites | `ApplicationPlaybackTests`, `PCPlaybackAudioJourneyTests`, `PCPlaybackIntegrationUITests`, `PlaybackEndJourneyTests`, `PlaybackVideoJourneyTests`, `PlaybackVideoFailureJourneyTests`, `PlayerChaptersJourneyTests`, `PlayerTranscriptTests`, `SleepTimerTests`, `CastApplicationTests`, `PlayerWidgetJourneyTests`, `NowPlayingJourneyTests`, `FeedAutoSkipTests`, `FeedVolumeTests`, `FeedPlaybackSpeedTests`, `KeepSkippedEpisodesTests`, `PlaybackIntervalSettingsTests`, `LocalEpisodeRowPlaybackTests`, `ShownotesRaceTests`, `ShownotesLifetimeTests`, `PlayerFavoriteTests`, `PlayerShareTests` |
| **Interchange** | Android backup and restore (`AndroidDatabase*`, `DatabaseImport`, `LibraryReplacement`, `FeedLibraryStore+Restore`, `ServerLibraryExport`, `LibraryExportSource`), `OPML*`, `HTMLExportWriter`, `AutomaticDatabaseExport`, `ExportAttemptJournal`, `JavaCompatibility`, `PendingNotices`, `TestSupport/BackupChecker/`, the import and export flows in `App/` | `$interchange`; for `TestSupport/BackupChecker/`: `python3 -m unittest discover -s Tools/tests -p 'test_compare_libraries.py'` | `OPMLExportFlowTests`, `OPMLImportViewTests`, `DatabaseImportFlowTests`, `AutomaticDatabaseExportRuntimeTests`, `InterruptedWorkNoticeViewTests`, `NavigationCountersViewTests` | `DatabaseExportJourneyTests`, `DatabaseImportJourneyTests`, `AutomaticDatabaseExportJourneyTests`, `OPMLExportJourneyTests`, `OPMLImportJourneyTests`, `HTMLExportJourneyTests` |
| **Extensions** | `Widget/`, `WidgetShared/`, `ShareExtension/`, `PlayerWidgetModel`, `PlayerWidgetPlayback`, `ShareHandoff`, `App/EntryIntents.swift`, `App/PlayerWidgetRuntime.swift` | `$extensions` | `PlayerWidgetViewTests`, `EntryPointsViewTests`, `AppIntentIdentifierTests` | `PlayerWidgetJourneyTests`, `EntryPointsJourneyTests` |
| **Screens** | `App/` (except the files named in other rows) and the screen logic in `Sources/NotTennaPodCore/` (layouts, menus, presentation, preferences of the screens) | `$app_ui` | the touched screens' view suites (by name, and `rg -lw '<Type>' AppTests`); for `EpisodeShareController.swift` (the `shareEpisodeStartAt` default) `PlayerShareViewTests`, `EpisodeSelectionTests`, `EpisodeDetailsMenuViewTests`; for the podcast preview and the screens' owners (`LibraryViewController+AddPodcast.swift` `showPreview`, `LibraryScreenOwners.swift`, `AppDelegate.screenOwners`) `PreviewWiringTests`, `PreviewBoundaryTests`, `FeedPreviewLifecycleTests`, `NavigationCountersViewTests`, `SceneRestorationViewTests` | the touched screens' journeys, among them the screen-only classes `CustomizationOverflowGestureTests`, `DefaultPageOverflowGestureTests`, `MessageOverflowGestureTests`, `EpisodeDetailsMenuTests`, `EpisodeDetailsScrollTests`, `ProjectAboutJourneyTests`, `SettingsSearchJourneyTests`, `ShownotesHitTypesTests`, `ShownotesLinkActionsTests`, and the screen side of `ShownotesLifetimeTests`, `ShownotesRaceTests`, `FeedNavigationTests`, `PlayerShareTests` and the library and playback classes above; for `AppDelegate.swift` also `LaunchTests`, `InterfaceSettingsJourneyTests`, `NotificationsJourneyTests`, `NowPlayingJourneyTests` |
| **Test infrastructure** | `Tools/`, `TestSupport/Servers/`, the hub, `Tests/NotTennaPodCoreTests/LoopbackHTTPServer.swift`, `AppUITests/NavigationQueries.swift`, `FixtureRunGate.swift` and `OrientationGuard.swift`, the build files | `$test_infra` | the view suites that use it | `FixtureRunGateTests` and `SettlingTests` (the UI test target's own checks, no app); the journeys that use the changed fixture server, helper or launch argument; for `NavigationQueries.swift`, `FixtureRunGate.swift` or `OrientationGuard.swift`: one journey class at least (every journey uses them) |

Three class names are both a view suite and a journey class (`ArchivedFeedTests`, `FeedEpisodeSelectionTests`, `SearchFeedMenuTests`): in the View suites column they are `NotTennaPodViewTests/<name>`, in the Journeys column `NotTennaPodUITests/<name>`. The area filters, matched against `NotTennaPodCoreTests.<Suite>/<test>`:

```sh
library='\.(Library(DownloadTests|Kind|LocalFolder|MemoryBudget|Playback|Queue|Reader|Schema20|Screen|Search|Snapshot|StorageGrowth)|StandaloneSeam|VisibilityRule|Derived|EpisodeList(Action|Index|Keys|sTests)|Feed(Deletion|EpisodeFilter|LibraryChange|LibraryStore|ListAction|Statistics|Tags)|Queue|Statistics(Period|Reset)Tests|Subscription(Statistics|Tags)|AllEpisodesFilter|AutomaticDownloadKeyed|BulkEpisodeAction|ChunkedOrderedList|DownloadsList|EpisodeMediaDeletionTarget|EpisodeStateAction|FullReloadReference|HomeSections|KeyedReads|LargeLibraryScale|Playback(LibraryData|PersistenceOrder|PositionSave)|ProjectedTextChange|RefreshSharedReads|RemovedEpisodeEffects)'
sync_server='\.(Server|Protocol2|Parity|Contract|Canonical|FetchEpisodeIdentity|ObservationDifference|SQLiteWriteBudget|SyncLoadStarvation)'
sync_other='\.(Synchronization|Gpodder|Nextcloud)'
libraries='\.(Library(Keep|Registry|Startup|Switching|TransferOwnership|OwnedPaths|DownloadReuse|LocationLayout)|AccountPolicy|KeepPendingProbe|KeepSetAsideNotice|MissingLibraryNotice|SavedStateRecovery|UnreadableSettingsFile|SettingsFileNames|Converted(AccountPolicies|SetAsideSettings))'
downloads_refresh='\.(AutomaticDownload(Filter|Tests)|AuxiliaryNetwork|Background|CredentialOrigin|Download(Action|Coordinator|Diagnostic|Log|Network|Preference)|EpisodeDuplicate|EpisodeNotification|EqualTitleEpisodes|NewEpisodeNotification|Feed(Authentication|AutoDelete|Fetcher|Network|Pagination|PermanentRedirectFragment|PullRefresh|Refresh)|GlobalDownload|Local(ArtworkBookmark|EpisodeArtwork|EpisodeDeletion|FeedRefresh|FeedScanner|Folder|MIME)|ManualFeedRefresh|MediaDownload|MobileImage|NotificationsTests|PeriodicFeedRefresh|PodcastProxy|Proxy|RedirectingProxy|Refresh(Hold|LibraryWork|Memo|WorkerCold)|ServerLibraryFetch|SharedDownloadCancellation)'
feed_parser='\.(FeedParser|FeedValueParsing|HostileFeedCorpus|FeedFetchCharacterization|StandaloneParseUpgrade|ProtectedRowClassification|EligibilityEvidence)'
discovery_search='\.(AddPodcastDiscovery|ExternalEntry|FeedAddress|FeedInformation|FeedPreviewSubscription|OnlineSearchSession|PodcastSearch|ReleaseSchedule)'
local_metadata='\.(CodecLocalMetadata|EpisodeArtworkReader|ID3CommentReader|LocalMediaMetadata|LocalMetadataDate|LocalPendingMetadata|VorbisDescription)'
interchange='\.(Android(BackupRoundTrip|Database)|AutomaticDatabaseExport|DatabaseImportRecovery|ExportAttemptJournal|HTMLExportWriter|JavaCompatibility|LibraryExport|LibraryGateCancellation|NavigationCountersOracle|OPML|ServerExport)'
playback='\.(AAC|ADTS|AVPlayer|ApplicationPlayback|Audio(Reset|Session)|AuthenticatedPlayback|Buffered|Elementary|EmbeddedChapter|EncodedAudio|EpisodeChapter|FFmpeg|FeedVolume|HTTP|HLSRoute|Heard|HostileMedia|ID3Unsync|KeepSkipped|LargeID3|LocalMP3|LocalPlayback|MP3|MP4|Matroska|MediaStreaming|Native|NowPlayingButton|Ogg|Opus|PC|Paused|Playback|Prefixed|Progressive|Receiver|RemoteChapter|Routed|SampleBuffer|Shared(Streaming|MP3)|Silence|Sleep|Stream|Surround|Transcript|UnknownDuration|VolumeControlled)'
extensions='\.(PlayerWidget|ExtensionIdentifier)'
app_ui='\.(DialogAllocation|DownloadsSwipe|DrawerLayout|Episode(ActionModel|DetailActions|HeaderLayout|ListScrollPosition|MarkUndo|Menu|Pager|QueueUndo|RowAction|RowTests|ShareText|SwipeCoordinator|Website)|Feed(ArtworkBlur|FilterEditor|HeaderLayout|LogDetails|PlaybackSpeedDraft|SkipDraft|URLConfirmation)|InboxSwipePreferences|InterfaceSettings|Navigation(BackPolicy|Configuration|Customization|PreferenceStore)|PacedRefresh|Player(Layout|Overflow|SeekLayout)|SceneNavigationState|SettingsRootComposition|SettingsSearch|ShellLayout|Shownotes|Source(Dialog|Message)|Statistics(PeriodCaption|Tabs|TextFormatter)|SubscriptionDisplay|SwipeSettings|TimeDisplay|ToolbarLayout|TranscriptScroll|UsageSuggestion)'
test_infra='\.(HubProxySmoke|NotTennaPodNaming)'
```

Together the filters match every host suite; a few match a neighbour's suite too (`$sync_server` also `ServerLibraryFetchTests`, `$playback` also the three `Playback…` persistence suites of the library and `TranscriptScrollTests`), and the union selects each test once.

### Host suites in the view target

`NotTennaPodViewTests` compiles the host suites below alongside `AppTests/`. The groups identify the host copies to exclude from ordinary view selections. `iphone-host` runs only `ios_boundary_host` with short seeds when playback, media or networking changed. These thirteen suites exercise the public playback engine with login and proxy settings, audio sessions, system controls, sample buffers, routing, HTTP, parsing and video presentation on iOS. The remaining host cases run on the Mac. Video presentation runs with views when the layout run covers it.

```sh
# Engine-only: pure Swift parsing, policy and state, with fakes where the platform would be.
engine_only=(EncodedAudioQueueTests HTTPMediaByteRangesTests HTTPMediaRangeValidationTests MP3SourceTimelineTests MP3XingMetadataTests MP4GaplessMetadataTests PlaybackDisconnectPreferenceTests PlaybackHardwarePreferenceStoreTests PlaybackLoadControlTests PlaybackRecoveryControllerTests PlaybackTimelineResetTests PlayerOverflowTests RoutedPlaybackEngineTests SleepTimerTests TranscriptScrollTests)
# Platform-dependent, Apple media frameworks: AVFoundation, AudioToolbox and CoreMedia decoders, renderers, sample buffers and AVPlayer.
media=(AACDeterministicTests AACEditSequenceTests AACEmptyEditTests AACGaplessTests AACLocalSourceSelectionTests ADTSFormatChangeTests ADTSTruncationTests ApplicationPlaybackEngineTests ApplicationPlaybackSourceTests AuthenticatedPlaybackTests ElementaryIdentificationTests FFmpegBufferedSeekReferenceTests FFmpegMediaReaderTests FFmpegPlaybackMediaAdapterTests FFmpegPlaybackSourceTests HLSRouteTests HTTPCodecDemandTests HeardPlaybackRateTests LargeID3TagRoutingTests LocalMP3SourceTests MP3FormatChangeTests MP3LeadingMetadataTests MP3RequiredID3MetadataTests MP3SeekAdmissionTests MP4EditedStartupTests MP4StartupSourceTests MediaStreamingTimeoutTests NativeAACProfileTests NativeAudioIndexedPacketTests NativeAudioPacketProducerTests NativeAudioPlaybackSourceTests NativeAudioRecoveryTests NativeAudioRetainedSeekTests NativeAudioSourceTimelineTests NativeFLACLoadingTests NativeFLACSourceVariantsTests NativeIncrementalPCMDecoderTests NativeLocalAudioSourceTests NativeMP3LoadingTests NativeMP3LongSourceTests NativeMP3PCMDecoderTests NativeMP3PacketParserTests NativeMP3PlaybackSourceTests NativeMP4InputTests NativeMP4SourceTimelineTests NativePCMFileEndTests NativePCMFormatContinuityTests NativeStreamingRelayTests PCMDeferredRetryTests PCMDiscontinuityTests PCMFileRoutingTests PCMFiniteRetryTests PCMInputTimelineTests PCMLocalSourceSelectionTests PCMMP3RecoveryTests PCMNativeDeferredRetryTests PCMNativeRecoveryTests PCMParameterTransitionTests PCMPlaybackEngineTests PCMPlaybackFactoryTests PCMRecoveryFactoryTests PCMReferenceDecoderTests PCMRemoteRoutingTests PCMSourceResolutionTests PCMSourceRetryTests PCMVolumeRecoveryTests PausedHLSBufferingTests PlaybackCoordinatorTests PlaybackProcessedSelectionTests PlaybackRequestContextTests PlaybackResolvedSourceTests PlaybackSilenceFallbackTests PlaybackSourceIdentificationTests PlaybackSystemControlsTests PlaybackVideoCommandTests PlaybackVideoProcessingTests PlaybackVideoTimelineTests PlaybackVolumeTapTests PrefixedElementaryRouteTests ProgressiveStreamingRecoveryTests ProxyStreamingTests SampleBufferPCMOutputTests SampleBufferPlaybackSessionTests SharedMP3CacheTests SharedStreamingCacheTests SurroundDownmixTests UnknownDurationStreamingRecoveryTests VolumeControlledPCMTransportTests)
# Platform-dependent, networking: URLSession and CFNetwork through proxies and loopback servers, and iOS file protection.
network=(HTTPMemoryBackingTests HTTPRangeEndTests NativeRelayBodyTests PlaybackInputRecoveryTests PlaybackURLResolverTests ProxyMediaDownloadTests ProxyNetworkEnvironmentTests ProxyRecipientTests ReceiverNetworkRouteTests ReceiverStreamingRelayTests)
# Platform-dependent, Foundation: XMLParser, formatters and ICU, regular expressions, NotificationCenter delivery on the main queue.
foundation=(AudioSessionActivationControllerTests AudioSessionEventSourceTests FeedInformationLinksTests OPMLExportWriterTests OPMLImportTests OPMLReaderTests PlaybackApplicationPreferencesTests StatisticsTextFormatterTests TranscriptLoaderTests TranscriptTests)
# Device-dependent: UIKit and AVKit presentation, Picture in Picture. These also run on iPad and Duo.
device=(PlaybackVideoPresentationTests)
ios_boundary_host=(ApplicationPlaybackSourceTests AudioSessionActivationControllerTests AudioSessionEventSourceTests PlaybackSystemControlsTests SampleBufferPCMOutputTests SampleBufferPlaybackSessionTests NativeAACProfileTests PCMRemoteRoutingTests HLSRouteTests ProxyMediaDownloadTests HTTPMemoryBackingTests OPMLReaderTests PlaybackVideoPresentationTests)
```

The other host files in the target are helpers without tests (`LargeAndroidLibrary`, `PCIndexedMP3TailOracle`, `VolumeOracle`, `PCMTestFixture`, `PCMTestSources`, `PlaybackTestWaits`, `AACSeekOracle`, `PCNativeAACSeekDiagnostics`, `LoopbackHTTPServer`, `TestSeeds`). A host file added to the target gets its line here.

## Probe tests

Run only with the `NotTennaPodProbeTests` scheme. These experiments are excluded from the app, view-test and UI-journey schemes and are not among the suites that must pass. They test assumptions about Apple frameworks that an implementation choice depends on; a failed probe informs that choice and never justifies changing platform settings or dropping a requirement. The probe scheme has no fixture pre-action: start what a probe needs with `Tools/test-fixtures.sh start` first.

`ProxyProtocolProbeTests` and `ProxyStreamingProtocolProbeTests` perform real TLS HEAD and relay requests through the authenticated HTTP (18790) and SOCKS (18791) proxy fixture `TestSupport/Servers/serve-proxy-protocol-fixture.py`; the first also reaches a public HTTPS endpoint.

`BackgroundProxyProbeTests` downloads through the same proxy fixture with a background `URLSession` configured by `PodcastProxy.apply`: HTTP forward proxy, HTTPS through an authenticated CONNECT proxy and SOCKSv5; it also records that an HTTP proxy's 407 challenge is not offered to a background session's delegate.

## Acceptance runs

Acceptance A has three rows. `candidate` builds the pinned server with the pinned web client. `hub` runs the hub tests. `witness` checks a copy of the stopped journey server's data against those same pins. FULL includes these rows and uses the candidate for its host suites. To repeat A alone, set `NTP_HUB_RUN_DIR` to the hub folder saved by a previous `release --since <ref> --keep` or `full --keep` run. A missing, active or mismatched hub fails the witness.

The UI journeys and the iPhone's view tests run on the Simulator named by `NTP_ACCEPTANCE_IPHONE`, by default `NTP iPhone 1`, and the other two view destinations on `NTP_ACCEPTANCE_IPAD` and `NTP_ACCEPTANCE_DUO`, by default `NTP iPad` and `NTP Duo`; set them to the names of any iOS 27 Simulators you have, for example `NTP_ACCEPTANCE_IPHONE="iPhone 18 Pro Max" Tools/acceptance.sh medium`. The script never creates or renames a Simulator. `NTP_SERVER_CHECKOUT`, `NTP_WEB_CHECKOUT` (by default the sibling `NotTennaPod-Server` and `NotTennaPod-Web` checkouts) and `NTP_GO` (by default the server checkout's `.work/toolchains/go/bin/go`) select the checkouts and the Go toolchain; `Tools/checkouts.sh server|web|go` prints what every tool uses.

## Audio changes

A change to the audio output, transports, refill, queue depth, producers or speed processing needs two kinds of evidence ([AGENTS.md](../AGENTS.md)): `PCMRealTimeStarvationTests` must pass (the release check's quiet `audio` row, or `Tools/test-host.sh --filter PCMRealTimeStarvationTests` on a quiet Mac), and a person must listen on a real iPhone at 1.75× and 3×, seeking, with the screen in use and locked. The test plays a long episode from each packet producer, the MP3 (`LongMP3/`), the FLAC (`NativeBuffering/`) and the WebM Opus (`PacketProducer/long-opus.webm`), through the processed path into a muted transport at 1×, 1.75× and 3×, with the main thread blocked 400 ms of every second and every core loaded, and asserts that the renderer never runs out of audio and that the position advances at the selected speed. It is evidence about the pipeline's timing on the Mac, not about what is heard on a phone.

## Opt-in runs and overrides

These variables switch on runs that are off by default, or point a test at other inputs or outputs. Host suites read them from the environment. A UI journey or view test reads them from the test runner's environment: set them with a `TEST_RUNNER_` prefix on the `xcodebuild test` command (`TEST_RUNNER_HOME_SECTIONS_EXPECTED=<file> xcodebuild test …`), which `xcodebuild` passes to the runner without the prefix.

| Variable | Read by | Unset | Set |
| --- | --- | --- | --- |
| `NTP_SCALE=1` | The scale cases of `DerivedScaleTests`, `DerivedSequenceTests`, `KeyedReadsTests`, `LibraryMemoryBudgetTests`, `LibraryScreenBudgetTests`, `LibraryScreenModelEquivalenceTests`, `LibraryScreenOtherScreensTests`, `ProjectedTextChangeTests`, `RefreshWorkerColdTests`, `ServerChangeSetBudgetTests` and `ServerChangeSetScaleTests` | Ordinary sizes | Power-user libraries of 10,000 to 100,000 episodes. Use `-c release` for CPU and heap checks |
| `NTP_SEEDS=short` or `release` | The seeded and real-time suites listed under [the short seeds](#the-short-seeds) (`TestSeeds.swift`) | Every seed and case (FULL) | The short set (change and medium), plus witnesses and large libraries at release |
| `NTP_CHANGE_ORACLE=1` | The sync suites' stores (`ChangeSetOracle.swift`) | No oracle | Every transaction of the sync scenarios is checked against the change-set oracle |
| `NTP_SYNC_STARVATION[=<episodes>]` | `SyncLoadStarvationTests` | Not run | Runs at 1.75× on a quiet Mac. The value is the large podcast's episode count, 20,000 by default |
| `NTP_EXCHANGE_MEASURE[=<episodes>]` | `ServerExchangeMeasurementTests`, `ServerRecoveryMeasurementTests` | Not run | Measures large commits, the store's holds and playback-save latency (minutes long); the value is the large podcast's episode count, by default 20,000 for the exchange and 10,000 for recovery |
| `NTP_PRUNE_MEASURE=<episodes>` | `ServerPruneMeasurementTests` | Not run | Measures the phone's first pruning on the server's own floor at a library's size (26000: 70 podcasts of 375; 100000: 100 of 1,000), 80 % played: the archive's bytes before and after, the reconnection's time and peak footprint (minutes long) |
| `NTP_REFRESH_HOLD_TIMES=1` | `RefreshHoldBudgetTests` | Its work counters only | Also refreshes a copy of the library with playback saves every 5 ms around it, and prints the longest overlapping save (a sample, never a bound) |
| `NTP_SAVE_LATENCY=1` | `ServerPlaybackSaveLatencyTests.saveLatencyThroughAnEightHourOfflineSession` | Not run | Times every five-second save through eight hours of offline listening (a checkpoint export a minute, none accepted) and prints the medians and worst cases; minutes long, on a quiet Mac |
| `DATABASE_RESTORE_ORACLE_INPUT`, `DATABASE_RESTORE_ORACLE_OUTPUT` | `AndroidDatabaseRestoreTests.oracleHarnessExportsEveryInput` | Not run | Imports every `.db` in the input folder and writes, into the output folder, its re-export under the same name and `<name>.result.txt` (imported or rejected), for the `TestSupport/BackupChecker` round-trip checks |
| `DATABASE_BACKUP_KEEP=<file>` | `AndroidDatabaseBackupTests` | Nothing kept | Copies the written backup to that file, for an import on Android 3.12.1 |
| `NTP_INTEROP_OUT=<file>` | `LibraryExportTests.unitsBecomeStockRowsThatStockAndroidCountsLikeThePhone` | Nothing kept | Copies its export (statistics units written back as stock Android rows) to that file, for a check on the Android 3.12.1 emulator |
| `HTML_EXPORT_KEEP_DIR=<folder>` | `HTMLExportWriterTests` | Nothing kept | Writes each export that differs from its expected document into that existing folder (`<library>-feeds.html`, `<library>-favorites.html`) |
| `SUBSCRIPTION_TAGS_EXPORT_DIR=<folder>` | `SubscriptionTagsTests` | Nothing kept | Keeps each bulk edit's `BEFORE.db` and `AFTER.db` in a subfolder per case |
| `HOME_SECTIONS_EXPECTED=<file>`, `HOME_SECTIONS_DATABASE=<file>` | `HomeSectionsJourneyTests` | `TestSupport/Data/home-sections/expected/journey-rich.json` and `databases/rich.db` | Runs the journey on another Android database and its oracle output |
| `SUBSCRIPTIONS_EXPECTED=<file>`, `SUBSCRIPTIONS_DATABASE=<file>` | `SubscriptionsJourneyTests` | The expectations recorded in the test and `TestSupport/Data/subscriptions-screen/databases/mixed.db` | Runs the journey on another Android database and its oracle output |
| `QUEUE_SCENE_RESIZE_IN_MOUNTED_TESTS=1` | `QueueGestureTests.test09RTLLeadingHalfAndRotation` | Rotates the device | Stops before the device rotation, for the Duo, whose orientation request does not resize its scene; the view test `QueueInteractionViewTests.queueRTLRetainsOrderAndReachabilityAcrossDeliveredSceneResize` then supplies the real scene resize, so run it with the journey |
| `NTP_ELIGIBILITY_RECORD=1` | `EligibilityEvidenceTests.theReportersSelectionIsFrozen` | Compares the reporter's selection with the frozen one | Writes `Tests/NotTennaPodCoreTests/Fixtures/Eligibility/selection.json` from the reporter instead |
| `KEEP_LOCAL_EXPORTS=1` | Journeys that save into the Files storage | Their exports are removed when they end | Keeps them for an independent check (below) |

## The hub: lifecycle and evidence

The hub (`TestSupport/Servers/hub/`, described in [ARCHITECTURE](ARCHITECTURE.md#integration-acceptance-protocol-16)) runs the release candidate for the integration tests. Its ordinary lifecycle checks create one isolated run per test method. Cleanup is registered before construction, builds or readiness can fail. Restart, backup and witness checks seed their own account, populated library, queue, listening/history facts and sealed feed credentials.

Shutdown first refuses control arrivals, cancels waits, builds and administrative commands, and terminates owned Server output before joining startup/restart and in-flight control handlers. Publisher/proxy listener creation and stop share lifecycle locks. Web writes use cancellable nonblocking pipes. Actor groups and Playwright's separately detached browser groups have independent ownership receipts; an iOS-owned Node preload records detached browser launches and synchronizes the public ESM child-process exports. Every owned group must exit, including a wait after forced kill, before successful finalization. Child logs and events are finalized before a log-only snapshot is retained. A failed shutdown or snapshot preserves originals, records the primary failure separately and reports missing or possibly truncated evidence.

Evidence is unique per candidate and method/invocation:

- `.work/hub-evidence/<server>-<web>/<test>-<timestamp>-<unique>/private/`: complete allowlisted raw logs and the private receipt; directories are mode 0700 and files mode 0600.
- The sibling `shareable/`: filtered event fields and a receipt without free-form errors, request URLs, raw child output, credentials or personal paths.
- `.work/fixture-evidence/`: equivalent launcher snapshots after owned fixture groups exit. PID receipts include process birth identity; unknown/reused PIDs are refused and never signalled.

Snapshots never recursively copy server data, backup archives, setup codes, key bundles or passphrase inputs. An explicit witness command copies only a stopped synthetic data directory for its check. `--keep` keeps the original private run; otherwise successful finalization and retention precede disposable data removal. Retention is bounded to evidence file types, with no silent pruning of prior failure receipts. Delete ignored evidence explicitly once it is no longer needed.

`Tools/test-host.sh` and `Tools/sync-contract-vectors.sh` share a checkout-local file lock with `Tools/test-fixtures.sh`. The host wrapper restores exact `Package.resolved` bytes/mode or original absence after its child group has exited, including failure/cancellation. Host-launched Hubs also register detached child groups and pending terminal receipts outside the Swift command group. The wrapper checks their independent exits and terminal retention; a failed retention receipt with all writers exited still restores the original, preserves evidence and leaves a separate unfinished lease. If finalization cannot confirm exit, it preserves the original privately in `.work/validation/restore-pending-*` and fails without restoring while an unconfirmed writer may remain. Its group finalizer uses only the standard library, so isolated Tools copies remain self-contained. Fixture registrations represent active test/UI leases; unleased idle or unclassified PIDs are recorded in `.work/validation/lease-observation.json` and are not stopped or treated as heavy work. Guard nesting uses a verified inherited descriptor. A nested mutating command that lost its descriptor fails explicitly instead of deadlocking. The existing Foundation-launched `--check` host helper may verify its authenticated ancestor's still-held lock for a read-only check; mutation cannot use that branch.

The Hub runs only the current pinned Server/Web candidate. Public `/web/stop` stops the actor reversibly; the next Web command starts a new owned actor. Terminal Hub shutdown forbids resurrection. Detached build, Server, administrative and actor groups have private durable ownership receipts. Launcher stop succeeds only after every recorded group exits and the Hub hands off a successful terminal retention receipt; incomplete shutdown preserves logs and ownership receipts and fails explicitly.

A test registration remains active when its fixtures exit or crash. Its run must explicitly release it with `Tools/test-fixtures.sh stop <device-or-run-name>`; starting another run never silently removes registrations. The isolated vector-script test drops the outer checkout lock environment only for its disposable copy, whose distinct root acquires its own lock.

## Test data

Tests find all their inputs in the repository. Every input is synthetic, generated by the project, copied unchanged from AntennaPod (GPL-3.0, like this project) or produced by AntennaPod's own code; the sections below say which.

The generators run `ffmpeg`, `ffprobe`, `java` and `javac` from `PATH`; for the scripts that read them, `FFMPEG` and `FFPROBE` name other builds. The MP3 seek-marker and format-change generators take ffmpeg as an argument instead (`generate.py <ffmpeg> <empty output directory>`). Recorded commands in manifests and provenance files name the executables only; the recorded versions say which builds made the files.

### Map

Three kinds of evidence are kept apart: **runtime Android output** (made by AntennaPod or Media3 running on Android), **source-based oracles** (independent programs written from the pinned Android source, sharing no code with the app) and **synthetic inputs** (made by the project). Most of the programs that made these files are not in the repository and cannot be rerun from here. What a file records about its origin varies: some expected files name their oracle, some only the reference commit, some nothing; the consuming test's description says what its expectations come from.

| Folder | What it is | Kind | Used by |
| --- | --- | --- | --- |
| `TestSupport/Data/database-restore/` | Android backups ([below](#android-backups-testsupportdatadatabase-restore)); `android-3.12.1/first-journey-downloaded.db`, a database pulled from AntennaPod 3.12.1, is also the schema the backup writer must produce | Runtime Android output and synthetic | Restore, backup, export and recovery tests; `AndroidDatabaseBackupTests`; the database-import journey's Files seed (below) |
| `TestSupport/BackupChecker/` | `normalize.py` (the state Android 3.12.1 presents for a database, by its cursor semantics), `compare_roundtrip.py` (Android → iOS import → re-export), `compare_libraries.py` with `android_tie_order.json` (two exports of one library whose IDs differ, [below](#comparing-two-exports-compare_librariespy)), `check_edit_roundtrip.py` (edited on iOS, as Android would hold it), `android_statistics.py` and `navigation_counters.py` (Android's own SQL), `make_tie_fixture.py` (writes the tie fixture) | Source-based oracle, committed and runnable | `AndroidBackupRoundTripOracleTests`, `NavigationCountersOracleTests`, `LibraryExportTests`, the restore oracle harness ([overrides](#opt-in-runs-and-overrides)), `Tools/tests/test_compare_libraries.py`; NotTennaPod Server's export tests use a pinned copy |
| `TestSupport/Data/list-tie-order/` | `tie-fixture.db`: an Android 3.12.1 library whose every list has rows its ORDER BY leaves tied, written by `make_tie_fixture.py`; `android-3.12.1-order.json`: AntennaPod 3.12.1's order of each of its lists | Synthetic input; runtime Android output (Android 16 emulator) | `Tools/tests/test_compare_libraries.py` |
| `TestSupport/Data/episode-list-menus/`, `episode-pager/`, `home-sections/`, `queue-sort-clear/`, `statistics-tabs/`, `subscription-tags-bulk/`, `subscriptions-screen/`, `swipe-settings/` | Android-schema databases of synthetic libraries (and their inputs as JSON), with the expected lists, pages, sections, queues, statistics, tags, subscriptions and swipe settings | Synthetic inputs; expected files from source-based oracles, not committed. The episode-list, pager, Home, tags and subscriptions files name their oracle and reference commit; the queue and statistics files only the reference commit, the swipe-settings file its source pin | `EpisodeListsTests`, `EpisodePagerTests`, `HomeSectionsTests`, `QueueSortTests`, `StatisticsTabsTests`, `SubscriptionTagsTests`, `SubscriptionDisplayTests`, `SwipeSettingsTests`, their view tests and journeys |
| `TestSupport/Data/html-export/` | Android-schema databases and the expected HTML: `expected-escaped/` is the oracle's escaped output of Android 3.12.1's documents. `HTMLExportWriterTests` itself applies the NotTennaPod branding and two NULL adjustments (a NULL feed address written as `href=""`, a NULL-state feed kept in favorites) to the `missing` and `states` documents before comparing | Synthetic inputs; source-based oracle (not committed; described in the test) | `HTMLExportWriterTests` |
| `TestSupport/Data/background-work/` | Download-log retention, attempt-budget and transfer-assembly cases (with their reference commit) and the expected results | Source-based oracle (not committed; described in the test) | `BackgroundWorkTests` |
| `TestSupport/Data/interface-settings/`, `notifications-settings/`, `project-about/`, `settings-search/` | Expected settings screens, rows and search results. The notifications file records its reference commit, the settings-root and settings-search files their source files' hashes; the interface-settings file holds results only. The tests' descriptions add that settings search was cross-checked against lib.preferencesearch 2.7.3 and the 3.12.1 APK, and the settings root against an emulator capture | Source-based oracles (not committed) | `InterfaceSettingsTests`, `NotificationsTests`, `SettingsRootCompositionTests`, `SettingsSearchTests` and their view tests and journeys |
| `TestSupport/Data/add-podcast-discovery/` | Discovery inputs, pages and expectations ([below](#add-podcast-discovery-testsupportdataadd-podcast-discovery)) | Synthetic inputs; source-based oracle | `AddPodcastDiscoveryTests`, `AddPodcastJourneyTests` |
| `Tests/NotTennaPodCoreTests/Fixtures/LongMP3/` | 1,800 s of synthetic changing harmonics, 44.1 kHz mono MP3 (the FFmpeg command is in its manifest) | Synthetic | `PCMRealTimeStarvationTests`, `SyncLoadStarvationTests`, `NativeMP3LongSourceTests` |
| `Fixtures/MP4Gapless/`, `MP4EditedStartup/`, `AACEdits/`, `AACEmptyEdits/` | MP4 files rewritten from the `AACGapless/` encodes with gapless metadata and edit lists (forward, gaps, repeats, reverses, empty edits, clipped starts), and `android-report.json`: what Media3 1.10.0 played from each on an Android 16 emulator | Synthetic inputs (the rewriting script is not committed; manifests record sources and hashes); runtime Android output | `MP4GaplessMetadataTests`, `MP4ExactIntervalTests`, `MP4StartupSourceTests`, `MP4EditedStartupTests`, `AACEditSequenceTests`, `AACEmptyEditTests`, `AACLocalSourceSelectionTests` |
| `Fixtures/NativeMP4Timeline/`, `NativeFormatReference/` | MP4 timeline variants (edits, timescales, empty and priority tracks; their original is `StreamingFormats/tone-tail.m4a`) and MP4 extents, with Android 16 emulator reports of their durations and seekability | Synthetic inputs, committed (the programs that made them are not); runtime Android output | `NativeMP4SourceTimelineTests`, `MP4MediaTimescaleRouteTests`, `NativeAudioSourceTimelineTests`, `NativeAudioPacketProducerTests`, `NativeMP4InputTests` |
| `Fixtures/BufferedCodecReference/` | Android's decodes of the Ogg and WebM tones (16-bit PCM; the three Opus files decode to the same PCM, kept once as `tone-opus.ogg.s16`) and their buffer timeline | Runtime Android output | `FFmpegBufferedSeekReferenceTests` |
| `Fixtures/JavaHashOrder/` | `java-hash-order.json`: 57 puts of colliding feed URLs, the key order a default JDK `HashMap<String, Float>` gives them through its resizes and tree bins, the order AntennaPod's `CombinedSearcher.weightSearchResults` gives the same URLs, and the regime each step reached (read from the map's table); written by `JavaHashOrderOracle.java` beside it (its header comment gives the command) | Runtime JDK output (Temurin 21) | `JavaCompatibilityTests`, `AddPodcastDiscoveryTests` |
| `Fixtures/external-entry-oracle.json` | 95 address, subscription-link and shared-text cases with Android's outcome; for shared text also the iOS outcome (it opens the first link) | Source-based oracle (an independent Python probe of the pinned source, not committed) | `ExternalEntryTests` |

The sections below describe the other host fixtures and the UI journeys' fixtures.

### Feed parser vectors

`TestSupport/Contract/` holds byte-checked copies of NotTennaPod Server's shared contract vectors (`Tools/sync-contract-vectors.sh`, with `SHA256SUMS` and the server commit). The feed parser corpus and the expected outputs of Android AntennaPod 3.12.1's own parser are in `TestSupport/Contract/vectors/feeds/`; its `PROVENANCE.md` is generated with the corpus, copied with it and covered by `SHA256SUMS`, so it stays beside the files it describes. The library export's vectors (PROTOCOL §11.7) are in `TestSupport/Contract/vectors/export/`: `ServerExportVectorTests` applies each case's records to an empty server library, exports it with the phone's own exporter and compares the file with the server's through `compare_libraries.py` (only `never-dated` and a feed's last refresh attempt and its failure, the phone's own refreshes', left out), the export table row by row, and the OPML document byte for byte. The Android files the server's importer is tested with (`vectors/import/*.db`, `vectors/import-table/*.db`) are copied beside them: `ServerExportAgreementTests` imports each of them and the four libraries AntennaPod 3.12.1 made (`database-restore/android-3.12.1/`) on the pinned server, attaches a phone, and compares the phone's and the server's exports (`device-only` and `never-dated` left out, every list's order included; OPML byte for byte), also after listening, a statistics reset, a history removal and queue edits on the phone. In both, the order of rows Android leaves tied (equal dates, equal titles) is reported as a known issue rather than a failure: the server numbers such rows by its catalog order and creation rank, which the phone does not hold, and the phone writes them in the order its own lists show them.

### Host test fixtures

`Tests/NotTennaPodCoreTests/Fixtures/` holds the host tests' inputs. These fixtures come from the pinned Android source, Android runtime captures or independent generators, never from the Swift implementation. Oracles record original outputs at full precision; tests compare them at the precision a person would notice, exactly only for visible order, counters, text and data ([AGENTS.md](../AGENTS.md#the-goal)).

`release-schedule-oracle.json` contains 2100 predictions from the complete unchanged original ReleaseScheduleGuesser and DateUtils, including original real-world histories and synthetic five-zone/DST cases. It was generated by a Python probe script.

`feed-statistics-oracle.json` contains 1317 feed inputs and 7008 aggregate results from eight configurations of the original Java-constructed SQLite statistics query. It covers media/state/date boundaries and aggregate truncation and was generated by a Python probe script.

`feed-information-oracle.json` records 101 original description outputs and 118 funding lists from unchanged `HtmlToPlainText` and the original `FeedInfoFragment` funding block, with actual pinned Jsoup 1.15.1/Commons Lang 3.18.0. It was generated by a Python probe script.

`recycler-scroll-runtime.json` is an unchanged capture of 96 isolated Android RecyclerView 1.4.0 refresh layouts with source-aligned core/annotation versions and 20 settling frames. It records adapter positions, offsets, rows and attached-child geometry; it is not a whole feed-screen capture.

`queue-java.json` was generated by a shell script executing the original release 3.12.1 queue-placement calculator. It is not generated from the Swift implementation.

`synchronization-policy.json` records Android 3.12.1's `EpisodeActionFilter.getRemoteActionsOverridingLocalActions` (`net/sync/service`, commit `f8c641887e4677237b01b6e942ff8fe20fc8beec`, source SHA-256 `6e506bb90e4b83934a402957ee7613a2fc6b2f0714c6a56f92b0530dda3a109d`, both in the file) for one local and one remote action over the whole grid: the four kinds (NEW, DOWNLOAD, PLAY, DELETE) with five times (none, 0–3) on each side, 400 rows, 60 selected; `SynchronizationQueueTests` checks every row. To regenerate it, run that filter over the same grid. The file also notes two Android defects the app does not copy and tests on its own: a `NullPointerException` for an undated later local action, and Java `int` overflow of `position * 1000` (`positions`).

The matrix enumerates queue lengths 0 through 5, each entry without media / with idle media / with downloading media, every possible current item plus absent/missing/external playback, and the three deterministic placement modes. Random placement is tested separately for its inclusive range contract.

`HostileFeeds/` holds hand-written synthetic feed documents: malformed, truncated, wrongly encoded and hostile ones (external entities and DTDs, huge numbers, NUL bytes, other root elements). The same documents are in the feed parser corpus as `hostile-*.xml`, and their oracle is Android 3.12.1 itself on the emulator (`TestSupport/Contract/vectors/feeds/expected.jsonl`): `HostileFeedCorpusTests` checks each local document against its hash-bound corpus copy. `expected/mutations.jsonl` holds Android 3.12.1's own verdicts, from the emulator, on a seeded corpus `HostileFeedCorpusTests` derives from them: the same 750 documents are in the shared feed corpus as `mut-*.xml`, and each row is that corpus row's label, title and episode count (the test checks the two agree and that the corpus input is the one `SHA256SUMS` binds). Every library's parse reads all 750 as the device does.

`ParseUpgrade/` is the upgrade characterization of the switch to one feed parse (`StandaloneParseUpgradeTests`, `StandaloneParseUpgradeScenarioTests`, `StandaloneParseUpgradeLifecycleTests`): `documents/` are the feed documents, written as literal bytes by `make-documents.py` and bound by `SHA256SUMS` (`record*.xml`, what the earlier version subscribed to and loaded; the others, what each refresh serves); `library.json` and `files/` are a standalone library at schema 23 recorded from them by the version before every library parsed with one parse (its own feed parser, since removed, so they cannot be recorded again): every table's rows, records as their JSON text, the library folder's path as `$ROOT`, and the downloaded placeholder files; `device.jsonl` is Android 3.12.1's verdict on every document, from the emulator's `GoldenDeviceExportTest#exportFeeds` (NotTennaPod-Android at `dde0892ec`, AVD `Pixel_9_API_36`), without the run's header (the emulator's time zone and locale). The tests load the database and files without the app's code and take every expected value from `device.jsonl` or from the stored rows themselves.

`Eligibility/selection.json` is the eligibility reporter's frozen selection (`EligibilityEvidenceTests`): every selected corpus item title and HTML value input by ID, with the counts reconciled by the title's provenance; `NTP_ELIGIBILITY_RECORD=1` writes it.

**What the one-parse path checks.** Beside the upgrade tests (every expectation plain):
- **An early budget refusal does no work after it:** `FeedFetchCharacterizationTests.anEarlyBudgetRefusalDoesNoWorkAfterIt`, a server-library document over the depth budget in its first kilobyte followed by about 34 MB of well-formed items: the plain sentence, the XML reader stopping at the refusal's offset, the parse's work counter (the fetcher's test seam) at most the passes before the reader over the document, and the fetch faster than a full parse of the same items; `anEarlyBudgetRefusalIsNeverWordedFromTheTail` checks the wording.
- **Cancellation during the parse:** `cancellingDuringTheParseIsACancellation`, in both library kinds, cancels when the parse first asks whether to stop: a cancellation, never a location, the reader stopping there.
- **The standalone parse limit through the fetch:** `theStandaloneLimitDuringALargeMalformedParseIsTheTimeLimit` (an injected short limit) and `HostileFeedCorpusTests.parseStopsAtItsTimeLimit`; a server library's deadline, `theDeadlineDuringALargeMalformedParseIsTheTimeLimit`.
- **Eligibility:** `EligibilityEvidenceTests.theParityReaderReportsTheFrozenSelection` (the reader's `ParityItem.titleEligible` equals the frozen corpus selection, its rule-invariance the frozen HTML value inputs).

`ParityDatesGolden.json` is an unchanged copy of NotTennaPod Server's `internal/feed/testdata/dates_golden.json`, the server's date parser results that the phone's parity parse must match.

`OPMLFixtures/` holds OPML documents and `oracle.json`, the results of AntennaPod's unchanged reader with Android's own KXmlParser; NotTennaPod Server keeps an unchanged copy of the oracle and the supported cases' documents in `internal/importer/testdata/opml/`.

`Feeds/` contains all nine XML resources copied byte-for-byte from release 3.12.1 `parser/feed/src/test/resources/`. `FeedParserTests` adapts the assertions in the upstream `RssParserTest` and `AtomParserTest`, then adds source-derived scenarios. These expected values were not generated by the Swift parser. Copy equality was checked with `cmp` for every original file.

`duration-java.json` contains 1,463 cases generated by a shell script from the unchanged Java `DurationParser.java`. Inputs include the upstream examples, seconds −2 through 65 with seven fractional variants in seconds/minutes/hours forms, trailing colons, invalid values, signed/Unicode numbers, exponent/hex float forms, and overflow. The original algorithm runs directly on the Android Studio JDK; there are no Android stubs in this oracle.

`cover-oracle.json` contains 42 patterns generated by a Python tool. The tool extracts the palette, grey-shade method and drawing loop unchanged from the pinned `ui/glide/.../GenerativePlaceholderImageModelLoader.java`, retaining Java `String.hashCode` and `java.util.Random`. Minimal Canvas/Paint/filter stubs record drawing calls; they do not rasterize pixels or emulate Glide, gradients or JPEG encoding. Seven model strings (including the listening fixture URL, emoji, Japanese and composed/decomposed Unicode) run at six sizes, including a nonsquare size. Float coordinates/stroke widths are stored as signed IEEE bit patterns and colors/tints as unsigned ARGB integers. Source path/hash are inside the fixture. SHA-256: `16aa5afa1b87d60b29c5b0d38f80ed19421f36ed7832dc30439ed35777d7cd3b`. It covers the declared draw operations, not rasterized output.

`AACGapless/` holds three synthetic AAC-LC, HE-AAC and HE-AACv2 `.m4a` files from Apple's AAC encoder and Android's report on them (`android-report.json`). `manifest.json` also records the raw ADTS encodes made with them; those bytes are kept once, as `AACProfiles/lc-stereo.aac`, `he-stereo.aac` and `hev2-stereo.aac`.

`StreamingFormats/` contains eight synthetic tone encodings (WAV, M4A with and without a tail, ADTS, FLAC, Ogg Vorbis, Ogg Opus and WebM Opus) made with FFmpeg 8.1.2; its manifest records every command, the codec/container metadata and the hashes (the generating script is not committed). Apple's own parser and AVPlayer open all but the WebM (`StreamingFormatMatrixTests`); the app identifies WebM as Matroska first and plays it through the bundled decoder, which the ordinary playback tests cover (`BufferedPCMPlaybackEngineTests`, `PCMRemoteRoutingTests`). Native format detection and playback fixtures, not an Android runtime oracle. `StreamedBufferedStartupTests` repeats the Ogg tones' audio pages into ten- and twenty-five-minute episodes at run time (`OggRepetition`), so a streamed start can be told from reading the whole file without a large fixture.

`StreamingHLS/` is an AAC packet-preserving HLS remux of `StreamingFormats/tone.m4a`, generated with FFmpeg 8.1.2. Its manifest records the source hash, exact remux options and every playlist/segment hash. It tests native playlist playback and source routing for conventional and misleading URL extensions, including seek/rate/play intent kept across routing; it is not an Android runtime oracle.

`stream-loading-oracle.json` was generated by a Python probe from original Media3 1.10.0 method bodies and active AntennaPod 3.12.1 player configuration. It contains 2880 loading/start, 168 retry and 16 recovery cases, including nested causes, time/size boundaries, prior loading state and unknown-length/duration variants. These are policy comparisons with recording stubs, not Android network/cache/runtime evidence.

`vorbis-descriptions-oracle.json` contains 316 cases from complete unchanged original Vorbis reader classes, with separate retained crash/empty-page defect results. `VorbisDescriptions/` contains three unchanged original test media files. These binary fixtures also support the separate native metadata capability experiment; that experiment is not complete provider/UI parity.

`local-metadata-dates-oracle.json` records 222 original Java conversions from the unchanged LocalFeedUpdater date block and complete DateUtils with pinned Commons Lang 3.18.0. Swift comparisons retain source behavior except the encoded-instant corruption, whose corrected expectations come from original dashed equivalents. `local-metadata-native-oracle.json` joins ten actual Android callback observations to independently extracted image hashes; the builder verifies media hashes and excludes inconclusive descriptor rows.

`episode-artwork-oracle.json` retains 216 unchanged original image-priority cases and two stale-presence merge reproductions. It was generated reproducibly by a Python probe. The iOS test target bundles an unchanged `auphonic.ogg` to verify actual codec artwork after import/reopen.

`lazy-artwork-oracle.json` retains 108 cases from unchanged original lazy/check/availability/downloaded methods with a counted native adapter. It records cached flags and lookup decisions rather than actual native file reads. It was generated reproducibly by a Python probe; actual media, persistence and iOS discovery are verified separately.

`feed-header-capture.json` contains seven header rectangles extracted from the hash-verified original Android first-journey 07-subscribed capture. It supplies Android's measured text heights and bounds as layout reference, not a pixel target for UIKit.

`feed-filter-oracle.json` retains 753 unchanged original per-feed SQL queries, 1008 episode states and 759,024 bit-packed decisions. It was generated by a Python probe that executes unchanged Java classes in a disposable directory and their resulting queries in SQLite, not the separate in-memory matcher.

`statistics-format-runtime.json` contains 825 original APK/Android formatter results (345 durations, 345 file sizes, 135 dates). The shared host/iOS formatter tests compare 820 unchanged results and separately verify prevention of the five signed-overflow observations.

`dialog-allocation-runtime.json` contains 240 extracted Material 1.12.0/AppCompat 1.7.1 dependency measurements. 192 non-overflow rows supply intrinsic-size inputs and panel/body/action outputs; 48 source overflow rows are recorded but not reproduced. Generated by a Python extraction script. This isolates allocation and does not establish typography, original app journeys or gesture parity.

`feed-tag-order.json` is the 260-case API 36 ART corpus generated by a Java probe: initial, saved, same-screen and fresh-load tag ordering, including root/default, UTF16, capacity and collision-tree cases.

`StreamingHLSAES/` encrypts the five existing `StreamingHLS` AAC transport-stream segments with AES-128-CBC/PKCS7, per-segment explicit IVs and two deterministic fixture keys, then concatenates them for byte-range delivery. The multivariant master and imported URI variable test nested routing; rotation tests both key recipients. `manifest.json` records the OpenSSL version, all input/output hashes, offsets and the decrypted-byte check. This is a native transport fixture, not Android runtime acceptance.

`playback-unknown-duration.mp3` is the packet-preserving no-Xing remux used by the original selected-player deferred-retry probe. All 1150 audio packet payloads match `playback-30sec.mp3`.

`playback-vbr-stereo.mp3` is a deterministic 0.7 s 48 kHz stereo chirp encoded with libmp3lame VBR; the two channels differ. It extends incremental MP3 decoding/padding checks beyond the mono CBR fixture. `playback-vbr-low-rate.mp3` is the 22.05 kHz mono counterpart: Apple omits its declared padding, which a bounded source-based Xing fallback corrects.

`playback-indexed-vbr-stereo.mp3` and `playback-indexed-vbr-low-rate.mp3` are deterministic 30-second chirps for range-source seeking. Their longer encoded streams separate the initial withheld prefix from the 20-second target. Generation uses the same FFmpeg/libmp3lame and metadata flags as the short VBR fixtures, with duration 30 and chirp coefficients 7/9. They check that audio after a seek is complete, with native preroll, approximate time origins and final padding.

`playback-indexed-mllt-stereo-v3.mp3` and `playback-indexed-mllt-stereo-v4.mp3` add valid per-packet MLLT references to the 30-second VBR stereo fixture. The generator reads packet sizes independently with ffprobe, preserves the audio bytes and exercises actual FF/00 escapes at the tag/frame level. Both contain 1252 references with a 30024 ms source duration.

`playback-indexed-vbri-9.mp3` and `playback-indexed-vbri-3.mp3` replace that stereo fixture's non-audio metadata frame with valid VBRI tables over unchanged MPEG audio. These are constructed fixtures, not Fraunhofer encoder output. Their 9-entry and 3-entry tables include a 69,672-byte segment, exercising seeking across a bounded preview window.

`MP3SeekMarkers/` contains five six-second synthetic MP3s covering MPEG-1, 2 and 2.5 layer III: 8 kHz and 16 kHz mono CBR, 22.05 kHz and 44.1 kHz stereo VBR (nearly every frame borrows from the bit reservoir) and 48 kHz mono CBR, each with a Xing/Info header and LAME encoder delay/padding. `generate.py` made them with FFmpeg 9.0.2/libmp3lame and refuses to replace files; `manifest.json` records the commands, hashes, frame sizes, encoder delay/padding and reservoir use. The signal is a chirp plus seeded low-passed noise, different on each stereo channel, so any 50 ms of decoded audio occurs once. `MP3SeekAdmissionTests` uses them to check that a seek starts at the first whole MPEG frame at or after the target (Media3 drops whole codec buffers before the target), and where that audio really is. Synthetic signals, not an Android runtime oracle.

`MP3FormatChanges/` contains MP3s that change format mid-file, like a show with a spliced ad. `dai_mono.mp3` (stereo show, mono ad), `dai_48k.mp3` (44.1 kHz show, 48 kHz ad) and `dai_monoshow_stereoad.mp3` (mono show, stereo ad) are 10 s of synthetic speech, a 5 s tone ad and 10 s more speech, without Xing frames (made by `SyntheticSpeech/make-speech-fixtures.sh`, see below). `stereo-mono-stereo.mp3`, `mono-stereo-mono.mp3`, `low-high-low.mp3` (22.05 kHz MPEG-2 show, 48 kHz ad) and `high-low-high.mp3` (48 kHz stereo show, 16 kHz mono ad) join three independently encoded segments whose every channel carries its own tone, shaped by a slow envelope and seeded noise. `converted-chain.mp3` joins six segments in five formats (44.1 kHz stereo, then 48 kHz stereo, 48 kHz mono, 22.05 kHz mono and 16 kHz mono converted in a row, then 44.1 kHz stereo); each is quiet seeded noise with 2 kHz marker bursts 60 ms after its start and 40 ms before its end, so every segment's position, including its last moments, can be measured. `generate.py` made them with FFmpeg 9.0.2/libmp3lame and copies the three speech files; it refuses to replace files, and `manifest.json` records commands, hashes and each segment's byte range, MPEG frames, rate, channels and tones. `MP3FormatChangeTests` decodes each segment on its own with the test's own converter as the reference. Synthetic signals, not an Android runtime oracle.

`LongNativeFormats/` contains 368-second 48 kHz mono synthetic ADTS, fast/tail-M4A and FLAC fixtures generated by a Python script. Its manifest records commands, encoder version, metadata and hashes; generation refuses to replace existing fixtures. They exercise native index acquisition and seeking into the six-minute tail.

`HeardRate/` contains synthetic signals that name their own content time, generated by a Python script with FFmpeg 8.1.2 (manifest: commands, hashes, marker definitions; the generator refuses to replace them). `ticks.mp3` (44.1 kHz mono), `ticks.aac` (ADTS, 48 kHz mono) and `ticks.m4a` (44.1 kHz stereo) are 30 s of 60 ms tone bursts every 0.2 s, burst i at 300 Hz + 25 Hz × i, `ticks.mov` is `ticks.m4a`'s AAC remuxed into QuickTime (`ftyp qt  `, FFmpeg 9.0.2, recorded in the manifest), and `ticks.flac` (FLAC) and `ticks.opus` (Ogg Opus, 64 kbit/s) are the same signal at 48 kHz mono, encoded with FFmpeg 9.0.2 (recorded in the manifest); `gaps.mp3` is 12.7 s of a rising tone (200 Hz + 100 Hz/s × t) in five "speech" windows with 61 % digital silence between them. `HeardPlaybackRateTests` reads them back from the PCM handed to the renderer to measure the speed heard and what skip-silence removes. Synthetic test signals, not an Android runtime oracle; the expectations come from Android's player settings.

`QuickTime/tone.mov` is a synthetic 4 s mono 44.1 kHz 440 Hz tone in QuickTime (`ftyp qt  `, AAC), made with FFmpeg 9.0.2 (`-f lavfi -i sine=frequency=440:sample_rate=44100:duration=4 -map_metadata -1 -ac 1 -fflags +bitexact -flags:a +bitexact -c:a aac -b:a 64k -f mov -movflags +faststart`; SHA-256 `b6b9903eb4b7aaf4d8ef2fba6d7414dad0d0b78d3632ad32cd8409f588d01625`). `StreamedQuickTimeRouteTests` plays it, and the same bytes with the first box renamed `free` as an older QuickTime writer leaves them, downloaded and streamed; `StreamingAudioTypeDetectorTests` identifies both.

`FLACVariants/` contains two lossless variable-block versions of the existing eight-second FLAC tone, with 1024/2048/4096-sample blocks and a 3072-sample final block, with and without a seek table. The generator refuses an existing destination, preserves encoded subframes, rewrites RFC 9639 headers/CRCs, and checks every packet position/duration and the decoded audio against the source with FFmpeg/ffprobe. Its manifest records hashes and all 188 packet positions. The original Media3 extractor was also run on these files in a seek probe. They exercise the native zero-frame-count/capacity adapter and seeking with and without an index.

`PlaybackDecoder/dai_adts_mono.aac` and `PlaybackDecoder/dai_adts_48k.aac` (`SyntheticSpeech/make-speech-fixtures.sh`, FFmpeg's AAC encoder) are 10 s of 44.1 kHz stereo synthetic speech, a 5 s inserted "ad" (a 440 Hz mono tone at 44.1 kHz, or a 660 Hz stereo tone at 48 kHz), then 10 s more speech, concatenated as raw ADTS. With `changing.aac` they exercise ADTS whose decoder configuration changes mid-stream. `derive-fixtures.py` makes `changing.aac` and `changing-video.ts` by joining two one-second encodes each; its `manifest.json` lists those intermediate `part-*` files, which are not kept. `PlaybackDecoder/stereo-markers-mono-ad.aac` (`make-stereo-markers.sh`, FFmpeg 9.0.2) is 2 s of 44.1 kHz stereo with a 440 Hz left and a 660 Hz right marker, a 1 s mono 1000 Hz ad and the same 2 s again. SHA-256 `6909d1adc7bef420007ecd8b1b3db9cc96abd0f21a56f857e20c9b5c3aafbcfd` (mono) and `585440f5d7ded3023a85af795b470cb2a0dbcbc63ec665d73820e818bd83213d` (48k).

`Surround/` holds multichannel fixtures for stereo playback of surround audio. `labelled-5.1.m4a` (AAC-LC), `labelled-5.1.aac` (the same AAC as ADTS), `labelled-5.1.flac`, `labelled-5.1.opus` and `labelled-7.1.opus` give every channel its own one-second sine (FC 300, FL 500, FR 700, LFE 60, BL 1100, BR 1300 Hz; 7.1 adds SL 1700, SR 1900 Hz), made by `make-surround.sh` with FFmpeg 9.0.2. The same script makes `layout-change-6ch.aac`: raw ADTS with six channels throughout whose layout changes after one second, from 5.1 (a 500 Hz tone on back-left only) to hexagonal (FL FR FC BL BR BC, written with a PCE; a 700 Hz tone on back-centre only). `surround.m4a` and `surround.opus` (`SyntheticSpeech/make-speech-fixtures.sh`) are 20 s of synthetic speech on the centre channel only, with a quiet 220 Hz tone on front left and right.

`SyntheticSpeech/` makes the seven fixtures with speech in them: the three spliced MP3 shows, the two spliced ADTS shows and the two centre-dialogue surround files. `generate_speech.py` writes 53.7 s of speech-like sound that is entirely synthetic, from a fixed seed and the Python standard library: formant-synthesized syllables (a glottal pulse train at about 100–190 Hz, falling across each phrase and rising on stressed syllables, through five formant resonators gliding between seven vowel targets, with plosive bursts, fricative noise and short releases), word gaps and phrase pauses of 0.6–8.3 s, over a seeded room-noise floor of about −66 dBFS; RMS −20 dBFS, peaks at −2 dBFS. It is no recording and no voice, and it says nothing. `make-speech-fixtures.sh` cuts and encodes it with FFmpeg 9.0.2: the first and second 10 s around 5 s ads (−6 dB sines: 440 Hz mono and 660 Hz stereo at 48 kHz for the stereo shows, 440 Hz stereo for the mono show), and the first 20 s on the centre of a 5.1 mix. The script prints the files' SHA-256; `MP3FormatChanges/manifest.json` records the MP3s and the ADTS hashes are above. SHA-256 of the speech `22dc75b9ca5dfa4780eb7eb3cd4f3da477aa261356dc586e5fc22c90b26f38c4`, `surround.m4a` `6880b078a737f452ccf818a6abc2bf1e415f208ff201e4fe5f1ed9925771fe16` and `surround.opus` `ab2d40e3b27b952362cba7b61c528bdc68ae158ddd46e19ce050bd5ae60bb8db`; two runs give the same bytes.

`NativeBuffering/` contains an 1800-second 48 kHz mono FLAC generated by a Python script that refuses replacement. The 23,638,580-byte file exceeds the default encoded-audio budget; its manifest records the generation arguments, the file's and the decoded audio's SHA-256, its frames and its 18750 packets. It exercises default-budget suspension/refill, the five-minute back buffer, seeks within buffered audio and HTTP recovery, and is the FLAC episode of `PCMRealTimeStarvationTests`.

`OPMLExportFixtures/` was generated by a JVM probe from AntennaPod 3.12.1's unchanged OpmlWriter and cached upstream KXml2 2.3.0; `provenance.json` there records the commands and adapters. Raw OPML is the independent writer output; `cases.json` retains the exact inputs and externally parsed attributes. The date is the actual isolated JVM source write time in Asia/Kathmandu. No Android runtime or provider verification is implied.

#### Sleep timer

`sleep-timer-oracle.json` was generated by a Python probe from eight unchanged AntennaPod 3.12.1 timer/preference/event/value classes. It records 1024 timer steps and all 576 automatic hour ranges. Android services, vibration and shake detection are recording stubs; a package-local Java `System` supplies a controlled wall clock. This is original-code behavior evidence, not Android device execution.

`transcript-oracle.json` contains 87 deterministic JSON/VTT/SRT inputs executed against unchanged AntennaPod 3.12.1 parser/model classes by a Python probe. It records parsed segments/speakers, empty results and thrown exceptions. Four explicitly marked cases test prevention of three parser exceptions and SRT body truncation after a second colon; ordinary expectations remain the original output.

`transcript-scroll-ordinary.json` and `transcript-scroll-tall.json` retain ten Android API 36 RecyclerView 1.4.0 trajectories from the unchanged release transcript scroll method. They are framework/runtime evidence, not original-app motion recordings.

#### Player chapters

`player-chapter-policy-oracle.json` retains Android API 36 results for 512 merge cases, 44 current-chapter selections, 105 previous/next controls and 30 parser documents from the pinned 3.12.1 app. Cover methods are mechanically extracted unchanged into a collaborator harness; merge, selection and JSON parsing invoke app classes.

`EmbeddedChapters/` contains 43 generated ID3v2.3/v2.4, Ogg Vorbis/Opus and Nero fixtures plus 7 unchanged original encoder files. Its manifest records each byte count/hash/source; the generator refuses to replace changed fixture bytes. Android readers/ChapterUtils produce the 50-case oracle, including image-range hashes. The two distinct-ID collision cases keep the original nil/error result and have separate native defect-prevention assertions; the other 48 require the original output.

`now-playing-oracle.json` is the output of a Python oracle script run on the pinned Android source: "Set notification buttons" ids, default, dialog order and labels, the exactly-two rule and error text, Media3 button order, and the iOS subset and command table.

### Android backups (`TestSupport/Data/database-restore/`)

Synthetic test libraries; their feeds point at local fixture servers or `example.invalid`. NotTennaPod Server keeps unchanged copies of the first four groups below in `internal/importer/androiddb/testdata/`; `gap-data/` is this app's counter-test data.

- `android-3.12.1/`: libraries made by AntennaPod 3.12.1 on the Android emulator.
- `older-versions/`: backups generated from the table definitions of older AntennaPod releases (`PodDBAdapter` at the release named in each file name, 0.8 to 3.8.0), and `v3110000-edges.db`, edge values in the 3.12.1 schema that Android never writes (`AndroidDatabaseRestoreTests.edgeValuesImportAsAndroidReadsThem` and `AndroidBackupRoundTripOracleTests.edgeValuesComeBackWithOnlyTheirDocumentedDifferences` read a copy with one reason-22 download-log row added, so this file's bytes stay as the server copies them).
- `android-3.12.1-upgraded/`: the same older files after AntennaPod 3.12.1 itself upgraded them (the oracle for the ported upgrader).
- `invalid/`: files the import must refuse, each with the message `AndroidDatabaseRestoreTests.invalidBackupsAreRefusedWithSourceStyleMessages` expects; `invalid.json` records what Android does with each.
- `gap-data/`: `counter-states.db`, an Android 3.12.1 library with NEW episodes in subscribed, archived and preview feeds; `counter-actions.json`, the actions taken on it (the last two download a subscribed episode and mark it played, so both downloaded counter settings have a positive state); and `counter-expected.json`, Android's own counter SQL run after each action by `navigation_counters.py` (`NavigationCountersOracleTests`, and `NavigationCountersViewTests` for the first seven actions).

### Comparing two exports (`compare_libraries.py`)

`TestSupport/BackupChecker/compare_libraries.py` compares two Android databases as the same library when their IDs differ: the phone's export, the server's export and a source Android file number feeds, items and media differently. Its docstring is the reference; in short:

- **Roles, for every file.** `--left-roles FILE` or `--left-android-made`, and the same for the right file; a missing roles argument is an error (exit 2). A sidecar, written by the exporter that made the file, lists every `FeedItems.id` once as `episode` or `unit` (a unit names its episode) and may mark an episode `never_dated`. `--…-android-made` declares a library Android made itself, every row an episode. A file Android pulled after importing one of our exports takes that export's sidecar, because Android's import copies the file whole.
- **Values.** Both files are normalized with `normalize.py`; feeds are labelled by download URL and items by (feed, role, item identifier, media URL, date, title), equal labels counted as a multiset, and every field compared with each ID replaced by the label it points to. Where several rows share a label, a reference to one of them (a queue entry, a unit's episode, a download-log entry, a list position) also names that row's values, so a queued row cannot trade places with its unqueued twin. An item's second and later `FeedMedia` rows, which Android's statistics add up although its screens show the first, are compared too.
- **Order.** Each Android 3.12.1 list query runs verbatim on both files: the feed list, each podcast's episodes with its own filter and sort order, Episodes, Inbox, Favourites, Downloads, History and the queue. Rows the ORDER BY leaves tied are ordered by that query's entry in `android_tie_order.json`, never by the local SQLite's plan, and the ordered lists must be equal. A swap of two tied items' IDs therefore fails although every value is equal.
- **Named ignore sets only:** `device-only` (what a device keeps for itself, listed in the docstring; each podcast's episode list then uses Android's default filter and sort order on both sides), `D1` (FeedMedia download state; a list filtered by download state, Downloads or a podcast's, then runs without that one condition on both sides, keeping its sort order and other conditions), `ids` (accepted, changes nothing: raw IDs are always relabelled) and `never-dated` (the date of an episode its feed never dated, on rows both sidecars mark; each exporter writes the date it first saw such an episode). No set covers order or roles. Beside `never-dated`, the one other documented difference between the phone's and the server's export of one library is the order of rows Android leaves tied: the server numbers them by its catalog order and creation rank, which the phone does not hold, and the phone by the order its lists show; the export tests report it as a known issue, never through an ignore set.

**The tie order is Android's.** SQLite's tie order follows each query's plan, so each list has its own entry in `android_tie_order.json`: its source, ORDER BY and completion. `TestSupport/Data/list-tie-order/android-3.12.1-order.json` is AntennaPod 3.12.1's own order of the tie fixture's lists (`{"lists": {"<list name>": [ids…]}}`, the names `compare_libraries.list_queries` gives; feed IDs for the feed list, item IDs otherwise), recorded on the Android 16 emulator: the fixture imported through Settings → Database import, then NotTennaPod-Android's test-only exporter `ListOrderExportTest` ran each list's `DBReader` call. A `verified` entry names that evidence, and `test_compare_libraries.py` requires its order of the fixture to equal Android's: the feed list completes ties by feed ID, a podcast's episodes, Inbox and Favourites by item ID ascending, Downloads by item ID descending, Episodes by feed ID and then item ID, and History by media ID. The last two aren't functions of the item ID alone, but of IDs both exporters assign in rank order (each episode's media ID equals its item ID), so an export fixes them. To record again (for a new AntennaPod release): import the fixture into that release, run `ListOrderExportTest` with the `ntpListOrderOut` argument, pull the file it writes into the app's external files folder, and compare.

**The server's copy.** NotTennaPod Server's export tests run an unchanged copy of `compare_libraries.py` with what it imports (`normalize.py`, `compare_roundtrip.py`) and `android_tie_order.json`. The copy names the commit of this repository it was taken from and the SHA-256 of each file, and changes only by copying again from a later commit, as the server's Android backup fixtures are copied from `TestSupport/Data/database-restore/`.

### Synchronization fixture servers

`TestSupport/Servers/serve-synchronization-fixture.py` (a gpodder.net-compatible account) and `serve-nextcloud-fixture.py` (Nextcloud Login Flow v2 and the gpoddersync provider) serve synthetic accounts on loopback, with the fixed password `fixture-password`; nothing in them comes from a real account.

### View test fixtures

The show-notes view tests (`ShownotesSubresourceTests`) load the notes and their subresources from an HTTPS server on 127.0.0.1 (`AppTests/ShownotesFixtureServer.swift`), as a publisher's are. Its certificates are not in the repository: the `NotTennaPodViewTests` scheme's test pre-action runs `Tools/shownotes-tls-fixture.sh`, which makes two fresh self-signed certificates for 127.0.0.1 into the ignored `.work/test-fixtures/shownotes-tls/` (it can also be run by hand). Nothing is added to a trust store: a Debug-only hook in the notes trusts exactly the `trusted` certificate's SHA-256 fingerprint, and `other` is the control a test expects to be rejected.

### UI journey fixtures

Run `Tools/simulators.sh` once on the Mac. It clones a shut-down test iPhone with Files storage already prepared into `NTP iPhone 1` through `NTP iPhone 4`. Choose the source with `--iphone <name-or-identifier>` if several exist. It also creates `NTP iPad` and `NTP Duo` for views, using the newest matching models and runtimes. The view row builds once and runs each destination’s tests serially. The iPad and Duo can run the [layout suites](#ipad-and-duo-layout-suites) beside the iPhone.

`Tools/acceptance.sh full --only journeys` builds once. `Tools/journey-lanes.py` assigns journeys to iPhones by the estimates in [journey-seconds.txt](../Tools/journey-seconds.txt). Update that table when adding or removing a class. Only the long `ServerSynchronizationJourneyTests` class splits by method. Each method starts with its own account and library. The hub smoke and the three compaction methods stay on the first iPhone so the witness checks a stopped store with compacted history. The OPML import also stays there to preserve the feed URLs in the document. Use `NTP_JOURNEY_LANES=1` for the serial fallback, or 2, 3 or 4 for parallel runs. The shared runner named by `NTP_RUNNER` reserves the selected Simulators together and holds the fixture ports for the run.

Each lane gets separate build products, results, Files storage and mutable servers. [fixture_ports.py](../TestSupport/Servers/fixture_ports.py) assigns the ports and the launcher puts them in the run receipt. Only the read-only listening and discovery servers are shared. Lane 1 uses the serial paths below and retains the witness hub when requested. Other lanes that run sync start separate disposable hubs, including their own fault proxy, clock, publisher and data. They use `.work/test-fixtures/lane-<number>/` for their logs, receipts and server state.

The UI journeys' fixture servers (`TestSupport/Servers/`) start from the NotTennaPod scheme's test pre-action (`Tools/test-fixtures.sh`) and serve the media in `TestSupport/Media/` and `AppUITests/Fixtures/` (served from the Mac; the UI test bundle does not carry them). Xcode ignores a pre-action's exit status, so the bundle checks before any test that the fixtures started for its own run (`AppUITests/FixtureRunGate.swift`). The run is named by the command that runs xcodebuild, a new value for every invocation: `TEST_RUNNER_NTP_FIXTURE_RUN=$(uuidgen) xcodebuild test …` (or `test-without-building`). The pre-action inherits it, and xcodebuild hands it to the test runner as `NTP_FIXTURE_RUN`, so the bundle learns its run from its own environment, not from a file another run could have left. The pre-action removes any earlier receipt for its Simulator, refuses a run without a value or with one already used on that Simulator (`.work/test-fixtures/runs/<Simulator>.used`), and passes the run and its own parent process (the invocation's xcodebuild) to the launcher, which publishes `<Simulator>.receipt.json` (this checkout, this Simulator, this run, seeded, and that process by ID and start time) only once every server listens and the Files storage is seeded, and removes it when a start fails or a run stops. The bundle admits the run only when the receipt names its run, checkout and Simulator, is seeded, and its process still runs with the recorded start time; otherwise every test fails at once with the reason and the end of `.work/test-fixtures/pre-action.log`, no journey body runs and xcodebuild exits non-zero. So journeys run from `xcodebuild test` and `test-without-building` with the value (as above, and in `Tools/acceptance.sh`), and not from Xcode's Test action, a command without the value, or `-xctestrun` without the scheme's pre-action.

#### Controlled listening (`TestSupport/Media/listening/`)

`feed.xml` is synthetic project-owned test data with two episodes, stable identifiers, fixed publication dates, HTML shownotes, no artwork and 30-second enclosure durations. The two enclosure URLs share the same audio bytes but keep different URL identities.

`navigation.xml` adds forty stable synthetic episodes for feed scrolling and Back navigation, using the same media bytes with distinct enclosure URLs.

`30sec.mp3` is copied unchanged from release 3.12.1 `app/src/androidTest/assets/30sec.mp3`, commit `f8c641887e4677237b01b6e942ff8fe20fc8beec`, SHA-256 `93209db68e1db6c3fed062b8ae530e1d00eb50d42b8d46e3da72b725ae211271`. Upstream's GPL-3.0 license applies (see [LICENSE](../LICENSE)). Android reports about 30.04 s for it (30,040 ms after playback, 30,041 ms from `MediaMetadataRetriever`), although the feed declares 30,000 ms; AVFoundation's asset duration reports 30,000 ms.

`TestSupport/Servers/serve-listening-fixture.py` serves this directory on 127.0.0.1:18765, together with the refresh route (`/feed.xml?edited=1`) and the online-search routes (`/directory/*`, `/online-feed.xml`). `Tools/test-fixtures.sh` starts it from the NotTennaPod scheme's test pre-action. By hand, from the workspace root:

```sh
python3 -u TestSupport/Servers/serve-listening-fixture.py
```

For an Android emulator, map the same port with `adb reverse tcp:18765 tcp:18765` and add `http://127.0.0.1:18765/feed.xml` through the RSS dialog. The iOS Simulator reaches the host's loopback address directly.

This server supports full-file downloads only, not ranges, resume, throttling, errors or authentication; those have dedicated fixture servers.

`transcript-feed.xml` and `transcript.json` are synthetic fixtures for player overflow/transcripts: the same 30-second MP3, a website and social URL under reserved `example.invalid`, and six five-second JSON transcript entries with two speakers. The enclosure length is 120017 bytes. Android imports this URL with an `application/rss+xml` VIEW intent; wait for its media session's `state=PLAYING(3)` before pausing with media key 127 to obtain an idle capture.

`transcript-long-feed.xml` / `transcript-long.json` use six five-second synthetic text segments over the same MP3. Each paragraph repeats deterministic words 16 times to force list scrolling on iPhone, iPad and Duo. The text is a layout/gesture fixture, not a transcription.

`transcript-lines-feed.xml` / `transcript-lines.json` contain 101 numbered lines in the first segment and one following segment at 5 s. They check that Line 100 is the final visible line while the full text and following-segment navigation are kept.

`shownotes-actions.xml` contains one 30-second episode with an encoded HTTP URL, a 15-second internal timecode and an email link, for the long-press journey (action order, clipboard paste, share/browser handoff, paused seeking on episode and player surfaces).

`shownotes-hit-types.xml` supplies a CRC-verified embedded PNG in linked and plain forms, mixed image-anchor text, a selectable word, an ordinary text link and a publisher-script sentinel, for image-hold, selection-copy and browser-return journeys on both shownotes surfaces.

`shownotes-race.xml` provides two distinct long documents over the same MP3 for the A→B→A media-replacement journey; component tests control delayed readiness separately.

`sync-60sec.mp3` is project-generated 440 Hz mono audio (60 s, 22050 Hz, 32 kbps MP3) used by `serve-synchronization-fixture.py`. Generate with `ffmpeg -f lavfi -i sine=frequency=440:sample_rate=22050:duration=60 -ac 1 -c:a libmp3lame -b:a 32k sync-60sec.mp3`; ffprobe reports 60.000000 s and 240449 bytes. Its 60-second duration keeps the remote 12-second position outside the default final-30-second smart-mark-played window, which the 30-second fixture cannot do.

#### Gated HLS playback (`TestSupport/Media/listening/buffering-hls/`)

Generated from the deterministic 30-second MP3 fixture with the command, version and hashes in `manifest.json`: AAC transport-stream segments with a normal VOD playlist. `TestSupport/Servers/serve-player-buffering.py` serves this directory on loopback port 18808 (started by `Tools/test-fixtures.sh` from the scheme's test pre-action) with per-test UUID gates: first no segments, then parts 00–06, then all parts. Chapters 0/10/25 use integer seconds because the pinned PodcastIndex parser uses `optInt` before multiplying by 1000. The 25 s chapter lies beyond the partial data and leaves time to verify resumed playback before natural completion. No production media or networking path is replaced.

#### Episode end (`TestSupport/Media/playback-end/`)

Project-generated sine tones for the episode-end and kill-while-playing journeys (`AppUITests/PlaybackEndJourneyTests.swift`). They are served by `TestSupport/Servers/serve-playback-end-fixture.py` on 127.0.0.1:18778, which `Tools/test-fixtures.sh` starts from the NotTennaPod scheme's test pre-action. The tones carry no meaning; only their lengths matter, so that an episode reaches its natural end within seconds.

| File | Content | Duration (ffprobe) | Bytes | SHA-256 |
| --- | --- | --- | --- | --- |
| `tone-8sec.mp3` | 440 Hz mono, 22050 Hz, 32 kbps | 8.000000 s | 32489 | `860b68de2a44bfc33ffda0e26afb5bc655113734d0b9c0af0b2a45a4a755ae56` |
| `tone-20sec.mp3` | 660 Hz mono, 22050 Hz, 32 kbps | 20.000000 s | 80450 | `175285170553a37bba0438f21c0df477598db977dc93a60d23c314b7b3a19aca` |

Generated with FFmpeg 8.1.2:

```sh
ffmpeg -f lavfi -i sine=frequency=440:sample_rate=22050:duration=8 -ac 1 -c:a libmp3lame -b:a 32k -bitexact tone-8sec.mp3
ffmpeg -f lavfi -i sine=frequency=660:sample_rate=22050:duration=20 -ac 1 -c:a libmp3lame -b:a 32k -bitexact tone-20sec.mp3
```

The 60-second "Earlier episode" reuses `TestSupport/Media/listening/sync-60sec.mp3` (see [Controlled listening](#controlled-listening-testsupportmedialistening)).

`/feed.xml?run=<id>` lists only "Earlier episode" (1 January 2001, 60 s) until the test calls `/advance?run=<id>&stage=1`. From then on it also lists Episode A (4 January, 8 s), Episode B (3 January, 20 s) and Episode C (2 January, 8 s). Because they are newer than the episode already stored, a refresh puts them in the Inbox (Android `FeedDatabaseWriter.updateFeed`, "new episodes" action ADD_TO_INBOX by default). Each run id has its own stage, so tests never share feed state.

#### List Remove from inbox (`TestSupport/Media/list-inbox/`)

`episode.wav` is project-generated 120-second mono PCM silence: 8,000 samples/second, signed 16-bit little-endian, one channel, uncompressed RIFF/WAVE. It contains 960,000 frames and 1,920,000 data bytes; the 44-byte header makes the file 1,920,044 bytes. Its SHA-256 is `1caa48318d0e447618c834d28d814ab469928d72c8ea57d5d10650338803aee5`.

The file is deterministic synthetic data written with Python's `wave` module from zero-valued samples. It is not copied from the Android reference or any third-party source. It provides a valid, seekable 120-second enclosure with accurate duration/length metadata for list-action journeys.

`Tools/test-fixtures.sh` starts the server on port 18777 from the NotTennaPod scheme's test pre-action. To run it by hand from the workspace root:

```sh
python3 -u TestSupport/Servers/serve-list-inbox-fixture.py --host 127.0.0.1 --port 18777
```

The default stage for a new UUID namespace is `/feed.xml?session=<UUID>` with only `inbox-0`. `GET /advance?session=<UUID>&stage=1` exposes `inbox-2`, `inbox-1`, then `inbox-0`; `stage=0` resets that namespace. Episode numbers increase with UTC publication time, so the Inbox's default newest-first order displays stage 1 as 2, 1, 0. The same WAV is served for each enclosure as `/media.wav?episode=N`, with GET, HEAD and single byte-range support.

RSS uses `audio/wav`, enclosure length 1,920,044 and `itunes:duration` 120. RSS does not encode AntennaPod's NEW state; the app's refresh classification of the two newly delivered items supplies it.

#### Add-podcast discovery (`TestSupport/Data/add-podcast-discovery/`)

Served by `TestSupport/Servers/serve-discovery-fixture.py` on `127.0.0.1:18820`, which `Tools/test-fixtures.sh` starts for every UI run (scheme pre-action).

All data is synthetic and has one source: `TestSupport/Data/add-podcast-discovery/` (written by the discovery oracle's fixture builder; NotTennaPod Server keeps unchanged copies of its pages in `internal/feed/testdata/discovery/`). The server reads `discovery-inputs.json` and `pages/*` from there and does not keep copies, so the app tests, host tests and the Android oracle use the same bytes. Expectations come from `TestSupport/Data/add-podcast-discovery/expected/discovery.json` (oracle, cross-checked against the unchanged Java classes, 73/73).

What the server changes, and why:

- `{BASE}` in pages becomes `http://127.0.0.1:18820`, the oracle's default base, so the chooser order in `expected/discovery.json` applies unchanged.
- Image URLs (`img.example.org`) and fyyd feed URLs (`fyyd.example.de`) are moved to this server, so no test reaches the internet.
- Combined-search feed URLs keep their `example.org`/`example.net` hosts: the displayed order hashes those URLs, and the journeys only read the rows.
- Apple lookups (`/apple/lookup?id=N`) return `/feeds/top-N.xml` on this server; `/feeds/*.xml` are small valid RSS feeds (with an author, so a subscribed suggestion is excluded).
- The top list for `DE` has German titles (country selection is visible), and `AQ` answers HTTP 400.

In DEBUG, a UI-test launch (`-test-library-id`) always sends the Apple top list here; `-test-discovery` also sends Apple, Podcast Index and fyyd searches and lookups here (`/apple`, `/podcastindex`, `/fyyd` path prefixes). The Podcast Index route answers 401 without the auth headers.

#### Files provider (`TestSupport/Media/files-provider/`)

Documents the UI journeys pick through the real system Files picker. `Tools/test-fixtures.sh start <udid>` (the NotTennaPod scheme's test pre-action) copies them into the Simulator's "On My iPhone/iPad" storage (`group.com.apple.FileProvider.LocalStorage`) before every UI run, and removes earlier test exports and every other folder there. **That storage is the test Simulator's whole "On My iPhone/iPad": every folder at its root is deleted at each UI run, so keep nothing of your own there.** Within a run the storage stays as seeded: every journey that saves into it (OPML, database and HTML export, automatic backup) removes what it saved when it ends, pass or fail (`keepLocalFilesSeeded` in `AppUITests/NavigationQueries.swift`). To keep a journey's exports for independent checking, run that journey alone with `TEST_RUNNER_KEEP_LOCAL_EXPORTS=1`.

- `OPML/*.opml`: OPML import journeys, one copy per test library in folder `OPML-<library-id>`. `malformed.opml` is a truncated document; `refresh.opml` re-imports the retained feeds that the `refresh-lifecycle` fixture seeds.
- The database-import journey's three backups are copied from `TestSupport/Data/database-restore/` by the seed under the names the journey picks: `android-3.12.1/emulator-parity-library.db`, `invalid/newer-3110001.db` as `newer-version-backup.db` and `invalid/text-file.db` as `not-a-database.db`.
- `DatabaseExport`: an empty folder is created for the automatic-export journey.

#### Playback video (`AppUITests/Fixtures/PlaybackVideo/`)

Original synthetic 96 s H264/AAC MP4, 320×180 at 25 fps, with two mono 48 kHz AAC tracks (eng 440 Hz, deu 880 Hz). Each track alternates two seconds of tone and two seconds of silence. The burned-in four-digit number is the zero-based frame index (divide by 25 for source seconds); the background cycles red/blue/green/yellow every 2 s. `generate.py` creates the bytes and validates all tracks with the installed FFmpeg/ffprobe; `manifest.json` records the hash, counts, profiles and tool version. No external or copyrighted input.

`serve.py --port 59421 --device <simulator-udid>` serves the RSS feed and progressive/range media. `Tools/test-fixtures.sh` starts it from the NotTennaPod scheme's test pre-action with the Simulator running the tests (`TARGET_DEVICE_IDENTIFIER`; any UUID is accepted), and the scheme sets `PLAYBACK_VIDEO_FIXTURE_URL=http://127.0.0.1:59421`. Its `/checkpoint?library=<test-UUID>` endpoint reads that Simulator's UUID-named test library read-only (SQLite `mode=ro`) so tests can check saved favorite/position/speed/silence state after pause and relaunch. It never writes application data.

`PlaybackVideoJourneyTests` covers download and progressive entry, seek, audio-track selection, speed plus skip-silence, pause/resize, audio-only/reattach and downloaded-state relaunch through the real app engine. The numbered frame on screen shows which source time is rendered; UI labels alone do not prove video/audio sync. Picture-in-Picture restoration and Duo display transitions need a runtime that supports them.

## Simulator selections

The runner reads the space-separated rows below. Use a whole class when the flow changes throughout, or `Class/method` for an independent case. A failed result records the individual methods in `.groups` and the affected view destinations in `.devices`. If setup failed before a test ran, investigate setup. A pass in isolation does not explain the failure.

Run individual checks with the same runner as the wider selections. For example,

```sh
Tools/test-simulators.sh journeys .work/attach "NTP iPhone 1" 4 ServerSynchronizationJourneyTests/test03AnAccountWithALibraryAttachesWithoutAskingAndShowsItsPodcasts
Tools/test-simulators.sh views .work/menu.xcresult "NTP Duo" -- 'InterfaceSettingsViewTests/userInterfaceRowsAndThemeCardsApplyAtOnceAndPersist(rtl:)'
Tools/test-simulators.sh views .work/screens.xcresult "NTP iPhone 1" "NTP iPad" "NTP Duo" --layout InterfaceSettingsViewTests BackgroundMediaDownloadsViewTests
```

Use a new output path for each run. With `--`, each named view destination runs the selection. With `--layout`, list the phone first. It runs the selection once. The remaining devices run just the selected layout suites, or stay idle if none match. The layout results are in the adjacent `.layout.xcresult`.

### Core journeys

A release includes the journeys for the changed [areas](#area--suites). Each `core_journey` row names a class and one or more area filters. The candidate smoke always checks clean launch, downloaded playback through relaunch and the hub bridge.

```text
core_journey ServerAcceptanceHubSmokeTests sync_server test_infra
core_journey ServerSynchronizationJourneyTests sync_server libraries
core_journey LibrarySwitchJourneyTests libraries
core_journey ApplicationPlaybackTests playback
core_journey PlaybackEndJourneyTests playback
core_journey PlaybackVideoJourneyTests playback
core_journey BackgroundWorkJourneyTests downloads_refresh
core_journey DownloadsControlsTests downloads_refresh
core_journey DatabaseImportJourneyTests interchange
core_journey DatabaseExportJourneyTests interchange
core_journey AutomaticDatabaseExportJourneyTests interchange
core_journey OPMLImportJourneyTests interchange
core_journey OPMLExportJourneyTests interchange
core_journey HTMLExportJourneyTests interchange
core_journey EpisodeListsJourneyTests library
core_journey QueueGestureTests library
core_journey AddPodcastJourneyTests discovery_search
core_journey EntryPointsJourneyTests extensions
core_journey PlayerWidgetJourneyTests extensions
core_journey CastApplicationTests playback
```

### Screen journeys

Each `screen_journey` row names a class and the repository paths that exercise its flow. Match any pattern with Python `fnmatch` against the whole path. A change to the class's own file also selects it. When changing shared controls, include the screens whose flows change with them.

```text
screen_journey ArchivedFeedTests App/LibraryViewController+Subscriptions.swift App/LibraryViewController+Feed.swift App/RemoveFeedController.swift Sources/*/FeedDeletion.swift
screen_journey CustomizationOverflowGestureTests App/NavigationCustomizationController.swift Sources/*/NavigationCustomization.swift
screen_journey DefaultPageOverflowGestureTests App/DefaultPageController.swift Sources/*/NavigationConfiguration.swift
screen_journey DownloadLogGestureTests App/DownloadLog*.swift App/LibraryViewController+Downloads.swift
screen_journey DownloadLogTests App/DownloadLog*.swift App/FeedLogDetailsDialog.swift App/LibraryViewController+Downloads.swift Sources/*/DownloadLog*.swift
screen_journey EpisodeDetailsMenuTests App/EpisodeHeaderView.swift App/LibraryViewController+EpisodeActions.swift App/LibraryViewController+EpisodePager.swift Sources/*/EpisodeMenu*.swift Sources/*/EpisodeDetail*.swift
screen_journey EpisodeDetailsScrollTests App/EpisodeHeaderView.swift App/EpisodePagerView.swift App/ShownotesWebView.swift Sources/*/EpisodeHeaderLayout.swift
screen_journey EpisodeNotificationTests App/*Notification*.swift Sources/*/EpisodeNotification*.swift
screen_journey EpisodePagerJourneyTests App/*EpisodePager*.swift Sources/*/EpisodePager.swift
screen_journey FeedAuthenticationTests App/FeedAuth*.swift App/FeedCredential*.swift Sources/*/FeedAuth*.swift Sources/*/FeedCredentials.swift Sources/*/PlaybackHTTPAuthentication.swift
screen_journey FeedAutoDeleteTests App/*FeedSettings*.swift Sources/*/FeedAutoDelete.swift
screen_journey FeedAutoDownloadTests App/*FeedSettings*.swift App/AutomaticDownloadFilterController.swift Sources/*/AutomaticDownload*.swift
screen_journey FeedAutoSkipTests App/*FeedSettings*.swift App/FeedAutoSkipController.swift Sources/*/FeedSkipDraft.swift
screen_journey FeedEpisodeSelectionTests App/LibraryViewController+Feed.swift App/EpisodeSelectionBar.swift Sources/*/FeedBulkAction.swift
screen_journey FeedInformationTests App/FeedInformation*.swift App/LibraryViewController+Feed.swift Sources/*/FeedInformation*.swift
screen_journey FeedListActionTests App/LibraryViewController+Feed.swift App/FeedSortController.swift App/FeedFilterController.swift Sources/*/FeedSort*.swift Sources/*/FeedShare*.swift
screen_journey FeedNavigationTests App/LibraryViewController+Feed.swift App/FeedAppBarView.swift App/SubscribedFeedHeaderView.swift
screen_journey FeedNewEpisodesTests App/*FeedSettings*.swift App/LibraryViewController+Preferences.swift Sources/*/FeedRefreshMerger.swift Sources/*/FeedLibraryStore+Refresh.swift
screen_journey FeedPaginationTests App/FeedPageFooter.swift App/LibraryViewController+Feed.swift Sources/*/FeedRefreshRequest.swift
screen_journey FeedPlaybackSpeedTests App/*FeedSettings*.swift App/FeedPlaybackSpeedController.swift Sources/*/FeedPlaybackSpeedDraft.swift
screen_journey FeedPreviewTests App/FeedPreview*.swift App/LibraryViewController+AddPodcast.swift Sources/*/FeedDiscovery.swift
screen_journey FeedPullRefreshTests App/FeedRefreshIndicator.swift App/LibraryViewController+Feed.swift Sources/*/FeedPullRefresh.swift
screen_journey FeedRefreshTests App/LibraryViewController+Feed.swift App/FeedURLEditFlow.swift Sources/*/FeedRefresh*.swift
screen_journey FeedRemovalTests App/RemoveFeedController.swift App/LibraryViewController+Feed.swift Sources/*/FeedDeletion.swift
screen_journey FeedSettingsTagsTests App/*FeedSettings*.swift App/FeedTagsController.swift Sources/*/FeedTag*.swift
screen_journey FeedVolumeTests App/*FeedSettings*.swift Sources/*/FeedVolumeAdaptation.swift
screen_journey FixtureRunGateTests AppUITests/FixtureRunGate.swift Tools/test-fixtures.sh TestSupport/Servers/fixture_ports.py
screen_journey HomeSectionsJourneyTests App/*Home*.swift Sources/*/Home*.swift
screen_journey InboxSwipeJourneyTests App/EpisodeRowSwipe.swift App/LibraryViewController+Swipe.swift App/SwipeOfferPresenter.swift Sources/*/EpisodeSwipe*.swift
screen_journey InterfaceSettingsJourneyTests App/InterfaceTheme.swift App/Appearance.swift App/LibraryViewController+Interface.swift App/PlaybackSpeedController.swift Sources/*/InterfacePreferences.swift
screen_journey KeepSkippedEpisodesTests App/LibraryViewController+Preferences.swift Sources/*/PlaybackQueuePreferenceStore.swift Sources/*/PlaybackCoordinator.swift
screen_journey LaunchTests App/AppDelegate*.swift App/SceneDelegate.swift App/LibraryViewController.swift App/LibraryViewController+SceneRestoration.swift App/Navigation*.swift App/DefaultPageController.swift App/UsageSuggestionView.swift App/EpisodeHeaderView.swift App/PlaybackSpeedController.swift Sources/*/Navigation*.swift Sources/*/QueueInformation.swift
screen_journey ListInboxActionTests App/LibraryViewController+Episode*.swift Sources/*/EpisodeListActions.swift
screen_journey LocalEpisodeRowPlaybackTests App/EpisodeRowView.swift App/LibraryViewController+Player.swift Sources/*/LocalPlayback*.swift
screen_journey MessageOverflowGestureTests App/SourceMessageController.swift App/ModalMessagePresenter.swift
screen_journey NavigationBadgeJourneyTests App/Navigation*.swift App/LibraryViewController+Interface.swift Sources/*/NavigationCounters.swift
screen_journey NextcloudAuthenticationTests App/Nextcloud*.swift App/SceneDelegate.swift Sources/*/Nextcloud*.swift
screen_journey NotificationsJourneyTests App/*Notification*.swift Sources/*/Notification*.swift
screen_journey NowPlayingJourneyTests App/PlaybackSystemControlsRuntime.swift App/LibraryViewController+Player.swift Sources/*/PlaybackSystemControls.swift
screen_journey OnlineSearchTests App/OnlineSearchView.swift App/LibraryViewController+AddPodcast.swift App/DiscoverView.swift Sources/*/FeedDiscovery.swift
screen_journey PCPlaybackAudioJourneyTests Sources/*/ApplicationPlaybackEngine.swift Sources/*/FFmpeg*.swift Sources/*/LocalPCM*.swift AppUITests/Fixtures/PlaybackAudio/*
screen_journey PCPlaybackIntegrationUITests App/PlaybackSystemControlsRuntime.swift App/LibraryViewController+Preferences.swift Sources/*/PlaybackHardware*.swift
screen_journey PlaybackIntervalSettingsTests App/PlaybackIntervalController.swift Sources/*/PlaybackInterval*.swift
screen_journey PlaybackVideoFailureJourneyTests App/PlaybackVideo*.swift Sources/*/PlaybackVideo*.swift AppUITests/Fixtures/PlaybackVideo/*
screen_journey PlayerChaptersJourneyTests App/*Chapter*.swift App/PlayerSeekBar.swift Sources/*/EpisodeChapter*.swift TestSupport/Servers/serve-player-*.py
screen_journey PlayerFavoriteTests App/PlayerView.swift App/LibraryViewController+Player.swift Sources/*/PlayerOverflow.swift
screen_journey PlayerShareTests App/PlayerView.swift App/EpisodeShareController.swift Sources/*/EpisodeShare*.swift
screen_journey PlayerTranscriptTests App/Transcript*.swift Sources/*/Transcript*.swift Sources/*/EpisodeTranscript.swift
screen_journey ProjectAboutJourneyTests App/AboutSettingsView.swift App/SettingsPage.swift
screen_journey ProxySettingsTests App/ProxySettingsController.swift Sources/*/Proxy*.swift TestSupport/Servers/serve-proxy-*.py
screen_journey QueueSortJourneyTests App/LibraryViewController+Queue.swift Sources/*/QueueSort.swift Sources/*/QueueInteractionPreferences.swift
screen_journey RemovedEpisodeRefreshTests App/LibraryViewController+Feed.swift Sources/*/LocalFeed*.swift Sources/*/FeedLibraryStore+LocalFolders.swift
screen_journey SearchEpisodeActionTests App/LibrarySearchView.swift App/LibraryViewController+Search.swift App/LibraryViewController+EpisodeActions.swift Sources/*/LibrarySearch*.swift
screen_journey SearchFeedMenuTests App/LibrarySearchView.swift App/LibraryViewController+Search.swift Sources/*/SearchFeedMenu.swift
screen_journey SettingsSearchJourneyTests App/*SettingsSearch*.swift Sources/*/SettingsSearch*.swift
screen_journey SettlingTests AppUITests/NavigationQueries.swift AppUITests/OrientationGuard.swift
screen_journey ShownotesHitTypesTests App/ShownotesWebView.swift App/ShownotesSelectionToolbar.swift Sources/*/ShownotesFormatter.swift
screen_journey ShownotesLifetimeTests App/ShownotesWebView.swift App/LibraryViewController+EpisodePager.swift Sources/*/ShownotesScrollStore.swift
screen_journey ShownotesLinkActionsTests App/Shownotes*.swift Sources/*/ShownotesLinkMenu.swift
screen_journey ShownotesRaceTests App/Shownotes*.swift App/LibraryViewController+EpisodePager.swift
screen_journey SleepTimerTests App/SleepTimer*.swift Sources/*/SleepTimer*.swift
screen_journey StatisticsPeriodJourneyTests App/StatisticsFilterController.swift App/LibraryViewController+Statistics.swift Sources/*/StatisticsPeriod*.swift
screen_journey StatisticsResetJourneyTests App/LibraryViewController+Statistics.swift Sources/*/StatisticsPreferenceStore.swift
screen_journey StatisticsTabsJourneyTests App/Statistics*View.swift App/LibraryViewController+Statistics.swift Sources/*/StatisticsTabs.swift
screen_journey SubscriptionTagsJourneyTests App/*SubscriptionTag*.swift App/FeedTagsController.swift Sources/*/SubscriptionTags.swift
screen_journey SubscriptionsJourneyTests App/SubscriptionViews.swift App/LibraryViewController+Subscription*.swift Sources/*/SubscriptionDisplay.swift Sources/*/SubscriptionListQueries.swift
screen_journey SwipeSettingsJourneyTests App/Swipe*.swift App/LibraryViewController+Swipe.swift Sources/*/Swipe*.swift
screen_journey SynchronizationSettingsTests App/Synchronization*.swift App/Gpodder*.swift App/LibraryViewController+ServerSynchronization.swift Sources/*/Synchronization*.swift
```

### iPad and Duo layout suites

`layout_view` names a suite that checks presentation, device idiom, right-to-left layout or accessibility. This includes mixed suites such as the Cast controls and incremental lists, which also check resizing or reading direction. The iPhone still covers the selected network, storage, runtime and engine tests.

```text
layout_view AddPodcastViewTests
layout_view AllEpisodesFilterViewTests
layout_view ArchivedFeedTests
layout_view AutomaticDatabaseExportRuntimeTests
layout_view AutomaticDownloadFilterViewTests
layout_view CastApplicationRuntimeTests
layout_view CastDeviceChooserTests
layout_view CastRippleFeedbackTests
layout_view DatabaseImportFlowTests
layout_view DefaultPageRowViewTests
layout_view DownloadLogSheetMotionTests
layout_view DownloadLogViewTests
layout_view DownloadsScreenViewTests
layout_view DownloadsSwipeViewTests
layout_view EpisodeDetailsMenuViewTests
layout_view EpisodeDetailsReachabilityTests
layout_view EpisodeHeaderViewTests
layout_view EpisodeListMenusViewTests
layout_view EpisodePagerViewTests
layout_view EpisodeRowAccessibilityViewTests
layout_view EpisodeSelectionTests
layout_view FeedAppBarViewTests
layout_view FeedAuthenticationViewTests
layout_view FeedCredentialEditTests
layout_view FeedEpisodeSelectionTests
layout_view FeedFilterViewTests
layout_view FeedInformationBodyViewTests
layout_view FeedInformationFlowTests
layout_view FeedLogDetailsViewTests
layout_view FeedNavigationViewTests
layout_view FeedPaginationViewTests
layout_view FeedPreviewLifecycleTests
layout_view FeedPullRefreshViewTests
layout_view FeedRecoveryNoticeTests
layout_view FeedRefreshFlowTests
layout_view FeedSortViewTests
layout_view FeedStatisticsCardsViewTests
layout_view FeedStatisticsLoadingViewTests
layout_view FeedURLEditViewTests
layout_view GlobalDownloadSettingsViewTests
layout_view GpodderAuthenticationFieldRenderingTests
layout_view HomeSectionsViewTests
layout_view InboxSwipeAppViewTests
layout_view InboxSwipeViewTests
layout_view IncrementalScreenViewTests
layout_view InterfaceSettingsViewTests
layout_view InterruptedWorkNoticeViewTests
layout_view KeepLogoutViewTests
layout_view KeepSkippedEpisodesPreferenceViewTests
layout_view LargeLibraryViewTests
layout_view LibraryReloadViewTests
layout_view LibrarySearchViewTests
layout_view ListInboxActionViewTests
layout_view LiveRowTimeViewTests
layout_view LocalArtworkViewTests
layout_view LocalEpisodeRowPlaybackViewTests
layout_view LocalFolderEntryViewTests
layout_view MessageActionReachabilityTests
layout_view MessageTitleViewTests
layout_view MessageTypographyViewTests
layout_view MissingLibraryNoticeViewTests
layout_view NavigationActionViewTests
layout_view NavigationCountersViewTests
layout_view NavigationDialogTitleViewTests
layout_view NavigationRowViewTests
layout_view NextcloudAuthenticationViewTests
layout_view NotificationsViewTests
layout_view NowPlayingViewTests
layout_view OPMLExportFlowTests
layout_view OPMLImportViewTests
layout_view OnlineSearchViewTests
layout_view OtherScreensIncrementalViewTests
layout_view PCPlaybackIntegrationTests
layout_view PlaybackErrorPresentationViewTests
layout_view PlaybackIntervalViewTests
layout_view PlaybackVideoControllerTests
layout_view PlaybackVideoPresentationTests
layout_view PlaybackVideoSurfaceTests
layout_view PlayerChapterSeekBarTests
layout_view PlayerChaptersTests
layout_view PlayerDetachedEpisodeViewTests
layout_view PlayerFavoriteViewTests
layout_view PlayerLoadingIndicatorTests
layout_view PlayerShareViewTests
layout_view PlayerShellAnimationViewTests
layout_view PlayerWidgetViewTests
layout_view PreferenceSwitchRenderingTests
layout_view PresentationResizingViewTests
layout_view PreviewBoundaryTests
layout_view PreviewWiringTests
layout_view ProxySettingsViewTests
layout_view QueueInteractionViewTests
layout_view QueueSortClearViewTests
layout_view SceneRestorationViewTests
layout_view SearchFeedMenuTests
layout_view ServerSynchronizationSettingsViewTests
layout_view SettingsRootViewTests
layout_view SettingsSearchViewTests
layout_view SharedDownloadCancellationViewTests
layout_view ShellResizingViewTests
layout_view ShownotesLifetimeViewTests
layout_view ShownotesLinkMenuViewTests
layout_view ShownotesRaceViewTests
layout_view ShownotesRecoveryViewTests
layout_view SleepTimerAccessibilityTests
layout_view SleepTimerTimeRangeTests
layout_view SleepTimerViewTests
layout_view SourceSingleChoiceShadowTests
layout_view StatisticsPeriodViewTests
layout_view StatisticsResetViewTests
layout_view StatisticsTabsViewTests
layout_view SubscribedFeedHeaderViewTests
layout_view SubscriptionTagsViewTests
layout_view SubscriptionsScreenViewTests
layout_view SwipeSettingsViewTests
layout_view SynchronizationDeliveryViewTests
layout_view SynchronizationSettingsViewTests
layout_view TranscriptViewTests
layout_view UsageSuggestionViewTests
```
