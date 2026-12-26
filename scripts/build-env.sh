# Sourced by test.sh, spike.sh and bundle.sh, from the repo root: where and how to build.
BUILD_DIR="${STARDIVE_BUILD_DIR:-$PWD/.build}"
JOBS="${STARDIVE_JOBS:-4}"

# Compiled system modules, about half of a build folder. Checkouts share them; the compiler locks each one as it writes.
MODULE_CACHE="${STARDIVE_MODULE_CACHE:-$HOME/.local/share/stardive/module-cache}"

# The Command Line Tools' Swift Testing. Every debug build uses these flags: a different set recompiles everything.
F=/Library/Developer/CommandLineTools/Library/Developer/Frameworks
DEBUG_FLAGS="-Xswiftc -F$F -Xswiftc -Xfrontend -Xswiftc -disable-cross-import-overlays
  -Xlinker -F$F -Xlinker -rpath -Xlinker $F"

# SwiftPM can stall on a nearly full disk instead of failing.
check_disk() {
  min="${STARDIVE_MIN_FREE_MB:-1024}"
  [ "$min" -eq 0 ] && return
  mkdir -p "$BUILD_DIR"
  free=$(($(df -Pk "$BUILD_DIR" | awk 'NR == 2 { print $4 }') / 1024))
  [ "$free" -ge "$min" ] && return
  echo "Not enough disk space to build: $free MB free, $min MB needed at $BUILD_DIR." >&2
  echo "Free some space, or set STARDIVE_MIN_FREE_MB (0 skips this check)." >&2
  exit 1
}
