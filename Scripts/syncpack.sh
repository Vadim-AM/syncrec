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

# Что собирать. Раньше пакет всегда делался целиком, но ТЗ-блоки нужны
# в лучшем случае каждой третьей встрече: статус-синк или ретро не про
# требования, и заставлять модель их выдумывать — верный способ получить
# правдоподобный вымысел в рабочем документе.
SYNCPACK_ARTIFACTS="${SYNCPACK_ARTIFACTS:-note,html,spec}"

# Где считать: облако (подписка Claude) или локальная модель.
#
# Локальный путь — отдельный скрипт с прямым запросом в Ollama, а НЕ тот же
# claude CLI, направленный на локальный сервер. Так пробовали 17.08: клиент
# тащит свой системный промпт с описаниями инструментов и ждёт ответ формата
# Anthropic, локальная модель в контракт не попадает — прогон висел 17 минут и
# не создал ни одного файла. Прямой запрос той же модели: 66 секунд.
SYNCPACK_BACKEND="${SYNCPACK_BACKEND:-cloud}"
SYNCPACK_LOCAL_MODEL="${SYNCPACK_LOCAL_MODEL:-qwen3.8:27b-mtp-q8_0}"
SYNCPACK_LOCAL_URL="${SYNCPACK_LOCAL_URL:-http://localhost:11434}"

if [ "$SYNCPACK_BACKEND" != "local" ]; then
    CLAUDE_BIN="$(command -v claude || true)"
    [ -n "$CLAUDE_BIN" ] || CLAUDE_BIN="/opt/homebrew/bin/claude"
    [ -x "$CLAUDE_BIN" ] || { echo "error: claude CLI not found" >&2; exit 1; }
fi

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

# Локальная сборка — отдельный путь целиком: свой промпт (без описаний
# инструментов), структурный ответ по JSON-схеме и рендер файлов на нашей
# стороне. Общее с облачным путём только вход и выходной контракт.
if [ "$SYNCPACK_BACKEND" = "local" ]; then
    LOCAL_SCRIPT="$SCRIPT_DIR/syncpack_local.py"
    [ -f "$LOCAL_SCRIPT" ] || { echo "error: syncpack_local.py not found: $LOCAL_SCRIPT" >&2; exit 1; }
    LOCAL_ARGS=(
        "$TRANSCRIPT"
        --date "$DATE"
        --duration "$DURATION_MIN"
        --audio-name "$BASENAME"
        --vault "$VAULT"
        --desktop "$DESKTOP"
        --artifacts "$SYNCPACK_ARTIFACTS"
        --model "$SYNCPACK_LOCAL_MODEL"
        --url "$SYNCPACK_LOCAL_URL"
    )
    [ "$DRY_RUN" = "--dry-run" ] && LOCAL_ARGS+=(--dry-run)
    exec /usr/bin/python3 "$LOCAL_SCRIPT" "${LOCAL_ARGS[@]}"
fi

# Подстановка шаблона: python3, не sed — транскрипт содержит /, &, переносы.
PROMPT="$(python3 - "$TEMPLATE" "$TRANSCRIPT" "$DATE" "$BASENAME" "$DURATION_MIN" "$VAULT" "$DESKTOP" "$SYNCPACK_ARTIFACTS" <<'PY'
import sys, pathlib, os
tpl, transcript, date, name, duration, vault, desktop, artifacts = sys.argv[1:9]

# Персонализация живёт вне репозитория — переменная окружения, иначе
# локальный файл рядом с логом приложения, иначе нейтральный дефолт.
# Раньше имя, должность, работодатель и внутренний жаргон были вшиты прямо
# в шаблон и уезжали в каждый клон публичного репозитория.
PERSONA_DIR = pathlib.Path.home() / "Library" / "Application Support" / "SyncRec"

def personal(env_name, file_name, default):
    value = os.environ.get(env_name)
    if value:
        return value.strip()
    path = PERSONA_DIR / file_name
    if path.exists() and path.read_text(encoding="utf-8").strip():
        return path.read_text(encoding="utf-8").strip()
    return default

persona = personal("SYNCPACK_PERSONA", "persona.txt", "ассистент, разбирающий рабочие встречи")
note_tags = personal("SYNCPACK_NOTE_TAGS", "note-tags.txt", "meeting")
glossary_raw = personal("SYNCPACK_GLOSSARY", "glossary.txt", "")
glossary = f" Словарь распознавателя: {glossary_raw}" if glossary_raw else ""

wanted = {a.strip() for a in artifacts.split(",") if a.strip()}
lines = []
if "note" in wanted:
    lines.append("- **Заметка в волт** (задача 1) — обязательно.")
if "html" in wanted:
    lines.append("- **HTML-пакет на Desktop** (задача 3) — обязательно.")
if "spec" in wanted:
    lines.append("- **ТЗ-блоки** (задача 2) — если на встрече обсуждали требования; если нет, честно пропусти.")
else:
    lines.append("- ТЗ-блоки НЕ нужны: даже если встреча была про требования, не составляй их.")
artifacts_block = "\n".join(lines)
text = pathlib.Path(tpl).read_text(encoding="utf-8")
tr = pathlib.Path(transcript).read_text(encoding="utf-8")
for key, value in (("{{TRANSCRIPT}}", tr), ("{{DATE}}", date), ("{{AUDIO_NAME}}", name),
                   ("{{DURATION_MIN}}", duration), ("{{VAULT}}", vault), ("{{DESKTOP}}", desktop),
                   ("{{ARTIFACTS}}", artifacts_block), ("{{PERSONA}}", persona),
                   ("{{NOTE_TAGS}}", note_tags), ("{{GLOSSARY}}", glossary)):
    text = text.replace(key, value)
sys.stdout.write(text)
PY
)"

if [ "$DRY_RUN" = "--dry-run" ]; then
    echo "$PROMPT"
    exit 0
fi

echo "==> syncpack: date=$DATE audio=$BASENAME duration=${DURATION_MIN}min vault=$VAULT" >&2

MODEL_ARGS=(--model claude-opus-5 --max-budget-usd 2)

# claude запускается в фоне с ловушкой на сигналы, а не в подстановке
# команд. Причина: приложение прибивает задание по таймауту через
# `terminate()`, который приходит ЭТОМУ скрипту. Внутри `$( )` клиент был
# ребёнком, сигнал ему не адресовался и по группе не рассылался — bash
# умирал, приложение показывало «пакет не собрался», а осиротевший claude
# продолжал работать и мог дописать файлы в волт задним числом.
CLAUDE_PID=""
CLAUDE_OUT="$(mktemp -t syncpack)"
cleanup_claude() {
    if [ -n "$CLAUDE_PID" ] && kill -0 "$CLAUDE_PID" 2>/dev/null; then
        kill -TERM "$CLAUDE_PID" 2>/dev/null || true
    fi
    rm -f "$CLAUDE_OUT"
}
trap cleanup_claude TERM INT EXIT

"$CLAUDE_BIN" -p "$PROMPT" \
    --add-dir "$(dirname "$TRANSCRIPT")" \
    --add-dir "$VAULT" \
    --add-dir "$DESKTOP" \
    --permission-mode acceptEdits \
    --allowedTools "Read,Glob,Grep,Write,Edit" \
    "${MODEL_ARGS[@]}" \
    --output-format text > "$CLAUDE_OUT" &
CLAUDE_PID=$!

CLAUDE_STATUS=0
wait "$CLAUDE_PID" || CLAUDE_STATUS=$?
CLAUDE_PID=""
OUTPUT="$(cat "$CLAUDE_OUT")"

if [ "$CLAUDE_STATUS" -ne 0 ]; then
    echo "error: claude завершился с кодом $CLAUDE_STATUS" >&2
    echo "$OUTPUT" >&2
    exit "$CLAUDE_STATUS"
fi

# Контракт: в выводе обязаны быть строки для того, что просили собрать —
# и только для него. Требовать обе строки безусловно нельзя с тех пор, как
# части пакета выбираются тумблерами: модель, честно собравшая одну заметку,
# получала «нарушение контракта» за отсутствие HTML, которого у неё не
# просили. Грепаем по всему stdout, не доверяя модели соблюсти «только эти
# строки» буквально.
NOTE_LINE="$(echo "$OUTPUT" | grep -E '^NOTE: ' | tail -1 || true)"
HTML_LINE="$(echo "$OUTPUT" | grep -E '^HTML: ' | tail -1 || true)"

MISSING=""
case ",$SYNCPACK_ARTIFACTS," in
    *,note,*) [ -z "$NOTE_LINE" ] && MISSING="$MISSING NOTE" ;;
esac
case ",$SYNCPACK_ARTIFACTS," in
    *,html,*) [ -z "$HTML_LINE" ] && MISSING="$MISSING HTML" ;;
esac

if [ -n "$MISSING" ]; then
    echo "error: output contract violated (нет строк:$MISSING); full output follows" >&2
    echo "$OUTPUT" >&2
    exit 2
fi

NOTE_PATH="${NOTE_LINE#NOTE: }"
HTML_PATH="${HTML_LINE#HTML: }"

# Проверяем существование только того, о чём модель отчиталась. Раньше
# проверялись оба пути безусловно, и сборка одной заметки падала с «reported
# html does not exist: » — с пустым путём в сообщении, потому что HTML никто
# и не просил.
[ -z "$NOTE_LINE" ] || [ -f "$NOTE_PATH" ] || { echo "error: reported note does not exist: $NOTE_PATH" >&2; exit 3; }
[ -z "$HTML_LINE" ] || [ -f "$HTML_PATH" ] || { echo "error: reported html does not exist: $HTML_PATH" >&2; exit 3; }

echo "$NOTE_LINE"
echo "$HTML_LINE"
