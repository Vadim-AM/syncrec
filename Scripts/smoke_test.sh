#!/usr/bin/env bash
set -euo pipefail

# QA smoke test — NOT run as part of build/install. First recording start
# triggers on-screen TCC prompts (mic + system audio), so this must be run
# interactively by a human, once, after granting both permissions.

cd "$(dirname "$0")/.."

OUTPUT_DIR="/tmp/synctest"
APP="$HOME/Applications/SyncRec.app"

rm -rf "$OUTPUT_DIR"
mkdir -p "$OUTPUT_DIR"

echo "==> playing test tone in background (~12s)"
(
    END=$((SECONDS + 12))
    while [ "$SECONDS" -lt "$END" ]; do
        afplay /System/Library/Sounds/Glass.aiff
    done
) &
PLAYER_PID=$!

echo "==> waiting for any previous instance to fully exit"
for _ in $(seq 1 20); do
    pgrep -x SyncRec >/dev/null 2>&1 || break
    sleep 0.5
done

# Direct binary launch, not `open --args`: open racing a dying instance can
# attach to it and silently drop the arguments (seen live 15.08 — the smoke
# instance came up with empty args and never started recording).
echo "==> launching SyncRec in smoke-test mode"
"$APP/Contents/MacOS/SyncRec" --smoke-test --duration 10 --output-dir "$OUTPUT_DIR" &

echo "==> waiting for SyncRec to exit (timeout 60s)"
EXITED=0
for i in $(seq 1 120); do
    if ! pgrep -x SyncRec >/dev/null 2>&1; then
        EXITED=1
        break
    fi
    sleep 0.5
done
kill "$PLAYER_PID" 2>/dev/null || true
wait "$PLAYER_PID" 2>/dev/null || true

if [ "$EXITED" -ne 1 ]; then
    echo "FAIL: SyncRec did not exit within 60s" >&2
    exit 1
fi

RESULT_FILE="$(ls -t "$OUTPUT_DIR"/sync_*.m4a 2>/dev/null | head -1 || true)"
if [ -z "$RESULT_FILE" ]; then
    echo "FAIL: no sync_*.m4a found in $OUTPUT_DIR" >&2
    exit 1
fi
echo "==> found $RESULT_FILE"

INFO="$(afinfo "$RESULT_FILE")"
echo "$INFO"

DATA_FORMAT_LINE="$(echo "$INFO" | grep '^Data format:' || true)"
CHANNELS="$(echo "$DATA_FORMAT_LINE" | grep -oE '[0-9]+ ch' | grep -oE '[0-9]+' || true)"
RATE="$(echo "$DATA_FORMAT_LINE" | grep -oE '[0-9]+ Hz' | grep -oE '[0-9]+' || true)"
DURATION="$(echo "$INFO" | grep '^estimated duration:' | awk '{print $3}' || true)"

FAIL=0

if [ "$CHANNELS" != "2" ]; then
    echo "FAIL: expected 2 channels, got '${CHANNELS:-?}'" >&2
    FAIL=1
fi

if [ "$RATE" != "48000" ]; then
    echo "FAIL: expected 48000 Hz, got '${RATE:-?}'" >&2
    FAIL=1
fi

DURATION_OK=$(awk -v d="${DURATION:-0}" 'BEGIN { print (d >= 8 && d <= 13) ? 1 : 0 }')
if [ "$DURATION_OK" != "1" ]; then
    echo "FAIL: duration '${DURATION:-?}'s outside [8,13]" >&2
    FAIL=1
fi

echo "==> level check (channel 1 = system audio hard-fails on silence, channel 0 = mic only logs)"
if ! swift Scripts/levelcheck.swift "$RESULT_FILE" --channel 1 --threshold 0.0001; then
    echo "FAIL: system channel (1) below threshold" >&2
    FAIL=1
fi
swift Scripts/levelcheck.swift "$RESULT_FILE" --channel 0 --threshold 0.0001 || echo "WARN: mic channel (0) below threshold (logged only, not fatal)"

if [ "$FAIL" -eq 0 ]; then
    echo "PASS"
    exit 0
else
    echo "FAIL"
    exit 1
fi
