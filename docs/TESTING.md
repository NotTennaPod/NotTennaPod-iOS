# Testing

Two checks, and nothing larger. Each has a hard limit, measured from start to end, builds included ([AGENTS](../AGENTS.md#building-and-testing)):

| When | Command | Runs | Limit |
| --- | --- | --- | --- |
| A change | `Tools/test-host.sh --changed [<ref>]` | Every test the changes since `<ref>` (by default the working tree's) can break | 5 minutes, with a warm build |
| A release | `Tools/acceptance.sh release` | Everything: this repository, the server's release check and the browser client's, side by side | 60 minutes |

[Tools/check.py](../Tools/check.py) holds the limits and runs both. A run past its limit is stopped and fails. Every run names its slowest tests: when one grows, make it faster, merge it or delete it. Logs and the summary are in `.work/check/<run>/`.

## What a change runs

What the changed files are built into decides, with no list to maintain:

- **Host tests** (`Tools/test-host.sh --shards 16`) unless only the app, its extensions or their tests changed.
- **View tests** (`Tools/test-simulators.sh views`) unless only host tests changed.
- Documentation runs nothing.

Three things it doesn't run. Do them as well when they apply:

- **A journey**, when its flow changed (launching, system sheets, background work, the widget, signing in, synchronization): `Tools/test-simulators.sh journeys FilesJourneyTests`, or one test as `Class/test`.
- **`Tools/test-host.sh --shards 1 --quiet --filter PCMRealTimeStarvationTests`** for a change to audio output, transports, refill, queue depth, producers or speed processing. Keep the Mac free while it runs, and [listen on a real iPhone](#audio-changes).
- **The other repository**, when what the two share changed ([below](#shared-with-the-server-and-the-browser-client)).

After a failure, fix the cause, repeat the failed test, then run the change check: `Tools/test-host.sh --filter 'Suite/test'`, `Tools/test-simulators.sh views 'Suite/test()'`. Passing alone does not explain a failure beside other work.

## The commands

- **`Tools/test-host.sh`** builds with the product's test seams (`-DNTP_TEST_SEAMS`; the app never has them), puts test libraries on a shared RAM disk (`Tools/test-tmp.sh`) and restores `Package.resolved`. `--shards <n>` spreads the suites over n processes, the longest first by the last runs' times, and those that listen to a player last. Suites that measure real time (`QUIET` in `Tools/host-shards.py`) run only with `--quiet`; the release runs them alone.
- **`Tools/test-simulators.sh views`** runs every view test once, over three iPhones, and on the iPad and the Duo the suites whose layout can differ there (`layout` in the script). Add a suite to that list when it depends on the window, the idiom or a fold. With suite names it runs just those on one iPhone. Animations run ten times as fast.
- **`Tools/test-simulators.sh journeys`** spreads the UI journeys over four iPhones, each with its own local servers. `Tools/journey-lanes.py` holds their measured seconds. They don't run from Xcode's Test action.
- **`Tools/simulators.sh`**, once on a Mac, makes the test Simulators: `NTP iPhone 1` to `NTP iPhone 4`, `NTP iPad` and `NTP Duo`.

On a shared Mac set `NTP_RUNNER` to the runner that lends processors and Simulators. Waiting for them isn't counted. Use a normal shell: under `launchd`, video playback can miss its end.

## What earns a test its place

A test stays only while all four hold:

1. It guards something a person would notice, or their data. Not internal call order, private names, log text, source text, imperceptible timing, or the test tools beyond a smoke.
2. Nothing else catches the same break. Several tests of one rule become one, or one table of cases.
3. It is at the fastest level that can catch it: logic in a host test, a screen in a view test, and a journey only for what needs the real app process.
4. It is worth its seconds: one size, one seed, and only the widths, languages and devices that can differ. A shorter limit handed in, or a fake clock, instead of a wait.

## What the journeys prove

Everything one screen does is a view test. These need the running app:

| Journey | What it guards |
| --- | --- |
| `LaunchJourneyTests` | The first launch, the drawer's gestures, the place kept when iOS ends the app, and Home, the default page and an unsubscribed podcast after a relaunch |
| `PlaybackJourneyTests` | Download, seek and speed kept over a relaunch; the end of an episode, the next one, and the position when the app ends; the player's buttons, menu and sleep timer; video |
| `DownloadsJourneyTests` | Automatic download by a podcast's own settings, deleting several downloads, and cancelling one |
| `FilesJourneyTests` | An Android backup replacing the library, each export saved and shared, automatic export's folder access, a podcast list from the picker and from Files |
| `BackgroundWorkJourneyTests` | A download that finishes with the app closed; a change sent after the app is left; iOS's own notifications and where they lead |
| `EntryPointsJourneyTests` | Safari, the Share Extension, Shortcuts, quick actions, podcast links and a website's address |
| `PlayerWidgetJourneyTests` | The installed widget and the Control Center control |
| `AccountJourneyTests` | A private podcast's login, the proxy and a Nextcloud account after a relaunch |
| `ListGestureJourneyTests` | Dragging and swiping the queue, clearing the Inbox and the history, and holding a show-notes link |
| `ServerSynchronizationJourneyTests` | Changes and listening both ways, two libraries on one phone, a new password, Replace library and its undo, and recovery without the person |

After the journeys the server's own witness replays what each phone left on its server (`Tools/witness.sh`).

## Audio changes

`PCMRealTimeStarvationTests` plays long episodes through the processed path at 1×, 1.75× and 3× while the main thread is blocked and every core is loaded, and asserts that the renderer never runs out and the position advances at the chosen speed. It is evidence about the pipeline on the Mac, not about what is heard. So a person also listens on a real iPhone at 1.75× and 3×, seeking, with the screen in use and locked.

## Shared with the server and the browser client

Check both ends of a change to what they share, against the commits that will ship together: this repository's change check, then `make change` in the server and `npm run changed` in the browser client.

| Shared | Here | There |
| --- | --- | --- |
| The protocol | `Sync/`, `Accounts/` | the server's `internal/api` and `internal/protocol`; the browser client's sync code |
| Contract vectors | `TestSupport/Contract/` (`Tools/sync-contract-vectors.sh`; the release runs its `--check`) | the server's `contract/vectors`, which the browser client reads too |
| Rules on every side | `CanonicalQueueSort`, `QueueKey`, `Contract*`, `CausalOrder`, `FetchEpisodeIdentity` | the server's `internal/queue`, `internal/contract`, `internal/ops`; the browser client's queue |
| The feed parser | `Sync/Parity/`; `Tools/parity-tables.sh` regenerates its tables | the server's `internal/feed` |
| Android formats | `AndroidDatabase*`, `OPML*`, `ServerLibraryExport`, `TestSupport/BackupChecker/` | the server's `internal/importer` and `internal/export`; the browser client's import and export (`npm run changed`) |
| Files the server copies | `TestSupport/Data/database-restore/`, `Fixtures/OPMLFixtures/`, `Fixtures/Feeds/`, `TestSupport/Data/add-podcast-discovery/pages/` | refresh its byte-identical copies in a server commit (`internal/importer`, `internal/feed`, `contract/vectors/feeds`), then `make change`; the browser client's import reads the parity library too, so `npm run changed` with `NTP_SERVER_SINCE=<base>` |
| Pinned commits | `TestSupport/Server/*.txt` | the server's `Dockerfile` `WEB_COMMIT` |
| Wording | `App/Resources/en.lproj/Localizable.strings`, `.stringsdict` | in the browser client, with `NTP_IOS_STRINGS` and `NTP_IOS_PLURALS` naming those files: `node scripts/strings.mjs --check`; when it differs, `npm run strings`, commit, `npm run changed` |

The release check needs the server and browser checkouts at the pinned commits: the browser client's check refuses a server that carries another build of it.

## Opt-in variables

Off in both checks; for looking at something by hand.

| Variable | Effect |
| --- | --- |
| `DATABASE_RESTORE_ORACLE_INPUT`, `DATABASE_RESTORE_ORACLE_OUTPUT` | `AndroidDatabaseRestoreTests.oracleHarnessExportsEveryInput` imports every `.db` of the first folder and writes its re-export into the second, for `TestSupport/BackupChecker` |
| `DATABASE_BACKUP_KEEP=<file>`, `NTP_INTEROP_OUT=<file>`, `HTML_EXPORT_KEEP_DIR=<folder>`, `SUBSCRIPTION_TAGS_EXPORT_DIR=<folder>` | Keep what `AndroidDatabaseBackupTests`, `LibraryExportTests`, `HTMLExportWriterTests` and `SubscriptionTagsTests` write, for a check on Android |

Where the test data comes from is in [TEST-DATA](TEST-DATA.md).
