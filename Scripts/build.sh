#!/bin/bash
# Builds SyncBar.app into ./build.
#
#   Scripts/build.sh            build
#   Scripts/build.sh install    build, copy to /Applications, and open it
#
# Signed for this Mac only, unless CODE_SIGN_IDENTITY names a certificate from your keychain, for example
# "Developer ID Application". Needs Xcode 27.
set -euo pipefail
cd "$(dirname "$0")/.."

identity=${CODE_SIGN_IDENTITY:--}
products=build/DerivedData/Build/Products/Release
app=build/SyncBar.app

echo "Building SyncBar…"
log=build/build.log
mkdir -p build
if ! xcodebuild -project SyncBar.xcodeproj -scheme SyncBar -configuration Release -derivedDataPath build/DerivedData \
  -destination 'generic/platform=macOS' CODE_SIGN_IDENTITY="$identity" CODE_SIGN_STYLE=Manual build >"$log" 2>&1; then
  grep -E "error:" "$log" || tail -n 30 "$log"
  echo "The build failed. The whole log is in $log." >&2
  exit 1
fi
rm -rf "$app"
ditto "$products/SyncBar.app" "$app"
codesign --verify --strict "$app"
echo "Built $app ($(lipo -archs "$app/Contents/MacOS/SyncBar"))"

if [ "${1:-}" = install ]; then
  target=/Applications/SyncBar.app
  # This doesn't interrupt syncing: Syncthing is a program of its own.
  pkill -xU "$UID" SyncBar && sleep 1
  rm -rf "$target"
  ditto "$app" "$target"
  open "$target"
  echo "Installed $target"
fi
