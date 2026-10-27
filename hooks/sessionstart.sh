#!/bin/bash
# Автоподхват HANDOFF на старте/резюме/после компакта сессии Claude Code.
# Контракт: НИКОГДА не падать и не блокировать сессию (see statusline.sh header).
set -u
# Дочерний CLI council.sh (PF_COUNCIL_RUN=1): одноразовый процесс, HANDOFF и
# реестр ему не нужны — молчим, вход сливаем, rc 0 (QA 2.0.0, тихий режим).
if [ "${PF_COUNCIL_RUN:-}" = 1 ]; then cat >/dev/null 2>&1; exit 0; fi

# Тот же контракт, что в statusline.sh/context-guard.sh/doctor.sh (F-20): под
# `set -u` голый $HOME в среде без HOME — это «unbound variable», то есть смерть
# скрипта. Наружу это выглядело как rc=0 и пустой вывод — «живых шпаргалок
# нет», хотя они есть: подхват HANDOFF молча терялся. Этот хук был последним
# без PF_EFFECTIVE_HOME.
PF_EFFECTIVE_HOME="${HOME:-${TMPDIR:-/tmp}}"
# Папка самого хука: признак мастерской для предупреждения «cwd не проект».
PF_SS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd)"

# Единственная точка вывода additionalContext (переиспользуется всеми путями
# выхода run(), включая «cwd не проект» до появления HANDOFF-контекста).
# Локальные переменные вызывающей run() (has_jq, project_dir, sid) видны здесь по
# динамической области видимости bash — emit_ctx вызывается только из run(),
# и всегда после того, как project_dir уже определён.
emit_ctx() {
  local ctx="$1" sid_line
  # Строка сессии (QA pf-workflow 2.0.0, Ж-5): агент не видит свой session_id,
  # а HANDOFF и реестр его требуют. С 2.1.1 (ревью Codex R02) — ПОЛНЫЙ id: по
  # первым 8 знакам две сессии неразличимы. Значение из входа хука идёт в
  # контекст модели, поэтому печатается только целиком безопасное (знаки
  # [A-Za-z0-9._-], не длиннее 128); урезанное или почищенное было бы чужим
  # id — такое не печатаем вовсе. Последней строкой.
  sid_line="${sid:-}"
  case "$sid_line" in *[!A-Za-z0-9._-]*) sid_line="" ;; esac
  [ "${#sid_line}" -le 128 ] || sid_line=""
  # R05: механический снимок этой сессии — указатель, только когда своего
  # HANDOFF нет (compact/resume; snap_line и own_ok — переменные run()).
  if [ -n "${snap_line:-}" ] && [ "${own_ok:-0}" != 1 ]; then
    ctx="${ctx:+$ctx
}${snap_line}"
  fi
  if [ -n "$sid_line" ]; then
    ctx="${ctx:+$ctx
}Сессия: ${sid_line} — это значение поля session_id в HANDOFF/реестре."
  fi
  # Ничего собрать не удалось (ни warn, ни HANDOFF, ни id сессии) -> молчим.
  [ -n "$ctx" ] || return 0
  # Codex (T-172, report T-169 В1): plain stdout of SessionStart becomes model
  # context there. Plain text, not Claude's hookSpecificOutput JSON: Codex
  # parses hook JSON strictly, and a field it does not expect could drop it.
  if [ "${PF_HOOK_PLATFORM:-}" = codex ]; then
    printf '%s\n' "$ctx"
    return 0
  fi
  if [ "$has_jq" = 1 ]; then
    jq -n --arg ctx "$ctx" '{hookSpecificOutput: {hookEventName: "SessionStart", additionalContext: $ctx}}'
  else
    SS_MSG="$ctx" python3 -c '
import json, os
print(json.dumps({"hookSpecificOutput": {"hookEventName": "SessionStart", "additionalContext": os.environ["SS_MSG"]}}))
'
  fi
}

# Поле из файла HANDOFF идёт в контекст модели — не целиком: не длиннее
# 120 знаков (QA 2.0.0, Y3). Режем по знакам, а не байтам (кириллица): через
# python3; без него — подстрока bash (в UTF-8-локали тоже по знакам).
clip_field() {
  if command -v python3 >/dev/null 2>&1; then
    SS_V="$1" python3 -c '
import os, sys
v = os.environ["SS_V"]
v = v if len(v) <= 120 else v[:119] + "\u2026"
sys.stdout.buffer.write(v.encode("utf-8", "surrogateescape"))
' 2>/dev/null
  else
    printf '%s' "${1:0:120}"
  fi
}

# Список ожидания (T-165): строки реестра автопилота активного HANDOFF в
# статусе «запущен». Разбор таблицы — копия логики skill-library/hooks/
# wait-guard.sh (RUNNING_WORD/NEGATED/split_row/running_rows: колонка «Статус»
# по заголовку, «НЕ запущен» не работает, `\|` внутри ячейки); дистрибутивы
# ставятся по отдельности, поэтому копия, а не вызов чужого файла. Печатает ОДНУ
# строку «<ячейки до Статуса через · > ; …» либо ничего: нет python3, нет
# таблицы, любая ошибка -> пусто (хук не мешает работе).
running_wait_list() {
  command -v python3 >/dev/null 2>&1 || return 0
  SS_HANDOFF="$1" python3 -c '
import os, re

RUNNING_WORD = re.compile(r"(?<![А-Яа-яЁё])(?:пере)?запущен[аоы]?(?![А-Яа-яЁё])", re.IGNORECASE)
NEGATED = re.compile(r"(?<![А-Яа-яЁё])не[\s*_`~]*$", re.IGNORECASE)
STATUS_HEADER = re.compile(r"^[\s*_`~]*(?:статус|status)[\s*_`~]*$", re.IGNORECASE)

def status_running(cell):
    return any(not NEGATED.search(cell[:m.start()]) for m in RUNNING_WORD.finditer(cell))

def split_row(line):
    return [c.strip() for c in re.split(r"(?<!\\)\|", line.strip().strip("|"))]

def is_separator(cells):
    return bool(cells) and bool(cells[0]) and set(cells[0]) <= set("-: ")

def items(path):
    out = []
    with open(path, encoding="utf-8", errors="replace") as fh:
        lines = [line.strip() for line in fh]
    status_idx, ncols = None, 0
    for i, s in enumerate(lines):
        if not s.startswith("|"):
            continue
        cells = split_row(s)
        if is_separator(cells):
            continue
        nxt = lines[i + 1] if i + 1 < len(lines) else ""
        if nxt.startswith("|") and is_separator(split_row(nxt)):
            hits = [k for k, c in enumerate(cells) if STATUS_HEADER.match(c)]
            status_idx, ncols = (hits[0] if hits else None), len(cells)
            continue
        if status_idx is None or status_idx == ncols - 1:
            status, head = cells[-1], cells[:-1]
        elif len(cells) == ncols:
            status, head = cells[status_idx], cells[:status_idx] + cells[status_idx + 1:]
        else:
            status, head = " | ".join(cells), [c for c in cells if not RUNNING_WORD.search(c)]
        if not status_running(status):
            continue
        label = " · ".join(c for c in head if c) or s[:60]
        out.append(label if len(label) <= 120 else label[:119] + "\u2026")   # QA 2.0.0 Y3
    return out

try:
    print("; ".join(items(os.environ["SS_HANDOFF"])))
except Exception:
    pass
' 2>/dev/null | head -n 1 | tr -d '\r'
  return 0
}

# Чей HANDOFF (T-165; договор об идентификаторе 2.1.1, ревью Codex R01/R02).
# Вход — пути активных HANDOFF по строке (stdin), аргумент — полный id сессии.
# Печатает «own|none|foreign<TAB>путь» на каждый файл.
#   own     — `session_id` во frontmatter РАВЕН полному id сессии (комментарий
#             после значения отбрасывается, как в wait-guard.sh); старое
#             значение ровно из 8 знаков (2.1.0 и раньше) — своё, только если
#             id сессии начинается с него И ни у одного другого активного
#             HANDOFF session_id не начинается с тех же 8 знаков;
#   none    — session_id не задан, пуст или «—» (шаблон без хуков): владелец
#             не доказан — это НЕ «свой» (R01);
#   unconfirmed — старое 8-знаковое значение совпало с началом id, но
#             префикс неоднозначен или платформа — Codex (N2): не «свой»;
#   foreign — всё остальное.
# Разбор — awk, сравнение — bash: владелец определяется и без python3
# (иначе без него свой HANDOFF стал бы справкой).
handoff_fid() {
  awk 'NR==1 && $0!="---"{exit} NR>1 && $0=="---"{exit}
       NR>1 && /^[[:space:]]*session_id:/ {
         sub(/^[[:space:]]*session_id:/, ""); sub(/#.*/, "");
         gsub(/^[[:space:]`"\047]+|[[:space:]`"\047]+$/, ""); print; exit }' "$1" 2>/dev/null | tr -d '\r'
}
handoff_owners() {
  local sid="${1:-}" p fid paths="" fids="" n who
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    fid=$(handoff_fid "$p")
    case "$fid" in "—"|"-"|"–") fid="" ;; esac
    paths="${paths}${p}
"
    fids="${fids}${fid}
"
  done
  while IFS= read -r p <&3 && IFS= read -r fid <&4; do
    [ -n "$p" ] || continue
    if [ -z "$fid" ]; then
      who=none
    elif [ -n "$sid" ] && [ "$fid" = "$sid" ]; then
      who=own
    elif [ -n "$sid" ] && [ "${#fid}" -eq 8 ] && [ "${sid:0:8}" = "$fid" ]; then
      # Старое 8-знаковое значение: своё, только если этот префикс у одного
      # файла и это не Codex (N2: id Codex — UUIDv7, первые 8 знаков — время
      # с шагом ~65 с, сессии одной минуты делят префикс). Иначе владелец не
      # подтверждён — справка, но не «другой сессии».
      n=$(printf '%s' "$fids" | cut -c1-8 | grep -cxF -- "$fid")
      if [ "$n" = 1 ] && [ "${PF_HOOK_PLATFORM:-}" != codex ]; then who=own; else who=unconfirmed; fi
    else
      who=foreign
    fi
    printf '%s\t%s\n' "$who" "$p"
  done 3<<< "$paths" 4<<< "$fids"
  return 0
}

# file_mtime PATH — время правки (BSD `stat -f %m`, GNU `stat -c %Y`; проверяем
# результат, не код возврата — см. цикл в run()); пусто, если не прочитать.
file_mtime() {
  local m
  m=$(stat -f %m "$1" 2>/dev/null) || m=""
  case "$m" in ''|*[!0-9]*) m=$(stat -c %Y "$1" 2>/dev/null) || m="" ;; esac
  case "$m" in ''|*[!0-9]*) m="" ;; esac
  printf '%s' "$m"
}

# own_snapshot_line PROJECT SID — R05 (ревью Codex; второе мнение 2.1.1): строка-
# указатель на самый свежий (не старше 7 суток) механический снимок ЭТОЙ
# сессии — `<дата>-auto-<sid>.md` в каталоге HANDOFF проекта или в аварийном
# ~/.claude/context-state/handoff/. Владение — точно по имени файла: тот же
# безопасный id, что печатает emit_ctx, без префиксов и без совместимости.
own_snapshot_line() {
  local proj="$1" sid="$2" f m best="" best_m=0 cutoff
  [ -n "$sid" ] || return 0
  case "$sid" in *[!A-Za-z0-9._-]*) return 0 ;; esac
  [ "${#sid}" -le 128 ] || return 0
  cutoff=$(( $(date +%s) - 7*24*3600 ))
  for f in "$proj/.agents/runtime/handoff/"[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]-auto-"$sid".md \
           "$PF_EFFECTIVE_HOME/.claude/context-state/handoff/"[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]-auto-"$sid".md; do
    [ -f "$f" ] && [ ! -L "$f" ] || continue
    m=$(file_mtime "$f"); [ -n "$m" ] || continue
    [ "$m" -ge "$cutoff" ] || continue
    if [ "$m" -gt "$best_m" ]; then best="$f"; best_m="$m"; fi
  done
  [ -n "$best" ] || return 0
  printf 'Механический снимок этой сессии перед сжатием: %s — это не HANDOFF: сверь с git и пакетами.' "$best"
}

# owner_of PATH — own|none|foreign из готового списка $owners (run() ниже).
owner_of() {
  local w
  w=$(printf '%s\n' "${owners:-}" | awk -F'\t' -v p="$1" '$2 == p {print $1; exit}')
  printf '%s' "${w:-none}"
}

run() {
  local input
  input=$(cat)
  [ -z "$input" ] && return 0

  local has_jq=0
  command -v jq >/dev/null 2>&1 && has_jq=1

  local row source cwd_in sid
  if [ "$has_jq" = 1 ]; then
    #  вместо таба: табы у bash-read схлопываются, пустые поля сдвигают соседей.
    row=$(printf '%s' "$input" | jq -r '[(.source // ""), (.cwd // ""), (.session_id // "")] | join("\u001f")' 2>/dev/null)
  else
    row=$(printf '%s' "$input" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    d = {}
print("\x1f".join([str(d.get("source") or ""), str(d.get("cwd") or ""), str(d.get("session_id") or "")]))
' 2>/dev/null)
  fi
  IFS=$'\x1f' read -r source cwd_in sid <<< "$row"

  # `fork` (Codex T-172; Claude Code `--fork-session`, N1 of the 2.1.1 second
  # opinion) starts a new branch with a NEW session_id, so no HANDOFF is "its
  # own" — treated as startup on every platform (a list to check, the human
  # decides; never «продолжи»), and the fork gets its OWN session line: else it
  # copies the parent's id from the inherited history and takes its files.
  if [ "$source" = fork ]; then source=startup; fi
  case "$source" in
    startup|resume|compact|clear) : ;;
    *) return 0 ;;
  esac

  # Лёгкая уборка раз в сессию: state-файлы старше 14 суток никому не нужны.
  find "$PF_EFFECTIVE_HOME/.claude/context-state" -name '*.json' -mtime +14 -delete 2>/dev/null

  local project_dir handoff_dir warn snap_line="" own_ok=0
  project_dir="${CLAUDE_PROJECT_DIR:-$cwd_in}"
  [ -z "$project_dir" ] && return 0
  if [ "$source" = compact ] || [ "$source" = resume ]; then
    snap_line=$(own_snapshot_line "$project_dir" "${sid:-}")
  fi

  # Р14/I-077: сессия из чужой/пустой папки работает молча — снимки и заявки
  # уходят в глобальные папки (~/.claude/context-state/handoff/), а не в
  # проект. Признак «не проект» — нет ни AGENTS.md, ни .agents/.
  # Только в мастерской (хук запущен из канона _tools: рядом skill-library/):
  # у друзей обычный репозиторий без AGENTS.md — не повод для шума (T-180, G4 🟡3).
  warn=""
  if [ -d "$PF_SS_DIR/../skill-library" ] && [ ! -f "$project_dir/AGENTS.md" ] && [ ! -d "$project_dir/.agents" ]; then
    warn="⚠ cwd не проект: ${project_dir} — снимки и заявки уйдут в глобальные папки"
  fi

  handoff_dir="$project_dir/.agents/runtime/handoff"
  if [ ! -d "$handoff_dir" ]; then
    emit_ctx "$warn"
    return 0
  fi

  local now cutoff
  now=$(date +%s)
  cutoff=$(( now - 7*24*3600 ))

  # Собрать "mtime<TAB>путь" для *.md со status: active во фронтматтере и
  # mtime не старше 7 суток.
  local listing f mtime
  listing=""
  for f in "$handoff_dir"/*.md; do
    [ -f "$f" ] || continue
    # Время правки файла: у BSD/macOS `stat -f %m`, у GNU/Linux `stat -c %Y` —
    # это РАЗНЫЕ программы с одинаковым именем. Раньше стояла только BSD-форма,
    # и на Linux каждый файл молча выпадал из списка: подхват HANDOFF там не
    # работал вообще, а выглядело это как «живых шпаргалок нет» (I-036 —
    # «не смог проверить» обязано отличаться от «проверил, чисто»).
    mtime=$(stat -f %m "$f" 2>/dev/null) || mtime=""
    # Проверяем не код возврата, а РЕЗУЛЬТАТ: GNU-шный stat при `-f` печатает
    # сведения о файловой системе, то есть «успех» с непригодным выводом.
    case "$mtime" in ''|*[!0-9]*) mtime=$(stat -c %Y "$f" 2>/dev/null) || mtime="" ;; esac
    case "$mtime" in ''|*[!0-9]*) continue ;; esac
    if [ "$mtime" -lt "$cutoff" ] 2>/dev/null; then continue; fi
    # Смотрим ТОЛЬКО frontmatter (между первой и второй «---»): строка
    # «status: active» в теле файла не должна оживлять closed-шпаргалку.
    # «active» может сопровождаться хвостом-комментарием — терпим всё после пробела.
    if awk 'NR==1 && $0!="---"{exit 1} NR>1 && $0=="---"{exit} NR>1{print}' "$f" 2>/dev/null \
       | grep -qE '^status:[[:space:]]*"?active"?([[:space:]]|$)'; then
      listing="${listing}${mtime}	${f}
"
    fi
  done
  if [ -z "$listing" ]; then
    emit_ctx "$warn"
    return 0
  fi

  local top context_lines line task_field extra hours wait_list owners
  top=$(printf '%s' "$listing" | sort -rn | head -n 3)
  # Владельцы всех активных HANDOFF разом: 8-знаковое старое значение своё,
  # только если его префикс не делит никто другой (договор 2.1.1).
  owners=$(printf '%s' "$listing" | cut -f2- | handoff_owners "${sid:-}")
  # compact/resume/clear: свой HANDOFF (точное совпадение session_id) — первым,
  # с «продолжи» и списком ожидания. Своего нет — ни один файл не «твой»: без
  # session_id (владелец не доказан) и чужие показываются только справкой, без
  # «продолжи» и без чужих заданий (ревью Codex R01). startup — как раньше.
  local pick_f="" pick_mtime="" m2 f2 own2_f=""
  if [ "$source" = "compact" ] || [ "$source" = "resume" ] || [ "$source" = "clear" ]; then
    while IFS=$'\t' read -r m2 f2; do
      [ -z "$f2" ] && continue
      if [ "$(owner_of "$f2")" = own ]; then
        if [ -z "$pick_f" ]; then pick_f="$f2"; pick_mtime="$m2"; else own2_f="$f2"; break; fi
      fi
    done <<< "$(printf '%s' "$listing" | sort -rn)"
    if [ -n "$pick_f" ]; then
      own_ok=1
      top="${pick_mtime}	${pick_f}
$(printf '%s\n' "$top" | grep -vF "	${pick_f}")"
      top=$(printf '%s' "$top" | head -n 3)
    fi
  fi
  context_lines=""
  while IFS=$'\t' read -r mtime f; do
    [ -z "$f" ] && continue
    hours=$(( (now - mtime) / 3600 ))
    task_field=$(head -n 20 "$f" 2>/dev/null | grep -E '^task:' | head -1 | sed -E 's/^task:[[:space:]]*//; s/[[:space:]]*$//; s/^"(.*)"$/\1/' | tr -d '\r')
    case "${task_field:-}" in
      ""|"—") extra="" ;;
      *) extra=", задача «$(clip_field "$task_field")»" ;;
    esac
    if [ -z "$context_lines" ]; then
      if [ "$source" = "clear" ]; then
        # T-168: после ручного /clear человек сам решает, продолжать ли, —
        # только указатель, без «продолжи» и без списка ожидания.
        line="Активный HANDOFF ${f} — /pf-resume $(basename "$f" .md) (источник: clear, обновлён ${hours} ч назад${extra})."
        context_lines="$line"
        continue
      fi
      # T-165 (SPEC v3 разд. 3): после сжатия и на резюме HANDOFF свежий (его
      # пишет агент на 75 %), поэтому первая строка — «прочитай и продолжи»;
      # ручной и автоматический compact ведут себя одинаково. На свежем старте
      # (QA 2.0.0, Y3) — только перечень, как обещает README: новый чат может
      # быть о другой задаче, а HANDOFF — чужим (параллельная сессия, файл из
      # чужого репозитория); продолжать ли — решает человек (/pf-resume).
      if [ "$source" = "startup" ]; then
        line="Активный HANDOFF ${f} — /pf-resume $(basename "$f" .md) (источник: startup, обновлён ${hours} ч назад${extra}). Продолжать ли — решает человек."
      elif [ "$own_ok" = 1 ]; then
        line="Прочитай HANDOFF ${f} и продолжи (источник: ${source}, обновлён ${hours} ч назад${extra})."
      else
        # R01: своего HANDOFF у сессии нет — только справка. Не «продолжи» и
        # не список чужих заданий: после сжатия агент не должен сменить задачу.
        # Метка — в переменную ДО строки: `case … foreign)` внутри `$( … )` в
        # двойных кавычках ломается в bash 3.2 (macOS): `)` образца закрывает
        # подстановку.
        owner_lbl='владелец не указан'
        case "$(owner_of "$f")" in
          foreign) owner_lbl='другой сессии' ;;
          unconfirmed) owner_lbl='владелец не подтверждён' ;;
        esac
        line="Своего HANDOFF у этой сессии нет (session_id не совпал ни с одним). Для справки — активный HANDOFF ${f} (источник: ${source}, обновлён ${hours} ч назад${extra}, ${owner_lbl}): не продолжай его без решения человека."
      fi
      wait_list=""
      if [ "$source" = startup ] || [ "$own_ok" = 1 ]; then wait_list=$(running_wait_list "$f"); fi
      if [ -n "$wait_list" ]; then
        # T-168 (фикс-раунд 1): на startup субагенты закрытой сессии не
        # вернутся, но детач-процессы (council.sh --async через nohup, PID)
        # могут быть живы, а реестр может принадлежать параллельной живой
        # сессии — поэтому не «ждать» и не «не ждать», а «сверить».
        if [ "$source" = "startup" ]; then
          line="${line} Запущены по реестру прошлой сессии: ${wait_list}. Субагенты закрытой сессии не вернутся — сверь статусы пакетов; маркер или PID council проверь через \`council.sh --wait\` / \`kill -0\`; чужие задания не перезапускай."
          case "$(owner_of "$f")" in
            foreign) line="${line} (HANDOFF другой сессии — она может быть жива)" ;;
            unconfirmed) line="${line} (владелец HANDOFF не подтверждён — другая сессия может быть жива)" ;;
          esac
        else
          line="${line} Ты ждёшь: ${wait_list}."
        fi
      fi
      context_lines="$line"
      # Два своих активных HANDOFF (второе мнение 2.1.1, дыра (c)): не молча —
      # «продолжи» только по свежему, второй назвать: закрыть или слить.
      if [ "$own_ok" = 1 ] && [ -n "$own2_f" ]; then
        context_lines="$context_lines
Два активных HANDOFF этой сессии: ${f} (продолжи его) и ${own2_f} — закрой или слей."
      fi
    else
      context_lines="$context_lines
Ещё активный HANDOFF: ${f} (обновлён ${hours} ч назад${extra})."
    fi
  done <<< "$top"

  if [ -z "$context_lines" ]; then
    emit_ctx "$warn"
    return 0
  fi

  # Строка «cwd не проект» — после первой строки «Прочитай HANDOFF».
  if [ -n "$warn" ]; then
    context_lines="$context_lines
$warn"
  fi

  emit_ctx "$context_lines"
  return 0
}

( run ) 2>/dev/null
exit 0
