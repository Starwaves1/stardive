#!/bin/sh
# Runs the unit tests. Extra arguments go to `swift test`.
# Fails when no test ran: `swift test` exits 0 for a --filter that matches nothing.
set -eu
set -o pipefail
cd "$(dirname "$0")/.."
. scripts/swift-env.sh

case "${1:-}" in list|last) swift_debug test "$@"; exit ;; esac
for arg in "$@"; do
  case "$arg" in -l|--list-tests|-h|-help|--help|--help-hidden|--version|--show-codecov-path) swift_debug test "$@"; exit ;; esac
done

LOG=$(mktemp -t stardive-test)
trap 'rm -f "$LOG"' EXIT
swift_debug test "$@" | tee "$LOG"
if ! grep -q 'Test run with [1-9]' "$LOG"; then
  echo "error: swift test exited 0 but ran no tests. Check --filter, and that scripts/swift-env.sh still passes the Swift Testing flags." >&2
  exit 1
fi
