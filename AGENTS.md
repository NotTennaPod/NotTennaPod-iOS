# NotTennaPod for iOS

NotTennaPod is a native Swift/UIKit iOS app that clones the user experience of Android **AntennaPod**. It is not affiliated with AntennaPod. [README](README.md) covers setup, building and testing; [ARCHITECTURE](docs/ARCHITECTURE.md) covers the code layout and data contracts; [TESTING](docs/TESTING.md) covers the two checks and what earns a test its place.

It is one of four NotTennaPod repositories, checked out side by side: NotTennaPod-Server, the optional self-hosted sync server, whose `docs/PROTOCOL.md` and contract vectors define sync (the tests here pin its commit and copy its vectors); NotTennaPod-Web, the browser client the server serves; and NotTennaPod-Android, upstream AntennaPod plus test-only exporters that produce the Android reference results. Without a server the app behaves as AntennaPod does; server sync is opt-in.

The target is AntennaPod's latest tagged release. The app is currently built around AntennaPod 3.12.1; when a new release comes out, compare it with what the app was built around and update the app, its tests and its test data.

## The goal

**The app must work for a normal person and behave like Android AntennaPod:** the same features, screens, buttons, wording, settings, behaviour and data. Judge everything by what a person would notice.

What matters:
- Features and controls exist, are reachable and do the right thing.
- Audio plays, pauses, seeks and completes with nothing lost or skipped. Seeks land where asked. Speed is accurate (1.5× plays 1.5× within a few percent). Skip-silence and volume take effect.
- Downloads, the queue, played/new state and settings persist.
- Lists show the right items in Android's order, with the right counters.
- Data is never lost or changed. Android database backups, OPML and HTML export stay exactly interoperable with Android AntennaPod.
- Errors are shown sensibly; there are no crashes or hangs.
- Layout works on iPhone, iPad and Duo, through rotation and resizing and in right-to-left languages: nothing hidden, clipped, overlapping or misplaced.
- VoiceOver labels and actions work.

What doesn't matter: differences nobody can perceive (timing in microseconds, sub-point geometry, exact pixel colours), internal call or timer order, and matching Android's implementation when the visible result is the same.

**It must look like AntennaPod.** Keep Android's icons, wording, composition (order, grouping, placement) and capabilities; check by eye with side-by-side screenshots against Android. Adapting measurements to screen size is fine; relocation, missing features or an iOS redesign are not. When an Apple platform difference prevents literal Android behaviour, use the smallest adaptation that keeps the capability, meaning, wording and icons. Don't copy Android crashes or data-loss bugs.

## The pillars

These are of the utmost importance, in every change:
- The code is elegant and simple, with low technical debt: as simple as it can be while doing what it needs to do, and no simpler. Prefer the simple solution to the complex one. Build each rule once, in the code that owns it, and extend what exists instead of adding a second path. Refactor when a fix needs it.
- Fix the problems that matter, at their cause, and move on. Don't chase edge cases that don't matter, and don't build complex patchworks of code or patches on patches.
- Delicate things still require rigor. Anything that could lose or change a person's data, such as sync, backups, restores, migrations, imports and exports, gets careful design and tests that prove it. Rigor still means one clear design, never a patchwork of guards.
- Never spin in endless rounds of review and fixes on anything, delicate work included. Fix what matters, verify it once, and move on.

## Building and testing

- Before building a feature, write a short checklist (screens, wording, rules) from the [Android AntennaPod source](https://github.com/AntennaPod/AntennaPod) (the latest release tag) and the Android app. Look at how Pocket Casts and other open-source podcast apps solve iOS-specific problems; they inform, they don't decide behaviour.
- For every check and failure, ask: if this were broken, would a person notice? If yes, it must work: fix the app, or make the check reliable. If no, relax or remove that one check. A test checks behaviour that matters (what a person sees and does, data, the protocol and Android formats, saved-data identifiers, performance that matters), never comments, formatting, source bytes, private names, internal call order, log text or imperceptible timing; when a test fails for checking the wrong thing, narrow it to the real obligation or remove it, and never change the product to satisfy it.
- **The two limits are hard: a change is checked in at most 5 minutes, and a release in at most 60 with the server's and the browser client's release checks beside it.** Wall clock, builds included. `Tools/check.py` holds them, stops a run that passes its limit and names the slowest tests. There is no larger or slower check, on request or on a schedule. Never raise a limit, hide a test in another command, or skip one without saying so. When a run comes near its limit, make the slowest tests faster, merge them, run them beside others, or delete what matters least; never drop coverage a person's data needs.
- **A test earns its place** only if it guards something a person would notice or their data, nothing else catches the same break, it is at the fastest level that can catch it, and it is worth its seconds ([the rule](docs/TESTING.md#what-earns-a-test-its-place)). A new test must meet that rule and fit the limits. A test has one size and one seed.
- Test at the right level: logic and data with host tests; screens, menus and layout (including iPad, Duo and right-to-left) with view tests; UI journeys only for what needs the running app: relaunches, system sheets, background work, the widget, signing in. Effort in proportion to risk: deep for playback, downloads and data interchange; light for a settings row.
- **Done** means it works and looks like Android on the iPhone and passes the [change check](docs/TESTING.md#what-a-change-runs) on the tree being merged, with a journey when its flow changed. When layout changes, compare iPad, Duo, right-to-left and VoiceOver too. At merge repeat it only after a conflict or overlapping edits, and check what is [shared with the server and the browser client](docs/TESTING.md#shared-with-the-server-and-the-browser-client). Before shipping run `Tools/acceptance.sh release`.
- **Audio changes need real-time proof.** Any change to output, transports, refill, queue depth, producers or speed processing must pass `PCMRealTimeStarvationTests` and a listening check on a real iPhone (1.75× and 3×, seeking, screen in use and locked). Never trade audio safety margin for CPU savings.
- Tests are self-sufficient: the commands start their fixture servers, and inputs live in the repository. Wait for conditions, never sleep. In a journey, tap only after an element has settled (`tapWhenSettled`) and type with `typeTextSettled`.
- Never change device, Simulator, macOS or system settings to make a test pass. A test that changes a setting restores it.
- Don't rename saved-data identifiers (database `application_id`, settings keys and file names, Keychain services, widget kinds, the App Group, background task IDs, the `antennapod_local:`/`antennapod_generative_cover:` prefixes, the `antennapod-subscribe` scheme, and the App Intents identifiers: every intent type (the widget's settings, buttons and control, Open and Search), its parameters' names and types, and the `AntennaPodPage` type with its raw values). Users' libraries, widgets and Shortcuts depend on them. The only exception is an explicit migration that keeps the old identity (for App Intents, a `persistentIdentifier` or a migration that matches the stored names and types).

## Environment

- Xcode 27.1 or later (needed for the Duo Simulator), selected with `xcode-select` or `DEVELOPER_DIR` for every Xcode command. Minimum iOS 27.0.
- Run one set of UI journeys at a time on the Mac; it uses all four test iPhones.
- Host tests run one at a time inside each process. `Tools/test-host.sh --shards N` runs up to N processes side by side, at most one for each core: they wait more than they compute.
- Put builds, results and other disposable files in the ignored `.work/` folder.
- `swift test` rewrites `Package.resolved`; `Tools/test-host.sh` restores it.

## Before every push

Work happens on branches. Before pushing, make sure everything wanted is merged into `main`. Push only `main`: never another branch, `--all`, `--mirror` or tags.

Always run the privacy scan first, before every push without exception, however small. Scan everything that will be pushed (the tracked files, and the metadata of every commit being pushed) for personally identifiable information or anything else that shouldn't go to GitHub:

- personal names, usernames and email addresses; the commit author and committer must be the project identity;
- home directories and absolute local paths, machine and host names, IP addresses, device and Simulator identifiers, and Apple team IDs;
- keys, tokens, passwords, certificates and signing profiles; documented public keys, such as AntennaPod's Podcast Index pair, are the exception;
- time zones and locale: commit dates must be in UTC, and no local time-zone names, offsets or locale may appear in files, fixtures or logs;
- personal data: real podcast libraries, OPML, databases, listening history and screenshots;
- metadata hidden in binary files, such as EXIF or GPS in images and tags in audio;
- internal notes, mentions of AI tools or review process, logs, build outputs, caches and other artifacts.

Fix anything found before pushing.
