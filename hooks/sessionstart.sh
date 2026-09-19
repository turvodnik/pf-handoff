#!/bin/bash
# Автоподхват HANDOFF на старте/резюме/после компакта сессии Claude Code.
# Контракт: НИКОГДА не падать и не блокировать сессию (see statusline.sh header).
set -u

# Тот же контракт, что в statusline.sh/context-guard.sh/doctor.sh (F-20): под
# `set -u` голый $HOME в среде без HOME — это «unbound variable», то есть смерть
# скрипта. Наружу это выглядело как rc=0 и пустой вывод — «живых шпаргалок
# нет», хотя они есть: подхват HANDOFF молча терялся. Этот хук был последним
# без PF_EFFECTIVE_HOME.
PF_EFFECTIVE_HOME="${HOME:-${TMPDIR:-/tmp}}"

# resolve_limits_script — T-136: находит limits.sh (pf-do, T-133) тем же
# резолвером, что council.sh/codex-review.sh для соседних скриптов pf-do:
# ~/.claude → ~/.codex → ~/.gemini, первый существующий путь. В дистрибутиве
# pf-handoff без pf-do резолвер не находит ничего — сегмент/строка молча
# опускаются (контракт тикета). PF_LIMITS_SCRIPT — override пути к скрипту:
# основной способ подмены в тестах, но действует и в бою (тот же уровень
# доверия к переменным окружения, что у PF_STATUSLINE_CONFIG/
# CONTEXT_HOOKS_ORCA_STATUSLINE — требует контроля над env процесса).
resolve_limits_script() {
  if [ -n "${PF_LIMITS_SCRIPT:-}" ]; then printf '%s' "$PF_LIMITS_SCRIPT"; return 0; fi
  ls "$PF_EFFECTIVE_HOME/.claude/skills/pf-do/scripts/limits.sh" \
     "$PF_EFFECTIVE_HOME/.codex/skills/pf-do/scripts/limits.sh" \
     "$PF_EFFECTIVE_HOME/.gemini/skills/pf-do/scripts/limits.sh" 2>/dev/null | head -1
}

# get_limits_line DIR — «Лимиты: …» строка (limits.sh --line, ≤120 знаков),
# с внешним watchdog 3 с (limits.sh уже даёт себе внутренние 5 с на Orca —
# снаружи нужен более короткий предел, SessionStart не должен ощутимо тормозить
# старт сессии). Нет скрипта / не исполняем / ошибка / таймаут → пустая строка,
# rc run() не меняется. DIR передаём как cwd — limits.sh ищет .agents/limits.json
# вверх от него (проектный файл переопределяет встроенный).
get_limits_line() {
  local dir="$1" script tmp pid watcher rc out
  script=$(resolve_limits_script)
  [ -n "$script" ] && [ -x "$script" ] || return 0
  tmp=$(mktemp "${TMPDIR:-/tmp}/pf-limits-line.XXXXXX" 2>/dev/null) || return 0
  # `exec` вместо простой команды в подоболочке (T-133 урок): под /bin/bash
  # 3.2 (macOS floor) подоболочка НЕ схлопывается в exec-вызов, и TERM,
  # посланный $pid, убивает саму подоболочку, а не скрипт — limits.sh
  # (и его дочерний Orca) продолжает жить до своего 5-секундного watchdog.
  # `exec` внутри подоболочки заменяет её процесс скриптом — TERM доходит.
  ( cd "$dir" 2>/dev/null || cd /; exec "$script" --line >"$tmp" 2>/dev/null ) &
  pid=$!
  # По T-133 сам limits.sh на TERM печатает «Лимиты: неизвестно» с rc 0 —
  # rc не отличит «успел ответить» от «убит по таймауту». Маркер watcher'а
  # отличает: файл создаётся, ТОЛЬКО если watchdog реально сработал.
  # Ревью 🔴1: watcher-подоболочка наследует write-end пайпа $(get_limits_line …)
  # (это функция вызывается через command substitution) — `sleep 3` без
  # собственного перенаправления держит пайп открытым все 3 с, даже когда
  # $script отвечает мгновенно (kill "$watcher" ниже убивает ТОЛЬКО саму
  # подоболочку, sleep — независимый процесс, унаследовавший тот же fd).
  # >/dev/null 2>&1 закрывает watcher'у доступ к этому пайпу — теперь
  # закрытие зависит только от завершения "$pid".
  ( sleep 3; kill -TERM "$pid" 2>/dev/null && : > "$tmp.timeout" ) >/dev/null 2>&1 &
  watcher=$!
  wait "$pid" 2>/dev/null; rc=$?
  kill "$watcher" 2>/dev/null; wait "$watcher" 2>/dev/null
  # Codex-препасс: rc игнорировался — ошибка limits.sh (упал/убит сигналом,
  # но не нашим TERM) могла напечатать частичный stdout в $tmp. Контракт
  # «ошибка → ничего не печатать» — печатаем только rc=0 без маркера таймаута.
  if [ -f "$tmp.timeout" ] || [ "$rc" -ne 0 ]; then
    out=""
  else
    out=$(cat "$tmp" 2>/dev/null)
  fi
  rm -f "$tmp" "$tmp.timeout" 2>/dev/null
  printf '%s' "$out"
}

# Единственная точка вывода additionalContext (переиспользуется всеми путями
# выхода run(), включая «cwd не проект» до появления HANDOFF-контекста).
# Локальные переменные вызывающей run() (has_jq, project_dir) видны здесь по
# динамической области видимости bash — emit_ctx вызывается только из run(),
# и всегда после того, как project_dir уже определён.
# T-136: после уже собранного контекста — одна строка limits.sh --line, если
# она есть (иначе исходный текст ctx не меняется — «после существующего
# вывода»/byte-for-byte без данных).
emit_ctx() {
  local ctx="$1" limits_line
  limits_line=$(get_limits_line "${project_dir:-.}")
  if [ -n "$limits_line" ]; then
    if [ -n "$ctx" ]; then
      ctx="$ctx
$limits_line"
    else
      ctx="$limits_line"
    fi
  fi
  # Ничего собрать не удалось (ни warn/HANDOFF, ни лимитов) -> молчим, как
  # раньше (каждый вызывающий сайт теперь безусловный — см. правки T-136 —
  # именно эта проверка сохраняет прежнее «нет output» на пустом контексте).
  [ -n "$ctx" ] || return 0
  if [ "$has_jq" = 1 ]; then
    jq -n --arg ctx "$ctx" '{hookSpecificOutput: {hookEventName: "SessionStart", additionalContext: $ctx}}'
  else
    SS_MSG="$ctx" python3 -c '
import json, os
print(json.dumps({"hookSpecificOutput": {"hookEventName": "SessionStart", "additionalContext": os.environ["SS_MSG"]}}))
'
  fi
}

run() {
  local input
  input=$(cat)
  [ -z "$input" ] && return 0

  local has_jq=0
  command -v jq >/dev/null 2>&1 && has_jq=1

  local row source cwd_in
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

  case "$source" in
    startup|resume|compact) : ;;
    *) return 0 ;;
  esac

  # Лёгкая уборка раз в сессию: state-файлы старше 14 суток никому не нужны.
  find "$PF_EFFECTIVE_HOME/.claude/context-state" -name '*.json' -mtime +14 -delete 2>/dev/null

  # Ручной /compact отличаем от автокомпакта по свежей записи precompact.sh:
  # manual — человек действовал осознанно, ему хватит подсказки без автозагрузки;
  # auto — работа шла полным ходом, состояние надо подхватить немедленно.
  local trigger=""
  if [ "$source" = "compact" ] && [ -n "${sid:-}" ] && [ -f "$PF_EFFECTIVE_HOME/.claude/context-state/compacts.log" ]; then
    trigger=$(tail -n 50 "$PF_EFFECTIVE_HOME/.claude/context-state/compacts.log" 2>/dev/null | awk -v s="$sid" '$2==s {t=$3} END {print t}')
  fi

  local project_dir handoff_dir warn
  project_dir="${CLAUDE_PROJECT_DIR:-$cwd_in}"
  [ -z "$project_dir" ] && return 0

  # Р14/I-077: сессия из чужой/пустой папки работает молча — снимки и заявки
  # уходят в глобальные папки (~/.claude/context-state/handoff/), а не в
  # проект. Признак «не проект» — нет ни AGENTS.md, ни .agents/.
  warn=""
  if [ ! -f "$project_dir/AGENTS.md" ] && [ ! -d "$project_dir/.agents" ]; then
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

  local top context_lines line task_field extra hours
  top=$(printf '%s' "$listing" | sort -rn | head -n 3)
  context_lines=""
  while IFS=$'\t' read -r mtime f; do
    [ -z "$f" ] && continue
    hours=$(( (now - mtime) / 3600 ))
    task_field=$(head -n 20 "$f" 2>/dev/null | grep -E '^task:' | head -1 | sed -E 's/^task:[[:space:]]*//; s/[[:space:]]*$//; s/^"(.*)"$/\1/')
    case "${task_field:-}" in
      ""|"—") extra="" ;;
      *) extra=", задача $task_field" ;;
    esac
    line="Продолжение сессии (источник: ${source}). Живое состояние задачи: ${f} (обновлён ${hours} ч назад${extra}). Прочитай его перед продолжением (§13)."
    if [ -z "$context_lines" ]; then
      context_lines="$line"
    else
      context_lines="$context_lines
$line"
    fi
  done <<< "$top"

  if [ -z "$context_lines" ]; then
    emit_ctx "$warn"
    return 0
  fi

  # Строка «cwd не проект» — впереди остального контекста, ДО ветки compact
  # (та ветка ниже в manual-случае заменяет context_lines целиком).
  if [ -n "$warn" ]; then
    context_lines="$warn
$context_lines"
  fi

  # После компакта поведение зависит от того, кто его сделал.
  # Автокомпакт: свежайшие изменения живут только в сводке компактора —
  # немедленно подхватить HANDOFF и перенести их туда. Ручной /compact:
  # человек действовал сам — только подсказка, ничего не грузим по умолчанию.
  if [ "$source" = "compact" ]; then
    if [ "$trigger" = "manual" ]; then
      local newest_f slug
      newest_f=$(printf '%s' "$top" | head -n 1 | cut -f2)
      slug=$(basename "$newest_f" .md)
      context_lines="Компакт выполнен вручную; прежнее состояние НЕ подгружено. Продолжить прежнюю задачу — /pf-resume ${slug} (файл: ${newest_f}). Новая задача — просто работай, старый HANDOFF не тяни."
    else
      context_lines="$context_lines
Первым делом перенеси свежие изменения из сводки компакта в HANDOFF (pf-handoff), затем продолжай работу."
    fi
  fi

  emit_ctx "$context_lines"
  return 0
}

( run ) 2>/dev/null
exit 0
