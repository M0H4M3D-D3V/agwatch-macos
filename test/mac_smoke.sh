#!/bin/bash
# Starts the real menu bar item on macOS with an empty agents' home, checks that
# it keeps running and refreshes, then that it leaves nothing behind.
set -u
[ "$(uname)" = Darwin ] || { echo "macOS only"; exit 1; }
here=$(cd "$(dirname "$0")" && pwd -P)
work=$(mktemp -d); mkdir -p "$work/home/.codex" "$work/tmp"
fail() {
  echo "FAIL $1"; cat "$work/out"
  [ -n "${GITHUB_ACTIONS:-}" ] && echo "::error title=$1::$(tail -c 1500 "$work/out" | sed 's/%/%25/g' | awk '{ printf "%s%%0A", $0 }')"
  [ -n "${pid:-}" ] && pkill -P "$pid" 2>/dev/null; rm -rf "$work"; exit 1
}

TMPDIR="$work/tmp/" /bin/bash "$here/../agwatch-macos" try "$work/home" > "$work/out" 2>&1 &
pid=$!
host=""
for i in $(seq 1 30); do host=$(pgrep -P "$pid" osascript) && break; sleep 1; done
[ -n "$host" ] || fail "menu bar host did not start"
echo "ok   menu bar host started on macOS $(sw_vers -productVersion)"

state=$(find "$work/tmp" -maxdepth 1 -name 'agwatch-macos-trial.*')
printf '1\n\n1\n' > "$state/title.txt"    # an old result that is due: the host has to refresh by itself
sleep 12
kill -0 "$host" 2>/dev/null || fail "menu bar host stopped by itself"
echo "ok   still running after 12 seconds"
[ "$(head -1 "$state/title.txt")" -gt 1 ] || fail "the host did not refresh"
echo "ok   refreshed by itself"
grep -q "execution error" "$work/out" && fail "the host printed errors"
echo "ok   no script errors"
ps -o rss= -p "$host" | awk '{ printf "ok   memory %d MB\n", $1 / 1024 }'

kill "$host"; wait "$pid" 2>/dev/null
[ -z "$(find "$work/tmp" -mindepth 1 -maxdepth 1 -name 'agwatch-macos-trial.*')" ] || fail "trial folder is left"
echo "ok   nothing left behind"
rm -rf "$work"
