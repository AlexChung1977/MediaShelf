#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

# Same local certificate FrameKeep uses. Ad-hoc signing changes every build, so
# macOS drops the screen-recording grant. This identity stays put across installs.
sign_app() {
  local app="$1"
  local identity="Framekeep Local Codesign"
  local root
  root="$(cd "$(dirname "$0")/../.." && pwd)"
  local keychain="$HOME/Library/Application Support/Framekeep/codesign/framekeep.keychain-db"
  local setup="$root/FrameKeep/scripts/setup-codesign.sh"
  local unlock="$root/FrameKeep/scripts/unlock-codesign.sh"
  local entitlements="Apps/MediaShelf/MediaShelf.entitlements"

  if [[ ! -f "$keychain" && -x "$setup" ]]; then
    "$setup"
  fi
  if [[ -x "$unlock" ]]; then
    "$unlock" || true
  fi

  if [[ -f "$keychain" ]] && security find-identity -v -p codesigning "$keychain" 2>/dev/null | grep -Fq "$identity"; then
    codesign --force --deep --sign "$identity" \
      --keychain "$keychain" \
      --timestamp=none \
      --options runtime \
      --entitlements "$entitlements" \
      "$app"
  else
    echo "warning: stable codesign identity missing; screen recording will reset each install" >&2
    codesign --force --deep --sign - "$app"
  fi
}

swift build -c release --product MediaShelf
BIN_DIR="$(swift build -c release --product MediaShelf --show-bin-path)"

# User Applications folder, and the system Applications folder when writable.
TARGETS=("$HOME/Applications/MediaShelf.app")
if [[ -w /Applications ]]; then
  TARGETS+=("/Applications/MediaShelf.app")
fi

for APP in "${TARGETS[@]}"; do
  rm -rf "$APP"
  mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
  cp "$BIN_DIR/MediaShelf" "$APP/Contents/MacOS/MediaShelf"
  cp "Apps/MediaShelf/Info.plist" "$APP/Contents/Info.plist"
  cp "Apps/MediaShelf/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
  printf 'APPL????' > "$APP/Contents/PkgInfo"
  chmod +x "$APP/Contents/MacOS/MediaShelf"
  xattr -cr "$APP" 2>/dev/null || true
  sign_app "$APP"
  echo "Installed $APP"
done

LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
if [[ -x "$LSREGISTER" ]]; then
  for APP in "${TARGETS[@]}"; do
    "$LSREGISTER" -f "$APP"
  done
fi
