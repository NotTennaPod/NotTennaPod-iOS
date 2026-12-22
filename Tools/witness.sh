#!/bin/zsh
# After the journeys: the pinned server's own witness on what each phone left on its server (a stopped server's data is
# replayed from its history and must come out the same).
set -euo pipefail
cd ${0:A:h:h}
source=${$(Tools/ntp-server.sh --with-web 2>/dev/null | tail -1):h}/src
found=(.work/test-fixtures/lane-*/server/data(N))
(( $#found )) || { print "witness: no server data; run the journeys first"; exit 1 }
for data in $found; do make -C $source acceptance-witness DATA=${data:A} GO="$(Tools/checkouts.sh go)"; done
