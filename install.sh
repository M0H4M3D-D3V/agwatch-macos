#!/bin/bash
# Installs agwatch-macos from a signed GitHub release. Nothing from the release
# is unpacked or run before its signature has been checked.
#
#   curl -fsSL https://github.com/M0H4M3D-D3V/agwatch-macos/releases/latest/download/install.sh | bash
#
# Another agents' home:   ... | bash -s -- --agents-home ~/path/to/home
# Without installing it:  ... | bash -s -- try
# A certain version:      ... | AGWATCH_MACOS_VERSION=1.1.0 bash
# Check a download only:  bash install.sh verify agwatch-macos-1.1.0.tar
set -euo pipefail

# In functions, so that a download cut off halfway runs nothing.
settings() {
  PATH=/usr/bin:/bin:/usr/sbin:/sbin; export PATH
  unset PERL5LIB PERLLIB PERL5OPT PERL5DB
  REPO=https://github.com/M0H4M3D-D3V/agwatch-macos
  NAME=agwatch-macos
  # Public keys that may sign releases, one per line. An installed copy checks
  # updates with the keys it already has, never with keys from the download.
  RELEASE_KEYS='ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDxIZYyyGdxN9LIGKC6VSESrOa2f2CJ0oGCas7NjiTh4'
}
fail() { echo "agwatch-macos: $*" >&2; exit 1; }
need_key() { [ -n "$RELEASE_KEYS" ] || fail "this copy has no release key, so it cannot check a download"; }

verify() {    # FILE SIGNATURE
  need_key
  command -v ssh-keygen >/dev/null || fail "missing ssh-keygen, which checks the signature"
  { [ -s "$1" ] && [ -s "$2" ]; } || fail "the release or its signature is missing"
  printf '%s\n' "$RELEASE_KEYS" | sed '/^ *$/d; s/^ */agwatch-macos-release /' > "$TMP/keys"
  ssh-keygen -Y verify -f "$TMP/keys" -I agwatch-macos-release -n "$NAME" -s "$2" < "$1" >/dev/null 2>&1 \
    || fail "the signature is wrong. Nothing was unpacked or run."
}

unpack() {    # FILE VERSION: plain files in one folder, nothing else
  local kinds paths entry
  kinds=$(tar -tvf "$1" | cut -c1 | sort -u | tr -d '\n')
  [ "$kinds" = - ] || fail "the release holds something other than files"
  paths=$(tar -tf "$1")
  while IFS= read -r entry; do
    case "$entry" in
      *..*|*[!A-Za-z0-9._/-]*) fail "the release holds an unexpected path" ;;
      "$NAME-$2"/?*) ;;
      *) fail "the release holds an unexpected path" ;;
    esac
  done <<EOF
$paths
EOF
  mkdir "$TMP/new" && tar -xf "$1" -C "$TMP/new"
  [ "$(cat "$TMP/new/$NAME-$2/VERSION")" = "$2" ] || fail "the release is not version $2"
}

download() {    # URL FILE
  local from
  from=$(curl -q -fsSL --proto '=https' --proto-redir '=https' --max-time 120 --max-filesize 20000000 \
    -o "$2" -w '%{url_effective}' "$1") || fail "could not download $1"
  case "$from" in
    https://github.com/*|https://release-assets.githubusercontent.com/*|https://objects.githubusercontent.com/*) ;;
    *) fail "unexpected download address" ;;
  esac
}
latest_version() {
  local url
  url=$(curl -q -fsS --proto '=https' --max-time 30 -o /dev/null -w '%{redirect_url}' "$REPO/releases/latest") \
    || fail "GitHub is not reachable"
  case "$url" in "$REPO"/releases/tag/v*) echo "${url##*/v}" ;; *) fail "there is no release yet" ;; esac
}
is_version() { printf '%s\n' "$1" | grep -E '^[0-9]{1,5}\.[0-9]{1,5}\.[0-9]{1,5}$' >/dev/null; }
is_newer() {    # is $1 newer than $2?
  perl -e 'my ($x, $y) = map { [split /\./] } @ARGV;
    for (0 .. 2) { my $c = $x->[$_] <=> $y->[$_]; exit($c < 0 ? 1 : 0) if $c } exit 1' "$1" "$2"
}

main() {
  local command=install version="${AGWATCH_MACOS_VERSION:-}" asked="${AGWATCH_MACOS_VERSION:-}" current="" yes="" answer file
  settings
  TMP=$(mktemp -d "${TMPDIR:-/tmp}/agwatch-macos-download.XXXXXX")
  trap 'rm -rf "$TMP"' EXIT
  trap 'exit 130' INT TERM HUP
  umask 077

  case "${1:-}" in
    verify) verify "${2:-}" "${3:-${2:-}.sig}"; echo "Signature is good: $2"; return ;;
    try) command=try; shift ;;
    update)
      command=update; current="${2:-}"; shift; [ $# -gt 0 ] && shift
      if [ "${1:-}" = --yes ]; then yes=1; shift; fi ;;
  esac
  [ "$(uname)" = Darwin ] || fail "macOS only"
  need_key
  [ -n "$version" ] || version=$(latest_version)
  is_version "$version" || fail "not a version: $version"

  if [ "$command" = update ]; then
    if [ "$version" = "$current" ]; then echo "agwatch-macos $current is the latest version."; return; fi
    if ! is_version "$current"; then
      [ -n "$asked" ] || fail "the installed version is unknown. Name the one you want with AGWATCH_MACOS_VERSION."
    elif ! is_newer "$version" "$current"; then
      [ -n "$asked" ] || fail "the latest release ($version) is older than yours ($current). Not installing it."
      echo "Warning: $version is older than $current."
    fi
    echo "Installed: $current"
    echo "New:       $version"
    echo "Changes:   $REPO/releases/tag/v$version"
    if [ -z "$yes" ]; then
      [ -t 0 ] || fail "run this in a terminal, or use: agwatch-macos update --yes"
      printf 'Install it? [y/N] '; read -r answer
      case "$answer" in y|Y|yes|YES) ;; *) echo "Nothing changed."; return ;; esac
    fi
    command=install
  fi

  echo "Downloading agwatch-macos $version"
  file="$NAME-$version.tar"
  download "$REPO/releases/download/v$version/$file" "$TMP/$file"
  download "$REPO/releases/download/v$version/$file.sig" "$TMP/$file.sig"
  verify "$TMP/$file" "$TMP/$file.sig"
  echo "Signature is good."
  unpack "$TMP/$file" "$version"
  /bin/bash "$TMP/new/$NAME-$version/agwatch-macos" "$command" "$@"
}
main "$@"
