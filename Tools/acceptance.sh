#!/bin/zsh
# The test runs made on request (docs/TESTING.md, "Test tiers"): SHORT, MEDIUM and FULL, and the integration
# acceptance A (PROTOCOL §16), which FULL includes. Runs one phase's rows in order and writes
# .work/acceptance/<run>/summary.md with the iOS commit, each row's command, duration, load averages and result; with
# acceptance A's rows also the server and web commits, the candidate, the seed, the clock offsets the hub recorded and
# the PROTOCOL §16 scenario rows still pending.
#
#   Tools/acceptance.sh short|medium|full|A [--run <name>] [--only <row>[,<row>…]] [--seed <n>] [--keep-going] [--keep] [--list]
#   NTP_ACCEPTANCE_IPHONE, NTP_ACCEPTANCE_IPAD and NTP_ACCEPTANCE_DUO (default "iPhone 18 Pro", "iPad Pro 13-inch (M5)"
#   and "iPhone Duo") name the Simulators.
#
# The tiers' area filters, view-target suite lists and journey batches are docs/TESTING.md's shell blocks, read from
# there so there is one copy. Before anything runs, it refuses an empty or unknown --only name, a missing or empty
# selection, and journey selections that do not match the journey classes either way; a row that runs no test fails.
# FULL and acceptance A clear the short seeds and size overrides, so they run every seed and size.
# Tools/tests/test_acceptance.py checks these refusals.
#
# Rows of phase A: the candidate; the hub's own tests; the server's `make check build cross-build` on the candidate's
# source, with the long race run (LONG_RACE=1), whose race run is the media acceptance (ffmpeg required), then the
# importer's queue budget at full size (make check runs it only under race, smaller); the web client's `npm run check`
# and its journeys, player and layout suites on the candidate (NTP_SERVER_BINARY); the iOS host suites of the attachment
# and the exchange against the candidate; the attach journeys and the hub smoke on the iPhone (UI: one Simulator,
# nothing else heavy); the server witness on the journeys' data. Each row's output is in <row>.log; the
# journeys' hub keeps its folder (server data, event log, witness copies) in hub/. A failed run keeps everything; a
# passing run drops the server's data copies. NTP_ACCEPTANCE=<seed> is exported to every row (the sweeps read it).
set -u
root=${0:A:h:h}
cd $root
phase=${1:-}
[[ $phase == (short|medium|full|A) ]] || { print -u2 "usage: $0 short|medium|full|A [--run <name>] [--only <rows>] [--seed <n>] [--keep-going] [--keep] [--list]"; exit 2 }
shift
run_name=$(date -u +%Y%m%dT%H%M%SZ)-$phase
only_given=0 only_list="" seed=$(( (RANDOM << 15) | RANDOM )) keep_going=0 keep=0 list=0
while (( $# )); do
  case $1 in
    --run) run_name=$2; shift;;
    --only) only_given=1 only_list=${2-}; shift;;
    --seed) seed=$2; shift;;
    --keep-going) keep_going=1;;
    --keep) keep=1;;
    --list) list=1;;
    *) print -u2 "unknown option $1"; exit 2;;
  esac
  shift
done
export NTP_ACCEPTANCE=$seed
# The Simulators, by name: the UI journeys and the iPhone's view tests run on the first.
iphone=${NTP_ACCEPTANCE_IPHONE:-iPhone 18 Pro}
ipad=${NTP_ACCEPTANCE_IPAD:-iPad Pro 13-inch (M5)}
duo=${NTP_ACCEPTANCE_DUO:-iPhone Duo}

# The tiers' filters and lists (docs/TESTING.md): SHORT's and MEDIUM's selections, the area filters, the host suites
# compiled into the view target by class, and the journey batches. Each must be there and not empty.
eval "$(grep -E '^(core|short|short_views|short_journey|medium_journeys|library|sync_server|playback|engine_only|media|network|foundation|device|journeys[1-8])=' docs/TESTING.md)"
for v in core short short_views short_journey medium_journeys library sync_server playback engine_only media network foundation device journeys{1..8}; do
  [[ -n ${(P)v} ]] || { print -u2 "acceptance: docs/TESTING.md defines no $v"; exit 2 }
done
view_host=($engine_only $media $network $foundation)
batched=($journeys1 $journeys2 $journeys3 $journeys4 $journeys5 $journeys6 $journeys7 $journeys8)
# The journey classes and their test methods: every XCTestCase subclass in AppUITests, directly or through another
# class, with the test methods its body and its extensions declare, one class a line ("Class testA testB"). Comments
# and string literals are read past; a class header it cannot read, or a class declared twice, fails.
journey_index=$(python3 -I - AppUITests/*.swift <<'PY'
import re, sys

def code(text):
    """The source with comments and string literals blanked, newlines kept (interpolations are code)."""
    out, i, n = [], 0, len(text)
    def blank(a, b):
        out.append(re.sub(r"[^\n]", " ", text[a:b]))
    def string(i):
        m = re.match(r'(#*)("""|")', text[i:])
        hashes, close = m.group(1), m.group(2) + m.group(1)
        j = i + len(m.group(0))
        while j < n:
            if text.startswith("\\" + hashes + "(", j):
                blank(i, j + len(hashes) + 2)
                j = code_until(j + len(hashes) + 2, ")")
                i = j
                continue
            if text[j] == "\\" and not hashes:
                j += 2
                continue
            if text.startswith(close, j):
                j += len(close)
                break
            j += 1
        blank(i, j)
        return j
    def code_until(i, end):
        depth = 0
        while i < n:
            c = text[i]
            if text.startswith("//", i):
                j = text.find("\n", i)
                j = n if j < 0 else j
                blank(i, j)
                i = j
            elif text.startswith("/*", i):
                depth_c, j = 1, i + 2
                while j < n and depth_c:
                    if text.startswith("/*", j):
                        depth_c, j = depth_c + 1, j + 2
                    elif text.startswith("*/", j):
                        depth_c, j = depth_c - 1, j + 2
                    else:
                        j += 1
                blank(i, j)
                i = j
            elif c == '"' or re.match(r'#+"', text[i:i + 8]):
                i = string(i)
            else:
                if end and c == "(":
                    depth += 1
                elif end and c == ")":
                    if depth == 0:
                        out.append(c)
                        return i + 1
                    depth -= 1
                out.append(c)
                i += 1
        return i
    code_until(0, None)
    return "".join(out)

def body(source, start):
    """The text between the brace at start and its match."""
    depth, i = 0, start
    while i < len(source):
        if source[i] == "{":
            depth += 1
        elif source[i] == "}":
            depth -= 1
            if depth == 0:
                return source[start + 1:i]
        i += 1
    sys.exit(f"acceptance: an unclosed declaration in AppUITests near {source[start:start + 40]!r}")

def tests(inner):
    """The test methods declared directly in a type's body (not in a nested type)."""
    found, depth, i = [], 0, 0
    for m in re.finditer(r"[{}]|\bfunc\s+(test\w*)\s*\(", inner):
        if m.group(0) == "{":
            depth += 1
        elif m.group(0) == "}":
            depth -= 1
        elif depth == 0:
            found.append(m.group(1))
    return found

declared, methods = {}, {}
for path in sys.argv[1:]:
    source = code(open(path, encoding="utf-8").read())
    for m in re.finditer(r"\bclass\s+(?!(?:func|var|let|subscript|override|final|static)\b)([A-Za-z_]\w*)", source):
        name = m.group(1)
        header = re.match(r"\s*(?::([^{]*))?\{", source[m.end():])
        if not header:
            sys.exit(f"acceptance: cannot read the class header of {name} in {path}")
        inherited = [t.strip() for t in (header.group(1) or "").split(",") if t.strip()]
        declared.setdefault(name, []).append((inherited[0].split(".")[-1] if inherited else "", path))
        methods.setdefault(name, []).extend(tests(body(source, m.end() + header.end() - 1)))
    for m in re.finditer(r"\bextension\s+([A-Za-z_]\w*)\b[^{]*\{", source):
        methods.setdefault(m.group(1), []).extend(tests(body(source, m.end() - 1)))
journeys, grown = set(), True
while grown:
    grown = False
    for name, declarations in declared.items():
        if name not in journeys and any(parent == "XCTestCase" or parent in journeys for parent, _ in declarations):
            journeys.add(name)
            grown = True
# A test class, or a class one is built on, declared more than once (private classes of different files can share a
# name) leaves which class owns a method unknown.
for name in sorted(journeys):
    if len(declared[name]) > 1:
        sys.exit(f"acceptance: the journey class {name} is declared more than once ({', '.join(p for _, p in declared[name])})")
for name in sorted(journeys):
    print(" ".join([name] + methods.get(name, [])))
PY
) || exit 2
classes=(${${(f)journey_index}%% *})
(( ${#classes} )) || { print -u2 "acceptance: no journey class found in AppUITests"; exit 2 }
missing=(${classes:|batched}) unknown=(${batched:|classes}) unique=(${(u)batched})
(( ${#missing} == 0 )) || { print -u2 "acceptance: no journey batch in docs/TESTING.md names ${missing[*]}"; exit 2 }
(( ${#unknown} == 0 )) || { print -u2 "acceptance: the journey batches in docs/TESTING.md name ${unknown[*]}, which is no journey class"; exit 2 }
(( ${#unique} == ${#batched} )) || { print -u2 "acceptance: a journey class is in two batches in docs/TESTING.md"; exit 2 }
# SHORT's and MEDIUM's journeys: a class, or a class and one of its own test methods, each named literally.
for journey in $short_journey $medium_journeys; do
  class=${journey%%/*} method=${journey#*/}
  [[ $journey == */* ]] || method=""
  [[ $class =~ '^[A-Za-z_][A-Za-z0-9_]*$' && ( -z $method || $method =~ '^[A-Za-z_][A-Za-z0-9_]*$' ) ]] ||
    { print -u2 "acceptance: docs/TESTING.md selects the journey $journey, which is no class or class/method name"; exit 2 }
  (( ${classes[(Ie)$class]} )) || { print -u2 "acceptance: docs/TESTING.md selects the journey $journey, but $class is no journey class"; exit 2 }
  entry=${(M)${(f)journey_index}:#$class(| *)}
  if [[ -n $method ]] && (( ! ${${=entry}[(Ie)$method]} )); then
    print -u2 "acceptance: docs/TESTING.md selects the journey $journey, but $class has no test $method"; exit 2
  fi
done
# The view tests on one Simulator, and journey classes on the iPhone, with a result bundle per row.
views() {
  local device=$1; shift
  xcodebuild test -project NotTennaPod.xcodeproj -scheme NotTennaPodViewTests -destination "platform=iOS Simulator,name=$device" \
    -parallel-testing-enabled NO -derivedDataPath .work/view -resultBundlePath $run/$name.xcresult "$@"
}
# Each journey invocation names its own run, which the scheme's pre-action and the UI test bundle's fixture check
# require (AppUITests/FixtureRunGate.swift). Its hub starts in a fresh folder: only acceptance A's journeys keep theirs
# (NTP_HUB_RUN_DIR) for the witness, and a kept folder that already holds a batch's evidence refuses the next batch.
journeys() {
  env -u NTP_HUB_RUN_DIR TEST_RUNNER_NTP_FIXTURE_RUN=$(uuidgen) xcodebuild test -project NotTennaPod.xcodeproj -scheme NotTennaPod -destination "platform=iOS Simulator,name=$iphone" \
    -parallel-testing-enabled NO -derivedDataPath .work/journeys -resultBundlePath $run/$name.xcresult "${@/#/-only-testing:NotTennaPodUITests/}"
}

# The change-set oracle reads the whole visible model inside every write transaction, and the work meter counts those
# reads, so the suites that measure a transaction's work (its steps, rows and pages against the library's size) cannot
# hold under it; the oracle rows skip them, and they run, unchanged, in the host rows.
oracle_skip='\.(ServerChangeSetBudgetTests|ServerDirectUnitCostTests|ServerSaveWorkTests)/|ServerBoundedCutoverTests/(aStagedCatalogsTransactionsDoNotGrowWithTheCatalog|aCatalogRevealIsFlatInTheExistingLibrary)'

# name|what|command (run in the repository root; $run, $name, $binary, $web, $go, $iphone, $ipad and $duo are set).
# One invocation each; batches stay within 45 minutes.
rows_short=(
  "host|Host: the core (data never lost, exact Android interchange), the contract vectors, the frozen references, and the short read-model, change-capture and exchange-crash sequences|NTP_SEEDS=short Tools/test-host.sh --filter \"\$core\" --filter \"\$short\""
  "audio|Real-time audio: the renderer never starves at 1x, 1.75x and 3x with the main thread blocked and every core loaded (alone; a quiet Mac)|Tools/test-host.sh --filter '\\.PCMRealTimeStarvationTests/'"
  "iphone|iPhone views: OPML, statistics text and feed links on the device's parsers and formatters, lists patched in place equal a fresh open, the shell through resizing, the player and the rows' VoiceOver labels|views \"\$iphone\" \${short_views/#/-only-testing:NotTennaPodViewTests/}"
  "journey|A journey on the iPhone: a downloaded MP3 plays with processing, seeks and keeps its place across a relaunch|journeys \$short_journey"
)
# Host batches: every suite once, at the given seeds.
host_rows() {
  local seeds=$1 what=$2
  print -r -- "host-1|Host, $what: the exchange, recovery and change-set suites|$seeds Tools/test-host.sh --filter '\\.Server(Exchange|Recovery|ChangeSet)'"
  print -r -- "host-2|Host, $what: the rest of server sync|$seeds Tools/test-host.sh --filter \"\$sync_server\" --skip '\\.Server(Exchange|Recovery|ChangeSet)'"
  print -r -- "host-3|Host, $what: the library|$seeds Tools/test-host.sh --filter \"\$library\""
  print -r -- "host-4|Host, $what: playback|$seeds Tools/test-host.sh --filter \"\$playback\" --skip \"\$library\""
  print -r -- "host-5|Host, $what: every other suite|$seeds Tools/test-host.sh --skip \"\$sync_server\" --skip \"\$library\" --skip \"\$playback\""
}
rows_medium=(
  ${(f)"$(host_rows NTP_SEEDS=short 'short seeds')"}
  "iphone-host|The host suites compiled into the view target, on the iPhone, short seeds|TEST_RUNNER_NTP_SEEDS=short views \"\$iphone\" \${view_host/#/-only-testing:NotTennaPodViewTests/}"
  "iphone-views|The view suites on the iPhone|TEST_RUNNER_NTP_SEEDS=short views \"\$iphone\" \${view_host/#/-skip-testing:NotTennaPodViewTests/}"
  "journeys|Journeys on the iPhone: playback, the Android backup and OPML files, lists, and switching libraries|journeys \$medium_journeys"
)
rows_full=(
  ${(f)"$(host_rows '' 'every seed and case')"}
  "iphone-host|The host suites compiled into the view target, on the iPhone|views \"\$iphone\" \${view_host/#/-only-testing:NotTennaPodViewTests/}"
  "iphone-views|The view suites on the iPhone|views \"\$iphone\" \${view_host/#/-skip-testing:NotTennaPodViewTests/}"
  "ipad-views|The view suites and the device-dependent host suites on the iPad|views \"\$ipad\" \${view_host/#/-skip-testing:NotTennaPodViewTests/}"
  "duo-views|The view suites and the device-dependent host suites on the Duo|views \"\$duo\" \${view_host/#/-skip-testing:NotTennaPodViewTests/}"
  "journeys-1|Journeys on the iPhone, batch 1|journeys \$journeys1"
  "journeys-2|Journeys on the iPhone, batch 2|journeys \$journeys2"
  "journeys-3|Journeys on the iPhone, batch 3|journeys \$journeys3"
  "journeys-4|Journeys on the iPhone, batch 4|journeys \$journeys4"
  "journeys-5|Journeys on the iPhone, batch 5|journeys \$journeys5"
  "journeys-6|Journeys on the iPhone, batch 6|journeys \$journeys6"
  "journeys-7|Journeys on the iPhone, batch 7|journeys \$journeys7"
  "journeys-8|Journeys on the iPhone, batch 8|journeys \$journeys8"
  "scale-1|Power-user libraries on a release build: the episode lists' sequences|NTP_SCALE=1 Tools/test-host.sh -c release --filter '\\.LibraryScreenModelEquivalenceTests/'"
  "scale-2|Power-user libraries on a release build: the other screens' sequences|NTP_SCALE=1 Tools/test-host.sh -c release --filter '\\.LibraryScreenOtherScreensTests/'"
  "scale-3|Power-user libraries on a release build: derived data, keyed reads, the budgets, change sets and refresh|NTP_SCALE=1 Tools/test-host.sh -c release --filter '\\.(DerivedScale|DerivedSequence|KeyedReads|LibraryMemoryBudget|LibraryScreenBudget|ProjectedTextChange|RefreshWorkerCold|ServerChangeSetBudget|ServerChangeSetScale)Tests/'"
  "starvation|No starvation while a 20,000-episode sync applies (a quiet Mac)|NTP_SYNC_STARVATION=20000 Tools/test-host.sh --filter '\\.SyncLoadStarvationTests/'"
  "change-oracle-1|Every transaction of the exchange, recovery and change-set suites against the change-set oracle|NTP_CHANGE_ORACLE=1 Tools/test-host.sh --filter '\\.Server(Exchange|Recovery|ChangeSet)' --skip \"\$oracle_skip\""
  "change-oracle-2|Every transaction of the rest of server sync against the change-set oracle|NTP_CHANGE_ORACLE=1 Tools/test-host.sh --filter \"\$sync_server\" --skip '\\.Server(Exchange|Recovery|ChangeSet)' --skip \"\$oracle_skip\""
  "release|The Release build compiles|xcodebuild build -project NotTennaPod.xcodeproj -scheme NotTennaPod -configuration Release -destination 'generic/platform=iOS' -derivedDataPath .work/release CODE_SIGNING_ALLOWED=NO"
)
rows_A=(
  "candidate|The release candidate: the pinned server with the pinned web client|zsh Tools/ntp-server.sh --with-web && zsh Tools/ntp-server.sh --web-copy && \$binary --version"
  "hub|The hub's own tests (proxy modes, publisher, bridge, transplant, lifecycle with the candidate)|python3 -m unittest discover -s TestSupport/Servers/hub/tests -t TestSupport/Servers -v"
  "server|Server: make check build cross-build on the candidate's source, then the importer's queue budget at full size|rm -rf \$run/server-src && cp -c -R \${binary:h}/src \$run/server-src && make -C \$run/server-src check build cross-build GO=\$go LONG_RACE=1 && GOFLAGS= python3 \$run/server-src/scripts/check_ops.py select --go \$go --tests internal/importer:TestImportQueueAdmissionBudget -- -timeout 0"
  "web-check|Web: npm run check in the pinned web copy|cd \$web && npm run check"
  "web-journeys|Web: journeys, player and layout suites on the candidate|cd \$web && export NTP_SERVER=\${binary:h}/src NTP_SERVER_BINARY=\$binary && npm run journeys && npm run player && npm run layout"
  "ios-parser-latency|iOS parser latency in a quiet host slot, with its existing cancellation and memory assertions|Tools/test-host.sh --build-path .work/acceptance-build --filter ParityLatencyTests"
  "ios-pcm-safety|iOS real-time PCM starvation in a quiet host slot, with its existing audio safety assertions|Tools/test-host.sh --build-path .work/acceptance-build --filter PCMRealTimeStarvationTests"
  "ios-host|iOS host: contract vectors, recording, accounts, exchange (scenarios 1-13, 20-23) and the hub smoke against the candidate|NTP_SERVER_BINARY=\$binary Tools/test-host.sh --build-path .work/acceptance-build --filter 'Contract|ServerRecording|ServerAgreement|ServerAccounts|ServerClient|ServerExchange|HubProxySmoke'"
  "ios-journeys|iOS UI journeys on the iPhone: attachment, logout, switching and the hub smoke|export NTP_HUB_RUN_DIR=\$run/hub && Tools/test-fixtures.sh start && TEST_RUNNER_NTP_FIXTURE_RUN=\$(uuidgen) xcodebuild test -project NotTennaPod.xcodeproj -scheme NotTennaPod -destination \"platform=iOS Simulator,name=\$iphone\" -derivedDataPath .work/acceptance-build/xcode -parallel-testing-enabled NO -resultBundlePath \$run/ios-journeys.xcresult -only-testing:NotTennaPodUITests/ServerSynchronizationJourneyTests -only-testing:NotTennaPodUITests/LibrarySwitchJourneyTests -only-testing:NotTennaPodUITests/ServerAcceptanceHubSmokeTests"
  "witness|The server witness on the journeys' data directory|curl -sf -m 3600 -X POST -H 'Content-Type: application/json' -d '{}' http://127.0.0.1:18831/server/witness | python3 -c 'import json,sys; e=json.load(sys.stdin); print(e); sys.exit(0 if e.get(\"passed\") else 1)'"
)

rows_full+=($rows_A)
rows=("${(@P)${:-rows_$phase}}")
names=(${rows%%|*})
# --only: every name must be one of this phase's rows, and at least one must be given.
selected=($names)
if (( only_given )); then
  wanted=(${(s:,:)only_list})
  (( ${#wanted} )) || { print -u2 "acceptance: --only names no row (the rows of $phase: ${names[*]})"; exit 2 }
  unknown=(${wanted:|names})
  (( ${#unknown} == 0 )) || { print -u2 "acceptance: --only names ${unknown[*]}, which is no row of $phase (its rows: ${names[*]})"; exit 2 }
  selected=(${names:*wanted})
fi
only=,${(j:,:)selected},
# Acceptance A's preparation (the candidate, the hub's summary) only when one of its rows runs.
with_A=0
for name in ${rows_A%%|*}; do (( ${selected[(Ie)$name]} )) && with_A=1; done
# FULL and acceptance A run every seed and size: the short set and the size overrides are cleared.
cleared=()
if [[ $phase == (full|A) ]]; then
  for v in NTP_SEEDS NTP_CHANGESET_SEEDS NTP_CHANGESET_SEED NTP_CHANGESET_STEPS NTP_CHANGESET_EPISODES; do
    for w in $v TEST_RUNNER_$v; do [[ -n ${(P)w-} ]] && cleared+=($w); unset $w; done
  done
fi

# The PROTOCOL §16 scenarios of acceptance A: where each is evidenced now, or why it is pending. Never a stand-in pass.
matrix=(
  "1|pending|iOS journeys; a cross-client journey"
  "2|pending|a cross-client journey and the server-crash sweep"
  "3|pending|a cross-client journey"
  "4|pending|iOS journeys"
  "5|pending|iOS journeys"
  "6|pending|iOS journeys"
  "7|pending|iOS journeys"
  "8|run|ios-host (ServerExchangeScenarioTests)"
  "8a|pending|iOS journeys"
  "8b|pending|iOS journeys"
  "8c|partial|ios-host with stand-ins; the recorder's rerun needs the iOS journeys"
  "8d|pending|iOS journeys"
  "9|run|ios-host (ServerExchangeScenarioTests)"
  "10|pending|iOS journeys"
  "11|pending|iOS journeys"
  "12|run|ios-host (ServerExchangeScenarioTests)"
  "13|pending|a cross-client journey"
  "14|pending|iOS journeys"
  "15|pending|iOS journeys"
  "16|pending|iOS journeys"
  "17|pending|iOS journeys"
  "17a|pending|iOS journeys"
  "17b|pending|iOS journeys"
  "18|pending|iOS journeys"
  "19|pending|iOS journeys"
  "20|pending|iOS journeys"
  "21|pending|iOS journeys"
  "22|pending|iOS journeys"
  "23|partial|ios-host, ios-journeys (attach journeys); the extension (no media request reaches Pub) is pending"
  "24|pending|a cross-client journey"
  "25|pending|a cross-client journey (R is ready in the hub)"
  "26|pending|iOS journeys"
  "27|run|ios-host (accounts), web-journeys"
  "28|pending|iOS journeys"
  "29|pending|iOS journeys"
  "30|pending|iOS journeys"
  "31|pending|iOS journeys"
  "32|pending|iOS journeys"
  "33|pending|iOS journeys"
  "34|pending|iOS journeys"
  "35|pending|iOS journeys"
  "36|pending|iOS journeys"
  "37|pending|iOS journeys"
  "38|pending|iOS journeys"
  "39|pending|a cross-client journey"
  "40|run|web-journeys (web only)"
  "41|pending|iOS journeys"
  "42|partial|ios-host (the exchange's part); a cross-client journey pending"
  "43|pending|iOS journeys"
  "44|pending|iOS journeys"
  "45|pending|iOS journeys"
  "46|pending|iOS journeys (scenario 46's vectors)"
)

if (( list )); then
  for entry in $rows; do print -r -- "${entry%%|*}: $(cut -d'|' -f2 <<< $entry)"; done
  exit 0
fi

run=$root/.work/acceptance/$run_name
mkdir -p $run
summary=$run/summary.md
load() { sysctl -n vm.loadavg | tr -d '{}' | awk '{print $1" "$2" "$3}' }
binary="" web=""
if (( with_A )); then
  binary=$(zsh Tools/ntp-server.sh --with-web 2>$run/candidate-build.log) || { print -u2 "acceptance: the candidate did not build; see $run/candidate-build.log"; exit 1 }
  web=$(zsh Tools/ntp-server.sh --web-copy 2>>$run/candidate-build.log) || { print -u2 "acceptance: the web copy failed; see $run/candidate-build.log"; exit 1 }
fi
go=$(sh Tools/checkouts.sh go)
ios=$(git rev-parse HEAD)
dirty=$([[ -n $(git status --porcelain --untracked-files=no) ]] && print " (with uncommitted changes)")
grep_pin() { grep -v '^#' TestSupport/Server/$1 | head -1 | tr -d '[:space:]' }

{
  print "# Run $run_name (${${phase:u}/A/acceptance A})"
  print
  print -r -- "- Started (UTC): $(date -u '+%Y-%m-%d %H:%M:%S'), load average $(load)"
  print -r -- "- iOS: \`$ios\` ($(git rev-parse --abbrev-ref HEAD))$dirty"
  if (( with_A )); then
    print -r -- "- Server: \`$(grep_pin server-version.txt)\`; web: \`$(grep_pin web-version.txt)\`"
    print -r -- "- Candidate: \`${binary#$root/}\` ($($binary --version 2>/dev/null))"
    print -r -- "- Seed: NTP_ACCEPTANCE=$seed (rerun with \`Tools/acceptance.sh $phase --seed $seed\`)"
  fi
  (( ${#cleared} )) && print -r -- "- Cleared for every seed and size: ${cleared[*]}"
  print
  print "| Row | What | Started (UTC) | Duration | Load (1, 5, 15 min) | Result |"
  print "| --- | --- | --- | --- | --- | --- |"
} > $summary

failed=0
for entry in $rows; do
  name=${entry%%|*} rest=${entry#*|}
  what=${rest%%|*} command=${rest#*|}
  if [[ $only != *,$name,* ]]; then
    print "| $name | $what | | | | not selected (--only) |" >> $summary
    continue
  fi
  if (( failed && !keep_going )); then
    print "| $name | $what | | | | not run (an earlier row failed) |" >> $summary
    continue
  fi
  [[ $command == *(xcodebuild test|'views "'|'journeys $')* ]] && print "acceptance: $name runs on a Simulator (one at a time; nothing else heavy)"
  print "acceptance: $name ..."
  started=$(date -u +%H:%M:%S) before=$(load) begin=$SECONDS
  print -r -- "\$ $command" > $run/$name.log
  ( eval $command ) >> $run/$name.log 2>&1
  code=$? none=""
  seconds=$(( SECONDS - begin ))
  # A test row passes only if it ran a test: a filter or class that matches nothing runs none and exits 0.
  if (( code == 0 )) && [[ $command == *(test-host.sh|xcodebuild test|'views "'|'journeys $')* ]] &&
     ! grep -Eq 'Test run with [1-9][0-9]* tests?|Executed [1-9][0-9]* tests?' $run/$name.log; then
    code=3 none=", it ran no test"
  fi
  result=$([[ $code == 0 ]] && print pass || print "**fail** (exit $code$none, see $name.log)")
  (( code == 0 )) || failed=1
  print "| $name | $what | $started | $(( seconds / 60 ))m $(( seconds % 60 ))s | $before | $result |" >> $summary
  print "acceptance: $name $result"
done

# Acceptance A's journeys' hub stops with the fixtures (their run registry is this checkout's).
if (( with_A )) && [[ $only == *,ios-journeys,* || $only == *,witness,* ]]; then
  Tools/test-fixtures.sh stop > $run/fixtures-stop.log 2>&1 || failed=1
fi

(( with_A )) && {
  print
  print "## Clock offsets"
  print
  offsets=""
  [[ -f $run/hub/events.jsonl ]] && offsets=$(python3 TestSupport/Servers/hub/summary.py clock-offsets $run/hub/events.jsonl)
  print -r -- "${offsets:-- none recorded by the journeys' hub or the server (the hub and ios-host rows start their own servers)}"
  print
  print "## PROTOCOL §16 scenarios in this phase"
  print
  print "| Row | Status | Evidence or what it waits for |"
  print "| --- | --- | --- |"
  for entry in $matrix; do
    print "| ${entry%%|*} | $(cut -d'|' -f2 <<< $entry) | $(cut -d'|' -f3- <<< $entry) |"
  done
} >> $summary
{
  print
  print "Finished (UTC) $(date -u '+%Y-%m-%d %H:%M:%S'), load average $(load). Result: $([[ $failed == 0 ]] && print 'every row run passed' || print 'FAILED')."
} >> $summary

if (( failed == 0 && !keep )); then
  rm -rf $run/server-src $run/hub/server/data $run/hub/witness/*/data(N)
fi
print "acceptance: summary in $summary"
exit $failed
