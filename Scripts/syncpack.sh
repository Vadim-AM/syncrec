#!/usr/bin/env bash
set -euo pipefail

# syncpack.sh <transcript.txt> [--dry-run]
#
# Собирает пакет по транскрипту встречи: decision-заметку в Obsidian-волт и
# HTML на Desktop. Вывод для PackBuilder.swift: строки `NOTE: <путь>` и
# `HTML: <путь>`, при отказе — последняя строка stderr `error: …`.
#
# Транскрипт — чужая речь, поэтому модель умеет одно: создавать файлы в пустой
# временной папке. Волта она не видит, готовое раскладывает этот скрипт.
#
# SYNCPACK_VAULT и SYNCPACK_DESKTOP меняют целевые папки, SYNCPACK_ARTIFACTS —
# состав пакета (note, html, spec). --dry-run печатает промпт и выходит.

TRANSCRIPT="${1:?usage: syncpack.sh <transcript.txt> [--dry-run]}"
DRY_RUN="${2:-}"

fail() { echo "error: $1" >&2; exit 1; }

[ -f "$TRANSCRIPT" ] || fail "транскрипт не найден: $TRANSCRIPT"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
TEMPLATE="$SCRIPT_DIR/syncpack-prompt.md"
[ -f "$TEMPLATE" ] || fail "шаблон промпта не найден: $TEMPLATE"

NOTES="${SYNCPACK_VAULT:-$HOME/Documents/Vault}/01-work/decisions"
DESKTOP="${SYNCPACK_DESKTOP:-$HOME/Desktop}"
ARTIFACTS="${SYNCPACK_ARTIFACTS:-note,html,spec}"
ARTIFACTS="${ARTIFACTS// /}"
wants() { case ",$ARTIFACTS," in *",$1,"*) return 0 ;; *) return 1 ;; esac; }
wants note || wants html || fail "нечего собирать: нужна заметка или HTML"

# Дата встречи — из имени файла sync_YYYY-MM-DD_HHMM.*, иначе mtime файла.
BASENAME="$(basename "$TRANSCRIPT" .txt)"
if [[ "$BASENAME" =~ ([0-9]{4}-[0-9]{2}-[0-9]{2}) ]]; then
    DATE="${BASH_REMATCH[1]}"
else
    DATE="$(date -r "$TRANSCRIPT" +%Y-%m-%d)"
fi

# Длительность — из записи рядом; в раздельном режиме у неё суффикс дорожки.
DURATION_MIN="?"
for AUDIO in "${TRANSCRIPT%.txt}.m4a" "${TRANSCRIPT%.txt}_mic.m4a"; do
    [ -f "$AUDIO" ] || continue
    SECS="$(afinfo "$AUDIO" 2>/dev/null | awk '/estimated duration/{print int($3)}')"
    [ -z "$SECS" ] || DURATION_MIN="$(( (SECS + 59) / 60 ))"
    break
done

WORK="$(cd "$(mktemp -d -t syncpack)" && pwd -P)"
trap 'rm -rf "$WORK"' EXIT
mkdir "$WORK/out"

python3 - "$TEMPLATE" "$TRANSCRIPT" "$DATE" "$BASENAME" "$DURATION_MIN" "$NOTES" "$WORK/out" "$ARTIFACTS" > "$WORK/prompt.md" <<'PY'
import os, pathlib, sys
template, transcript, date, name, duration, notes, out, artifacts = sys.argv[1:9]

# Персонализация живёт вне репозитория: переменная окружения, иначе локальный
# файл рядом с журналом приложения, иначе нейтральный дефолт.
PERSONA_DIR = pathlib.Path.home() / "Library" / "Application Support" / "SyncRec"

def personal(env_name, file_name, default):
    value = os.environ.get(env_name, "").strip()
    path = PERSONA_DIR / file_name
    if not value and path.exists():
        value = path.read_text(encoding="utf-8").strip()
    return value or default

glossary = personal("SYNCPACK_GLOSSARY", "glossary.txt", "")

wanted = {a.strip() for a in artifacts.split(",")}
lines = []
if "note" in wanted:
    lines.append("- **Заметка в волт** (задача 1) — обязательно.")
if "html" in wanted:
    lines.append("- **HTML-пакет** (задача 3) — обязательно.")
if "spec" in wanted:
    lines.append("- **ТЗ-блоки** (задача 2) — если на встрече обсуждали требования; если нет, честно пропусти.")
else:
    lines.append("- ТЗ-блоки НЕ нужны: даже если встреча была про требования, не составляй их.")

existing = sorted(p.stem for p in pathlib.Path(notes).glob("*.md"))

text = pathlib.Path(template).read_text(encoding="utf-8")
# Транскрипт подставляется последним: похожее на плейсхолдер в нём — просто текст.
for key, value in (
    ("{{PERSONA}}", personal("SYNCPACK_PERSONA", "persona.txt", "ассистент, разбирающий рабочие встречи")),
    ("{{NOTE_TAGS}}", personal("SYNCPACK_NOTE_TAGS", "note-tags.txt", "meeting")),
    ("{{GLOSSARY}}", f" Словарь распознавателя: {glossary}" if glossary else ""),
    ("{{DATE}}", date),
    ("{{AUDIO_NAME}}", name),
    ("{{DURATION_MIN}}", duration),
    ("{{OUT}}", out),
    ("{{ARTIFACTS}}", "\n".join(lines)),
    ("{{EXISTING_NOTES}}", "\n".join(f"- {n}" for n in existing) or "(пока нет ни одной)"),
    ("{{TRANSCRIPT}}", pathlib.Path(transcript).read_text(encoding="utf-8")),
):
    text = text.replace(key, value)
sys.stdout.write(text)
PY

if [ "$DRY_RUN" = "--dry-run" ]; then
    cat "$WORK/prompt.md"
    exit 0
fi

CLAUDE_BIN="$(command -v claude || echo /opt/homebrew/bin/claude)"
[ -x "$CLAUDE_BIN" ] || fail "claude CLI не найден"

echo "==> syncpack: date=$DATE audio=$BASENAME duration=${DURATION_MIN}min artifacts=$ARTIFACTS" >&2

# --tools и --restricted вместе: есть только Write, и только внутри текущей
# папки. Одного --allowedTools мало — он разрешает без вопроса, а не запрещает.
(
    cd "$WORK/out"
    exec "$CLAUDE_BIN" -p \
        --restricted --strict-mcp-config --tools "Write" \
        --permission-mode acceptEdits \
        --model opus --max-budget-usd 2 \
        --output-format text < "$WORK/prompt.md" > "$WORK/claude.log" 2> "$WORK/claude.err"
) &
CLAUDE_PID=$!

# Приложение останавливает сборку сигналом этому скрипту, сам claude его не
# получает и продолжил бы работать один.
stop_claude() {
    kill -TERM "$CLAUDE_PID" 2>/dev/null || return 0
    for _ in 1 2 3 4 5 6 7 8 9 10; do
        kill -0 "$CLAUDE_PID" 2>/dev/null || return 0
        sleep 0.5
    done
    kill -KILL "$CLAUDE_PID" 2>/dev/null || true
}
trap stop_claude TERM INT

STATUS=0
wait "$CLAUDE_PID" || STATUS=$?
trap '' TERM INT

# Переносит готовый файл; одноимённый прежний разбор не перезаписывает.
place() { # <файл> <папка>
    local name="${1##*/}" target n=2
    target="$2/$name"
    while [ -e "$target" ]; do
        target="$2/${name%.*} ($n).${name##*.}"
        n=$((n + 1))
    done
    mkdir -p "$2" && mv "$1" "$target" && echo "$target"
}

# Готовое раскладывается и после отказа: прогон платный, а файл уже целый.
SAVED=""
MISSING=""
deliver() { # <часть> <расширение> <папка> <метка> <название>
    local file target found=""
    wants "$1" || return 0
    while IFS= read -r file; do
        if ! target="$(place "$file" "$3")"; then
            trap - EXIT
            fail "$5: не удалось перенести в $3, готовый файл остался здесь: $file"
        fi
        found=1
        echo "$4: $target"
    done < <(find "$WORK/out" -type f -name "*.$2")
    if [ -n "$found" ]; then SAVED="$SAVED $5"; else MISSING="$MISSING $5"; fi
}
deliver note md "$NOTES" NOTE заметка
deliver html html "$DESKTOP" HTML HTML

if [ "$STATUS" -eq 0 ] && [ -z "$MISSING" ]; then exit 0; fi

cat "$WORK/claude.err" "$WORK/claude.log" >&2
REASON="модель не создала:$MISSING"
if [ "$STATUS" -ne 0 ]; then
    REASON="claude завершился с кодом $STATUS: $(cat "$WORK/claude.err" "$WORK/claude.log" | sed '/^$/d' | tail -n 1)"
fi
fail "$REASON${SAVED:+ (сохранено:$SAVED)}"
