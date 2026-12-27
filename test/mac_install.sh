#!/bin/bash
# Installs, updates in place and purges with the real launchd of a Mac. For CI: it
# replaces an installed agwatch-macos, so it refuses to run where there is one.
set -u
[ "$(uname)" = Darwin ] || { echo "macOS only"; exit 1; }
job="gui/$(id -u)/io.github.m0h4m3d-d3v.agwatch-macos"
launchctl print "$job" >/dev/null 2>&1 && { echo "agwatch-macos is installed here, not touching it"; exit 1; }
here=$(cd "$(dirname "$0")/.." && pwd -P); work=$(mktemp -d); export HOME="$work/a home"; mkdir -p "$HOME/.codex"
cmd="$HOME/.local/bin/agwatch-macos"; state="$HOME/Library/Application Support/agwatch-macos"
fail() {
  echo "FAIL $1"; cat "$work/out"; cat "$state/error.log" 2>/dev/null
  [ -n "${GITHUB_ACTIONS:-}" ] && echo "::error title=$1::$({ tail -c 1200 "$work/out"; launchctl print "$job" 2>&1 | head -30; cat "$state/error.log" 2>/dev/null; } | sed 's/%/%25/g' | awk '{ printf "%s%%0A", $0 }')"
  launchctl bootout "$job" 2>/dev/null; rm -rf "$work"; exit 1
}
running() { launchctl print "$job" 2>/dev/null | grep 'state = running' >/dev/null; }

/bin/bash "$here/agwatch-macos" install > "$work/out" 2>&1 || fail "install"
running || fail "not running after the install"; echo "ok   installed and running under launchd"
first=$(readlink "$state/app"); "$cmd" install > "$work/out" 2>&1 || fail "install again"
[ "$(readlink "$state/app")" != "$first" ] && running || fail "the new copy is not in use"; echo "ok   replaced by a new copy, still running"
[ -z "$(find "$state" ! -type l -perm +077)" ] || fail "files others can read"; echo "ok   files are private"
"$cmd" stop; sleep 1; running && fail "still running after stop"; "$cmd" start; sleep 3; running || fail "not running after start"; echo "ok   stop and start"
[ -s "$state/error.log" ] && fail "errors from the menu bar item"; echo "ok   no errors"
"$cmd" purge > "$work/out" 2>&1 || fail "purge"; sleep 1; running && fail "still running after purge"
[ -z "$(find "$HOME" -name '*agwatch*')" ] || fail "purge left something"; echo "ok   purged"
rm -rf "$work"
