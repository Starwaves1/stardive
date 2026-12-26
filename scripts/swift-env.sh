# Sourced by the build scripts, from the checkout's root. Not run on its own.
# Every debug build must pass the same flags: SwiftPM recompiles everything when they change.
# The flags stay out of Package.swift because `swift test` then exits 0 without running any tests.

# One build folder per checkout, so checkouts don't overwrite each other's builds.
BUILD_DIR="${STARDIVE_BUILD_DIR:-$HOME/.local/share/stardive/build/$(pwd -P | shasum | cut -c1-12)}"

# swift_debug build|test [args...]: uses the Command Line Tools' Swift Testing (Xcode's needs its license accepted).
swift_debug() {
  subcommand=$1
  shift
  frameworks=/Library/Developer/CommandLineTools/Library/Developer/Frameworks
  swift "$subcommand" --scratch-path "$BUILD_DIR" \
    -Xswiftc "-F$frameworks" -Xswiftc -Xfrontend -Xswiftc -disable-cross-import-overlays \
    -Xlinker "-F$frameworks" -Xlinker -rpath -Xlinker "$frameworks" "$@"
}
