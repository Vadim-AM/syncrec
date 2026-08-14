#!/usr/bin/env bash
set -euo pipefail

APP_DST="$HOME/Applications/SyncRec.app"

if pgrep -x SyncRec >/dev/null 2>&1; then
    echo "==> stopping running SyncRec (SIGTERM, graceful)"
    killall SyncRec || true
    for _ in $(seq 1 20); do
        pgrep -x SyncRec >/dev/null 2>&1 || break
        sleep 0.5
    done
fi

echo "==> removing $APP_DST"
rm -rf "$APP_DST"

if [ "${1:-}" = "--reset-tcc" ]; then
    echo "==> resetting TCC grants for com.syncrec.app"
    tccutil reset All com.syncrec.app
fi

echo "==> done"
