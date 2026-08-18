#!/usr/bin/env python3
"""Локальная сборка пакета по транскрипту встречи — напрямую через Ollama.

Почему отдельный путь, а не тот же `claude -p` с ANTHROPIC_BASE_URL: замер
17.08 показал, что клиент Claude Code тащит в запрос свой системный промпт с
описаниями инструментов и ждёт ответ в формате Anthropic — локальная модель в
этот контракт не попадает. Прогон висел 17 минут и не создал ни одного файла.
Прямой запрос той же модели с чистым промптом дал заметку за 66 секунд.

Разделение труда здесь другое, чем в облачном пути: модель отвечает только за
содержание (JSON по схеме), а файлы — .md в волт и .html на Desktop — собирает
этот скрипт по фиксированному шаблону. Три следствия:

- модели не нужны права на запись файлов;
- HTML всегда одинаково аккуратный, а не «как модель вспомнила про sticky TOC»;
- тумблеры частей пакета становятся структурным ограничением: если ТЗ не
  просили, поля для него нет в схеме, и выдумать его физически некуда.

Контракт вывода тот же, что у syncpack.sh — последние строки stdout:
    NOTE: <абсолютный путь>
    HTML: <абсолютный путь>
"""

from __future__ import annotations

import argparse
import json
import os
import pathlib
import re
import shutil
import subprocess
import sys
import time
import urllib.error
import urllib.request

SCRIPT_DIR = pathlib.Path(__file__).resolve().parent

# Ступени контекстного окна. num_ctx определяет размер KV-кэша, то есть
# сколько памяти модель займёт и как долго будет прогреваться, — держать
# запас «на всякий случай» здесь стоит секунд и гигабайтов, поэтому окно
# берётся минимальное из подходящих под конкретный транскрипт.
CTX_STEPS = (4096, 8192, 16384, 32768, 65536, 131072)
MAX_OUTPUT_TOKENS = 6144
# Кириллица в BPE дороже латиницы; 2.5 символа на токен — консервативная
# оценка снизу, специально с запасом в сторону большего окна.
CHARS_PER_TOKEN = 2.5

REQUEST_TIMEOUT_SECONDS = 900

# Длинные встречи разбираются по частям. Один проход по сорокаминутному
# транскрипту физически влезает в окно, но модель на нём резюмирует: 18.08
# сорок три минуты дали столько же пунктов, сколько одиннадцать. На куске в
# десять-пятнадцать минут сжимать нечего, и разбор получается подробным.
# Цена — несколько запросов вместо одного, то есть примерно вдвое дольше.
LONG_TRANSCRIPT_CHARS = 4500
# ...или дольше двенадцати минут, даже если символов меньше. Порог по одному
# объёму текста промахивается: в этих записях плотность речи около сорока слов
# в минуту, и семнадцатиминутная встреча 18.08 дала 4162 символа - на 338
# меньше порога, так что разбиралась одним проходом и дала семь пунктов.
LONG_MEETING_MINUTES = 12
# Кусок примерно на десять минут разговора. Дробить мельче, чем «разговор,
# который целиком держишь в голове», смысла нет, а крупнее — модель снова
# начинает сжимать: на 4200 символах сорокаминутная встреча дала 17 пунктов,
# на 2600 — заметно больше.
CHUNK_TARGET_CHARS = 2600
# Перекрытие, чтобы договорённость, попавшая на стык, не потерялась целиком:
# в конце куска она уже прозвучала, в начале следующего — ещё звучит.
CHUNK_OVERLAP_CHARS = 500


# --------------------------------------------------------------------------
# Промпт и схема
# --------------------------------------------------------------------------

SYSTEM_PROMPT = """\
Ты разбираешь транскрипт рабочей встречи и возвращаешь СТРОГО JSON по схеме.

Правила:
1. Не выдумывай. Каждое решение, задача, участник, цифра - только из транскрипта.
   Прозвучало неуверенно или обрывочно - это открытый пункт, а не решение.
2. У каждого решения и каждой задачи есть поле evidence - ДОСЛОВНЫЙ кусок
   транскрипта (5-15 слов), на котором пункт держится. Копируй буквально,
   не пересказывай. Не можешь найти такой кусок - значит пункта не было,
   не пиши его.
3. Условия («если», «пока», «до тех пор») переноси в ту же сторону, в какую
   они сказаны. Перед тем как записать «если X, то Y», найди это место в
   транскрипте и перечитай: перепутанные ветки опаснее пропущенных.
4. Имя исполнителя ставь, только если человеку поручили вслух или он сам
   взял задачу. Упомянут в разговоре - это НЕ значит, что он исполнитель.
   Говорящий от первого лица («я сегодня сделаю») по имени обычно не назван -
   пиши «не назван» и вынеси вопрос в открытые пункты.
5. participants - только реально прозвучавшие имена. Никого не назвали -
   оставь список пустым, не пиши в него «не назван».
6. Транскрипт распознан автоматически (whisper) и содержит ошибки. Словарь
   рабочих сокращений - расшифровки НЕ придумывай, бери отсюда:
   - MCP - в транскрипте бывает «эмсипи»
   - прот, прод - продакшн-стенд
   Незнакомое сокращение оставляй как есть, в скобках расшифровку не
   выдумывай. Восстанавливай по смыслу, но не достраивай факты.
   Слово, абсурдное в рабочем контексте, - это ошибка распознавания, а не
   цитата: «расистический вход» - российский вход, «в кубани» - в кубере,
   «тетос кейсы» - тест-кейсы. Пиши осмысленный вариант, а не то, что
   услышал микрофон.
7. open_questions - то, что реально ждёт ответа и мешает двигаться:
   нерешённое, неназначенное, повисшее. Не пиши заглушки («статус не
   назван», «что-то ещё»), не тащи бытовое (свет, Wi-Fi, погода, отпуска -
   с этого начинается любой созвон, и в разбор это не переносят) и не
   превращай в вопрос то, что уже решили или что никого не блокирует.
8. Пункт, у которого есть исполнитель и действие («Петя разберёт параметр
   find»), - это задача. В решения идёт то, о чём договорились как о факте
   («минорное переносим в сентябрь»). Один и тот же пункт в обоих списках
   не дублируй.
9. Язык - русский. Технические термины и идентификаторы - как есть.
10. Пунктуация: обычный дефис « - » вместо длинного тире.
11. Без вступлений и пояснений вокруг JSON: только сам объект.
"""

USER_TEMPLATE = """\
Встреча {date}, длительность ~{duration} мин.

{volume_hint}

Разбери транскрипт и заполни JSON:

- topic: тема встречи, 2-5 слов, без даты
- participants: имена участников, прозвучавшие в разговоре
- context: 2-4 предложения о том, зачем собирались и в чём был вопрос
- decisions: то, о чём договорились. title - ключевой термин решения
  (3-6 слов), detail - суть в 1-3 предложениях, evidence - дословная цитата
- tasks: кому что делать. assignee - имя, what - формулировка задачи,
  evidence - дословная цитата, где эту задачу дали или взяли
- open_questions: нерешённое, неуверенное, повисшее{spec_hint}

=== ТРАНСКРИПТ ===

{transcript}
"""

SPEC_HINT = """
- spec_blocks: требования к фичам, если на встрече обсуждали «что сделать».
  title - название, goal - цель и бизнес-эффект без технических деталей,
  priority - P0/P1/P2 по критичности, items - меры списком.
  Встреча не про требования (статус-синк, ретро, орг-вопросы) - оставь пустым\
"""


def volume_hint(duration_minutes: str) -> str:
    """Ожидаемая полнота разбора под длительность встречи.

    Без такой планки модель выдаёт конспект одного размера что на десять
    минут, что на сорок: 18.08 сорокатрёхминутный созвон дал три решения и
    четыре задачи, при том что в транскрипте их вдвое-втрое больше. Разбор
    встречи - инвентаризация, а не пересказ, и объём надо называть.
    """
    try:
        minutes = int(duration_minutes)
    except ValueError:
        return (
            "Пройди транскрипт целиком, от первой реплики до последней, "
            "и выпиши ВСЁ, о чём договорились."
        )

    expected = max(3, round(minutes / 4))
    return (
        f"Это примерно {minutes} мин разговора - за такое время обычно набирается "
        f"порядка {expected} решений и задач суммарно. Пройди транскрипт целиком, от "
        "первой реплики до последней, и выпиши ВСЁ, о чём договорились: мелкие "
        "договорённости («это скипаем», «спросим у такого-то», «ждём тег») - такие же "
        "решения, как крупные. Насчитал заметно меньше - вернись и перечитай вторую "
        "половину, там обычно и теряется."
    )


def split_transcript(text: str) -> list[str]:
    """Режет транскрипт на куски по границам предложений, с перекрытием.

    По предложениям, а не по символам: реплика, разорванная посередине, теряет
    и смысл, и возможность процитировать её дословно.
    """
    sentences = re.split(r"(?<=[.!?…])\s+", text)
    chunks: list[str] = []
    current: list[str] = []
    current_len = 0

    for sentence in sentences:
        current.append(sentence)
        current_len += len(sentence) + 1
        if current_len >= CHUNK_TARGET_CHARS:
            chunks.append(" ".join(current))
            # Хвост предыдущего куска уходит в начало следующего.
            tail: list[str] = []
            tail_len = 0
            for previous in reversed(current):
                if tail_len >= CHUNK_OVERLAP_CHARS:
                    break
                tail.insert(0, previous)
                tail_len += len(previous) + 1
            current = tail
            current_len = tail_len

    remainder = " ".join(current).strip()
    if remainder:
        # Огрызок короче перекрытия — это и есть хвост предыдущего куска,
        # отдельным запросом он ничего нового не даст.
        if chunks and len(remainder) <= CHUNK_OVERLAP_CHARS + 50:
            chunks[-1] = chunks[-1] + " " + remainder
        else:
            chunks.append(remainder)

    return chunks or [text]


# Служебные слова, одинаковые у любой пары формулировок: оставлять их в
# сравнении значит завышать сходство всего со всем.
STOP_WORDS = {
    "и", "в", "на", "по", "для", "с", "со", "из", "к", "у", "о", "об", "от",
    "что", "как", "это", "не", "но", "а", "же", "то", "так", "уже", "ещё",
    "его", "их", "их", "все", "всё", "быть", "был", "было", "нужно", "надо",
}


def stems(text: str) -> set[str]:
    """Значимые слова, обрезанные до корня.

    Обрезка до пяти букв — грубый стемминг, но русские окончания он снимает:
    «запрос» и «запросе» становятся одним словом, а «исправить» и
    «оптимизировать» остаются разными. Без него дубль из соседних кусков —
    «разобрать и оптимизировать параметр find» против «разобрать и исправить
    параметр find в запросе» — проезжал как два пункта.
    """
    words = normalize_for_match(text).split()
    return {word[:5] for word in words if len(word) > 3 and word not in STOP_WORDS}


def similar(first: str, second: str) -> bool:
    """Похожи ли две формулировки настолько, чтобы считать их одним пунктом."""
    a = stems(first)
    b = stems(second)
    if not a or not b:
        return False
    overlap = len(a & b) / len(a | b)
    return overlap >= 0.5


def merge_parts(parts: list[dict], want_spec: bool) -> dict:
    """Склеивает разборы кусков, выбрасывая повторы со стыков."""
    merged: dict = {
        "topic": "",
        "participants": [],
        "context": "",
        "decisions": [],
        "tasks": [],
        "open_questions": [],
    }
    if want_spec:
        merged["spec_blocks"] = []

    for part in parts:
        for name in part.get("participants") or []:
            # Соседние куски дают одно имя в разных падежах («Петь» и «Петя»),
            # и точное сравнение пропускает такую пару в список как двух
            # человек. Сверяем по началу слова, оставляя вариант подлиннее.
            cleaned = name.strip()
            if not cleaned:
                continue
            existing = next(
                (
                    seen
                    for seen in merged["participants"]
                    if seen.lower().startswith(cleaned.lower())
                    or cleaned.lower().startswith(seen.lower())
                ),
                None,
            )
            if existing is None:
                merged["participants"].append(cleaned)
            elif len(cleaned) > len(existing):
                merged["participants"][merged["participants"].index(existing)] = cleaned

        for item in part.get("decisions") or []:
            if not any(similar(item["title"], seen["title"]) for seen in merged["decisions"]):
                merged["decisions"].append(item)

        for item in part.get("tasks") or []:
            if not any(similar(item["what"], seen["what"]) for seen in merged["tasks"]):
                merged["tasks"].append(item)

        for question in part.get("open_questions") or []:
            if not any(similar(question, seen) for seen in merged["open_questions"]):
                merged["open_questions"].append(question)

        if want_spec:
            for block in part.get("spec_blocks") or []:
                if not any(similar(block["title"], seen["title"]) for seen in merged["spec_blocks"]):
                    merged["spec_blocks"].append(block)

    return merged


def collect_missed(
    url: str,
    model: str,
    transcript: str,
    duration: str,
    found: dict,
    schema: dict,
) -> dict:
    """Проход по всему транскрипту в поисках того, что не попало в разбор.

    Разбор по частям видит текст кусками и теряет то, что раскрывается на
    расстоянии: договорённость, названную в начале и подтверждённую в конце.
    Здесь модель впервые видит запись целиком - и уже со списком найденного,
    так что её работа сводится к вопросу «чего тут не хватает», а это ей
    даётся заметно лучше, чем «выпиши всё» по длинному тексту.
    """
    known = [f"- {item['title']}" for item in found.get("decisions") or []]
    known += [f"- {item['what']}" for item in found.get("tasks") or []]
    if not known:
        return {}

    prompt = (
        f"Встреча ~{duration} мин. По ней уже выписаны такие решения и задачи:\n\n"
        + "\n".join(known)
        + "\n\nПрочитай транскрипт целиком и найди то, что в этот список НЕ попало: "
        "договорённости, поручения и открытые вопросы, которых выше нет. Повторять "
        "уже перечисленное не нужно - если всё существенное на месте, верни пустые "
        "списки. Правила и формат прежние, у каждого пункта - дословная цитата.\n\n"
        "=== ТРАНСКРИПТ ===\n\n" + transcript
    )
    budget = output_budget(len(transcript))
    try:
        extra, elapsed, _ = call_ollama(
            url, model, SYSTEM_PROMPT, prompt, schema,
            pick_context_window(len(SYSTEM_PROMPT) + len(prompt), budget), budget,
        )
    except SystemExit:
        # Добор - надстройка над готовым разбором: сорвался, значит просто
        # отдаём то, что собрали по частям.
        return {}

    added = len(extra.get("decisions") or []) + len(extra.get("tasks") or [])
    print(f"    добор по всей записи: {elapsed:.1f} с, нашлось ещё {added}", file=sys.stderr)
    return extra


def duration_of_chunk(total_duration: str, chunk_chars: int, total_chars: int) -> str:
    """Сколько примерно минут в куске — пропорционально его доле в тексте."""
    try:
        minutes = int(total_duration)
    except ValueError:
        return "?"
    share = chunk_chars / total_chars if total_chars else 1
    return str(max(1, round(minutes * share)))


def summarize_meeting(url: str, model: str, duration: str, data: dict) -> tuple[str, str]:
    """Тема и постановка по уже собранным пунктам.

    Отдельным запросом, потому что тему нельзя брать из первого куска: начало
    встречи — это «привет, как дела, у кого свет отключили», и заголовок вышел
    бы про Wi-Fi. На вход идут только заголовки решений и задач, так что запрос
    короткий и быстрый.
    """
    lines = [f"- {item['title']}" for item in data.get("decisions") or []]
    lines += [f"- {item['assignee']}: {item['what']}" for item in data.get("tasks") or []]
    if not lines:
        return "Встреча", ""

    schema = {
        "type": "object",
        "properties": {"topic": {"type": "string"}, "context": {"type": "string"}},
        "required": ["topic", "context"],
    }
    prompt = (
        f"Встреча длиной ~{duration} мин. Вот всё, о чём на ней договорились:\n\n"
        + "\n".join(lines)
        + "\n\nДай JSON: topic - тема встречи 2-5 слов без даты; context - 2-4 "
        "предложения о том, чему была посвящена встреча. Только по этому списку, "
        "ничего не добавляй."
    )
    try:
        result, _, _ = call_ollama(
            url, model, "Ты кратко называешь тему рабочей встречи. Отвечай СТРОГО JSON.",
            prompt, schema, pick_context_window(len(prompt) + 400, 512), 512,
        )
        return result.get("topic") or "Встреча", result.get("context") or ""
    except SystemExit:
        # Сшивка — украшение поверх готового разбора: если она не удалась,
        # терять из-за этого собранные пункты нельзя.
        return "Встреча", ""


def build_schema(artifacts: set[str]) -> dict:
    """JSON Schema под запрошенные части пакета.

    `spec_blocks` появляется в схеме, только когда ТЗ действительно просили:
    выключенный тумблер должен закрывать возможность, а не просить о ней.
    """
    string_list = {"type": "array", "items": {"type": "string"}}
    schema = {
        "type": "object",
        "properties": {
            "topic": {"type": "string"},
            "participants": string_list,
            "context": {"type": "string"},
            # evidence — дословная опора пункта в транскрипте. Нужна дважды:
            # она дисциплинирует модель на этапе ответа (нечего процитировать —
            # нечего и писать) и позволяет потом механически проверить, что
            # пункт не выдуман. В заметку не попадает, живёт только в проверке.
            "decisions": {
                "type": "array",
                "items": {
                    "type": "object",
                    "properties": {
                        "title": {"type": "string"},
                        "detail": {"type": "string"},
                        "evidence": {"type": "string"},
                    },
                    "required": ["title", "detail", "evidence"],
                },
            },
            "tasks": {
                "type": "array",
                "items": {
                    "type": "object",
                    "properties": {
                        "assignee": {"type": "string"},
                        "what": {"type": "string"},
                        "evidence": {"type": "string"},
                    },
                    "required": ["assignee", "what", "evidence"],
                },
            },
            "open_questions": string_list,
        },
        "required": ["topic", "participants", "context", "decisions", "tasks", "open_questions"],
    }

    if "spec" in artifacts:
        schema["properties"]["spec_blocks"] = {
            "type": "array",
            "items": {
                "type": "object",
                "properties": {
                    "title": {"type": "string"},
                    "goal": {"type": "string"},
                    "priority": {"type": "string", "enum": ["P0", "P1", "P2"]},
                    "items": string_list,
                },
                "required": ["title", "goal", "priority", "items"],
            },
        }

    return schema


def output_budget(transcript_chars: int) -> int:
    """Сколько токенов резервировать под ответ — всегда потолок.

    Раньше считалось пропорционально материалу, ради ступени окна пониже и
    вдвое меньшего KV-кэша. Экономия копеечная, а риск прямой: короткому
    транскрипту доставалось меньше места под ответ, чем нужно подробному
    разбору. Память на этой машине не дефицит - место под ответ дороже.
    """
    return MAX_OUTPUT_TOKENS


def pick_context_window(prompt_chars: int, output_tokens: int = MAX_OUTPUT_TOKENS) -> int:
    """Минимальная ступень окна, в которую влезает промпт плюс ответ."""
    need = int(prompt_chars / CHARS_PER_TOKEN) + output_tokens + 512
    for step in CTX_STEPS:
        if step >= need:
            return step
    return CTX_STEPS[-1]


# --------------------------------------------------------------------------
# Ollama
# --------------------------------------------------------------------------


def call_ollama(
    url: str, model: str, system: str, user: str, schema: dict, num_ctx: int,
    num_predict: int = MAX_OUTPUT_TOKENS,
) -> tuple[dict, float, float]:
    """Один запрос в /api/chat. Возвращает (данные, всего секунд, загрузка модели)."""
    payload = {
        "model": model,
        "messages": [
            {"role": "system", "content": system},
            {"role": "user", "content": user},
        ],
        # Рассуждения вслух здесь только съедают токены и время: ответ и так
        # структурный, а качество разбора от них на этой задаче не растёт.
        "think": False,
        "stream": False,
        "format": schema,
        "options": {
            "num_ctx": num_ctx,
            "num_predict": num_predict,
            # Разбор встречи — работа фактологическая: разнообразие
            # формулировок здесь ничего не стоит, а разнообразие фактов стоит
            # дорого.
            "temperature": 0.1,
        },
    }

    request = urllib.request.Request(
        f"{url.rstrip('/')}/api/chat",
        data=json.dumps(payload).encode("utf-8"),
        headers={"Content-Type": "application/json"},
    )

    started = time.monotonic()
    try:
        with urllib.request.urlopen(request, timeout=REQUEST_TIMEOUT_SECONDS) as response:
            body = json.loads(response.read().decode("utf-8"))
    except urllib.error.URLError as error:
        raise SystemExit(f"error: Ollama недоступна на {url}: {error}") from error
    elapsed = time.monotonic() - started

    load_seconds = body.get("load_duration", 0) / 1e9
    content = body.get("message", {}).get("content", "")
    if not content.strip():
        raise SystemExit("error: модель вернула пустой ответ")

    try:
        return json.loads(content), elapsed, load_seconds
    except json.JSONDecodeError as error:
        # С форматом-схемой грамматика гарантирована, поэтому единственная
        # реальная причина - обрыв по num_predict. Печатаем хвост: по нему
        # видно, оборвалось или пришёл мусор.
        raise SystemExit(
            f"error: ответ модели не разобрался как JSON ({error}); хвост: {content[-200:]}"
        ) from error


# --------------------------------------------------------------------------
# Рендер
# --------------------------------------------------------------------------

TRANSLIT = {
    "а": "a", "б": "b", "в": "v", "г": "g", "д": "d", "е": "e", "ё": "e",
    "ж": "zh", "з": "z", "и": "i", "й": "y", "к": "k", "л": "l", "м": "m",
    "н": "n", "о": "o", "п": "p", "р": "r", "с": "s", "т": "t", "у": "u",
    "ф": "f", "х": "h", "ц": "c", "ч": "ch", "ш": "sh", "щ": "sch",
    "ъ": "", "ы": "y", "ь": "", "э": "e", "ю": "yu", "я": "ya",
}


def slugify(text: str) -> str:
    """Латиница через дефис - для имени HTML-файла."""
    lowered = text.lower()
    out = "".join(TRANSLIT.get(char, char) for char in lowered)
    out = re.sub(r"[^a-z0-9]+", "-", out).strip("-")
    return out or "sync"


def safe_filename(text: str) -> str:
    """Имя .md-заметки: волт живёт в git и синкается, слэши и двоеточия здесь ни к чему."""
    cleaned = re.sub(r'[/\\:*?"<>|]', " ", text)
    return re.sub(r"\s+", " ", cleaned).strip()


def normalize_for_match(text: str) -> str:
    """Схлопывает регистр, пунктуацию и пробелы — всё, в чём цитата может
    разойтись с оригиналом безобидно."""
    lowered = text.lower().replace("ё", "е")
    return re.sub(r"[^а-яa-z0-9]+", " ", lowered).strip()


def evidence_is_grounded(evidence: str, transcript_normalized: str) -> bool:
    """Есть ли цитата в транскрипте.

    Точное вхождение — основной случай. Если не совпало, проверяем окно из
    первых пяти слов: модель часто дописывает к дословному началу свой хвост,
    и считать такой пункт выдуманным было бы неправдой. Пять слов подряд —
    уже не совпадение случайно.
    """
    normalized = normalize_for_match(evidence)
    if len(normalized) < 8:
        return False
    if normalized in transcript_normalized:
        return True
    words = normalized.split()
    if len(words) >= 5:
        return " ".join(words[:5]) in transcript_normalized
    return False


def check_evidence(data: dict, transcript: str) -> tuple[int, int, list[str]]:
    """(подтверждено, всего, список неподтверждённых) по решениям и задачам."""
    transcript_normalized = normalize_for_match(transcript)
    grounded = 0
    total = 0
    unsupported: list[str] = []

    for kind, key in (("решение", "decisions"), ("задача", "tasks")):
        for item in data.get(key) or []:
            total += 1
            evidence = item.get("evidence", "")
            if evidence_is_grounded(evidence, transcript_normalized):
                grounded += 1
            else:
                label = item.get("title") or item.get("what") or "?"
                unsupported.append(f"{kind}: {label[:60]}")

    return grounded, total, unsupported


def unique_path(path: pathlib.Path) -> pathlib.Path:
    """Свободное имя рядом с занятым: `… (2).md`, `… (3).md`.

    Заметку по той же встрече могли собрать раньше - облаком, или этой же
    моделью, и потом дописать руками. Перезаписать её значило бы стереть чужую
    работу молча, поэтому новый разбор ложится рядом, а что оставить, решает
    человек.
    """
    if not path.exists():
        return path
    for index in range(2, 100):
        candidate = path.with_name(f"{path.stem} ({index}){path.suffix}")
        if not candidate.exists():
            return candidate
    raise SystemExit(f"error: слишком много версий файла: {path}")


def find_related_notes(vault: pathlib.Path, topic: str, limit: int = 3) -> list[str]:
    """Существующие заметки решений, чьи имена пересекаются с темой.

    Локальная модель волта не видит, а придумывать ссылки нельзя - поэтому
    поиск чисто механический, по значимым словам темы в именах файлов. Ничего
    не совпало - секции просто не будет.
    """
    decisions_dir = vault / "01-work" / "decisions"
    if not decisions_dir.is_dir():
        return []

    words = {w for w in re.findall(r"[\w-]{5,}", topic.lower())}
    if not words:
        return []

    matches = []
    for path in sorted(decisions_dir.glob("*.md"), reverse=True):
        name = path.stem
        if any(word in name.lower() for word in words):
            matches.append(name)
        if len(matches) >= limit:
            break
    return matches


def render_note(data: dict, date: str, duration: str, related: list[str], want_spec: bool) -> str:
    participants = ", ".join(data.get("participants") or []) or "не названы"
    lines = [
        "---",
        "type: decision",
        "tags: [meeting]",
        "status: in-progress",
        f"date: {date}",
        f"updated: {date}",
        "source: personal",
        "---",
        "",
        f"Источник - диктофонная запись (~{duration} мин, SyncRec). Участники: {participants}.",
        "",
    ]

    if related:
        lines += [f"Продолжение серии [[{related[0]}]]", ""]

    context = (data.get("context") or "").strip()
    if context:
        lines += ["## Постановка", "", context, ""]

    decisions = data.get("decisions") or []
    if decisions:
        lines += ["## Решения", ""]
        for index, item in enumerate(decisions, 1):
            lines.append(f"{index}. **{item['title']}**: {item['detail']}")
        lines.append("")

    tasks = data.get("tasks") or []
    if tasks:
        lines += [
            "## Задачи",
            "",
            "| # | Трекер | Кому | Суть |",
            "|---|--------|------|------|",
        ]
        for index, task in enumerate(tasks, 1):
            lines.append(f"| {index} |  | {task['assignee']} | {task['what']} |")
        lines.append("")

    spec_blocks = data.get("spec_blocks") or []
    if want_spec and spec_blocks:
        lines += ["## ТЗ-блоки", ""]
        for block in spec_blocks:
            lines.append(f"### {block['title']} ({block['priority']})")
            lines += ["", block["goal"], "", "Необходимо добавить:", ""]
            for item in block.get("items") or []:
                lines.append(f"- {item}")
            lines.append("")

    open_questions = data.get("open_questions") or []
    if open_questions:
        lines += ["## Открытые пункты", ""]
        for question in open_questions:
            lines.append(f"- {question}")
        lines.append("")

    if len(related) > 1:
        lines += ["## Связанные заметки", ""]
        for name in related[1:]:
            lines.append(f"- [[{name}]]")
        lines.append("")

    return "\n".join(lines).rstrip() + "\n"


def escape(text: str) -> str:
    return (
        str(text)
        .replace("&", "&amp;")
        .replace("<", "&lt;")
        .replace(">", "&gt;")
        .replace('"', "&quot;")
    )


def render_html(data: dict, date: str, duration: str, audio_name: str, want_spec: bool) -> str:
    """Самодостаточный HTML-пакет: один style, один script, ничего внешнего."""
    css_path = SCRIPT_DIR / "syncpack-pack.css"
    css = css_path.read_text(encoding="utf-8") if css_path.exists() else ""

    topic = data.get("topic") or "Встреча"
    participants = data.get("participants") or []
    decisions = data.get("decisions") or []
    tasks = data.get("tasks") or []
    open_questions = data.get("open_questions") or []
    spec_blocks = (data.get("spec_blocks") or []) if want_spec else []

    sections = [("decisions", "Решения", len(decisions))]
    if spec_blocks:
        sections.append(("spec", "ТЗ-блоки", len(spec_blocks)))
    sections += [("tasks", "Задачи", len(tasks)), ("open", "Открытые пункты", len(open_questions))]

    toc = "\n".join(
        f'<li><a href="#{sid}">{escape(title)}<span class="cnt">{count}</span></a></li>'
        for sid, title, count in sections
    )

    meta = [
        ("Дата", date),
        ("Запись", f"{audio_name} · ~{duration} мин"),
        ("Участники", ", ".join(participants) or "не названы"),
        ("Решений / задач / вопросов", f"{len(decisions)} / {len(tasks)} / {len(open_questions)}"),
    ]
    meta_html = "\n".join(
        f'<div><div class="meta-k">{escape(key)}</div><div class="meta-v">{escape(value)}</div></div>'
        for key, value in meta
    )

    decision_cards = "\n".join(
        f'<div class="card"><h3><span class="num">{index}.</span>{escape(item["title"])}</h3>'
        f"<p>{escape(item['detail'])}</p></div>"
        for index, item in enumerate(decisions, 1)
    )

    task_rows = "\n".join(
        f'<tr><td class="num">{index}</td><td class="trk"></td>'
        f'<td class="who">{escape(task["assignee"])}</td><td>{escape(task["what"])}</td></tr>'
        for index, task in enumerate(tasks, 1)
    )

    open_items = "\n".join(f"<li>{escape(item)}</li>" for item in open_questions)

    spec_html = ""
    if spec_blocks:
        cards = []
        for index, block in enumerate(spec_blocks, 1):
            items = "\n".join(f"<li>{escape(item)}</li>" for item in block.get("items") or [])
            cards.append(
                f'<div class="card"><h3><span class="num">{index}.</span>{escape(block["title"])}'
                f' <span class="badge badge-prio">{escape(block["priority"])}</span></h3>'
                f'<p>{escape(block["goal"])}</p>'
                f'<ul class="open">{items}</ul>'
                f'<div class="bar"><button class="copy" data-md="{escape(spec_markdown(block))}">Скопировать MD</button></div>'
                "</div>"
            )
        spec_html = (
            '<section id="spec"><h2>ТЗ-блоки '
            f'<span class="badge badge-dec">{len(spec_blocks)}</span></h2>'
            + "\n".join(cards)
            + "</section>"
        )

    tasks_md = tasks_markdown(tasks)

    return f"""<!DOCTYPE html>
<html lang="ru">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>{escape(topic)} - встреча {date}</title>
<style>
{css}
  .badge-prio {{ background: var(--badge-open-bg); color: var(--badge-open-fg); }}
</style>
</head>
<body>
<div class="wrap">
<aside>
<h2>Содержание</h2>
<ol>
{toc}
</ol>
</aside>
<main>
<header class="pack">
<h1>{escape(topic)}</h1>
<p class="sub">Встреча {date} · пакет собран локально</p>
<div class="meta-grid">
{meta_html}
</div>
</header>

<section id="decisions">
<h2>Решения <span class="badge badge-dec">{len(decisions)}</span></h2>
{decision_cards}
</section>

{spec_html}

<section id="tasks">
<h2>Задачи <span class="badge badge-task">{len(tasks)}</span></h2>
<div class="bar"><button class="copy" data-md="{escape(tasks_md)}">Скопировать MD</button></div>
<table>
<thead><tr><th>#</th><th>Трекер</th><th>Кому</th><th>Суть</th></tr></thead>
<tbody>
{task_rows}
</tbody>
</table>
</section>

<section id="open">
<h2>Открытые пункты <span class="badge badge-open">{len(open_questions)}</span></h2>
<ul class="open">
{open_items}
</ul>
</section>

<footer>SyncRec · разбор локальной моделью · {date}</footer>
</main>
</div>
<script>
document.querySelectorAll('.copy').forEach(function (button) {{
  button.addEventListener('click', function () {{
    navigator.clipboard.writeText(button.dataset.md).then(function () {{
      var original = button.textContent;
      button.textContent = 'Скопировано';
      setTimeout(function () {{ button.textContent = original; }}, 1400);
    }});
  }});
}});
</script>
</body>
</html>
"""


def tasks_markdown(tasks: list[dict]) -> str:
    lines = ["| # | Трекер | Кому | Суть |", "|---|--------|------|------|"]
    for index, task in enumerate(tasks, 1):
        lines.append(f"| {index} |  | {task['assignee']} | {task['what']} |")
    return "\n".join(lines)


def spec_markdown(block: dict) -> str:
    lines = [f"## {block['title']} ({block['priority']})", "", block["goal"], "", "Необходимо добавить:", ""]
    lines += [f"- {item}" for item in block.get("items") or []]
    return "\n".join(lines)


# --------------------------------------------------------------------------


def find_ollama_binary() -> str | None:
    """Первый существующий бинарь из списка предпочтений.

    Список, а не «просто ollama» из PATH: у запущенного из бандла приложения
    PATH свой, короткий, и полагаться на него нельзя. Порядок - от самой
    вероятной установки к запасным; ~/.local/bin остался в списке на случай
    ручной сборки, хотя 18.08.2026 такая была снесена в пользу brew.
    """
    candidates = [
        "/opt/homebrew/bin/ollama",
        str(pathlib.Path.home() / ".local/bin/ollama"),
        "/usr/local/bin/ollama",
    ]
    for path in candidates:
        if os.path.exists(path):
            return path
    return shutil.which("ollama")


def ensure_ollama(url: str) -> None:
    """Поднимает `ollama serve`, если он ещё не запущен."""
    try:
        urllib.request.urlopen(f"{url.rstrip('/')}/api/version", timeout=2)
        return
    except (urllib.error.URLError, OSError):
        pass

    if "localhost" not in url and "127.0.0.1" not in url:
        raise SystemExit(f"error: Ollama недоступна на {url}")

    binary = find_ollama_binary()
    if binary is None:
        raise SystemExit("error: бинарь ollama не найден")

    print(f"==> syncpack: поднимаю {binary}", file=sys.stderr)
    subprocess.Popen(
        [binary, "serve"],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        start_new_session=True,
    )
    for _ in range(20):
        time.sleep(1)
        try:
            urllib.request.urlopen(f"{url.rstrip('/')}/api/version", timeout=2)
            return
        except (urllib.error.URLError, OSError):
            continue
    raise SystemExit("error: не удалось поднять Ollama")


def main() -> int:
    parser = argparse.ArgumentParser(description="Локальная сборка пакета по транскрипту встречи")
    parser.add_argument("transcript")
    parser.add_argument("--date", required=True)
    parser.add_argument("--duration", default="?")
    parser.add_argument("--audio-name", default="")
    parser.add_argument("--vault", required=True)
    parser.add_argument("--desktop", required=True)
    parser.add_argument("--artifacts", default="note,html")
    parser.add_argument("--model", default="qwen3.8:27b-mtp-q8_0")
    parser.add_argument("--url", default="http://localhost:11434")
    parser.add_argument("--dry-run", action="store_true", help="напечатать промпт и выйти")
    args = parser.parse_args()

    transcript_path = pathlib.Path(args.transcript)
    if not transcript_path.is_file():
        raise SystemExit(f"error: transcript not found: {transcript_path}")

    artifacts = {part.strip() for part in args.artifacts.split(",") if part.strip()}
    if not artifacts & {"note", "html"}:
        raise SystemExit("error: нечего собирать (нужен хотя бы note или html)")

    transcript = transcript_path.read_text(encoding="utf-8")
    want_spec = "spec" in artifacts

    user_prompt = USER_TEMPLATE.format(
        date=args.date,
        duration=args.duration,
        volume_hint=volume_hint(args.duration),
        spec_hint=SPEC_HINT if want_spec else "",
        transcript=transcript,
    )

    if args.dry_run:
        print(SYSTEM_PROMPT)
        print(user_prompt)
        return 0

    ensure_ollama(args.url)
    schema = build_schema(artifacts)
    started_all = time.monotonic()

    try:
        meeting_minutes = int(args.duration)
    except ValueError:
        meeting_minutes = 0

    if len(transcript) <= LONG_TRANSCRIPT_CHARS and meeting_minutes <= LONG_MEETING_MINUTES:
        budget = output_budget(len(transcript))
        num_ctx = pick_context_window(len(SYSTEM_PROMPT) + len(user_prompt), budget)
        print(
            f"==> syncpack: локально на {args.model}, окно {num_ctx} токенов "
            f"({len(transcript)} символов транскрипта)",
            file=sys.stderr,
        )
        data, elapsed, load_seconds = call_ollama(
            args.url, args.model, SYSTEM_PROMPT, user_prompt, schema, num_ctx, budget
        )
        print(
            f"==> syncpack: разбор готов за {elapsed:.1f} с (загрузка модели {load_seconds:.1f} с), "
            f"решений {len(data.get('decisions') or [])}, задач {len(data.get('tasks') or [])}",
            file=sys.stderr,
        )
    else:
        chunks = split_transcript(transcript)
        print(
            f"==> syncpack: локально на {args.model}, {len(transcript)} символов — "
            f"разбираю по частям ({len(chunks)})",
            file=sys.stderr,
        )

        parts = []
        for index, chunk in enumerate(chunks, 1):
            chunk_minutes = duration_of_chunk(args.duration, len(chunk), len(transcript))
            chunk_prompt = USER_TEMPLATE.format(
                date=args.date,
                duration=chunk_minutes,
                volume_hint=(
                    f"Это часть {index} из {len(chunks)} записи встречи, примерно "
                    f"{chunk_minutes} мин разговора. Разбирай ТОЛЬКО её, целиком и "
                    "подробно: соседние части разберут отдельно, дублировать их не "
                    "нужно, а пропущенное здесь не подберёт никто. Мелкие "
                    "договорённости («это скипаем», «спросим у такого-то», «ждём "
                    "тег») - такие же решения, как крупные."
                ),
                spec_hint=SPEC_HINT if want_spec else "",
                transcript=chunk,
            )
            budget = output_budget(len(chunk))
            num_ctx = pick_context_window(len(SYSTEM_PROMPT) + len(chunk_prompt), budget)
            part, elapsed, _ = call_ollama(
                args.url, args.model, SYSTEM_PROMPT, chunk_prompt, schema, num_ctx, budget
            )
            parts.append(part)
            print(
                f"    часть {index}/{len(chunks)}: {elapsed:.1f} с, "
                f"решений {len(part.get('decisions') or [])}, задач {len(part.get('tasks') or [])}",
                file=sys.stderr,
            )

        data = merge_parts(parts, want_spec)
        missed = collect_missed(args.url, args.model, transcript, args.duration, data, schema)
        if missed:
            data = merge_parts([data, missed], want_spec)
        data["topic"], data["context"] = summarize_meeting(
            args.url, args.model, args.duration, data
        )
        print(
            f"==> syncpack: разбор готов за {time.monotonic() - started_all:.1f} с, "
            f"решений {len(data.get('decisions') or [])}, задач {len(data.get('tasks') or [])}",
            file=sys.stderr,
        )

    # Проверка опор — диагностика, а не вето: цитата может быть верной по сути,
    # но пересказанной, и молча выбрасывать за это настоящее решение хуже, чем
    # показать цифру человеку.
    grounded, total, unsupported = check_evidence(data, transcript)
    if total:
        print(f"==> syncpack: цитатами подтверждено {grounded} из {total}", file=sys.stderr)
        for item in unsupported:
            print(f"    без опоры — {item}", file=sys.stderr)

    vault = pathlib.Path(args.vault)
    desktop = pathlib.Path(args.desktop)
    topic = (data.get("topic") or "Встреча").strip()
    audio_name = args.audio_name or transcript_path.stem

    note_path = None
    if "note" in artifacts:
        related = find_related_notes(vault, topic)
        note_dir = vault / "01-work" / "decisions"
        note_dir.mkdir(parents=True, exist_ok=True)
        note_path = unique_path(note_dir / f"{safe_filename(topic)} — встреча {args.date}.md")
        note_path.write_text(
            render_note(data, args.date, args.duration, related, want_spec), encoding="utf-8"
        )

    html_path = None
    if "html" in artifacts:
        desktop.mkdir(parents=True, exist_ok=True)
        html_path = unique_path(desktop / f"SyncPack-{slugify(topic)}-{args.date}.html")
        html_path.write_text(
            render_html(data, args.date, args.duration, audio_name, want_spec), encoding="utf-8"
        )

    if note_path:
        print(f"NOTE: {note_path}")
    if html_path:
        print(f"HTML: {html_path}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
