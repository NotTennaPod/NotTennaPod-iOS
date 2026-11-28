#!/bin/sh
# Prints where the NotTennaPod tools find the sibling checkouts and the Go toolchain:
#
#   Tools/checkouts.sh server|web|go
#
# NTP_SERVER_CHECKOUT, NTP_WEB_CHECKOUT and NTP_GO name them (an empty value counts as unset); otherwise they are the
# siblings of the outermost checkout (a worktree under <checkout>/.work/ uses its checkout's siblings), and the Go
# toolchain is the server checkout's `.work/toolchains/go/bin/go`. Nothing is checked here: a caller that needs the
# checkout says so when it is missing, and a configured path is never replaced by a guessed one.
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
top=${root%%/.work/*}
parent=$(dirname "$top")
server=${NTP_SERVER_CHECKOUT:-$parent/NotTennaPod-Server}
case ${1:-} in
  server) printf '%s\n' "$server" ;;
  web) printf '%s\n' "${NTP_WEB_CHECKOUT:-$parent/NotTennaPod-Web}" ;;
  go) printf '%s\n' "${NTP_GO:-$server/.work/toolchains/go/bin/go}" ;;
  *) echo "usage: $0 server|web|go" >&2; exit 2 ;;
esac
