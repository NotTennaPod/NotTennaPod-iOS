#!/bin/sh
# Keep refreshes of imported fixture addresses on this Mac. Use Go's resolver so DNS requests
# are subject to the same restriction as HTTP, instead of being made by a system service.
export GODEBUG="${GODEBUG:+$GODEBUG,}netdns=go"
publisher='(allow network-outbound (remote ip "localhost:*"))'
if [ "$1" = --offline ]; then publisher=; shift; fi
exec /usr/bin/sandbox-exec -p '
(version 1)
(allow default)
(deny network-outbound)
'"$publisher" "$@"
