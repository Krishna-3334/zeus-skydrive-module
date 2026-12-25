#!/bin/bash
# Builds "Zeus Skydrive.app" (development build) from this Swift package.
#   - release build of the SkydriveApp target
#   - Info.plist: menu-bar app (LSUIElement), macOS 14+, and the paths of this checkout's brain and node
#   - code signature: explicit environment override, pinned local identity, or ad hoc on an unconfigured checkout.
# Output: macos/SkydriveBridge/build/Zeus Skydrive.app
set -euo pipefail
cd "$(dirname "$0")/.."
PKG="$PWD"
REPO="$(cd ../.. && pwd)"
NODE="$(command -v node || true)"
[ -f "$REPO/src/brain/main.js" ] || { echo "brain code not found in $REPO" >&2; exit 1; }

mkdir -p "$PKG/build"
PIN="$PKG/.signing-identity"
if [ -n "${SKYDRIVE_SIGN_IDENTITY:-}" ]; then
  IDENTITY="$SKYDRIVE_SIGN_IDENTITY"
elif [ -f "$PIN" ]; then
  IDENTITY="$(cat "$PIN")"
  if ! [[ "$IDENTITY" =~ ^[[:xdigit:]]{40}$ ]] || ! security find-identity -v -p codesigning | grep -F "$IDENTITY" >/dev/null; then
    echo "Pinned signing identity unavailable. Restore it or explicitly choose SKYDRIVE_SIGN_IDENTITY." >&2
    exit 1
  fi
else
  IDENTITY=-
fi
swiftc scripts/ReadSpaces.swift -o "$PKG/build/read-spaces"
swiftc scripts/FindSkip.swift -o "$PKG/build/find-skip"
swift build -c release --product Skydrive
BIN="$(swift build -c release --show-bin-path)/Skydrive"

APP="${SKYDRIVE_APP_DIR:-$PKG/build}/Zeus Skydrive.app"
if pgrep -f "$APP/Contents/MacOS/Skydrive" >/dev/null; then
  echo "This copy of the app is running. Quit it first, then build again." >&2; exit 1
fi
DEST="$APP"
STAGE="$(mktemp -d "$PKG/build/.stage.XXXXXX")"
APP="$STAGE/Zeus Skydrive.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Skydrive"

PLIST="$APP/Contents/Info.plist"
cat > "$PLIST" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>com.zeus.skydrive</string>
  <key>CFBundleName</key><string>Zeus Skydrive</string>
  <key>CFBundleDisplayName</key><string>Zeus Skydrive</string>
  <key>CFBundleExecutable</key><string>Skydrive</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.5.0</string>
  <key>CFBundleVersion</key><string>5</string>
  <key>NSMicrophoneUsageDescription</key><string>Zeus Skydrive listens only while you hold or toggle the microphone button, to turn your speech into an instruction. Audio is not saved.</string>
  <key>NSSpeechRecognitionUsageDescription</key><string>Zeus Skydrive turns your speech into text instructions while the microphone button is on.</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSPrincipalClass</key><string>NSApplication</string>
</dict>
</plist>
PLIST
# Paths may contain spaces: insert with plutil rather than templating XML.
plutil -insert SkydriveRepoRoot -string "$REPO" "$PLIST"
[ -n "$NODE" ] && plutil -insert SkydriveNodePath -string "$NODE" "$PLIST"
# Ad-hoc builds and explicitly ephemeral builds use a fresh IPC secret.
# Provider account credentials use their own store.
if [ "$IDENTITY" = "-" ] || [ "${SKYDRIVE_SESSION_SECRET:-0}" = 1 ]; then
  plutil -insert SkydriveSessionSecret -bool true "$PLIST"
fi
plutil -lint "$PLIST" >/dev/null

codesign --force --sign "$IDENTITY" --timestamp=none "$APP"
codesign --verify --strict "$APP"
if [ "$IDENTITY" = "-" ]; then
  echo "signed ad-hoc (no certificate used). macOS treats every rebuild as a new app: Screen Recording and Accessibility" >&2
  echo "may have to be allowed again. Saved AI provider keys can also trigger a Keychain question; the local planner cannot." >&2
fi
if [ -e "$DEST" ]; then mv "$DEST" "$STAGE/previous.app"; fi
if ! mv "$APP" "$DEST"; then
  if [ -e "$STAGE/previous.app" ]; then mv "$STAGE/previous.app" "$DEST"; fi
  exit 1
fi
if [ -e "$STAGE/previous.app" ]; then
  echo "Previous build retained at $STAGE/previous.app" >&2
else
  rmdir "$STAGE"
fi
echo "$DEST"
