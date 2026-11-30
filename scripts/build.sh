#!/bin/zsh
# Build vmac, wrap it in VMac.app and ad-hoc sign it with the virtualization entitlement.
# Usage: scripts/build.sh [debug|release]   (default: debug)
#
# Everything is built in ~/Library/Caches/vmac-build, not in the repo: when ~/Desktop is synced by
# iCloud Drive, File Provider re-tags files there (FinderInfo/provenance), which makes codesign refuse
# the bundle and makes iCloud upload every build. dist/ in the repo is a symlink to the output.
set -euo pipefail

CONFIG="${1:-debug}"
ROOT="${0:A:h:h}"
OUT="$HOME/Library/Caches/vmac-build"
cd "$ROOT"

swift build -c "$CONFIG" --scratch-path "$OUT/build"
BIN="$(swift build -c "$CONFIG" --scratch-path "$OUT/build" --show-bin-path)/vmac"

APP="$OUT/dist/VMac.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$ROOT/Resources/Info.plist" "$APP/Contents/Info.plist"
cp "$BIN" "$APP/Contents/MacOS/vmac"
xattr -cr "$APP"

codesign --force --sign - --entitlements "$ROOT/Resources/vmac.entitlements" --options runtime "$APP/Contents/MacOS/vmac"
codesign --force --sign - --entitlements "$ROOT/Resources/vmac.entitlements" --options runtime "$APP"

# Keep the familiar repo path working: dist -> ~/Library/Caches/vmac-build/dist
if [[ ! -L "$ROOT/dist" ]]; then rm -rf "$ROOT/dist"; ln -s "$OUT/dist" "$ROOT/dist"; fi

echo "built $APP ($CONFIG)"
