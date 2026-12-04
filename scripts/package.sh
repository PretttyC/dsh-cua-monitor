#!/bin/sh
# Build the helper and produce the release artifact upload to GitHub Releases.
set -eu
cd "$(dirname "$0")/.."

./native/build.sh

VERSION=$(node -p "require('./package.json').version")
OUT="dist/DSH-CUA-Monitor.zip"
rm -f "$OUT"
/usr/bin/ditto -c -k --keepParent "dist/DSH CUA Monitor.app" "$OUT"

echo "artifact: $OUT ($(du -h "$OUT" | cut -f1))  version: $VERSION"
/usr/bin/shasum -a 256 "$OUT"
