#!/bin/sh
# Builds Stardive.app into ~/Applications (build files in .build). Signs with "Stardive Local Signing" when that identity exists,
# so macOS keeps Stardive's permissions across rebuilds; otherwise signs ad hoc (permissions reset each build).
set -eu
cd "$(dirname "$0")/.."
. scripts/build-env.sh
APP="$HOME/Applications/Stardive.app"
IDENTITY="Stardive Local Signing"
BUNDLE_ID="${STARDIVE_BUNDLE_ID:-dev.stardive.app}"  # macOS ties permissions to this id
SIGN_TIMEOUT="${STARDIVE_SIGN_TIMEOUT:-30}"

# codesign waits without a word on a Keychain dialog, which may be behind other windows.
sign() {
  status=0
  scripts/with-timeout.py "$SIGN_TIMEOUT" codesign --force --sign "$1" --identifier "$BUNDLE_ID" "$APP" || status=$?
  [ "$status" -eq 0 ] && return
  find "$APP" -name '*.cstemp' -delete
  if [ "$status" -eq 124 ]; then
    echo "codesign timed out after ${SIGN_TIMEOUT}s — check for a macOS Keychain approval dialog, choose Always Allow, and run this again." >&2
  fi
  exit "$status"
}

check_disk
swift build -c release --scratch-path "$BUILD_DIR" -j "$JOBS" -Xswiftc -module-cache-path -Xswiftc "$MODULE_CACHE"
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

