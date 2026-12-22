#!/bin/zsh
# The release check: every test of the phone, the server and the browser client, inside its limit (docs/TESTING.md).
[[ $# == 1 && $1 == release ]] || { print -u2 "usage: $0 release"; exit 2 }
exec python3 ${0:A:h}/check.py release
