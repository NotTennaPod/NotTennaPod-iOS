#!/bin/zsh
# Change, release and optional wider checks, and the candidate, hub tests and witness shared with acceptance A.
# Each row has a wall limit in seconds. On a shared Mac, NTP_RUNNER names the resource runner
# (run.py). It grants each row its own resources so a quiet row never waits on its own parent.
set -u
root=${0:A:h:h}
cd $root
phase=${1:-}
[[ $phase == (change|release|medium|full|A) ]] || { print -u2 "usage: $0 release --since <ref>|medium|full|A [--run <name>] [--only <rows or Suite/method>] [--seed <n>] [--layout] [--playback] [--journey <class>] [--keep] [--list]"; exit 2 }
shift
run_name=$(date -u +%Y%m%dT%H%M%SZ)-$phase
since="" only_given=0 only_list="" seed=$(( (RANDOM << 15) | RANDOM )) layout=0 playback_changed=0 keep=0 list=0
extra_journeys=()
while (( $# )); do
  case $1 in
    --since) (( $# >= 2 )) || { print -u2 "acceptance: --since needs a ref"; exit 2 }; since=$2; shift;;
    --shards) NTP_SHARDS=$2; shift;;
    --run) run_name=$2; shift;;
    --only) (( $# >= 2 )) || { print -u2 "acceptance: --only names no row"; exit 2 }; only_given=1 only_list=$2; shift;;
    --seed) seed=$2; shift;;
    --layout) layout=1;;
    --playback) playback_changed=1;;
    --journey) extra_journeys+=("$2"); shift;;
    --keep) keep=1;;
    --list) list=1;;
    *) print -u2 "unknown option $1"; exit 2;;
  esac
  shift
done
if [[ $phase == (change|release) ]]; then
  [[ -n $since || $only_given == 1 ]] || { print -u2 "acceptance: $phase needs --since <ref> or --only"; exit 2 }
elif [[ -n $since ]]; then
  print -u2 "acceptance: --since is for the change or release check"; exit 2
fi
export NTP_ACCEPTANCE=$seed
# The Simulators, by name: the UI journeys and the iPhone's view tests run on the first.
iphone=${NTP_ACCEPTANCE_IPHONE:-NTP iPhone 1}
ipad=${NTP_ACCEPTANCE_IPAD:-NTP iPad}
duo=${NTP_ACCEPTANCE_DUO:-NTP Duo}

# The selections in docs/TESTING.md are the ones the runner executes.
eval "$(grep -E '^(medium_journeys|quiet|sync_server|engine_only|media|network|foundation|device|ios_boundary_host)=' docs/TESTING.md)"
for v in medium_journeys quiet sync_server engine_only media network foundation device ios_boundary_host; do
  [[ -n ${(P)v-} ]] || { print -u2 "acceptance: docs/TESTING.md defines no $v"; exit 2 }
done
medium_journeys+=($extra_journeys)
medium_journeys=(${(u)medium_journeys})
view_host=($engine_only $media $network $foundation $device)
host_filters=() planned=() planned_views=() planned_journeys=() areas=() edges=() unmapped=()
all_views=0 exact_test=() exact_filter=() exact_row=()
selection=$(python3 Tools/check_selection.py "$phase" "$since") || exit 2
eval "$selection"
timed=($(awk '{print $1}' Tools/journey-seconds.txt))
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
missing=(${classes:|timed}) unknown=(${timed:|classes}) unique=(${(u)timed})
(( ${#missing} == 0 )) || { print -u2 "acceptance: no duration in Tools/journey-seconds.txt for ${missing[*]}"; exit 2 }
(( ${#unknown} == 0 )) || { print -u2 "acceptance: Tools/journey-seconds.txt names ${unknown[*]}, which is no journey class"; exit 2 }
(( ${#unique} == ${#timed} )) || { print -u2 "acceptance: duplicate class in Tools/journey-seconds.txt"; exit 2 }
if [[ -z $since ]]; then planned_journeys=($classes); fi
if (( only_given )) && [[ $only_list == *Tests(|/*) && $only_list != *,* ]]; then
  selection=$(python3 Tools/check_selection.py only "$only_list") || exit 2
  eval "$selection"
  only_list=$exact_row[1]
  case $only_list in
    journeys) planned_journeys=($exact_test); medium_journeys=($exact_test);;
    views|iphone-views|ipad-views|duo-views) planned_views=($exact_test); all_views=0; layout=0;;
    iphone-host) ios_boundary_host=($exact_test);;
    host|playback|corpus|audio|parser|starvation|scale-*) ;;
    *) print -u2 "acceptance: invalid test row $only_list"; exit 2;;
  esac
  if [[ $phase == release && $only_list == (iphone|ipad|duo)-views ]]; then only_list=views; fi
fi
for journey in $medium_journeys $planned_journeys; do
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
# Only the shared runner needs to know about machine-wide slots and devices.
bounded() {
  if [[ -n ${NTP_RUNNER:-} ]]; then
    python3 "$NTP_RUNNER" "$run_name-$name" --limit "$limit" "${resources[@]}" -- "$@"
  else
    /usr/bin/timeout -k 30s "$limit" "$@"
  fi
}

# Reserve all destinations for one build. Keep the retained hub on lane one.
views() {
  local -a options destinations
  if [[ $row == iphone-host ]]; then
    TEST_RUNNER_NTP_SEEDS=short Tools/test-simulators.sh views "$run/$name.xcresult" "$iphone" -- ${ios_boundary_host/#/-only-testing:NotTennaPodViewTests/}
    return
  fi
  destinations=("$iphone")
  local delimiter=--
  case $row in
    ipad-views) destinations=("$ipad");;
    duo-views) destinations=("$duo");;
    views)
      if [[ $exact_row == ipad-views ]]; then destinations=("$ipad")
      elif [[ $exact_row == duo-views ]]; then destinations=("$duo")
      elif (( layout )) || [[ $phase == full && -z $exact_test ]]; then
        destinations+=("$ipad" "$duo")
        [[ $phase == release ]] && delimiter=--layout
      fi;;
  esac
  if (( all_views || ! ${#planned_views} )); then
    options=(${view_host/#/-skip-testing:NotTennaPodViewTests/})
  else
    options=(${planned_views/#/-only-testing:NotTennaPodViewTests/})
  fi
  Tools/test-simulators.sh views "$run/$name.xcresult" "$destinations[@]" "$delimiter" "$options[@]"
}
journeys() {
  unset NTP_HUB_RUN_DIR
  local lanes=1
  if [[ $phase == (release|full) ]]; then
    lanes=${NTP_JOURNEY_LANES:-4}
    export NTP_HUB_RUN_DIR=$run/hub
  fi
  Tools/test-simulators.sh journeys "$run/$name" "$iphone" "$lanes" "$@"
}

host() {
  local -a config filters args
  case $row in
    host) filters=($host_filters); config=(--oracle-for "$sync_server" --skip "$quiet");;
    scale-3) filters=($scale_filters);;
    scale-optimized) config=(-c release); filters=($optimized_filters);;
    scale-screens) filters=($scale_screens_filter);;
    scale-long) config=(-c release); filters=($scale_long_filter);;
    *) config=(--skip-build)
       filters=("$(python3 Tools/host-shards.py --quiet-filter "$row")") || return 2;;
  esac
  (( ${#exact_filter} )) && filters=($exact_filter)
  if [[ $row != host ]] && (( ! ${#filters} )); then
    print -u2 "acceptance: no $row tests in this diff. Omit --since to select the entire row."
    return 2
  fi
  local filter
  for filter in $filters; do args+=(--filter "$filter"); done
  bounded Tools/test-host.sh $config --shards "$workers" -j "$workers" "$args[@]"
}

[[ $phase == change ]] && : ${NTP_SHARDS:=4}
shards=${NTP_SHARDS:-8}
[[ $shards == <1-> ]] || { print -u2 "acceptance: NTP_SHARDS must be a positive number"; exit 2 }
# Reserve only the workers the host runner can use.
capacity=$(( $(sysctl -n hw.ncpu) / 2 ))
(( capacity < 1 )) && capacity=1
(( shards > capacity )) && shards=$capacity
# name | wall limit (seconds, or sim for the Simulator runner’s own limits) | description | command
rows_A=(
  'candidate|300|The pinned server with the pinned web client|bounded zsh Tools/ntp-server.sh --with-web'
  'hub|210|The hub’s proxy, publisher, bridge, transplant and lifecycle tests|bounded python3 -m unittest discover -s TestSupport/Servers/hub/tests -t TestSupport/Servers -v'
  'witness|180|The server witness on a copy of the stopped journey server|bounded python3 Tools/witness.py "$hub_dir" "$run/$name"'
)
release="release|915|The Release build compiles|bounded xcodebuild build -project NotTennaPod.xcodeproj -scheme NotTennaPod -configuration Release -destination 'generic/platform=iOS' -derivedDataPath .work/release CODE_SIGNING_ALLOWED=NO"
playback="playback|600|Playback speed, loading and presentation against the real clock|host"
corpus="corpus|65|Parser limits on hostile and very large feeds|host"
audio="audio|150|Real-time playback at 1×, 1.75× and 3×|host"
iphone_host='iphone-host|sim|iOS audio, controls, routing, media, networking, OPML and video presentation|views'
view_rows=(
  'iphone-views|sim|The view suites on the iPhone|views'
  'ipad-views|sim|View tests on the iPad|views'
  'duo-views|sim|View tests on the Duo|views'
)
ordinary='host|2700|Host suites with transaction checks outside work measurements|host'
timing=("$playback" "$corpus" "$audio" "parser|180|Parser latency, cancellation and memory|host")
rows_change=("$ordinary" "$timing[@]")
rows_medium=("$ordinary" "$release")
(( playback_changed )) && rows_medium+=("$iphone_host")
rows_medium+=("$view_rows[1]")
(( layout )) && rows_medium+=("$view_rows[2]" "$view_rows[3]")
rows_medium+=('journeys|sim|Playback, Android files, lists, switching libraries and selected journeys|journeys $medium_journeys')
rows_medium+=("$playback" "$corpus")
(( playback_changed )) && rows_medium+=("$audio")
rows_release=(
  "$rows_A[1]" "$rows_A[2]" "$ordinary"
  'scale-3|1500|Power-user counters and change sets on disk|NTP_SCALE=1 host'
  'scale-screens|900|Lists, Home, subscriptions, drawer and search at 54,000 episodes|NTP_SCALE=1 host'
  'scale-optimized|2100|Derived fill CPU and resident heap at scale|NTP_SCALE=1 host'
  "$release" "$iphone_host"
  'views|sim|Affected iPhone views and layout checks when presentation changed|views'
  'journeys|sim|Selected journeys across prepared iPhones|journeys $planned_journeys'
  "$rows_A[3]" "$timing[@]"
  'starvation|1100|Playback at 1.75× during a 20,000-episode sync|NTP_SYNC_STARVATION=20000 host'
)
rows_full=("$rows_release[@]" 'scale-long|7200|Extended 54k and 100k screen histories|NTP_SCALE=1 host')
rows=("${(@P)${:-rows_$phase}}")
names=(${rows%%|*})
selected=($names)
reason="unchanged since $since"
if [[ -n $since ]]; then
  selected=(${names:*planned})
fi
if (( only_given )); then
  wanted=(${(s:,:)only_list})
  (( ${#wanted} )) || { print -u2 "acceptance: --only names no row (the rows of $phase: ${names[*]})"; exit 2 }
  unknown=(${wanted:|names})
  (( ${#unknown} == 0 )) || { print -u2 "acceptance: --only names ${unknown[*]}, which is no row of $phase (its rows: ${names[*]})"; exit 2 }
  selected=(${names:*wanted})
  reason="not selected (--only)"
fi
only=,${(j:,:)selected},
# When views include video presentation, run it there once with the other devices.
if [[ $only == *,views,* ]] && (( layout || all_views )) && (( ! ${#exact_test} )) &&
   (( ${selected[(Ie)iphone-host]} || ${#${planned_views:*device}} )); then
  ios_boundary_host=(${ios_boundary_host:|device})
  view_host=(${view_host:|device})
  if (( ${#planned_views} )); then planned_views+=(${device:|planned_views}); fi
fi
# Acceptance A's preparation (the candidate, the hub's summary) only when one of its rows runs.
with_A=0
for name in ${rows_A%%|*}; do (( ${selected[(Ie)$name]} )) && with_A=1; done
# FULL and acceptance A run every seed and size: the short set and the size overrides are cleared.
cleared=()
if [[ $phase == (release|change|full|A) ]]; then
  for v in NTP_SEEDS NTP_SCALE NTP_SYNC_STARVATION NTP_CHANGE_ORACLE NTP_CHANGESET_SEEDS NTP_CHANGESET_SEED NTP_CHANGESET_STEPS NTP_CHANGESET_EPISODES; do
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
  "8|run|host (ServerExchangeScenarioTests)"
  "8a|pending|iOS journeys"
  "8b|pending|iOS journeys"
  "8c|partial|host with stand-ins; the recorder's rerun needs the iOS journeys"
  "8d|pending|iOS journeys"
  "9|run|host (ServerExchangeScenarioTests)"
  "10|pending|iOS journeys"
  "11|pending|iOS journeys"
  "12|run|host (ServerExchangeScenarioTests)"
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
  "23|partial|host, journeys (attach journeys); the extension (no media request reaches Pub) is pending"
  "24|pending|a cross-client journey"
  "25|pending|a cross-client journey (R is ready in the hub)"
  "26|pending|iOS journeys"
  "27|run|host (accounts), web release check"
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
  "40|run|web release check (web only)"
  "41|pending|iOS journeys"
  "42|partial|host (the exchange's part); a cross-client journey pending"
  "43|pending|iOS journeys"
  "44|pending|iOS journeys"
  "45|pending|iOS journeys"
  "46|pending|iOS journeys (scenario 46's vectors)"
)

case $phase in
  medium|change) export NTP_SEEDS=short TEST_RUNNER_NTP_SEEDS=short;;
  release) export NTP_SEEDS=release TEST_RUNNER_NTP_SEEDS=release;;
esac
describe() {
  [[ -n $since ]] && print -r -- "Areas: ${areas[*]}; consumers: ${edges[*]}"
  (( ${#unmapped} )) && print -r -- "Unmapped, selecting everything: ${unmapped[*]}"
  if (( ${#exact_test} )); then
    print -r -- "Test: ${exact_test[*]}"
  elif [[ -n $since ]]; then
    print -r -- "Host filters: ${host_filters[*]}"
    print -r -- "Views (layout=$layout, all=$all_views): ${planned_views[*]}"
    (( ${planned[(Ie)iphone-host]} )) && print -r -- "iPhone host suites: ${ios_boundary_host[*]}"
    print -r -- "Journeys: ${planned_journeys[*]}"
  fi
}
if (( list )); then
  describe
  for entry in $rows; do
    row=${entry%%|*}
    if [[ $only == *,$row,* ]]; then
      print -r -- "$row: $(cut -d'|' -f3 <<< $entry)"
    else
      print -r -- "$row: skipped ($reason)"
    fi
  done
  exit 0
fi

[[ $run_name == [a-zA-Z0-9_-]* && $run_name != *[^a-zA-Z0-9_.-]* ]] || { print -u2 "acceptance: invalid run name"; exit 2 }
run=$root/.work/acceptance/$run_name
mkdir -p $root/.work/acceptance && mkdir -m 700 "$run" || exit 1
summary=$run/summary.md
load() { sysctl -n vm.loadavg | tr -d '{}' | awk '{print $1" "$2" "$3}' }
hub_dir=$run/hub
if [[ $only != *,journeys,* ]]; then hub_dir=${NTP_HUB_RUN_DIR:-$hub_dir}; fi

ios=$(git rev-parse HEAD)
dirty=$([[ -n $(git status --porcelain --untracked-files=no) ]] && print " (with uncommitted changes)")
grep_pin() { grep -v '^#' TestSupport/Server/$1 | head -1 | tr -d '[:space:]' }

{
  print "# Run $run_name ($phase)"
  print
  print -r -- "- Started (UTC): $(date -u '+%Y-%m-%d %H:%M:%S'), load average $(load)"
  print -r -- "- iOS: \`$ios\` ($(git rev-parse --abbrev-ref HEAD))$dirty"
  if (( with_A )); then
    print -r -- "- Server: \`$(grep_pin server-version.txt)\`; web: \`$(grep_pin web-version.txt)\`"
  fi
  print -r -- "- Seed: NTP_ACCEPTANCE=$seed (use --seed $seed for a repeat)"
  describe
  (( ${#cleared} )) && print -r -- "- Cleared overrides: ${cleared[*]}"
  print
  print "| Row | What | Started (UTC) | Duration | Load (1, 5, 15 min) | Result |"
  print "| --- | --- | --- | --- | --- | --- |"
} > $summary

# Keep each attempt's log and result bundle. The shared runner's wait is part of wall time.
run_row() {
  local entry=$1 workers=1
  local row=${entry%%|*} rest=${entry#*|}
  local name=$row limit=${rest%%|*}
  rest=${rest#*|}
  local what=${rest%%|*} command=${rest#*|} started before begin code seconds result none=""
  local -a resources
  case $row in
    host|scale-3)
      workers=$shards
      resources=(--cpu "$workers")
      # The row limits assume eight workers. Give smaller allocations the same processor budget.
      (( shards < 8 )) && limit=$(( limit * 8 / shards ))
      ;;
    scale-optimized|scale-long) workers=2; resources=(--cpu "$workers");;
    scale-*) resources=(--cpu "$workers");;
    playback|corpus|audio|parser|starvation) resources=(--quiet);;
    *) resources=(--cpu 3);;
  esac
  print "acceptance: $name ..."
  started=$(date -u +%H:%M:%S) before=$(load) begin=$SECONDS
  print -r -- "\$ $command" > $run/$name.log
  ( eval "$command" ) </dev/null >> $run/$name.log 2>&1
  code=$?
  seconds=$(( SECONDS - begin ))
  if (( code == 0 )) && [[ $row != (candidate|hub|witness|release|quiet-build) ]] &&
     ! grep -Eq 'Test run with [1-9][0-9]* tests?|Executed [1-9][0-9]* tests?' $run/$name.log; then
    code=3 none=", it ran no test"
  fi
  if (( code )); then
    result="**fail** (exit $code$none, see $name.log)"
  else
    result=pass
  fi
  print "| $name | $what | $started | $(( seconds / 60 ))m $(( seconds % 60 ))s | $before | $result |" >> $summary
  print "acceptance: $name $result"
  if (( code )); then print -r -- "$row $code" >> $run/failed; fi
  return $code
}

failed=0
: > $run/failed
skipped() {
  print -r -- "acceptance: $1 skipped ($2)"
  print -r -- "| $1 | | | | | $2 |" >> $summary
}
for row in $names; do
  [[ $only == *,$row,* ]] || skipped "$row" "$reason"
done
run_selected() {
  local row entry
  for row in "$@"; do
    [[ $only == *,$row,* ]] || continue
    entry=${(M)rows:#$row\|*}
    run_row "$entry"
  done
}
# The hub launcher tests take the same checkout lock as SwiftPM.
# Run those rows in sequence while independent builds and views run.
run_selected release &
if [[ $only == *,candidate,* ]]; then
  if run_selected candidate; then
    export NTP_SERVER_BINARY=$(tail -1 $run/candidate.log)
    [[ -x $NTP_SERVER_BINARY ]] || failed=1
  else
    failed=1
  fi
fi
if (( !failed )); then
  run_selected hub host scale-3 scale-screens scale-optimized scale-long &
  run_selected iphone-host iphone-views ipad-views duo-views views
  wait
  run_selected journeys
  run_selected witness
  if [[ $only == *,(playback|corpus|audio|parser|starvation),* ]]; then
    if run_row 'quiet-build|900|Build host tests before reserving a quiet machine|bounded Tools/test-host.sh --build-only -j 3'; then
      run_selected playback corpus audio parser starvation
    else
      for row in playback corpus audio parser starvation; do
        [[ $only == *,$row,* ]] && skipped "$row" "quiet build failed"
      done
    fi
  fi
else
  for row in $selected; do
    [[ $row == (release|candidate) ]] || skipped "$row" "candidate build failed"
  done
fi
wait
[[ -s $run/failed ]] && failed=1

[[ $phase == (A|full) ]] && (( with_A )) && {
  print
  print "## Clock offsets"
  print
  offsets=""
  [[ -f $hub_dir/events.jsonl ]] && offsets=$(python3 TestSupport/Servers/hub/summary.py clock-offsets $hub_dir/events.jsonl)
  print -r -- "${offsets:-- none recorded by the journeys' hub or the server (the hub and host rows start their own servers)}"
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
  result=passed
  (( failed )) && result=FAILED
  print "Finished (UTC) $(date -u '+%Y-%m-%d %H:%M:%S'), load average $(load). Result: $result."
} >> $summary

if (( failed == 0 && !keep )); then
  rm -rf $run/hub*/server/data(N) $run/hub/witness/*/data(N) $run/witness/data
fi
print "acceptance: summary in $summary"
exit $failed
