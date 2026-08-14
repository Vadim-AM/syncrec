#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."

APP_SRC="dist/SyncRec.app"
APP_DST="$HOME/Applications/SyncRec.app"

if [ ! -d "$APP_SRC" ]; then
    echo "error: $APP_SRC not found, run Scripts/build.sh first" >&2
    exit 1
fi

if pgrep -x SyncRec >/dev/null 2>&1; then
    echo "==> stopping running SyncRec (SIGTERM, graceful)"
    killall SyncRec || true
    for _ in $(seq 1 20); do
        pgrep -x SyncRec >/dev/null 2>&1 || break
        sleep 0.5
    done
    if pgrep -x SyncRec >/dev/null 2>&1; then
        echo "error: SyncRec still running after 10s, aborting install" >&2
        exit 1
    fi
fi

echo "==> installing to $APP_DST"
mkdir -p "$HOME/Applications"
rm -rf "$APP_DST"
ditto "$APP_SRC" "$APP_DST"
xattr -dr com.apple.quarantine "$APP_DST" || true

# Ad-hoc signatures get a new cdhash on every rebuild; instead of re-prompting,
# TCC may then SILENTLY deny mic/system-audio (recordings come out empty).
# Resetting guarantees fresh permission prompts on the next record start.
# Remove this once builds are signed with a stable SIGN_IDENTITY certificate.
if codesign -dv "$APP_DST" 2>&1 | grep -q 'Signature=adhoc'; then
    echo "==> ad-hoc signature: resetting TCC grants (fresh prompts on next record)"
    tccutil reset All com.syncrec.app >/dev/null 2>&1 || true
fi

echo "==> launching"
open "$APP_DST"

VERSION="$(defaults read "$APP_DST/Contents/Info.plist" CFBundleVersion 2>/dev/null || echo unknown)"
IDENTITY="$(codesign -dvv "$APP_DST" 2>&1 | awk -F'=' '/^Authority=/{print $2; exit}')"
[ -z "$IDENTITY" ] && IDENTITY="adhoc (-)"
echo "==> installed SyncRec build $VERSION, identity: $IDENTITY"
