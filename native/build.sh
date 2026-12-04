#!/bin/bash
# Builds "DSH CUA Monitor.app" into ../dist from the Swift sources in this folder.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
APP_NAME="DSH CUA Monitor"
APP="$ROOT/dist/$APP_NAME.app"
ARCH="$(uname -m)"
TARGET="$ARCH-apple-macos14.0"

echo "==> compiling ($TARGET)"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

swiftc \
	-O \
	-swift-version 5 \
	-target "$TARGET" \
	-module-name DSHCuaMonitor \
	$HERE/Sources/*.swift \
	-framework AppKit \
	-framework ScreenCaptureKit \
	-framework CoreImage \
	-framework CoreMedia \
	-o "$APP/Contents/MacOS/dsh-cua-monitor"

cp "$HERE/Info.plist" "$APP/Contents/Info.plist"
printf 'APPL????' > "$APP/Contents/PkgInfo"

if [ -f "$ROOT/icon.icns" ]; then
	cp "$ROOT/icon.icns" "$APP/Contents/Resources/AppIcon.icns"
	/usr/libexec/PlistBuddy -c "Add :CFBundleIconFile string AppIcon" "$APP/Contents/Info.plist" >/dev/null 2>&1 || true
fi

echo "==> signing (ad-hoc)"
# Signing identity: a stable-cert identity keeps the Screen Recording grant alive
# across rebuilds (ad-hoc signatures are pinned to the cdhash, which changes every build).
SIGN_ID="${DSH_CUA_SIGN_ID:-$(security find-identity -v -p codesigning 2>/dev/null \
  | awk -F'"' '/Apple Development/ {print $2; exit}')}"
if [ -z "$SIGN_ID" ]; then
  SIGN_ID="-"
  echo "==> no Apple Development identity; ad-hoc signing (re-grant after every rebuild)"
fi
echo "==> signing with: $SIGN_ID"
codesign --force --options runtime --sign "$SIGN_ID" --identifier "com.local.dsh-cua-monitor" --timestamp=none "$APP" >/dev/null
codesign --verify --verbose=1 "$APP" 2>&1 | tail -2

echo "==> built $APP"
du -sh "$APP" | awk '{print "    size: " $1}'