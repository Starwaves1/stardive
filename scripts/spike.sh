#!/bin/sh
# Runs Sonnet against the fake TextEdit screens: nothing is clicked or captured for real.
# Usage: scripts/spike.sh [scenario.json] [extra stardive-run args...]
set -eu
cd "$(dirname "$0")/.."
SCENARIO="${1:-fixtures/textedit/scenario-click.json}"
[ $# -gt 0 ] && shift
. scripts/build-env.sh
check_disk
swift build --product Stardive --scratch-path "$BUILD_DIR" -j "$JOBS" \
  -Xswiftc -module-cache-path -Xswiftc "$MODULE_CACHE" $DEBUG_FLAGS >/dev/null
ACTIONS=$(mktemp -t stardive-actions)
"$BUILD_DIR/debug/Stardive" run --fake "$SCENARIO" --actions "$ACTIONS" "$@" \
  "Open TextEdit, type hello in a new document, and save it as greeting."
echo "--- actions (screen points):"
grep -v '"screenshot"' "$ACTIONS"
