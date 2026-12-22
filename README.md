# NotTennaPod for iOS

NotTennaPod is a native iOS podcast app that recreates [AntennaPod](https://github.com/AntennaPod/AntennaPod) for Android: the same features, screens, wording, settings and behaviour, written in Swift and UIKit.

**NotTennaPod is not AntennaPod.** It is an independent project with no affiliation with, endorsement from or support by the AntennaPod project. Please don't report NotTennaPod problems to the AntennaPod team.

**AntennaPod version.** The target is AntennaPod's latest tagged release. The current code is built around AntennaPod 3.12.1 and is updated as new releases come out; version numbers in the code, tests and test data record what each part was built and checked against.

## Features

- Subscriptions, Inbox, Episodes, Queue, Downloads, Favorites, History and the Home screen, in Android AntennaPod's order and layout
- Playback of audio and video podcasts with variable speed, skip silence, volume adaptation, chapters, transcripts and a sleep timer
- Downloads, including automatic downloads and background transfers, with mobile-data and proxy rules
- Feed refresh in the background, new-episode notifications and per-podcast settings
- Google Cast
- Synchronization with gpodder.net and Nextcloud, or with an optional self-hosted NotTennaPod server
- Android interoperability: imports and exports Android AntennaPod database backups and OPML, and exports HTML (subscriptions and favorites), exactly as Android does
- Statistics, tags, swipe actions and settings search
- Home Screen widget, Control Center control, Siri and Shortcuts actions, quick actions and the share sheet
- iPhone, iPad and iPhone Duo layouts, with rotation, window resizing, right-to-left languages and VoiceOver

## Requirements

- A Mac with Apple silicon: the codec is built for arm64 only.
- **Xcode 27.1 or later**, which has the iPhone Duo Simulator. Download it from [Apple's developer site](https://developer.apple.com/download/applications/), signed in with an Apple developer account.
- The iOS 27 Simulator runtime (Xcode → Settings → Components). The app needs iOS 27.0 or later on the device or Simulator.
- [XcodeGen](https://github.com/yonaskolb/XcodeGen) 2.46.0 (the committed project is its output), and for building the codec: Python 3.12+, Meson, Ninja and pkg-config (all available from Homebrew: `brew install xcodegen python meson ninja pkg-config`).

Use Xcode 27.1 or later for every command below: select it with `sudo xcode-select --switch <Xcode.app>`, or for one shell set `DEVELOPER_DIR` to its `Contents/Developer` folder:

```sh
export DEVELOPER_DIR=<Xcode.app>/Contents/Developer
```

## Setting up a fresh checkout

Two dependencies are built or downloaded locally and never committed:

1. **Audio/video codec** (FFmpeg 9.0.2 and dav1d 1.5.4) as `Vendor/CFFmpegCodec.xcframework`: follow [DEPENDENCIES](docs/DEPENDENCIES.md#codec-ffmpeg-and-dav1d). The build takes a while; the package refuses to build without it.
2. **Google Cast SDK** 4.8.6 as `Vendor/GoogleCastSDK`: follow [DEPENDENCIES](docs/DEPENDENCIES.md#google-cast-sdk).

Then generate the Xcode project (and again whenever targets or schemes in `project.yml` change):

```sh
xcodegen generate --spec project.yml
```

## Building and running

Open `NotTennaPod.xcodeproj`, choose the **NotTennaPod** scheme and an iOS 27 Simulator, and run.

To build for the Simulator from the command line:

```sh
xcodebuild build -project NotTennaPod.xcodeproj -scheme NotTennaPod -configuration Debug \
  -destination 'generic/platform=iOS Simulator' -derivedDataPath .work/debug ARCHS=arm64
```

`ARCHS=arm64` is needed because the codec has only an arm64 Simulator slice: without it, the generic Simulator destination also builds x86_64 and fails to link.

To check that the Release build compiles without signing:

```sh
xcodebuild build -project NotTennaPod.xcodeproj -scheme NotTennaPod -configuration Release \
  -destination 'generic/platform=iOS' -derivedDataPath .work/release CODE_SIGNING_ALLOWED=NO
```

## Installing on an iPhone

1. On the iPhone, turn on **Developer Mode** (Settings → Privacy & Security), then connect it to the Mac.
2. In Xcode → Settings → Accounts, sign in with an Apple developer account. The account's team ID is shown there.
3. Find the phone's device ID with `xcrun devicectl list devices`.
4. Build and install:

```sh
xcodebuild build -project NotTennaPod.xcodeproj -scheme NotTennaPod -configuration Release \
  -destination 'generic/platform=iOS' -derivedDataPath .work/device \
  DEVELOPMENT_TEAM=<team-id> CODE_SIGN_STYLE=Automatic -allowProvisioningUpdates
xcrun devicectl device install app --device <device-id> \
  .work/device/Build/Products/Release-iphoneos/NotTennaPod.app
```

The app, share extension and widget use the IDs `org.nottennapod.app`, `org.nottennapod.app.share` and `org.nottennapod.app.widget`, and the app and widget share the App Group `group.org.nottennapod.app`. These belong to one developer team, so another team must change them all: the three `PRODUCT_BUNDLE_IDENTIFIER` settings in `project.yml` (the `NotTennaPod`, `NotTennaPodShare` and `NotTennaPodWidget` targets; they are explicit, so changing `bundleIdPrefix` alone does not change them), both `application-groups` entries there, the two `.entitlements` files and `PlayerWidget.appGroup` (`Sources/NotTennaPodCore/PlayerWidgetModel.swift`). Then regenerate the project.

If signing reports the App Group as missing, enable `com.apple.ApplicationGroups.iOS` under `SystemCapabilities` in the app's and widget's `TargetAttributes` of the generated project for one signing pass, then regenerate the project.

## Testing

Two checks, each inside a hard time limit ([TESTING](docs/TESTING.md)):

```sh
Tools/test-host.sh --changed <base-ref>   # what a change can break, in at most 5 minutes
Tools/acceptance.sh release               # everything, with the server and the browser client, in at most 60
```

| Tests | Command | What they cover |
| --- | --- | --- |
| Host | `Tools/test-host.sh --shards 8` | Logic and data on the Mac: feeds, playback processing, storage, synchronization, Android backup, OPML and HTML interchange |
| View | `Tools/test-simulators.sh views` | Screens, menus and layout, including iPad, Duo and right-to-left |
| UI journeys | `Tools/test-simulators.sh journeys` | What needs the running app: relaunches, system sheets, background work, the widget, signing in |

Tests find all their inputs in the repository. `Tools/simulators.sh` makes the test Simulators once.

### Test prerequisites

Besides the setup above, the server-backed tests run the NotTennaPod server and web client pinned in `TestSupport/Server/server-version.txt` and `web-version.txt`. `Tools/ntp-server.sh` builds them from archived copies of their checkouts (no checkout is changed), so these apply to the host tests and the UI journeys:

- **Sibling checkouts** of [NotTennaPod-Server](https://github.com/NotTennaPod/NotTennaPod-Server) and [NotTennaPod-Web](https://github.com/NotTennaPod/NotTennaPod-Web) beside this one (`../NotTennaPod-Server`, `../NotTennaPod-Web`), each holding its pinned commit (fetch there if it doesn't). `NTP_SERVER_CHECKOUT` and `NTP_WEB_CHECKOUT` name other locations.
- **Go 1.26 or later** (the server's `go.mod`). The scripts run `NTP_GO`, by default `<server checkout>/.work/toolchains/go/bin/go`; with Go installed elsewhere (`brew install go`), set `NTP_GO=$(command -v go)`. Go on `PATH` alone is not used.
- **Node 24 or later** (`brew install node`), and `npm ci` in the web checkout at the pinned commit: the build uses that checkout's `node_modules` only when its `package-lock.json` is the pinned commit's.
- **The Simulator's Files app opened once**, so its "On My iPhone" storage exists; the journeys stop with "open the Files app there once" otherwise.
- **For the release check**, what the server's and the browser client's own release checks need: `ffmpeg` and `ffprobe` 6 or later with the `aac` and `libopus` encoders, an `openssl` whose `req` takes `-addext`, and `npx playwright install` in the web checkout. Their pages give the details.

| Tests | Need |
| --- | --- |
| Host suites that run the pinned server (`Server*`, agreement, recovery, exchange) | The server checkout and Go: plain `Tools/ntp-server.sh` builds the server alone into `.work/ntp-server/<server commit>/` |
| The UI journeys | Both checkouts, Go, Node and `npm ci`: `Tools/ntp-server.sh --with-web` builds the server with the web client into `.work/ntp-server/<server>+web-<web>/` |

A build is cached under those paths and reused while the pins stay the same.

## Project layout

| Path | Contents |
| --- | --- |
| `Sources/NotTennaPodCore/` | Shared logic: feeds, storage, downloads, playback engine, Android interchange |
| `Sources/SQLiteBudget/` | The small C SQLite VFS that keeps bulk synchronization writes within a byte budget |
| `App/` | The UIKit app |
| `Widget/`, `WidgetShared/`, `ShareExtension/` | Home Screen widget and Control Center control, share extension |
| `Tests/` | Host tests and their fixtures |
| `AppTests/`, `AppUITests/`, `UITestFixtures/` | View tests, UI journeys and their in-app fixtures |
| `TestSupport/` | Fixture servers, Android-format test libraries and media used by the tests |
| `Tools/` | Codec and Cast setup scripts, the two checks and what they run |
| `Vendor/` | The codec and Cast SDK, created by the setup in [DEPENDENCIES](docs/DEPENDENCIES.md); not committed |

[ARCHITECTURE.md](docs/ARCHITECTURE.md) describes the main components and data contracts, [TESTING.md](docs/TESTING.md) the tests, and [TEST-DATA.md](docs/TEST-DATA.md) where their data comes from. [AGENTS.md](AGENTS.md) holds the project guidelines for contributors and coding tools.

## Licence

NotTennaPod is free software under the [GNU General Public License v3.0](LICENSE). It adapts code and behaviour from AntennaPod (GPL-3.0); [NOTICE.md](NOTICE.md) lists the adapted sources and their versions, and third-party licences are in [Licenses/](Licenses/). FFmpeg is used under the LGPL 2.1 and dav1d under the BSD 2-clause licence. The Google Cast SDK is Google's proprietary SDK, used under its own terms and not included in this repository.
