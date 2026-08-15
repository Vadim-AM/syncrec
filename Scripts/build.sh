#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."

echo "==> swift build -c release"
swift build -c release

BIN_PATH=".build/release/SyncRec"
APP_DIR="dist/SyncRec.app"

echo "==> (re)creating app bundle skeleton"
rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS"
mkdir -p "$APP_DIR/Contents/Resources"

cp "$BIN_PATH" "$APP_DIR/Contents/MacOS/SyncRec"
cp "Resources/Info.plist" "$APP_DIR/Contents/Info.plist"
[ -f "Resources/AppIcon.icns" ] && cp "Resources/AppIcon.icns" "$APP_DIR/Contents/Resources/AppIcon.icns"

cp "Scripts/syncpack.sh" "Scripts/syncpack-prompt.md" "$APP_DIR/Contents/Resources/"
chmod +x "$APP_DIR/Contents/Resources/syncpack.sh"

BUILD_VERSION="$(date +%Y%m%d.%H%M%S)"
plutil -replace CFBundleVersion -string "$BUILD_VERSION" "$APP_DIR/Contents/Info.plist"

IDENTITY="${SIGN_IDENTITY:--}"
if [ "$IDENTITY" = "-" ]; then
    echo "==> WARNING: ad-hoc signing (SIGN_IDENTITY not set)."
    echo "    After every rebuild macOS treats this as a new app and TCC will re-prompt."
    echo "    For stable grants across rebuilds, create a self-signed certificate (see README)"
    echo "    and set SIGN_IDENTITY, or reset current grants: tccutil reset All com.syncrec.app"
fi

echo "==> codesign (identity: $IDENTITY)"
codesign --force --sign "$IDENTITY" --timestamp=none "$APP_DIR"

echo "==> verify"
codesign --verify --deep --strict --verbose=2 "$APP_DIR"

echo "==> done: $APP_DIR (build $BUILD_VERSION, identity: $IDENTITY)"
