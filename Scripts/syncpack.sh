#!/usr/bin/env bash
set -euo pipefail

# syncpack.sh <transcript.txt> [--dry-run]
#
# Собирает промпт из syncpack-prompt.md и вызывает headless `claude -p`,
# который создаёт decision-заметку в волте и HTML-пакет ТЗ на Desktop.
# Контракт вывода: последние строки stdout — `NOTE: <path>` и `HTML: <path>`
# (их парсит PackBuilder.swift).
#
# Песочница: SYNCPACK_VAULT / SYNCPACK_DESKTOP переопределяют целевые пути
# (для тестовых прогонов без записи в настоящий волт).
# --dry-run: напечатать собранный промпт и выйти (отладка шаблона, claude
# не вызывается, денег/лимита не тратит).

TRANSCRIPT="${1:?usage: syncpack.sh <transcript.txt> [--dry-run]}"
DRY_RUN="${2:-}"

[ -f "$TRANSCRIPT" ] || { echo "error: transcript not found: $TRANSCRIPT" >&2; exit 1; }

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
TEMPLATE="$SCRIPT_DIR/syncpack-prompt.md"
[ -f "$TEMPLATE" ] || { echo "error: prompt template not found: $TEMPLATE" >&2; exit 1; }

VAULT="${SYNCPACK_VAULT:-$HOME/Documents/Vault}"
DESKTOP="${SYNCPACK_DESKTOP:-$HOME/Desktop}"

CLAUDE_BIN="$(command -v claude || true)"
[ -n "$CLAUDE_BIN" ] || CLAUDE_BIN="/opt/homebrew/bin/claude"
[ -x "$CLAUDE_BIN" ] || { echo "error: claude CLI not found" >&2; exit 1; }

# Дата встречи — из имени файла sync_YYYY-MM-DD_HHMM.*, иначе mtime файла.
BASENAME="$(basename "$TRANSCRIPT" .txt)"
if [[ "$BASENAME" =~ ([0-9]{4}-[0-9]{2}-[0-9]{2}) ]]; then
    DATE="${BASH_REMATCH[1]}"
else
    DATE="$(date -r "$TRANSCRIPT" +%Y-%m-%d)"
fi

# Длительность — из соседнего .m4a с тем же basename, если он есть.
AUDIO="$(dirname "$TRANSCRIPT")/$BASENAME.m4a"
DURATION_MIN="?"
if [ -f "$AUDIO" ]; then
    SECS="$(afinfo "$AUDIO" 2>/dev/null | awk '/estimated duration/{print int($3)}')"
    [ -n "$SECS" ] && DURATION_MIN="$(( (SECS + 59) / 60 ))"
fi

# Подстановка шаблона: python3, не sed — транскрипт содержит /, &, переносы.
PROMPT="$(python3 - "$TEMPLATE" "$TRANSCRIPT" "$DATE" "$BASENAME" "$DURATION_MIN" "$VAULT" "$DESKTOP" <<'PY'
import sys, pathlib
tpl, transcript, date, name, duration, vault, desktop = sys.argv[1:8]
text = pathlib.Path(tpl).read_text(encoding="utf-8")
tr = pathlib.Path(transcript).read_text(encoding="utf-8")
for key, value in (("{{TRANSCRIPT}}", tr), ("{{DATE}}", date), ("{{AUDIO_NAME}}", name),
                   ("{{DURATION_MIN}}", duration), ("{{VAULT}}", vault), ("{{DESKTOP}}", desktop)):
    text = text.replace(key, value)
sys.stdout.write(text)
PY
)"

if [ "$DRY_RUN" = "--dry-run" ]; then
    echo "$PROMPT"
    exit 0
fi

echo "==> syncpack: date=$DATE audio=$BASENAME duration=${DURATION_MIN}min vault=$VAULT" >&2

OUTPUT="$("$CLAUDE_BIN" -p "$PROMPT" \
    --add-dir "$(dirname "$TRANSCRIPT")" \
    --add-dir "$VAULT" \
    --add-dir "$DESKTOP" \
    --permission-mode acceptEdits \
    --allowedTools "Read,Glob,Grep,Write,Edit" \
    --model claude-opus-5 \
    --max-budget-usd 2 \
    --output-format text)"

# Контракт: где-то в выводе обязаны быть обе строки; грепаем по всему stdout,
# не доверяя модели соблюсти «только эти строки» буквально.
NOTE_LINE="$(echo "$OUTPUT" | grep -E '^NOTE: ' | tail -1 || true)"
HTML_LINE="$(echo "$OUTPUT" | grep -E '^HTML: ' | tail -1 || true)"

if [ -z "$NOTE_LINE" ] || [ -z "$HTML_LINE" ]; then
    echo "error: output contract violated (no NOTE:/HTML: lines); full output follows" >&2
    echo "$OUTPUT" >&2
    exit 2
fi

NOTE_PATH="${NOTE_LINE#NOTE: }"
HTML_PATH="${HTML_LINE#HTML: }"
[ -f "$NOTE_PATH" ] || { echo "error: reported note does not exist: $NOTE_PATH" >&2; exit 3; }
[ -f "$HTML_PATH" ] || { echo "error: reported html does not exist: $HTML_PATH" >&2; exit 3; }

echo "$NOTE_LINE"
echo "$HTML_LINE"
