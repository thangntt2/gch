#!/usr/bin/env bash
# Builds a macOS installer package: build/gch-<version>.pkg
#
# The package installs:
#   /Applications/gch.app                  the menu bar app (also the CLI binary)
#   /usr/local/bin/gch                     symlink to the CLI (made by postinstall)
#   /usr/local/share/gch/examples/         example transforms and scripts
# and postinstall copies the examples into the logged-in user's ~/.config/gch
# (never overwriting) and restarts gch if it was running.
#
# Usage:
#   scripts/package.sh                     # version from GCH_VERSION, default 0.1.0
#   GCH_VERSION=0.2.0 scripts/package.sh
#
# Optional signing for distribution to other Macs (without these the pkg is unsigned
# and the app ad-hoc signed: fine for your own machines, Gatekeeper warns elsewhere):
#   APP_SIGN_IDENTITY="Developer ID Application: Name (TEAMID)"
#   PKG_SIGN_IDENTITY="Developer ID Installer: Name (TEAMID)"
#   NOTARY_PROFILE=gch-notary              # from `xcrun notarytool store-credentials`
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VERSION="${GCH_VERSION:-0.1.0}"
IDENTIFIER="dev.gch.pkg"
BUILD="$ROOT/build"
STAGE="$BUILD/pkgroot"
SCRIPTS="$BUILD/pkgscripts"
COMPONENT="$BUILD/gch-component.pkg"
OUT="$BUILD/gch-$VERSION.pkg"

cd "$ROOT"

# 1. Build and bundle the app.
GCH_VERSION="$VERSION" scripts/bundle.sh release

# Re-sign with a real identity (hardened runtime is required for notarization).
if [[ -n "${APP_SIGN_IDENTITY:-}" ]]; then
    codesign --force --options runtime --timestamp --sign "$APP_SIGN_IDENTITY" "$BUILD/gch.app"
fi
codesign --verify --strict "$BUILD/gch.app"

# 2. Stage the payload.
rm -rf "$STAGE" "$SCRIPTS" "$COMPONENT" "$OUT"
mkdir -p "$STAGE/Applications" "$STAGE/usr/local/share/gch/examples" "$SCRIPTS"
ditto "$BUILD/gch.app" "$STAGE/Applications/gch.app"
cp -RX examples/. "$STAGE/usr/local/share/gch/examples/"   # -X: no xattrs, so no ._* files
find "$STAGE" -name .DS_Store -delete

cp scripts/pkg/postinstall "$SCRIPTS/postinstall"
chmod 755 "$SCRIPTS/postinstall"

# 3. Component plist: always install to /Applications, even if another copy of the
#    bundle id exists elsewhere (e.g. ~/Applications from `make install`).
PLIST="$BUILD/gch-component.plist"
pkgbuild --analyze --root "$STAGE" "$PLIST" >/dev/null
plutil -replace 0.BundleIsRelocatable -bool NO "$PLIST"

pkgbuild \
    --root "$STAGE" \
    --component-plist "$PLIST" \
    --scripts "$SCRIPTS" \
    --identifier "$IDENTIFIER" \
    --version "$VERSION" \
    --install-location / \
    "$COMPONENT"

# 4. Product archive (gives the installer a title and a macOS version check).
DIST="$BUILD/gch-distribution.xml"
cat > "$DIST" <<XML
<?xml version="1.0" encoding="utf-8"?>
<installer-gui-script minSpecVersion="2">
    <title>gch $VERSION</title>
    <options customize="never" require-scripts="false" hostArchitectures="$(uname -m)"/>
    <domains enable_anywhere="false" enable_currentUserHome="false" enable_localSystem="true"/>
    <volume-check>
        <allowed-os-versions><os-version min="14.0"/></allowed-os-versions>
    </volume-check>
    <choices-outline><line choice="default"><line choice="$IDENTIFIER"/></line></choices-outline>
    <choice id="default"/>
    <choice id="$IDENTIFIER" visible="false"><pkg-ref id="$IDENTIFIER"/></choice>
    <pkg-ref id="$IDENTIFIER" version="$VERSION" onConclusion="none">$(basename "$COMPONENT")</pkg-ref>
</installer-gui-script>
XML

SIGN_ARGS=()
[[ -n "${PKG_SIGN_IDENTITY:-}" ]] && SIGN_ARGS=(--sign "$PKG_SIGN_IDENTITY" --timestamp)
productbuild --distribution "$DIST" --package-path "$BUILD" "${SIGN_ARGS[@]+"${SIGN_ARGS[@]}"}" "$OUT"
rm -f "$COMPONENT"

# 5. Optional notarization.
if [[ -n "${NOTARY_PROFILE:-}" ]]; then
    [[ -n "${PKG_SIGN_IDENTITY:-}" && -n "${APP_SIGN_IDENTITY:-}" ]] \
        || { echo "notarization needs APP_SIGN_IDENTITY and PKG_SIGN_IDENTITY" >&2; exit 1; }
    xcrun notarytool submit "$OUT" --keychain-profile "$NOTARY_PROFILE" --wait
    xcrun stapler staple "$OUT"
fi

echo "built $OUT ($(uname -m))"
echo "install: sudo installer -pkg \"$OUT\" -target /   (or double-click it)"
