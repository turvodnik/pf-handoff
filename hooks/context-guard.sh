#!/bin/bash
# Пороговые вбросы контекста — одно тело на два события: UserPromptSubmit и
# PostToolUse (какое именно сработало, берём из .hook_event_name входа).
# Контракт: НИКОГДА не падать и не блокировать сессию (see statusline.sh header).
set -u
# Контракт «никогда не мешать сессии»: без HOME не выключаемся молча, а
# уходим во временный каталог (та же страховка, что в statusline.sh).
# $HOME САМ не переопределяем (F-20) — весь внутренний state живёт под
# PF_EFFECTIVE_HOME (см. statusline.sh, тот же контракт).
PF_EFFECTIVE_HOME="${HOME:-${TMPDIR:-/tmp}}"
HOOK_DIR="$(cd "$(dirname "$0")" 2>/dev/null && pwd)"

THRESH_Z1='[Контекст: занято %s%%, свободно ~%sk токенов. §13: сделай чекпоинт HANDOFF; новые крупные куски — субагентам или в новую сессию.]'
THRESH_Z2='[Контекст: занято %s%%, свободно ~%sk токенов. §13: новых M/L-кусков не начинать; доведи текущий до проверяемой точки и обнови HANDOFF.]'
THRESH_Z3='[Контекст: занято %s%%. §13: немедленно полный pf-handoff (сверка → перезапись → журнал → статусы). Автокомпакт близок — HANDOFF должен быть свежим.]'
# Хвосты второй зоны (T-031): на пороге t2 снимок состояния пишется САМ
# (autocheckpoint.sh), и агенту сообщается ФАКТ — записан или нет. Сжатие хук
# инициировать не может ни в каком виде (у хуков нет такого поля вывода), его
# на 80% запускает сам харнесс по настройке autoCompactWindow; задача этого
# сообщения — чтобы сжатие не застало состояние несохранённым.
THRESH_Z2_OK=' Авто-снимок состояния записан сам: %s. Смысловой чекпоинт всё равно за тобой: сделай pf-handoff — снимок собран скриптом и не отличает доказанное от заявленного.'
THRESH_Z2_FAIL=' ВНИМАНИЕ: авто-снимок состояния записать НЕ УДАЛОСЬ. Сжимать контекст нельзя (/compact и /clear запрещены), пока состояние не сохранено руками через pf-handoff: сжатие с потерей состояния хуже, чем его отсутствие (I-036). PreCompact заблокирует автосжатие до починки записи.'
# Budget mode (T-111): the project sets `budget_tokens` in context-budget.json
# and the percentages are taken from that budget, not from the model window
# (on a 1M window the window-percent thresholds never fire in practice).
# Separate constants on purpose — the window-mode strings above are frozen.
THRESH_Z1_BUDGET='[Контекст: занято %s%% бюджета (%sk из %sk), свободно ~%sk токенов бюджета. §13: сделай чекпоинт HANDOFF; новые крупные куски — субагентам или в новую сессию.]'
THRESH_Z2_BUDGET='[Контекст: занято %s%% бюджета (%sk из %sk), свободно ~%sk токенов бюджета. §13: новых M/L-кусков не начинать; доведи текущий до проверяемой точки и обнови HANDOFF.]'
THRESH_Z3_BUDGET='[Контекст: занято %s%% бюджета (%sk из %sk). §13: немедленно полный pf-handoff (сверка → перезапись → журнал → статусы). Бюджет проекта исчерпан — HANDOFF должен быть свежим.]'
# Rate limits (T-111): statusline.sh stores five_pct/five_reset/seven_pct/
# seven_reset in the state file; the guard announces each step once
# (announced_limits = "five=<0|70|85>;seven=<0|85|95>"), so a wave is not cut
# off by the subscription limit without a warning.
LIMIT_5H_WARN='[Лимит 5h: %s %%, сброс через %s; §13: новую волну не начинать выше 85 %%]'
LIMIT_5H_STOP='[Лимит 5h: %s %%, порог 85 %% пройден, сброс через %s; §13: не запускай новую волну]'
LIMIT_7D_WARN='[Лимит 7d: %s %%, сброс через %s; §13: новую волну не начинать выше 95 %%]'
LIMIT_7D_STOP='[Лимит 7d: %s %%, порог 95 %% пройден, сброс через %s; §13: не запускай новую волну]'

# "4hr 56m" / "4d 12hr 6m" / "0m" from an epoch reset time; garbage -> "—"
# (same helper as in statusline.sh — each hook stays self-contained).
fmt_reset() {
  local ep="${1%%.*}" now delta d h m
  case "$ep" in ''|*[!0-9]*) printf '%s' '—'; return 0 ;; esac
  now=$(date +%s)
  delta=$(( ep - now )); [ "$delta" -lt 0 ] && delta=0
  d=$(( delta / 86400 )); h=$(( (delta % 86400) / 3600 )); m=$(( (delta % 3600) / 60 ))
  if [ "$d" -gt 0 ]; then printf '%dd %dhr %dm' "$d" "$h" "$m"
  elif [ "$h" -gt 0 ]; then printf '%dhr %dm' "$h" "$m"
  else printf '%dm' "$m"; fi
}

# int_or_null VALUE — integer part of a number ("72.5" -> 72), else "null".
int_or_null() {
  local raw="${1%%.*}"
  case "$raw" in ''|*[!0-9]*) printf 'null' ;; *) printf '%s' "$raw" ;; esac
}

# transcript_usage TRANSCRIPT HAS_JQ — prints "<top_total>\t<corrected_total>"
# from the last usage block in the transcript tail, or nothing.
# top_total       = input + cache_creation + cache_read as the API reports them
#                   (this is also what the harness shows as context usage);
# corrected_total = the same sum from the LAST `type: "message"` entry of
#                   usage.iterations when there is more than one iteration.
# Why: a turn that calls the server-side `advisor` tool is billed as several
# iterations (main model -> advisor -> main model) and the top-level usage is
# their SUM — about 2x the real context (emwoody f797418f: 515 357 -> 1 033 942
# in one turn, every advisor turn in 171/172 transcripts). The harness, the
# status line and the old guard all read the doubled value, so the guard
# jumped 51 % -> "100 %" and skipped t2. Without `iterations` (an honest
# reading) both numbers are equal and nothing changes.
transcript_usage() {
  local tp="$1" has_jq="$2" usage_line parsed
  { [ -n "$tp" ] && [ -r "$tp" ]; } || return 0
  usage_line=$(tail -c 200000 -- "$tp" 2>/dev/null | grep '"cache_read_input_tokens"' | tail -1)
  [ -z "$usage_line" ] && return 0
  parsed=$(transcript_usage_parse "$usage_line" "$has_jq")
  if [ -n "$parsed" ]; then
    printf '%s' "$parsed"
    return 0
  fi
  # The structured parse failed — typically the line was cut by `tail -c`
  # (a tool result larger than 200 KB; usage sits at the END of the JSON, so
  # the numbers survive the cut). Same three greps the pre-T-111 fallback
  # used; no iterations are visible this way, so corrected = top.
  local m in_tok cache_creation cache_read
  m=$(printf '%s' "$usage_line" | grep -oE '"input_tokens":[0-9]+' | head -1); in_tok=${m#*:}
  m=$(printf '%s' "$usage_line" | grep -oE '"cache_creation_input_tokens":[0-9]+' | head -1); cache_creation=${m#*:}
  m=$(printf '%s' "$usage_line" | grep -oE '"cache_read_input_tokens":[0-9]+' | head -1); cache_read=${m#*:}
  local top=$(( ${in_tok:-0} + ${cache_creation:-0} + ${cache_read:-0} ))
  printf '%s\t%s' "$top" "$top"
}

transcript_usage_parse() {
  local usage_line="$1" has_jq="$2"
  if [ "$has_jq" = 1 ]; then
    printf '%s' "$usage_line" | jq -r '
      def tot: ((.input_tokens // 0) + (.cache_creation_input_tokens // 0) + (.cache_read_input_tokens // 0));
      (.message.usage // {}) as $u
      | ($u | tot) as $top
      | (if ($u.iterations|type) == "array" and ($u.iterations|length) > 1
         then ([$u.iterations[] | select(.type == "message")] | if length > 0 then (last | tot) else $top end)
         else $top end) as $corr
      | "\($top)\t\($corr)"' 2>/dev/null
  else
    printf '%s' "$usage_line" | python3 -c '
import json, sys
try:
    u = (json.load(sys.stdin).get("message") or {}).get("usage") or {}
except Exception:
    sys.exit(0)
def tot(x):
    return int(x.get("input_tokens") or 0) + int(x.get("cache_creation_input_tokens") or 0) + int(x.get("cache_read_input_tokens") or 0)
top = tot(u)
corr = top
it = u.get("iterations")
if isinstance(it, list) and len(it) > 1:
    msgs = [x for x in it if isinstance(x, dict) and x.get("type") == "message"]
    if msgs:
        corr = tot(msgs[-1])
print("%d\t%d" % (top, corr))
' 2>/dev/null
  fi
}

run() {
  local input
  input=$(cat)
  [ -z "$input" ] && return 0

  local has_jq=0
  command -v jq >/dev/null 2>&1 && has_jq=1

  local row session_id event transcript_path agent_id cwd_in
  if [ "$has_jq" = 1 ]; then
    # Каталог проекта — по той же формуле, что в statusline.sh (сперва
    # workspace.current_dir, потом cwd): иначе два хука читали бы
    # .agents/context-budget.json из разных каталогов.
    # Разделитель U+001F (unit separator), НЕ таб: таб для bash-read — «IFS-пробел»,
    # последовательные табы схлопываются, и пустые поля (например, отсутствующий
    # agent_id) сдвигали бы соседние значения на их место.
    row=$(printf '%s' "$input" | jq -r '[(.session_id // ""), (.hook_event_name // ""), (.transcript_path // ""), (.agent_id // ""), (if (.workspace|type) == "object" and ((.workspace.current_dir // "") != "") then .workspace.current_dir else (.cwd // "") end)] | join("\u001f")' 2>/dev/null)
  else
    row=$(printf '%s' "$input" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    d = {}
ws = d.get("workspace")
cwd = (ws.get("current_dir") if isinstance(ws, dict) else None) or d.get("cwd") or ""
print("\x1f".join([str(d.get("session_id") or ""), str(d.get("hook_event_name") or ""), str(d.get("transcript_path") or ""), str(d.get("agent_id") or ""), str(cwd)]))
' 2>/dev/null)
  fi
  IFS=$'\x1f' read -r session_id event transcript_path agent_id cwd_in <<< "$row"
  [ -z "$session_id" ] && return 0
  [ -z "$event" ] && event="UserPromptSubmit"
  # session_id и agent_id становятся именами файлов — только безопасные символы.
  case "$session_id" in *[!A-Za-z0-9._-]*) return 0 ;; esac
  case "${agent_id:-}" in *[!A-Za-z0-9._-]*) return 0 ;; esac

  # Субагентский вызов (во входе есть agent_id): процент РОДИТЕЛЯ для субагента —
  # дезинформация (у него своё, отдельное окно), а расход родительского
  # `announced` прятал бы предупреждение от самого родителя. Поэтому: считаем
  # собственное окно субагента по его транскрипту (путь вычислим по шаблону
  # <каталог>/<session_id>/subagents/agent-<agent_id>.jsonl) и ведём отдельный
  # state-ключ agent-<id>.json. Родительское состояние не читаем и не пишем.
  # Оговорка: окно для fallback берётся по модели из settings.json — если
  # субагент на другой модели (например haiku, 200k), оценка приблизительная.
  if [ -n "$agent_id" ]; then
    local sub_tp
    sub_tp="$(dirname "$transcript_path")/$session_id/subagents/agent-$agent_id.jsonl"
    if [ ! -r "$sub_tp" ]; then
      # Страховка на случай смены структуры каталогов harness'ом: сегодня ВСЕ
      # уровни вложенности (сын, внук, …) лежат плоско в subagents/ главной
      # сессии — проверено экспериментом с внуком 2026-08-10.
      sub_tp=$(find "$(dirname "$transcript_path")/$session_id" -maxdepth 4 -name "agent-$agent_id.jsonl" 2>/dev/null | head -n 1)
    fi
    { [ -n "$sub_tp" ] && [ -r "$sub_tp" ]; } || return 0
    transcript_path="$sub_tp"
    session_id="agent-$agent_id"
  fi

  # Пороги зон: по умолчанию 60/80/90, проект может переопределить файлом
  # <cwd>/.agents/context-budget.json вида {"thresholds": [50, 70, 85]}
  # (ровно три целых 1–99 по возрастанию; число или строка из одних цифр —
  # обе стороны трактуют одинаково; иначе — молча дефолт).
  local t1=60 t2=80 t3=90
  local cfg="$cwd_in/.agents/context-budget.json"
  if [ -n "$cwd_in" ] && [ -f "$cfg" ] && [ -r "$cfg" ]; then
    local trow=""
    if [ "$has_jq" = 1 ]; then
      trow=$(jq -r 'if (.thresholds|type)=="array" and (.thresholds|length)==3 then (.thresholds|map(tostring)|join("\t")) else "" end' "$cfg" 2>/dev/null)
    else
      trow=$(python3 -c '
import json, sys
try:
    d = json.load(open(sys.argv[1], encoding="utf-8-sig"))
    t = d.get("thresholds")
    assert isinstance(t, list) and len(t) == 3
    # str(x), НЕ str(int(x)): целочисленность проверяет bash ниже — так ветка
    # без jq отвергает дробные ровно как ветка с jq (и как statusline.sh).
    print("\t".join(str(x) for x in t))
except Exception:
    print("")
' "$cfg" 2>/dev/null)
    fi
    if [ -n "$trow" ]; then
      local c1 c2 c3
      IFS=$'\t' read -r c1 c2 c3 <<< "$trow"
      # Сначала «только цифры», как в statusline.sh: `test -ge` терпит пробелы и
      # знак (" 50", "+50"), поэтому без этого фильтра guard принимал конфиги,
      # которые статус-строка отвергает, и зоны бара расходились с директивами.
      case "$c1$c2$c3" in
        *[!0-9]*|'') : ;;
        *)
          if [ "$c1" -ge 1 ] 2>/dev/null && [ "$c1" -lt "$c2" ] 2>/dev/null && [ "$c2" -lt "$c3" ] 2>/dev/null && [ "$c3" -le 99 ] 2>/dev/null; then
            t1="$c1"; t2="$c2"; t3="$c3"
          fi ;;
      esac
    fi
  fi

  # Budget (T-111): optional `budget_tokens` in the same file — a positive
  # integer (digits only; a number or a digit-string, like thresholds).
  # Anything else -> silently window mode. statusline.sh validates identically.
  local budget=""
  if [ -n "$cwd_in" ] && [ -f "$cfg" ] && [ -r "$cfg" ]; then
    local brow=""
    if [ "$has_jq" = 1 ]; then
      brow=$(jq -r 'if has("budget_tokens") and (.budget_tokens|type) != "null" then (.budget_tokens|tostring) else "" end' "$cfg" 2>/dev/null)
    else
      brow=$(python3 -c '
import json, sys
try:
    d = json.load(open(sys.argv[1], encoding="utf-8-sig"))
    b = d.get("budget_tokens")
    print("" if b is None or isinstance(b, bool) else str(b))
except Exception:
    print("")
' "$cfg" 2>/dev/null)
    fi
    case "$brow" in
      ''|*[!0-9]*) : ;;
      *) [ "$brow" -ge 1 ] 2>/dev/null && budget="$brow" ;;
    esac
  fi

  local state_dir state_file
  state_dir="$PF_EFFECTIVE_HOME/.claude/context-state"
  state_file="$state_dir/$session_id.json"

  # Значения, которые в итоге пойдут в формулу/сообщение.
  local pct="" window="" used_tokens="" announced=0
  local s_pct="null" s_window="null" s_tokens="null" s_updated="null" s_announced=0
  # Limit fields (T-111) — absent in a pre-T-111 state file: read as null, and
  # the state is rewritten with them as null (old files stay readable).
  local s_five_pct="null" s_five_reset="null" s_seven_pct="null" s_seven_reset="null" s_ann_limits=""

  if [ -f "$state_file" ]; then
    if [ "$has_jq" = 1 ]; then
      row=$(jq -r '[(.pct // "null"), (.window // "null"), (.input_tokens // "null"), (.updated // "null"), (.announced // 0), (.five_pct // "null"), (.five_reset // "null"), (.seven_pct // "null"), (.seven_reset // "null"), (.announced_limits // "")] | map(tostring) | map(gsub("[\u0000-\u001F\u007F]"; " ")) | join("\t")' "$state_file" 2>/dev/null)
    else
      row=$(python3 -c '
import json, sys, re
try:
    d = json.load(open(sys.argv[1], encoding="utf-8-sig"))
except Exception:
    d = {}
def g(v):
    return "null" if v is None else v
row = [str(g(d.get("pct"))), str(g(d.get("window"))), str(g(d.get("input_tokens"))), str(g(d.get("updated"))), str(d.get("announced") or 0),
       str(g(d.get("five_pct"))), str(g(d.get("five_reset"))), str(g(d.get("seven_pct"))), str(g(d.get("seven_reset"))), str(d.get("announced_limits") or "")]
print("\t".join(re.sub(r"[\x00-\x1f\x7f]", " ", x) for x in row))
' "$state_file" 2>/dev/null)
    fi
    IFS=$'\t' read -r s_pct s_window s_tokens s_updated s_announced s_five_pct s_five_reset s_seven_pct s_seven_reset s_ann_limits <<< "$row"
    [ -z "${s_announced:-}" ] && s_announced=0
    [ "$s_announced" = "null" ] && s_announced=0
    # Numeric hygiene for the limit fields: an integer part or null, nothing
    # else reaches bash arithmetic (a junk value must not kill the hook).
    s_five_pct=$(int_or_null "${s_five_pct:-null}")
    s_five_reset=$(int_or_null "${s_five_reset:-null}")
    s_seven_pct=$(int_or_null "${s_seven_pct:-null}")
    s_seven_reset=$(int_or_null "${s_seven_reset:-null}")
    case "${s_ann_limits:-}" in five=[0-9]*\;seven=[0-9]*) : ;; *) s_ann_limits="" ;; esac

    if [ "${s_pct:-null}" != "null" ] && [ -n "${s_pct:-}" ]; then
      local now age
      now=$(date +%s)
      age=$(( now - ${s_updated:-0} ))
      if [ "$age" -le 300 ] 2>/dev/null; then
        pct="$s_pct"; window="$s_window"; used_tokens="$s_tokens"
      fi
    fi
    announced="$s_announced"
  fi

  # Last usage block of the transcript: "<top>\t<corrected>" (see
  # transcript_usage). Read once, used by the fallback below and by the
  # advisor-spike correction of a fresh state.
  local tu_top="" tu_corr=""
  IFS=$'\t' read -r tu_top tu_corr <<< "$(transcript_usage "${transcript_path:-}" "$has_jq")"
  case "${tu_top:-}" in ''|*[!0-9]*) tu_top=""; tu_corr="" ;; esac
  case "${tu_corr:-}" in ''|*[!0-9]*) tu_top=""; tu_corr="" ;; esac

  local fallback_used=0
  if [ -z "$pct" ]; then
    # Состояние отсутствует или устарело (>300с) — резервная эвристика: оценить
    # pct по хвосту транскрипта (последние ~200 КБ, последний блок usage).
    fallback_used=1
    # The corrected total (last main-model iteration) is the real context; on
    # an honest turn it equals the top-level sum, so nothing changes there.
    local est_tokens="${tu_corr:-0}"

    # Окно: если в (пусть устаревшем) state-файле оно было — используем его;
    # иначе резервная эвристика по имени модели. UserPromptSubmit/PostToolUse не
    # получают поле model в stdin (его отдаёт только SessionStart), поэтому
    # смотрим на статически сконфигурированную модель в settings.json — это
    # приближение, а не факт текущей сессии.
    if [ "${s_window:-null}" != "null" ] && [ -n "${s_window:-}" ]; then
      window="$s_window"
    else
      window=200000
      local settings_path model_name lc_model
      settings_path="${CLAUDE_SETTINGS_PATH:-$PF_EFFECTIVE_HOME/.claude/settings.json}"
      model_name=""
      if [ -r "$settings_path" ]; then
        if [ "$has_jq" = 1 ]; then
          model_name=$(jq -r '.model // ""' "$settings_path" 2>/dev/null)
        else
          model_name=$(python3 -c '
import json, sys
try:
    d = json.load(open(sys.argv[1], encoding="utf-8-sig"))
except Exception:
    d = {}
print(d.get("model") or "")
' "$settings_path" 2>/dev/null)
        fi
      fi
      lc_model=$(printf '%s' "${model_name:-}" | tr '[:upper:]' '[:lower:]')
      case "$lc_model" in
        *'[1m]'*|*fable*|*opus-5*|*sonnet-5*) window=1000000 ;;
        *) window=200000 ;;
      esac
    fi

    used_tokens="$est_tokens"
    if [ "$window" -gt 0 ] 2>/dev/null; then
      pct=$(( used_tokens * 100 / window ))
    else
      pct=0
    fi
  elif [ -n "$tu_top" ] && [ "$tu_top" != "$tu_corr" ] && [ "${used_tokens:-x}" = "$tu_top" ]; then
    # Fresh state, but statusline.sh stored exactly the doubled top-level sum
    # of an advisor turn (the harness reports it as context usage): take the
    # real context from the last main-model iteration instead. The match is
    # exact on purpose — a state written after a later honest turn no longer
    # equals the spike and is left alone.
    used_tokens="$tu_corr"
    if [ "$window" -gt 0 ] 2>/dev/null; then
      pct=$(( used_tokens * 100 / window ))
    else
      pct=0
    fi
  fi

  [ -z "${pct:-}" ] && return 0

  # Budget mode: percent of the project budget, from the token count (the
  # state's pct is the harness's percent of the window and is not used here).
  if [ -n "$budget" ]; then
    case "${used_tokens:-}" in ''|*[!0-9]*) used_tokens=0 ;; esac
    pct=$(( used_tokens * 100 / budget ))
  fi

  local new_announced=0 zone=0
  if [ "$pct" -ge "$t3" ] 2>/dev/null; then new_announced=$t3; zone=3
  elif [ "$pct" -ge "$t2" ] 2>/dev/null; then new_announced=$t2; zone=2
  elif [ "$pct" -ge "$t1" ] 2>/dev/null; then new_announced=$t1; zone=1
  fi

  # Everything below builds up to ONE emit (context directive and/or limit
  # lines) and ONE state write, so the two announcement channels cannot
  # clobber each other's bookkeeping.
  local out_announced="${announced:-0}" need_write=0 msg="" lim_msg=""

  if [ "$new_announced" -gt 0 ] 2>/dev/null && [ "$new_announced" -gt "${announced:-0}" ] 2>/dev/null; then
    local free_tokens xk uk bk
    if [ -n "$budget" ]; then
      free_tokens=$(( budget - used_tokens ))
    else
      free_tokens=$(( window - used_tokens ))
    fi
    [ "$free_tokens" -lt 0 ] && free_tokens=0
    xk=$(( free_tokens / 1000 ))
    uk=$(( used_tokens / 1000 )); bk=$(( ${budget:-0} / 1000 ))
    case "$zone" in
      1) if [ -n "$budget" ]; then msg=$(printf "$THRESH_Z1_BUDGET" "$pct" "$uk" "$bk" "$xk")
         else msg=$(printf "$THRESH_Z1" "$pct" "$xk"); fi ;;
      2) if [ -n "$budget" ]; then msg=$(printf "$THRESH_Z2_BUDGET" "$pct" "$uk" "$bk" "$xk")
         else msg=$(printf "$THRESH_Z2" "$pct" "$xk"); fi
         # Порог t2 — единственная точка, где чекпоинт выполняется без спроса.
         # Порог берётся из .agents/context-budget.json проекта, если он там
         # переопределён, поэтому снимок следует за настройкой проекта (в
         # отличие от autoCompactWindow, который глобален и задан в токенах).
         local snap ac_rc ac
         ac="$HOOK_DIR/autocheckpoint.sh"
         snap=""; ac_rc=1
         if [ -f "$ac" ] && [ -r "$ac" ]; then
           snap=$(bash "$ac" --session "$session_id" --cwd "${cwd_in:-}" \
                    --transcript "${transcript_path:-}" \
                    --reason "порог t2 ($pct%)" 2>/dev/null)
           ac_rc=$?
         fi
         if [ "$ac_rc" -eq 0 ] && [ -n "$snap" ]; then
           msg="$msg$(printf "$THRESH_Z2_OK" "$snap")"
         elif [ "$ac_rc" -eq 0 ]; then
           : # осознанный пропуск (субагент) — молча, это не отказ
         else
           msg="$msg$THRESH_Z2_FAIL"
         fi ;;
      3) if [ -n "$budget" ]; then msg=$(printf "$THRESH_Z3_BUDGET" "$pct" "$uk" "$bk")
         else msg=$(printf "$THRESH_Z3" "$pct"); fi ;;
    esac
    out_announced="$new_announced"; need_write=1
  elif [ "$pct" -lt "$t1" ] 2>/dev/null && [ "${announced:-0}" != 0 ]; then
    out_announced=0; need_write=1
  fi

  # --- rate limits 5h/7d (T-111) -------------------------------------------
  # Steps: 5h — 70 (warn) / 85 (stop); 7d — 85 (warn) / 95 (stop). A step is
  # announced once (announced_limits); it re-arms when the limit drops below
  # it again (the window has reset). Fields absent/null (old state, no
  # rate_limits in the status-line payload) -> step 0, nothing said.
  local old_five=0 old_seven=0 new_five=0 new_seven=0
  if [ -n "$s_ann_limits" ]; then
    old_five="${s_ann_limits#five=}"; old_five="${old_five%%;*}"
    old_seven="${s_ann_limits#*seven=}"
  fi
  if [ "$s_five_pct" != "null" ]; then
    if [ "$s_five_pct" -ge 85 ] 2>/dev/null; then new_five=85
    elif [ "$s_five_pct" -ge 70 ] 2>/dev/null; then new_five=70; fi
  fi
  if [ "$s_seven_pct" != "null" ]; then
    if [ "$s_seven_pct" -ge 95 ] 2>/dev/null; then new_seven=95
    elif [ "$s_seven_pct" -ge 85 ] 2>/dev/null; then new_seven=85; fi
  fi
  if [ "$new_five" -gt "$old_five" ] 2>/dev/null; then
    if [ "$new_five" -eq 85 ]; then lim_msg=$(printf "$LIMIT_5H_STOP" "$s_five_pct" "$(fmt_reset "$s_five_reset")")
    else lim_msg=$(printf "$LIMIT_5H_WARN" "$s_five_pct" "$(fmt_reset "$s_five_reset")"); fi
  fi
  if [ "$new_seven" -gt "$old_seven" ] 2>/dev/null; then
    local m7
    if [ "$new_seven" -eq 95 ]; then m7=$(printf "$LIMIT_7D_STOP" "$s_seven_pct" "$(fmt_reset "$s_seven_reset")")
    else m7=$(printf "$LIMIT_7D_WARN" "$s_seven_pct" "$(fmt_reset "$s_seven_reset")"); fi
    if [ -n "$lim_msg" ]; then lim_msg="$lim_msg"$'\n'"$m7"; else lim_msg="$m7"; fi
  fi
  local out_limits="five=$new_five;seven=$new_seven"
  [ "$out_limits" != "${s_ann_limits:-five=0;seven=0}" ] && need_write=1

  if [ -n "$msg" ] || [ -n "$lim_msg" ]; then
    if [ -n "$msg" ] && [ -n "$lim_msg" ]; then msg="$msg"$'\n'"$lim_msg"
    elif [ -n "$lim_msg" ]; then msg="$lim_msg"; fi
    emit_json "$event" "$msg" "$has_jq"
  fi
  if [ "$need_write" = 1 ]; then
    write_state "$state_dir" "$state_file" "$has_jq" "$fallback_used" "$out_announced" "$pct" "$window" "$used_tokens" "$s_pct" "$s_window" "$s_tokens" "$s_updated" \
      "$s_five_pct" "$s_five_reset" "$s_seven_pct" "$s_seven_reset" "$out_limits"
  fi
  return 0
}

emit_json() {
  local event="$1" msg="$2" has_jq="$3"
  if [ "$has_jq" = 1 ]; then
    jq -n --arg name "$event" --arg ctx "$msg" '{hookSpecificOutput: {hookEventName: $name, additionalContext: $ctx}}'
  else
    EAC_EVENT="$event" EAC_MSG="$msg" python3 -c '
import json, os
print(json.dumps({"hookSpecificOutput": {"hookEventName": os.environ["EAC_EVENT"], "additionalContext": os.environ["EAC_MSG"]}}, ensure_ascii=False))
'
  fi
}

# write_state — точечно обновляет announced, сохраняя остальные поля состояния.
# Если использовался fallback (state не было/устарело) — пишем свежие
# pct/window/input_tokens/updated; иначе — переносим их из уже прочитанного
# state без изменений (их актуальность — забота statusline.sh).
write_state() {
  local state_dir="$1" state_file="$2" has_jq="$3" fallback_used="$4" ann="$5"
  local fresh_pct="$6" fresh_window="$7" fresh_used="$8"
  local s_pct="$9" s_window="${10}" s_tokens="${11}" s_updated="${12}"
  # T-111: limit fields are carried over as read (statusline.sh owns them);
  # announced_limits is the guard's own bookkeeping, like announced.
  local five_pct="${13:-null}" five_reset="${14:-null}" seven_pct="${15:-null}" seven_reset="${16:-null}" ann_limits="${17:-five=0;seven=0}"
  local out_pct out_window out_tokens out_updated tmp

  if [ "$fallback_used" = 1 ]; then
    out_pct="$fresh_pct"; out_window="$fresh_window"; out_tokens="$fresh_used"; out_updated=$(date +%s)
  else
    out_pct="$s_pct"; out_window="$s_window"; out_tokens="$s_tokens"; out_updated="${s_updated:-$(date +%s)}"
  fi
  [ "$out_updated" = "null" ] && out_updated=$(date +%s)

  mkdir -p "$state_dir" 2>/dev/null
  tmp="$state_dir/.tmp.$$.$RANDOM"
  if [ "$has_jq" = 1 ]; then
    jq -n --argjson pct "$out_pct" --argjson window "$out_window" --argjson input_tokens "$out_tokens" \
          --argjson updated "$out_updated" --argjson announced "$ann" \
          --argjson five_pct "$five_pct" --argjson five_reset "$five_reset" \
          --argjson seven_pct "$seven_pct" --argjson seven_reset "$seven_reset" \
          --arg announced_limits "$ann_limits" \
      '{pct: $pct, window: $window, input_tokens: $input_tokens, updated: $updated, announced: $announced, five_pct: $five_pct, five_reset: $five_reset, seven_pct: $seven_pct, seven_reset: $seven_reset, announced_limits: $announced_limits}' \
      > "$tmp" 2>/dev/null
  else
    python3 -c '
import json, sys
p, w, t, u, a, fp, fr, sp, sr, al = sys.argv[1:11]
def n(v):
    return None if v == "null" else int(v)
print(json.dumps({"pct": int(p), "window": int(w), "input_tokens": int(t), "updated": int(u), "announced": int(a),
                  "five_pct": n(fp), "five_reset": n(fr), "seven_pct": n(sp), "seven_reset": n(sr), "announced_limits": al}))
' "$out_pct" "$out_window" "$out_tokens" "$out_updated" "$ann" "$five_pct" "$five_reset" "$seven_pct" "$seven_reset" "$ann_limits" > "$tmp" 2>/dev/null
  fi
  if [ -s "$tmp" ]; then
    mv -f "$tmp" "$state_file"
  else
    rm -f "$tmp" 2>/dev/null
  fi
}

( run ) 2>/dev/null
exit 0
