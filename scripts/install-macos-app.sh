#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

BIN_DIR="$(swift build -c release --product MediaShelf --show-bin-path)"
APP="$HOME/Applications/MediaShelf.app"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/MediaShelf" "$APP/Contents/MacOS/MediaShelf"
cp "Apps/MediaShelf/Info.plist" "$APP/Contents/Info.plist"
cp "Apps/MediaShelf/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
chmod +x "$APP/Contents/MacOS/MediaShelf"
codesign --force --sign - "$APP"

LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
if [[ -x "$LSREGISTER" ]]; then
  "$LSREGISTER" -f "$APP"
fi

echo "Installed $APP"
