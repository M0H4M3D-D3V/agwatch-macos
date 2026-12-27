#!/bin/bash
# Downloads agwatch-macos from GitHub and runs its own `install`.
#
#   curl -fsSL https://raw.githubusercontent.com/M0H4M3D-D3V/agwatch-macos/main/install.sh | bash
#
# Another agents' home:       ... | bash -s -- --agents-home ~/path/to/home
# Without installing it:      ... | bash -s -- try
# A fixed version:            ... | AGWATCH_MACOS_REF=v1.0.0 bash
set -euo pipefail

# In a function, so that a download cut off halfway runs nothing.
main() {
  local ref="${AGWATCH_MACOS_REF:-main}" command=install
  [ "$(uname)" = Darwin ] || { echo "agwatch-macos needs macOS" >&2; exit 1; }
  if [ "${1:-}" = try ]; then command=try; shift; fi
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/agwatch-macos-download.XXXXXX")
  trap 'rm -rf "$tmp"' EXIT
  trap 'exit 130' INT TERM HUP
  echo "Downloading agwatch-macos ($ref)"
  curl -fsSL "https://github.com/M0H4M3D-D3V/agwatch-macos/archive/$ref.tar.gz" | tar -xz -C "$tmp" --strip-components 1
  /bin/bash "$tmp/agwatch-macos" "$command" "$@"
}
main "$@"
