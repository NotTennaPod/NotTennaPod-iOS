#!/bin/zsh
# Quiet host validation, synchronized with contract resync and fixture launch.
# Forward swift-test arguments while enforcing --no-parallel and exact Package.resolved restoration.
# NTP_TEST_SEAMS compiles the product's test seams (fault injections, test hooks, counters); the app never sets it.
set -euo pipefail
root=${0:A:h:h}
cd "$root"
if [[ ${1:-} == --changed ]]; then
  shift
  exec Tools/acceptance.sh change --since "$@"
fi
build_arguments=(--build-path .work/host-build)
driver=0
for argument in "$@"; do
  [[ $argument != --parallel ]] || { print -u2 'test-host: --parallel conflicts with the required quiet host run'; exit 2; }
  [[ $argument != (--shards|--shards=*|--build-only) ]] || driver=1
  [[ $argument != --build-path && $argument != --build-path=* ]] || build_arguments=()
done
guard=(python3 Tools/validation-lock.py --kind host --restore-package-resolved --)
# Scale and sync-load tests measure real drive performance.
if [[ -n ${NTP_SCALE:-}${NTP_SYNC_STARVATION:-}${NTP_EXCHANGE_MEASURE:-}${NTP_PRUNE_MEASURE:-} ]]; then
  unset NTP_TEST_TMP
elif [[ -z ${NTP_TEST_TMP:-} ]]; then
  guard=(Tools/test-tmp.sh --host "${guard[@]}")
fi
if (( driver )); then
  exec "${guard[@]}" python3 Tools/host-shards.py "$@"
fi
exec "${guard[@]}" \
  xcrun swift test --package-path . "${build_arguments[@]}" -Xswiftc -DNTP_TEST_SEAMS --no-parallel "$@"
