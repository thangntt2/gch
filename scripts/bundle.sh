#!/usr/bin/env bash
# Builds gch and wraps it in a minimal .app bundle (needed for notifications and launch at login).
# Usage: scripts/bundle.sh [debug|release]   → build/gch.app
set -euo pipefail

CONFIG="${1:-release}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/build/gch.app"
VERSION="${GCH_VERSION:-0.1.0}"

cd "$ROOT"
# --disable-sandbox: SwiftPM's sandbox breaks macro plugins when the build itself runs sandboxed.
swift build -c "$CONFIG" --disable-sandbox --product gch
BIN="$(swift build -c "$CONFIG" --disable-sandbox --show-bin-path)/gch"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/gch"
# Guide for coding agents; the app copies it to ~/.config/gch/AGENTS.md at launch.
cp -X "$ROOT/bundle/AGENTS.md" "$APP/Contents/Resources/AGENTS.md"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key><string>dev.gch.app</string>
    <key>CFBundleName</key><string>gch</string>
    <key>CFBundleDisplayName</key><string>gch</string>
    <key>CFBundleExecutable</key><string>gch</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>$VERSION</string>
    <key>CFBundleVersion</key><string>$VERSION</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>LSUIElement</key><true/>
    <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST

# Ad-hoc signature so macOS accepts notifications / login item registration.
codesign --force --sign - "$APP" >/dev/null
echo "built $APP"
