#!/bin/bash
# Builds "Zeus Skydrive.app" (development build) from this Swift package.
#   - release build of the SkydriveApp target
#   - Info.plist: menu-bar app (LSUIElement), macOS 14+, and the paths of this checkout's brain and node
#   - code signature: a STABLE identity when one is available, so the Keychain keeps recognising the app
#     across rebuilds (an ad-hoc signature changes with every build, and macOS then asks for the login
#     password before the app may read its own brain secret). Order: $SKYDRIVE_SIGN_IDENTITY, else the first
#     "Apple Development" identity in your keychain, else ad-hoc (with a warning).
# Output: macos/SkydriveBridge/build/Zeus Skydrive.app
set -euo pipefail
cd "$(dirname "$0")/.."
PKG="$PWD"
REPO="$(cd ../.. && pwd)"
NODE="$(command -v node || true)"
[ -f "$REPO/src/brain/main.js" ] || { echo "brain code not found in $REPO" >&2; exit 1; }

swift build -c release --product Skydrive
BIN="$(swift build -c release --show-bin-path)/Skydrive"

APP="$PKG/build/Zeus Skydrive.app"
rm -rf "$APP"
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
plutil -lint "$PLIST" >/dev/null

# Identity chosen by SHA-1 hash so no certificate name (which contains an account email) is printed.
IDENTITY="${SKYDRIVE_SIGN_IDENTITY:-}"
if [ -z "$IDENTITY" ]; then
  IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null | awk '/"Apple Development: /{print $2; exit}')"
fi
if [ -n "$IDENTITY" ]; then
  codesign --force --sign "$IDENTITY" --timestamp=none "$APP"
  echo "signed with a stable identity (${IDENTITY:0:8}...)"
else
  codesign --force --sign - --timestamp=none "$APP"
  echo "WARNING: ad-hoc signature. macOS will ask for your login password after each rebuild before the app can" >&2
  echo "         read its Keychain items. Set SKYDRIVE_SIGN_IDENTITY to a code-signing identity to avoid this." >&2
fi
echo "$APP"
