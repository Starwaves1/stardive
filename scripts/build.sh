#!/bin/sh
# Debug build that shares scripts/test.sh's cache. A bare `swift build` in the same folder recompiles everything.
# Usage: scripts/build.sh [extra swift build args...]
set -eu
cd "$(dirname "$0")/.."
. scripts/swift-env.sh
swift_debug build "$@"
