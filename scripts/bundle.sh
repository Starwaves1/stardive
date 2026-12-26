#!/bin/sh
# Builds Stardive.app into ~/Applications. Signs with "Stardive Local Signing" when that identity exists,
# so macOS keeps Stardive's permissions across rebuilds; otherwise signs ad hoc (permissions reset each build).
set -eu
cd "$(dirname "$0")/.."
. scripts/swift-env.sh
APP="$HOME/Applications/Stardive.app"
IDENTITY="Stardive Local Signing"
BUNDLE_ID="${STARDIVE_BUNDLE_ID:-dev.stardive.app}"  # macOS ties permissions to this id
SIGN_TIMEOUT="${STARDIVE_CODESIGN_TIMEOUT:-60}"  # seconds

# sign IDENTITY: codesign waits forever on a Keychain prompt nobody answers, so it gets a time limit.
# The alarm outlives perl's exec and kills codesign with SIGALRM, which the shell reports as 142 (128 + 14).
sign() {
  rm -f "$APP/Contents/MacOS/"*.cstemp
  status=0
  perl -e '$SIG{ALRM} = "DEFAULT"; alarm shift; exec @ARGV or die "$ARGV[0]: $!\n"' "$SIGN_TIMEOUT" \
    codesign --force --sign "$1" --identifier "$BUNDLE_ID" "$APP" || status=$?
  [ "$status" -eq 0 ] && return
  rm -f "$APP/Contents/MacOS/"*.cstemp
  if [ "$status" -eq 142 ]; then
    echo "error: codesign was stopped after ${SIGN_TIMEOUT}s. It was probably waiting on a Keychain prompt." >&2
    echo "Look for the prompt and choose Always Allow, or run: security unlock-keychain ~/Library/Keychains/login.keychain-db" >&2
    echo "Then run scripts/bundle.sh again. $APP is not signed until that succeeds." >&2
  fi
  exit "$status"
}

swift build -c release --scratch-path "$BUILD_DIR"
mkdir -p "$APP/Contents/MacOS"
cp Resources/Info.plist "$APP/Contents/Info.plist"
plutil -replace CFBundleIdentifier -string "$BUNDLE_ID" "$APP/Contents/Info.plist"
cp "$BUILD_DIR/release/Stardive" "$APP/Contents/MacOS/Stardive"

if security find-identity -p codesigning | grep -q "\"$IDENTITY\""; then
  sign "$IDENTITY"
  echo "Signed with $IDENTITY: $APP"
else
  sign -
  echo "Signed ad hoc (run scripts/make-signing-cert.sh once to keep permissions across rebuilds): $APP"
fi
codesign --verify "$APP"
codesign -d -r- "$APP" 2>&1 | grep designated || true

