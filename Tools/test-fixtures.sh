#!/bin/zsh
# Starts/stops every loopback fixture server the UI tests use, each on its own port.
# The NotTennaPod scheme's test pre-action runs `start` and its post-action `stop`, so an ordinary
# `xcodebuild test` has its fixtures; it can also be run by hand:  Tools/test-fixtures.sh start|stop|status|seed [device-udid]
# With a device it also seeds that Simulator's Files storage (seed_files).
set -u
cd "$(dirname "$0")/.."
ROOT=$PWD
# Each lane has its own registry, receipts, logs and processes inside this checkout. Lane 1
# uses the ordinary serial paths and keeps the two static servers alive for the whole run.
lane=${TEST_RUNNER_NTP_FIXTURE_LANE:-1}
[[ $lane == [1-4] ]] || { print -u2 "invalid fixture lane $lane"; exit 2 }
STATE=${NTP_FIXTURE_STATE:-$ROOT/.work/test-fixtures}
(( lane == 1 )) || STATE=$STATE/lane-$lane
mkdir -p $STATE
# Serialize starts/stops/seeding with host tests and resync. A verified inherited descriptor avoids
# nested acquisition when this script is called by the scheme's pre-action.
if ! python3 Tools/validation-lock.py --verify; then
  exec python3 Tools/validation-lock.py --kind fixture --fixture-state "$STATE" -- /bin/zsh "$0" "$@"
fi
DEVICE=${2:-${TARGET_DEVICE_IDENTIFIER:-}}
T=TestSupport/Servers; F=Tests/NotTennaPodCoreTests/Fixtures
# The hub's run folder; an acceptance run (Tools/acceptance.sh) names its own, and keeps it.
if (( lane != 1 )); then unset NTP_HUB_RUN_DIR; fi
if [ -n "${NTP_HUB_RUN_DIR:-}" ]; then HUB_RUN=${NTP_HUB_RUN_DIR:a}; HUB_KEEP=--keep; else HUB_RUN=$STATE/hub; HUB_KEEP=""; fi
# The port map also goes in the run receipt for the test bundle.
typeset -A port_map
endpoints=$(python3 "$T/fixture_ports.py") || exit 1
port_map=(${=endpoints})
# name|port checked|command
SERVERS=(
  "paged-feed|$port_map[paged-feed]|python3 -u $T/serve-paged-feed-fixture.py"
  "pull-refresh|$port_map[pull-refresh]|python3 -u $T/serve-pull-refresh-fixture.py"
  "feed-selection|$port_map[feed-selection]|python3 -u $T/serve-feed-selection-fixture.py"
  "new-episodes|$port_map[new-episodes]|python3 -u $T/serve-new-episodes-fixture.py"
  "authenticated|$port_map[authenticated]|python3 -u $T/serve-authenticated-feed-fixture.py"
  "downloads-controls|$port_map[downloads-controls]|python3 -u $T/serve-downloads-controls-fixture.py"
  "preview|$port_map[preview]|python3 -u $T/serve-preview-fixture.py"
  "auto-download|$port_map[auto-download]|python3 -u $T/serve-auto-download-fixture.py"
  "download-log|$port_map[download-log]|python3 -u $T/serve-download-log-fixture.py"
  "list-inbox|$port_map[list-inbox]|python3 -u $T/serve-list-inbox-fixture.py --host 127.0.0.1 --port $port_map[list-inbox]"
  "playback-end|$port_map[playback-end]|python3 -u $T/serve-playback-end-fixture.py"
  "proxy|$port_map[proxy]|python3 -u $T/serve-proxy-protocol-fixture.py --report $STATE/proxy-report.json --media TestSupport/Media/listening/30sec.mp3 --live-media $F/playback-unknown-duration.mp3 --hls $F/StreamingHLS --hls-aes $F/StreamingHLSAES"
  "app-playback|$port_map[app-playback]|python3 -u $T/serve-app-playback-fixture.py"
  "player-chapters|$port_map[player-chapters]|python3 -u $T/serve-player-chapters.py"
  "player-buffering|$port_map[player-buffering]|python3 -u $T/serve-player-buffering.py"
  "chapter-dismissal|$port_map[chapter-dismissal]|python3 -u $T/serve-chapter-dismissal.py"
  "synchronization|$port_map[synchronization]|python3 -u $T/serve-synchronization-fixture.py"
  "nextcloud|$port_map[nextcloud]|python3 -u $T/serve-nextcloud-fixture.py"
  "playback-audio|$port_map[playback-audio]|python3 -u AppUITests/Fixtures/PlaybackAudio/serve_playback_audio.py --fixtures-root $F --port $port_map[playback-audio] --receipt $STATE/playback-audio-receipt.json"
)
[ -n "$DEVICE" ] && SERVERS+=("playback-video|$port_map[playback-video]|python3 -u AppUITests/Fixtures/PlaybackVideo/serve.py --port $port_map[playback-video] --device $DEVICE")
# The first lane's manual registration keeps both immutable services and the hub alive.
if (( lane == 1 )); then
  SERVERS+=(
    "listening|$port_map[listening]|python3 -u $T/serve-listening-fixture.py"
    "discovery|$port_map[discovery]|python3 -u $T/serve-discovery-fixture.py"
  )
fi
# The witness retains lane one's hub. Other sync lanes have disposable, private hubs.
if (( lane == 1 )) || [[ ${TEST_RUNNER_NTP_SYNC:-} == 1 ]]; then
  SERVERS+=(
    "ntp-server|$port_map[ntp-server]|python3 -u $T/serve-ntp-server-fixture.py --port $port_map[ntp-server] --server-port $port_map[server] --publisher-port $port_map[publisher] --run-dir $HUB_RUN $HUB_KEEP"
  )
fi
# The script's own tests (TestSupport/Servers/hub/tests/test_fixtures.py) give their own state folder and servers.
[ -n "${NTP_FIXTURE_SERVERS:-}" ] && SERVERS=("${(@f)NTP_FIXTURE_SERVERS}")

listening() { lsof -nP -iTCP:$1 -sTCP:LISTEN >/dev/null 2>&1; }
listener_pids() { lsof -nP -t -iTCP:$1 -sTCP:LISTEN 2>/dev/null; }
# A port is this checkout's when the process listening on it is the live one this checkout started for it.
owned() {
  local pid
  [ -f $STATE/$1.pid ] || return 1
  pid=$(cat $STATE/$1.pid)
  python3 Tools/fixture-process.py owned --state "$STATE" --name "$1" && listener_pids $2 | grep -qx "$pid"
}
any_owned() {
  local entry
  for entry in $SERVERS; do local name=${entry%%|*} rest=${entry#*|}; owned $name ${rest%%|*} && return 0; done
  return 1
}
# Every listening port must be one of this checkout's own; another's listener is reported, never shared.
no_foreign() {
  local entry found=0
  for entry in $SERVERS; do
    local name=${entry%%|*} rest=${entry#*|}; local port=${rest%%|*}
    listening $port || continue
    owned $name $port && continue
    local pid=$(listener_pids $port | head -1)
    echo "test-fixtures: port $port ($name) is held by process ${pid:-?} ($(ps -o command= -p ${pid:-0} 2>/dev/null | cut -c1-100)), not by this checkout's fixtures ($STATE); stop it, or wait for the run that started it" >&2
    found=1
  done
  return $found
}
pin() { grep -v '^#' $ROOT/TestSupport/Server/$1 | head -1 | tr -d '[:space:]'; }
# A shared hub must be configured with this checkout's candidate, run its pinned server now,
# and, when NTP_HUB_RUN_DIR is given, use that folder.
hub_matches() {
  local entry
  for entry in $SERVERS; do
    [ "${entry%%|*}" = ntp-server ] || continue
    local rest=${entry#*|}; local port=${rest%%|*}
    listening $port || continue
    curl -s -m 10 http://127.0.0.1:$port/status | python3 -c '
import json, sys
expected_run, named, server, web, port = sys.argv[1:]
try:
    status = json.load(sys.stdin)
except ValueError:
    sys.exit(f"test-fixtures: the hub on port {port} gave no status; it is not shared")
candidate = status.get("candidate") or {}
active = (status.get("server") or {}).get("commit")
# No quotes inside the replacement fields: the scheme'"'"'s actions may run the system python3, older than 3.12.
running = (candidate.get("server_commit"), candidate.get("web_commit"))
if running != (server, web):
    sys.exit(f"test-fixtures: the hub on port {port} runs candidate server {running[0]} web "
             f"{running[1]}, not this checkout'"'"'s server {server} web {web}; it is not shared")
# Check the running identity as well as the configured candidate.
if active != server and not (active is None and not status.get("ready")):
    sys.exit(f"test-fixtures: the hub on port {port} runs server {active}, not this checkout'"'"'s pinned server "
             f"{server}; it is not shared")
folder = status.get("run", "")
if named and folder.rstrip("/") != expected_run.rstrip("/"):
    sys.exit(f"test-fixtures: the hub on port {port} keeps its run folder in {folder}, not NTP_HUB_RUN_DIR "
             f"{expected_run}; stop the fixtures first")
' "$HUB_RUN" "${NTP_HUB_RUN_DIR:-}" "$(pin server-version.txt)" "$(pin web-version.txt)" $port || return 1
  done
  return 0
}
# Runs on different Simulators share the servers: `start` registers its run, `stop` stops them after the last one.
# validation-lock.py holds the checkout-local file lock for this whole command.
kill_servers() {
  python3 Tools/fixture-process.py stop --state "$STATE"
}
launch() { python3 Tools/fixture-process.py launch --state "$STATE" --name "$1" --port "$2" -- ${=3}; }
wait_port() { python3 Tools/fixture-process.py wait-port --state "$STATE" --port "$1"; }
# Each run registers under its device, so a run can only release its own registration: a post-action whose
# pre-action failed, or a stray stop, can no longer stop the servers under another run.
REGISTRY=$STATE/users.d
register() { mkdir -p $REGISTRY; touch $REGISTRY/${DEVICE:-manual}; }
registered() { ls $REGISTRY 2>/dev/null | wc -l | tr -d ' '; }
# The run receipt the UI test bundle checks before any test (AppUITests/FixtureRunGate.swift): this checkout, this
# Simulator, this run (NTP_FIXTURE_INVOCATION: the command's TEST_RUNNER_NTP_FIXTURE_RUN, which the test runner gets
# too) and the process running the test invocation (NTP_FIXTURE_INVOKER: the pre-action's parent, xcodebuild), by its
# process ID and start time. Both are set by the scheme's pre-action; a start without them (by hand) publishes nothing.
# The receipt is removed when a start begins and when a run stops, and published whole, after every server listens and
# the Files storage is seeded.
RUNS=$STATE/runs
void_receipt() { [ -n "$DEVICE" ] && rm -f "$RUNS/$DEVICE.receipt.json"; return 0; }
publish_receipt() {
  [ -n "$DEVICE" ] && [ -n "${NTP_FIXTURE_INVOCATION:-}" ] && [ -n "${NTP_FIXTURE_INVOKER:-}" ] || return 0
  mkdir -p $RUNS
  local seeded=true; [ -z "${NTP_FIXTURE_NO_SEED:-}" ] || seeded=false
  python3 - "$RUNS" "$DEVICE" "$NTP_FIXTURE_INVOCATION" "$ROOT" "${#SERVERS}" "$seeded" "$NTP_FIXTURE_INVOKER" <<'PY'
import json, os, subprocess, sys, tempfile, time
folder, device, invocation, checkout, servers, seeded, invoker = sys.argv[1:]
sys.path.insert(0, os.path.join(checkout, "TestSupport", "Servers"))
from fixture_ports import PORTS
# The invoking process's start, as the UI test bundle reads it (sysctl's start time, whole seconds since 1970).
shown = subprocess.run(["ps", "-o", "lstart=", "-o", "comm=", "-p", str(int(invoker))], capture_output=True, text=True,
                       env={**os.environ, "LC_ALL": "C"})
if shown.returncode != 0 or not shown.stdout.strip():
    sys.exit(f"the invoking process {invoker} is not running")
fields = shown.stdout.split()
started = int(time.mktime(time.strptime(" ".join(fields[:5]), "%a %b %d %H:%M:%S %Y")))
name = os.path.basename(" ".join(fields[5:]))
handle, temporary = tempfile.mkstemp(dir=folder, prefix=".receipt-")
with os.fdopen(handle, "w") as out:
    json.dump({"ports": PORTS, "invocation": invocation, "device": device, "checkout": checkout, "servers": int(servers),
               "seeded": seeded == "true", "invoker": {"pid": int(invoker), "started": started, "name": name}},
              out, sort_keys=True)
    out.write("\n")
os.replace(temporary, os.path.join(folder, device + ".receipt.json"))
PY
}
stop() {
  void_receipt
  rm -f $REGISTRY/${DEVICE:-manual}
  local users=$(registered)
  if [ $users -le 0 ]; then
    kill_servers || return 1
    rm -rf $REGISTRY; echo "test-fixtures: stopped"
  else echo "test-fixtures: $users run(s) still using the servers"; fi
}
start() {
  void_receipt
  # Registrations cover the test's lifetime, including a fixture crash. Only that run's explicit
  # post-action/stop releases its registration; PID disappearance is not a stale-lease rule.
  # Another run of this checkout uses the servers: share them once every listener is checked to be this
  # checkout's (and the hub this run's), and start only the missing ones instead of restarting the set under it.
  if [ $(registered) -gt 0 ]; then
    if ! no_foreign || ! hub_matches; then void_receipt; exit 1; fi
    local shared_failed=0 started=0
    for entry in $SERVERS; do
      local name=${entry%%|*} rest=${entry#*|}; local port=${rest%%|*} cmd=${rest#*|}
      listening $port && continue
      started=1
      launch "$name" "$port" "$cmd" || { shared_failed=1; continue; }
      wait_port $port || { echo "test-fixtures: $name did not listen on $port; see $STATE/$name.log" >&2; shared_failed=1; }
    done
    if [ $shared_failed = 0 ] && seed_files && publish_receipt; then
      register
      [ $started = 0 ] && echo "test-fixtures: servers already listening; shared" || echo "test-fixtures: shared servers completed"
      return
    fi
    void_receipt
    exit 1
  fi
  kill_servers || exit 1
  local failed=0
  for entry in $SERVERS; do
    local name=${entry%%|*} rest=${entry#*|}; local port=${rest%%|*} cmd=${rest#*|}
    if listening $port; then
      local pid=$(listener_pids $port | head -1)
      echo "test-fixtures: port $port ($name) is held by process ${pid:-?} ($(ps -o command= -p ${pid:-0} 2>/dev/null | cut -c1-100)), not by this checkout's fixtures ($STATE)" >&2
      failed=1; continue
    fi
    launch "$name" "$port" "$cmd" || failed=1
  done
  for entry in $SERVERS; do
    local name=${entry%%|*} rest=${entry#*|}; local port=${rest%%|*}
    wait_port $port || { echo "test-fixtures: $name did not listen on $port; see $STATE/$name.log" >&2; failed=1; }
  done
  seed_files || failed=1
  [ $failed = 0 ] && { publish_receipt || failed=1; }
  if [ $failed = 0 ]; then rm -rf $REGISTRY; register; echo "test-fixtures: ${#SERVERS} servers listening"
  else void_receipt; kill_servers; rm -rf $REGISTRY; exit 1; fi
}
# Places the Files-picker documents (TestSupport/Media/files-provider) into the Simulator's local Files storage.
seed_files() {
  [ -n "$DEVICE" ] && [ -z "${NTP_FIXTURE_NO_SEED:-}" ] || return 0
  # The Simulators' data; the script's own tests give a made-up one (TestSupport/Servers/hub/tests/test_fixtures.py).
  local devices=${NTP_SIMULATOR_DEVICES:-$HOME/Library/Developer/CoreSimulator/Devices}
  local group="" meta
  for meta in $devices/$DEVICE/data/Containers/Shared/AppGroup/*/.com.apple.mobile_container_manager.metadata.plist(N); do
    [ "$(plutil -extract MCMMetadataIdentifier raw "$meta" 2>/dev/null)" = group.com.apple.FileProvider.LocalStorage ] && group=${meta:h}
  done
  [ -n "$group" ] || { echo "test-fixtures: no local Files storage on $DEVICE; open the Files app once" >&2; return 1; }
  local store="$group/File Provider Storage" P=TestSupport/Media/files-provider
  mkdir -p "$store"
  # Earlier test exports would trigger the Save picker's replace prompt.
  rm -f "$store"/AntennaPodBackup-*.db(N) "$store"/NotTennaPodBackup-*.db(N) "$store"/antennapod-feeds-*.(opml|html)(N) "$store"/nottennapod-feeds-*.(opml|html)(N) "$store"/antennapod-favorites-*.html(N) "$store"/nottennapod-favorites-*.html(N)
  # The storage's folders are all this seed's own, made again below: any other folder an earlier seed left (under
  # another name) would push the journeys' folders out of the picker's view.
  rm -rf "$store"/*(/N)
  # The database-import journey's backups, under the names it picks: a valid library, a newer schema, a file that is not a database.
  local R=TestSupport/Data/database-restore
  cp $R/android-3.12.1/emulator-parity-library.db "$store/"
  cp $R/invalid/newer-3110001.db "$store/newer-version-backup.db"
  cp $R/invalid/text-file.db "$store/not-a-database.db"
  rm -rf "$store/DatabaseExport"; mkdir "$store/DatabaseExport"
  # The OPML journeys use these fixed library IDs (their Files folders are named after them), so each run also
  # starts their app libraries empty; an earlier run's imported subscriptions would otherwise still be there.
  # The app's data container is found by its metadata, as the Files storage is: `simctl get_app_container` answers
  # only for a booted device, and the pre-action runs before xcodebuild boots a shut-down one.
  local id app apps=()
  for meta in $devices/$DEVICE/data/Containers/Data/Application/*/.com.apple.mobile_container_manager.metadata.plist(N); do
    [ "$(plutil -extract MCMMetadataIdentifier raw "$meta" 2>/dev/null)" = org.nottennapod.app ] && apps+=(${meta:h})
  done
  for id in 9A490CDF-7E51-457F-9576-188511EB247C F0483971-C6CE-430B-ACAA-EB6A521272AC C49DFF3B-C214-4EE7-A820-1FFAE7CB4EFF \
            5C4734B7-61CA-487F-B3AC-5ED0BFAE3208 39724F84-202F-4455-9037-1ED941C991C9; do
    rm -rf "$store/OPML-$id"; mkdir "$store/OPML-$id"; cp $P/OPML/*.opml "$store/OPML-$id/"
    for app in $apps; do rm -rf "$app/Library/Application Support/UITests-$id"; done
  done
  echo "test-fixtures: Files storage seeded"
}
status() { for entry in $SERVERS; do local name=${entry%%|*} rest=${entry#*|}; local port=${rest%%|*}; listening $port && echo "up   $port $name" || echo "DOWN $port $name"; done; }
# Xcode ignores the scheme pre-action's exit code. Invalidate the previous receipt first,
# then admit only a new invocation, even if the device moved between lanes.
pre_action() {
  local invocation=${TEST_RUNNER_NTP_FIXTURE_RUN:-} used=$ROOT/.work/test-fixtures/runs/$DEVICE.used
  mkdir -p ${used:h} && void_receipt || return 1
  if [[ -z $invocation ]]; then
    print -u2 "test-fixtures: give each xcodebuild test a new TEST_RUNNER_NTP_FIXTURE_RUN"
    return 1
  fi
  if grep -qxF -- "$invocation" "$used" 2>/dev/null || ! print -r -- "$invocation" >> "$used"; then
    print -u2 "test-fixtures: the run $invocation was used before on this Simulator, or cannot be recorded"
    return 1
  fi
  export NTP_FIXTURE_INVOCATION=$invocation
  start
}

case ${1:-} in
  pre-action) pre_action > "$STATE/pre-action.log" 2>&1;;
  post-action) stop > "$STATE/post-action.log" 2>&1;;
  start) start;; seed) seed_files;; stop) stop;; status) status;; *) echo "usage: $0 start|stop|status|seed [device-udid]" >&2; exit 2;; esac
