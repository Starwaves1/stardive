#!/bin/bash
# Runs the unit tests with the Command Line Tools' Swift Testing (Xcode's needs its license accepted).
# Builds only the tests and StardiveCore. Usage: scripts/test.sh [--all-targets] [--skip-build] [swift test args...]
set -eu
cd "$(dirname "$0")/.."
. scripts/build-env.sh

# Flags that change what gets built go to both steps, so the tests run the build they asked for.
both=(--scratch-path "$BUILD_DIR" -j "$JOBS" -Xswiftc -module-cache-path -Xswiftc "$MODULE_CACHE" $DEBUG_FLAGS)
targets=(--product StardivePackageTests)
tests=(--skip-build)
build=1
while [ $# -gt 0 ]; do
  case "$1" in
    --skip-build) build=0 ;;
    --all-targets) targets=(--build-tests) ;;
    -c|--configuration|-j|--jobs|--scratch-path|--sanitize|--triple|--sdk|--toolchain|--swift-sdk|--traits|-Xswiftc|-Xcc|-Xcxx|-Xlinker)
      both+=("$1")
      if [ $# -gt 1 ]; then both+=("$2"); shift; fi ;;
    --configuration=*|--jobs=*|--scratch-path=*|--sanitize=*|--triple=*|--sdk=*|--toolchain=*|--swift-sdk=*|--traits=*|--enable-code-coverage)
      both+=("$1") ;;
    *) tests+=("$1") ;;
  esac
  shift
done

# limited VARIABLE SECONDS COMMAND...: a step that fails or times out ends the script, so stale tests never run.
limited() {
  local variable=$1 seconds=$2 status=0
  shift 2
  scripts/with-timeout.py "$seconds" "$@" || status=$?
  [ $status -eq 124 ] && echo "Set $variable to allow more than ${seconds}s (0: no limit)." >&2
  [ $status -eq 0 ] || exit $status
}
if [ $build -eq 1 ]; then
  check_disk
  # Its own limit: a cold build on a busy Mac can take minutes, a test run takes seconds.
  limited STARDIVE_BUILD_TIMEOUT "${STARDIVE_BUILD_TIMEOUT:-900}" swift build "${targets[@]}" "${both[@]}"
fi
limited STARDIVE_TEST_TIMEOUT "${STARDIVE_TEST_TIMEOUT:-180}" swift test "${both[@]}" "${tests[@]}"
