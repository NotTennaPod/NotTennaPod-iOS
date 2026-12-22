#!/bin/zsh
# The host tests (docs/TESTING.md). Other arguments go to swift test, such as --filter 'FeedParserTests'.
#   Tools/test-host.sh --changed [<ref>]        the change check: every test the changes since <ref> (HEAD) can break
#   Tools/test-host.sh --shards <n> [...]       whole suites over n processes
#   Tools/test-host.sh [...]                    one process
# NTP_TEST_SEAMS compiles the product's test seams (fault injections, test hooks, counters); the app never sets it.
set -euo pipefail
cd ${0:A:h:h}
if [[ ${1:-} == --changed ]]; then exec python3 Tools/check.py change ${2:-HEAD}; fi
# SwiftPM rewrites Package.resolved.
resolved=$(mktemp); cp Package.resolved $resolved
trap 'cp $resolved Package.resolved; rm -f $resolved' EXIT
trap 'exit 130' INT TERM
# Test libraries live on a RAM disk. The suites that measure real time keep the real drive, whose waits are part of it.
volume=(Tools/test-tmp.sh --host)
if [[ " $* " == *" --quiet "* ]]; then unset NTP_TEST_TMP; volume=(); elif [[ -n ${NTP_TEST_TMP:-} ]]; then volume=(); fi
# No editor index and no debug symbols: no test needs them, and a build takes a tenth less.
build=(--build-path .work/host-build --disable-index-store -debug-info-format none -Xswiftc -DNTP_TEST_SEAMS)
if [[ " $* " == *" --shards "* ]]; then
  $volume python3 Tools/host-shards.py $build "$@"
else
  $volume xcrun swift test --package-path . $build --no-parallel "$@"
fi
