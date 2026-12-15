#!/bin/zsh
# Select view suites by device and run each journey once across the prepared iPhones.
set -euo pipefail
cd ${0:A:h:h}
script=${0:A}
mode=()
if [[ ${1:-} == --quiet ]]; then mode=(--quiet); shift; fi
invocation=("$@")
project=(-project NotTennaPod.xcodeproj -derivedDataPath .work/sim-build)
test_options=(-collect-test-diagnostics never -parallel-testing-enabled NO
              -test-timeouts-enabled YES -maximum-test-execution-time-allowance 900)
build() {
  /usr/bin/timeout -k 30s 15m xcodebuild build-for-testing -jobs 2 $project -scheme "$1" -destination "platform=iOS Simulator,name=$2"
}

record_failures() {
  [[ -d $1 ]] || return 1
  xcrun xcresulttool get test-results tests --path "$1" | python3 Tools/simulator-failures.py "$2" "$3"
}

# Use the same build for both groups. Only the phone group needs the scheme's TLS
# pre-action. Running it twice would overwrite the identities during the network tests.
view_group() {
  local bundle=$1
  shift
  local -a devices destinations run
  while [[ $1 != -- ]]; do
    devices+=("$1")
    destinations+=(-destination "platform=iOS Simulator,name=$1")
    shift
  done
  shift
  if [[ $bundle == $result ]]; then
    run=($project -scheme NotTennaPodViewTests)
  else
    local -a specs=(.work/sim-build/Build/Products/NotTennaPodViewTests_*.xctestrun(Nom[1]))
    (( ${#specs} )) || { print -u2 "Missing view test build"; return 1 }
    run=(-xctestrun "$specs[1]")
  fi
  local code=0
  /usr/bin/timeout -k 30s 37m xcodebuild test-without-building $run \
    $destinations -maximum-concurrent-test-simulator-destinations 3 $test_options -resultBundlePath "$bundle" "$@" || code=$?
  if (( code )); then
    record_failures "$bundle" "${result:r}" views || true
    return "$code"
  fi
  # Multi-destination Xcode output omits the suite totals. Check each device in the result bundle.
  if (( ${#devices} > 1 )) || [[ -d $bundle ]]; then
    xcrun xcresulttool get test-results summary --path "$bundle" | python3 -c '
import json, sys
counts = {row["device"]["deviceName"]: row["passedTests"]
          for row in json.load(sys.stdin)["devicesAndConfigurations"]}
for name in sys.argv[1:]:
    if not counts.get(name):
        sys.exit(f"No view tests passed on {name}")
    print(f"Executed {counts[name]} tests on {name}")
' "$devices[@]"
  fi
}

views() {
  local result=$1 first=$2
  shift
  local -a locks devices filters layout selected skipped
  while (( $# )) && [[ $1 != (--|--layout) ]]; do
    devices+=("$1")
    shift
  done
  (( ${#devices} && $# )) || { print -u2 "views needs devices followed by -- or --layout"; return 2 }
  local mode_flag=$1 selector name
  shift
  local -a unique=(${(u)devices})
  (( ${#devices} == ${#unique} )) || { print -u2 "duplicate view device"; return 2 }
  for selector in "$@"; do
    case $selector in
      -skip-testing:NotTennaPodViewTests/*) skipped+=("$selector");;
      -only-testing:NotTennaPodViewTests/*) selected+=("${selector#*/}");;
      -*) print -u2 "unknown view option: $selector"; return 2;;
      *) selected+=("$selector");;
    esac
  done
  filters=("${selected[@]/#/-only-testing:NotTennaPodViewTests/}" "$skipped[@]")
  if [[ $mode_flag == --layout ]] && (( ${#devices} > 1 )); then
    local -a suites=($(awk '$1 == "layout_view" {print $2}' docs/TESTING.md))
    (( ${#suites} )) || { print -u2 "missing layout_view list"; return 2 }
    if (( ${#selected} )); then
      for selector in "$selected[@]"; do
        name=${selector%%/*}
        if (( ${suites[(Ie)$name]} )); then layout+=("$selector"); fi
      done
    else
      layout=($suites)
    fi
    if (( !${#layout} )); then devices=("$first"); fi
  fi
  for name in "$devices[@]"; do locks+=(--sim "$name"); done
  reserve 3150 $(( ${#locks} )) $locks
  build NotTennaPodViewTests "$first"
  if (( !${#layout} )); then
    view_group "$result" "$devices[@]" -- "$filters[@]"
    return
  fi

  view_group "${result:r}.layout.xcresult" "${devices[@]:1}" -- \
    "${layout[@]/#/-only-testing:NotTennaPodViewTests/}" "$skipped[@]" &
  local pid=$! phone=0 other=0
  view_group "$result" "$first" -- "$filters[@]" || phone=$?
  wait "$pid" || other=$?
  if (( phone == 124 || other == 124 )); then return 124; fi
  return $(( phone || other ))
}

# Take the Simulator locks together, before starting the static services. A second run
# cannot take the first lane's ports while another lane is still using them.
reserve() {
  local seconds=$1 cpu=$2
  shift 2
  if [[ -n ${NTP_RUNNER:-} ]]; then
    exec python3 "$NTP_RUNNER" "${invocation[1]}-${invocation[2]:t}" $mode --cpu "$cpu" --limit "$seconds" "$@" -- \
      env -u NTP_RUNNER "$script" "${invocation[@]}"
  fi
}

lane() {
  local index=$1 device=$2 folder=$3 limit=$4
  shift 4
  local data=.work/sim-lanes/$index
  mkdir -p ${data:h}
  rm -rf "$data"
  cp -cR .work/sim-build "$data"
  export TEST_RUNNER_NTP_FIXTURE_RUN=$(uuidgen) TEST_RUNNER_NTP_FIXTURE_LANE=$index
  if [[ "$*" == *ServerSynchronizationJourneyTests/* ]]; then export TEST_RUNNER_NTP_SYNC=1; fi
  /usr/bin/timeout -k 30s "$limit" xcodebuild test-without-building -project NotTennaPod.xcodeproj \
    -scheme NotTennaPod -derivedDataPath "$data" -destination "platform=iOS Simulator,name=$device" \
    $test_options -resultBundlePath "$folder/$index.xcresult" "${@/#/-only-testing:NotTennaPodUITests/}"
}

journeys() {
  local folder=$1 first=$2 count=$3
  shift 3
  local plan index device
  local -a phones locks pids selection
  plan=$(python3 Tools/journey-lanes.py "$count" "$@")
  selection=("${(@f)plan}")
  count=${#selection}
  phones=("$first")
  for ((index=2; index<=count; index++)); do phones+=("NTP iPhone $index"); done
  local -a unique=(${(u)phones})
  (( ${#phones} == ${#unique} )) || { print -u2 "duplicate journey device"; return 2 }
  for device in $phones; do locks+=(--sim "$device"); done
  # About 1.5 times a lane's measured time, with a separate allowance for the shared build.
  local limit=$(( 21600 / count ))
  [[ -n ${NTP_HUB_RUN_DIR:-} ]] || limit=3660
  reserve $(( limit + 1200 )) $(( 2 * count )) --journeys $locks
  build NotTennaPod "$first"
  # All hubs use one immutable candidate. Finish a cold build before any hub starts.
  if (( count > 1 )) && [[ $plan == *ServerSynchronizationJourneyTests/* ]]; then
    Tools/ntp-server.sh --with-web
  fi
  mkdir -p "$folder"
  local failed=0 code
  {
    if (( count > 1 )); then Tools/test-fixtures.sh start; fi
    for ((index=1; index<=count; index++)); do
      print -r -- "$phones[$index]: $selection[$index]"
      lane "$index" "$phones[$index]" "$folder" "$limit" ${=selection[$index]} > "$folder/$index.log" 2>&1 &
      pids+=($!)
    done
    for ((index=1; index<=count; index++)); do
      code=0
      wait "$pids[$index]" || code=$?
      if (( code )) || ! grep -E 'Executed [1-9][0-9]* tests?' "$folder/$index.log" | tail -1; then
        print -u2 "Journey lane $index failed or ran no tests. See $folder/$index.log"
        tail -15 "$folder/$index.log"
        record_failures "$folder/$index.xcresult" "$folder" journeys || true
        if (( code == 124 )); then failed=124; elif (( !failed )); then failed=1; fi
      fi
    done
  } always {
    if (( count > 1 )); then Tools/test-fixtures.sh stop || failed=1; fi
  }
  return "$failed"
}

case ${1:-} in
  views) shift; views "$@";;
  journeys) shift; journeys "$@";;
  *) print -u2 "usage: $0 views RESULT DEVICE... --|--layout [CLASS[/METHOD]...] | journeys FOLDER IPHONE LANES SELECTORS..."; exit 2;;
esac
