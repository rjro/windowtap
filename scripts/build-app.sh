#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONFIG="${1:-release}"
BUILD_DIR="$ROOT_DIR/build"
APP_BUNDLE="$BUILD_DIR/WindowTap.app"
CONTENTS_DIR="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"

echo "==> Building WindowTap ($CONFIG)..."
cd "$ROOT_DIR"
swift build -c "$CONFIG"

BIN_DIR="$(swift build -c "$CONFIG" --show-bin-path)"
APP_BIN="$BIN_DIR/WindowTap"
CLI_BIN="$BIN_DIR/windowtap-cli"

echo "==> Assembling $APP_BUNDLE..."
rm -rf "$APP_BUNDLE"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"

cp "$APP_BIN" "$MACOS_DIR/WindowTap"
cp "$CLI_BIN" "$MACOS_DIR/windowtap-cli"
cp "$ROOT_DIR/Resources/Info.plist" "$CONTENTS_DIR/Info.plist"

# Generate native macOS AppIcon.icns
ICONSET_DIR="$BUILD_DIR/AppIcon.iconset"
rm -rf "$ICONSET_DIR"
swift "$ROOT_DIR/scripts/generate-icon.swift" "$ICONSET_DIR"
iconutil -c icns "$ICONSET_DIR" -o "$RESOURCES_DIR/AppIcon.icns"
rm -rf "$ICONSET_DIR"

# Code sign: prefer local Apple Development certificate so TCC preserves permissions across rebuilds;
# otherwise fall back to ad-hoc signing with explicit bundle identifier.
SIGN_ID="${CODESIGN_IDENTITY:-}"
if [[ -z "$SIGN_ID" ]]; then
    SIGN_ID="$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Apple Development|Developer ID Application/{print $2; exit}' || true)"
fi

if [[ -n "$SIGN_ID" ]]; then
    echo "==> Signing with identity: $SIGN_ID"
    codesign --force --deep --options runtime --sign "$SIGN_ID" "$APP_BUNDLE"
else
    echo "==> Signing ad-hoc with identifier com.rjro.windowtap"
    codesign --force --deep --sign - --identifier "com.rjro.windowtap" "$APP_BUNDLE"
fi

codesign --verify --deep --strict "$APP_BUNDLE"
echo "==> Built & signed: $APP_BUNDLE"
echo "    Launch with: open \"$APP_BUNDLE\""
