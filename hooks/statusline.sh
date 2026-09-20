#!/bin/bash
# statusLine-обёртка Claude Code.
# Контракт: НИКОГДА не падать (set -u, но без set -e; вся логика — в подоболочке,
# чтобы даже фатальная ошибка "unbound variable" не уронила финальный exit 0).
# 1) прочитать stdin один раз; 2) прогнать его через орковский statusline (для
#    его собственной телеметрии, вывод подавляем); 3) распарсить context_window
#    и напечатать свою строку; 4) атомарно сохранить состояние сессии для
#    context-guard.sh.
set -u
# Контракт «всегда exit 0»: без HOME не падаем (QA №3), числа — с точкой (не запятой).
# $HOME САМ не переопределяем (F-20): чужой код ниже по стеку (дочерние
# команды, будущие правки) не должен принять временный каталог за настоящий
# домашний. Весь внутренний state живёт под PF_EFFECTIVE_HOME — либо
# настоящий $HOME, либо, при его отсутствии, TMPDIR/tmp.
PF_EFFECTIVE_HOME="${HOME:-${TMPDIR:-/tmp}}"
export LC_ALL=C

# Путь переопределяем только для тестов (фикстура "орковский скрипт отсутствует"
# без переименования реального файла Orca — чужие файлы ~/.orca/agent-hooks/*
# не трогаем). По умолчанию — стандартный путь Orca; нет Orca — условие ниже
# просто пропустит вызов, наша часть работает без изменений.
ORCA_STATUSLINE="${CONTEXT_HOOKS_ORCA_STATUSLINE:-$PF_EFFECTIVE_HOME/.orca/agent-hooks/claude-statusline.sh}"

# "4hr 56m" / "4d 12hr 6m" / "0m" из epoch-времени сброса; мусор -> "—".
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

# sl_int_or_null VALUE — integer part of a number ("72.5" -> 72), else "null".
sl_int_or_null() {
  local raw="${1%%.*}"
  case "$raw" in ''|*[!0-9]*) printf 'null' ;; *) printf '%s' "$raw" ;; esac
}

# T-136: same resolver as sessionstart.sh (council.sh/codex-review.sh style —
# ~/.claude -> ~/.codex -> ~/.gemini, first hit). PF_LIMITS_SCRIPT overrides
# the path: the main way tests substitute a fake script, but it acts in prod
# too (same trust level as PF_STATUSLINE_CONFIG/CONTEXT_HOOKS_ORCA_STATUSLINE —
# needs control over the process env either way). No pf-do in the
# distribution -> nothing found -> segment silently stays hidden.
resolve_limits_script() {
  if [ -n "${PF_LIMITS_SCRIPT:-}" ]; then printf '%s' "$PF_LIMITS_SCRIPT"; return 0; fi
  ls "$PF_EFFECTIVE_HOME/.claude/skills/pf-do/scripts/limits.sh" \
     "$PF_EFFECTIVE_HOME/.codex/skills/pf-do/scripts/limits.sh" \
     "$PF_EFFECTIVE_HOME/.gemini/skills/pf-do/scripts/limits.sh" 2>/dev/null | head -1
}

# call_limits_json_with_watchdog SCRIPT — `"$script" --json` with an external
# 1 s watchdog (review round 1, 🟡 2): statusline runs on every turn, and
# `limits.sh` itself only bounds Orca at 5 s — a slow/broken/fake script would
# stall the whole status line for up to that long on every cache miss. Same
# pattern as sessionstart.sh's get_limits_line (exec in the subshell so a
# TERM under /bin/bash 3.2 reaches the real process, not just the wrapper;
# watcher's own stdout/stderr redirected to /dev/null — round-1 🔴 1 lesson,
# otherwise the watcher subshell would hold the command-substitution pipe
# open for the full 1 s even on a fast answer). Timeout or nonzero rc -> "".
call_limits_json_with_watchdog() {
  local script="$1" tmp pid watcher rc out
  tmp=$(mktemp "${TMPDIR:-/tmp}/pf-limits-json.XXXXXX" 2>/dev/null) || return 1
  ( exec "$script" --json >"$tmp" 2>/dev/null ) &
  pid=$!
  ( sleep 1; kill -TERM "$pid" 2>/dev/null && : > "$tmp.timeout" ) >/dev/null 2>&1 &
  watcher=$!
  wait "$pid" 2>/dev/null; rc=$?
  kill "$watcher" 2>/dev/null; wait "$watcher" 2>/dev/null
  if [ -f "$tmp.timeout" ] || [ "$rc" -ne 0 ]; then
    out=""
  else
    out=$(cat "$tmp" 2>/dev/null)
  fi
  rm -f "$tmp" "$tmp.timeout" 2>/dev/null
  [ -n "$out" ] || return 1
  printf '%s' "$out"
}

# spawn_limits_refresh SCRIPT CACHE_DIR CACHE_FILE — refresh the cache in the
# BACKGROUND (owner decision 2026-09-20, T-134 🟡(к)/T-136): on a machine
# without Orca a cold `limits.sh --json` (codex app-server poll ≈ 1.1 s) never
# fits the 1 s watchdog, so the segment could never appear; the detached call
# below runs without that watchdog and leaves the cache for the NEXT render.
# The render never waits for it. Guards: one refresh at a time (a lock
# directory — mkdir is atomic on bash 3.2, no O_EXCL needed; a lock older
# than 120 s is an orphan of a killed refresh and is reclaimed), the same
# rc/validity gate as the synchronous path (rc != 0 or non-JSON → the cache
# is left untouched), stdio closed so the statusline's own command
# substitution is never held open (round-1 🔴 1 lesson), and any failure
# here is silent: this helper can never change the hook's exit code. A
# failed refresh (rc != 0 / non-JSON) leaves a `.refresh.fail` stamp and no
# new refresh starts for 60 s (Codex P2: a permanently broken script must
# not be re-spawned on every render); a live lock is also what the cold
# path (no cache yet) checks before paying its synchronous attempt.
limits_refresh_running() {
  # limits_refresh_running CACHE_FILE — 0 when a refresh lock exists and is
  # younger than 120 s (an older one is an orphan and does not count).
  local lock="$1.refresh.lock" lmtime now
  [ -d "$lock" ] || return 1
  lmtime=$(stat -f %m "$lock" 2>/dev/null) || lmtime=""
  case "$lmtime" in ''|*[!0-9]*) lmtime=$(stat -c %Y "$lock" 2>/dev/null) || lmtime="" ;; esac
  case "$lmtime" in ''|*[!0-9]*) lmtime=0 ;; esac
  now=$(date +%s)
  [ $(( now - lmtime )) -lt 120 ]
}
spawn_limits_refresh() {
  local script="$1" cache_dir="$2" cache_file="$3" lock fail now lmtime fmtime
  lock="$cache_file.refresh.lock"
  fail="$cache_file.refresh.fail"
  mkdir -p "$cache_dir" 2>/dev/null || return 0
  if [ -f "$fail" ]; then
    fmtime=$(stat -f %m "$fail" 2>/dev/null) || fmtime=""
    case "$fmtime" in ''|*[!0-9]*) fmtime=$(stat -c %Y "$fail" 2>/dev/null) || fmtime="" ;; esac
    case "$fmtime" in ''|*[!0-9]*) fmtime=0 ;; esac
    now=$(date +%s)
    [ $(( now - fmtime )) -ge 60 ] || return 0      # back-off after a failed refresh
  fi
  if ! mkdir "$lock" 2>/dev/null; then
    lmtime=$(stat -f %m "$lock" 2>/dev/null) || lmtime=""
    case "$lmtime" in ''|*[!0-9]*) lmtime=$(stat -c %Y "$lock" 2>/dev/null) || lmtime="" ;; esac
    case "$lmtime" in ''|*[!0-9]*) lmtime=0 ;; esac
    now=$(date +%s)
    [ $(( now - lmtime )) -ge 120 ] || return 0      # a live refresh is running — never a second one
    rmdir "$lock" 2>/dev/null; mkdir "$lock" 2>/dev/null || return 0
  fi
  (
    # No EXIT trap here: under /bin/bash 3.2 a backgrounded subshell that
    # leaves through `exit` skips it (seen live 2026-09-20: the lock stayed
    # behind after a failed refresh) — the lock is released unconditionally
    # on the single path out of this block instead.
    if limits_refresh_once "$script" "$cache_file"; then rm -f "$fail" 2>/dev/null; else : > "$fail" 2>/dev/null; fi
    rmdir "$lock" 2>/dev/null
  ) >/dev/null 2>&1 </dev/null &
  return 0
}

# limits_refresh_once SCRIPT CACHE_FILE — one `--json` call, the same
# rc/validity gate as the synchronous path; 0 = the cache was rewritten.
limits_refresh_once() {
  local script="$1" cache_file="$2" bg_out bg_rc
  bg_out=$(PF_LIMITS_BG=1 "$script" --json 2>/dev/null); bg_rc=$?
  [ "$bg_rc" -eq 0 ] && [ -n "$bg_out" ] || return 1
  if [ "${has_jq:-0}" = 1 ]; then
    printf '%s' "$bg_out" | jq -e . >/dev/null 2>&1 || return 1
  else
    printf '%s' "$bg_out" | python3 -c 'import json,sys; json.load(sys.stdin)' >/dev/null 2>&1 || return 1
  fi
  printf '%s' "$bg_out" > "$cache_file.tmp.bg.$$" 2>/dev/null && mv -f "$cache_file.tmp.bg.$$" "$cache_file" 2>/dev/null
}

# get_limits_json — `limits.sh --json`, cached PF_EFFECTIVE_HOME/.claude/context-state/
# limits-line.txt for 60 s (statusline runs every turn; a live `limits.sh --json`
# call measured ~167-660 ms on this machine, above the 150 ms budget — see the
# ticket's measurement requirement). No script / empty output / not valid
# JSON (review round 1, 💭 5 — a non-JSON answer, e.g. a stray "Лимиты:
# неизвестно" line, would otherwise sit in the cache for 60 s hiding a
# segment that the very next call could have filled) -> nothing printed,
# cache left untouched. A cache older than 60 s is served AS IS and refreshed
# in the background (spawn_limits_refresh); only a missing cache pays the
# synchronous 1 s attempt, and when that attempt times out the same
# background refresh warms the cache for the next render.
get_limits_json() {
  local script cache_dir cache_file now mtime out
  script=$(resolve_limits_script)
  [ -n "$script" ] && [ -x "$script" ] || return 1
  cache_dir="$PF_EFFECTIVE_HOME/.claude/context-state"
  cache_file="$cache_dir/limits-line.txt"
  now=$(date +%s)
  if [ -f "$cache_file" ] && [ -s "$cache_file" ]; then
    mtime=$(stat -f %m "$cache_file" 2>/dev/null) || mtime=""
    case "$mtime" in ''|*[!0-9]*) mtime=$(stat -c %Y "$cache_file" 2>/dev/null) || mtime="" ;; esac
    case "$mtime" in ''|*[!0-9]*) mtime=0 ;; esac
    if [ $(( now - mtime )) -ge 60 ]; then
      spawn_limits_refresh "$script" "$cache_dir" "$cache_file"
    fi
    cat "$cache_file" 2>/dev/null
    return 0
  fi
  # Cold path (no cache yet): a refresh already running will fill the cache
  # in a moment — do not pay a second synchronous attempt on top of it
  # (Codex P2: parallel cold renders duplicated the expensive call).
  limits_refresh_running "$cache_file" && return 1
  out=$(call_limits_json_with_watchdog "$script") || { spawn_limits_refresh "$script" "$cache_dir" "$cache_file"; return 1; }
  [ -n "$out" ] || return 1
  if [ "$has_jq" = 1 ]; then
    printf '%s' "$out" | jq -e . >/dev/null 2>&1 || return 1
  else
    printf '%s' "$out" | python3 -c 'import json,sys; json.load(sys.stdin)' >/dev/null 2>&1 || return 1
  fi
  mkdir -p "$cache_dir" 2>/dev/null
  printf '%s' "$out" > "$cache_file.tmp.$$" 2>/dev/null && mv -f "$cache_file.tmp.$$" "$cache_file" 2>/dev/null
  printf '%s' "$out"
}

run() {
  local input
  input=$(cat)
  [ -z "$input" ] && return 0

  # Орковский statusline вызываем тем же защитным условием, что и в settings.json
  # (существует/читаем/исполняем — иначе пропустить). Его stdout/stderr подавляем:
  # он используется только ради побочного эффекта (телеметрия rate_limits в Orca),
  # печатать свою строку статуса — наша задача.
  if [ -f "$ORCA_STATUSLINE" ] && [ -r "$ORCA_STATUSLINE" ] && [ -x "$ORCA_STATUSLINE" ]; then
    printf '%s' "$input" | /bin/sh "$ORCA_STATUSLINE" >/dev/null 2>&1
  fi

  local has_jq=0
  command -v jq >/dev/null 2>&1 && has_jq=1

  local row session_id pct_raw window_raw tokens_raw model_name effort_lvl
  local lines_add lines_del cost_usd dur_ms five_pct five_reset seven_pct seven_reset cwd_in
  if [ "$has_jq" = 1 ]; then
    row=$(printf '%s' "$input" | jq -r '
      [
        (.session_id // ""),
        (if (.context_window|type) == "object" then (.context_window.used_percentage // "null") else "null" end),
        (if (.context_window|type) == "object" then (.context_window.context_window_size // "null") else "null" end),
        (if (.context_window|type) == "object" then (.context_window.total_input_tokens // "null") else "null" end),
        (if (.model|type) == "object" then (.model.display_name // "") else "" end),
        (if (.effort|type) == "object" then (.effort.level // "") else "" end),
        (if (.cost|type) == "object" then (.cost.total_lines_added // 0) else 0 end),
        (if (.cost|type) == "object" then (.cost.total_lines_removed // 0) else 0 end),
        (if (.cost|type) == "object" then (.cost.total_cost_usd // "null") else "null" end),
        (if (.cost|type) == "object" then (.cost.total_duration_ms // "null") else "null" end),
        (if (.rate_limits|type) == "object" and (.rate_limits.five_hour|type) == "object" then (.rate_limits.five_hour.used_percentage // "null") else "null" end),
        (if (.rate_limits|type) == "object" and (.rate_limits.five_hour|type) == "object" then (.rate_limits.five_hour.resets_at // "null") else "null" end),
        (if (.rate_limits|type) == "object" and (.rate_limits.seven_day|type) == "object" then (.rate_limits.seven_day.used_percentage // "null") else "null" end),
        (if (.rate_limits|type) == "object" and (.rate_limits.seven_day|type) == "object" then (.rate_limits.seven_day.resets_at // "null") else "null" end),
        (if (.workspace|type) == "object" and ((.workspace.current_dir // "") != "") then .workspace.current_dir else (.cwd // "") end)
      ] | map(tostring) | map(gsub("[\u0000-\u001F\u007F]"; " ")) | join("\u001f")
    ' 2>/dev/null)
  else
    row=$(printf '%s' "$input" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    d = {}
cw = d.get("context_window") if isinstance(d.get("context_window"), dict) else {}
cost = d.get("cost") if isinstance(d.get("cost"), dict) else {}
rl = d.get("rate_limits") if isinstance(d.get("rate_limits"), dict) else {}
fh = rl.get("five_hour") if isinstance(rl.get("five_hour"), dict) else {}
sd = rl.get("seven_day") if isinstance(rl.get("seven_day"), dict) else {}
ws = d.get("workspace") if isinstance(d.get("workspace"), dict) else {}
def g(src, key, default="null"):
    v = src.get(key)
    return default if v is None else v
row = [str(d.get("session_id") or ""),
       str(g(cw, "used_percentage")), str(g(cw, "context_window_size")), str(g(cw, "total_input_tokens")),
       str(d.get("model", {}).get("display_name") or "") if isinstance(d.get("model"), dict) else "",
       str(d.get("effort", {}).get("level") or "") if isinstance(d.get("effort"), dict) else "",
       str(g(cost, "total_lines_added", "0")), str(g(cost, "total_lines_removed", "0")),
       str(g(cost, "total_cost_usd")), str(g(cost, "total_duration_ms")),
       str(g(fh, "used_percentage")), str(g(fh, "resets_at")),
       str(g(sd, "used_percentage")), str(g(sd, "resets_at")),
       str(ws.get("current_dir") or d.get("cwd") or "")]
import re
row = [re.sub(r"[\x00-\x1f\x7f]", " ", x) for x in row]
print("\x1f".join(row))' 2>/dev/null)
  fi

  IFS=$'\x1f' read -r session_id pct_raw window_raw tokens_raw model_name effort_lvl lines_add lines_del cost_usd dur_ms five_pct five_reset seven_pct seven_reset cwd_in <<< "$row"
  # effort.level — только известные значения (поле опционально: старые CLI/модели без effort его не шлют).
  case "${effort_lvl:-}" in low|medium|high|xhigh|max) : ;; *) effort_lvl="" ;; esac

  # Числовая гигиена (QA №1/№4): нечисловые used_percentage/window → «нет контекста»,
  # нечисловые tokens → 0. Иначе строка вроде "true" доходит до bash-арифметики
  # и под set -u убивает подоболочку до printf (пустой вывод и потеря state).
  case "${pct_raw:-null}" in ''|*[!0-9.]*) pct_raw="null" ;; esac
  case "${window_raw:-null}" in ''|*[!0-9.]*) window_raw="null" ;; esac
  window_raw="${window_raw%%.*}"; [ -z "$window_raw" ] && window_raw="null"
  case "${tokens_raw:-0}" in ''|*[!0-9.]*) tokens_raw=0 ;; esac

  # ---------- РЕНДЕР: конфигурируемый, стиль ccstatusline;
  # сам ccstatusline не ставим — §12 supply-chain, у нас ноль зависимостей.
  # Конфиг (опционален): ~/.config/pf-handoff/statusline.json — раскладка строк,
  # бар, разделитель, цвета. Нет файла или он кривой — дефолты (вид без конфига
  # идентичен v1.5.0). Env-переопределение пути — для тестов.
  local cfg_file="${PF_STATUSLINE_CONFIG:-$PF_EFFECTIVE_HOME/.config/pf-handoff/statusline.json}"
  local cfg_l1="model,effort,context,branch" cfg_l2="session,weekly,helpers"
  local cfg_bw=20 cfg_bf="█" cfg_be="░" cfg_sep=" | " cfg_colors=1
  if [ -f "$cfg_file" ] && [ -r "$cfg_file" ]; then
    local crow=""
    if [ "$has_jq" = 1 ]; then
      crow=$(sed '1s/^\xef\xbb\xbf//' "$cfg_file" 2>/dev/null | jq -r '
        def names: if type=="array" then (map(tostring|gsub(",";" "))|join(",")) else "__absent__" end;
        [ (.line1|names), (.line2|names),
          (.bar_width // 20|tostring), (.bar_filled // "█"), (.bar_empty // "░"),
          (if has("separator") then (.separator|tostring) else "__absent__" end),
          (if .colors == false then "0" else "1" end)
        ] | map(gsub("[\u0000-\u001F\u007F]"; " ")) | join("\u001f")' 2>/dev/null)
    else
      crow=$(python3 -c '
import json, sys, re
try:
    d = json.load(open(sys.argv[1], encoding="utf-8-sig"))
except Exception:
    d = {}
def names(v):
    return ",".join(str(x).replace(",", " ") for x in v) if isinstance(v, list) else "__absent__"
row = [names(d.get("line1")), names(d.get("line2")),
       str(d.get("bar_width") or 20), str(d.get("bar_filled") or "█"), str(d.get("bar_empty") or "░"),
       (str(d.get("separator")) if "separator" in d and d.get("separator") is not None else "__absent__"),
       "0" if d.get("colors") is False else "1"]
print("\x1f".join(re.sub(r"[\x00-\x1f\x7f]", " ", x) for x in row))' "$cfg_file" 2>/dev/null)
    fi
    if [ -n "$crow" ]; then
      local c1 c2 cb cf ce cs cc
      IFS=$'\x1f' read -r c1 c2 cb cf ce cs cc <<< "$crow"
      # «__absent__» = ключа нет (оставляем дефолт); пустая строка = ключ задан
      # ПУСТЫМ списком — уважаем: строка отключена намеренно.
      [ "$c1" != "__absent__" ] && cfg_l1="$c1"
      [ "$c2" != "__absent__" ] && cfg_l2="$c2"
      case "$cb" in *[!0-9]*|''|0*) : ;; *) [ "$cb" -ge 5 ] && [ "$cb" -le 60 ] && cfg_bw="$cb" ;; esac
      [ -n "$cf" ] && cfg_bf="$cf"
      [ -n "$ce" ] && cfg_be="$ce"
      [ "$cs" != "__absent__" ] && cfg_sep="$cs"
      [ "$cc" = "0" ] && cfg_colors=0
    fi
  fi

  local C_RST=$'\033[0m' C_DIM=$'\033[2m' C_LBL=$'\033[1;36m' C_VAL=$'\033[36m'
  local C_GRN=$'\033[32m' C_YLW=$'\033[33m' C_RED=$'\033[31m' C_BLU=$'\033[1;34m'
  if [ "$cfg_colors" = 0 ]; then
    C_RST=""; C_DIM=""; C_LBL=""; C_VAL=""; C_GRN=""; C_YLW=""; C_RED=""; C_BLU=""
  fi
  local SEP="${C_DIM}${cfg_sep}${C_RST}"

  # Числа контекста (валидность pct/window уже проверена выше; null → сегмент пуст)
  local ctx_ok=1 pct_int=0 tokens_int=0 tokens_k=0 win_label="" filled=0 bar="" zone="" budget="" budget_pct=0 budget_label=""
  if [ "${pct_raw:-null}" = "null" ] || [ "${window_raw:-null}" = "null" ]; then
    ctx_ok=0
  else
    pct_int=$(printf '%s' "$pct_raw" | cut -d. -f1); [ -z "$pct_int" ] && pct_int=0
    pct_int=$(( 10#$pct_int ))
    tokens_int=$(printf '%s' "${tokens_raw:-0}" | cut -d. -f1); [ -z "$tokens_int" ] && tokens_int=0
    tokens_int=$(( 10#$tokens_int ))
    tokens_k=$(( tokens_int / 1000 ))
    case "$window_raw" in
      1000000) win_label="1.0M" ;;
      200000)  win_label="200k" ;;
      *) win_label=$(awk -v w="$window_raw" 'BEGIN{ if (w>=1000000) printf "%.1fM", w/1000000; else printf "%dk", int(w/1000) }') ;;
    esac
    # Границы цветовых зон — из порогов ПРОЕКТА (.agents/context-budget.json в cwd),
    # чтобы бар краснел там же, где guard шлёт директивы; нет конфига — 60/80.
    local z1=60 z2=80 zrow=""
    if [ -n "${cwd_in:-}" ] && [ -f "$cwd_in/.agents/context-budget.json" ] && [ -r "$cwd_in/.agents/context-budget.json" ]; then
      if [ "$has_jq" = 1 ]; then
        zrow=$(jq -r 'if (.thresholds|type)=="array" and (.thresholds|length)==3 then (.thresholds|map(tostring)|join("\t")) else "" end' "$cwd_in/.agents/context-budget.json" 2>/dev/null)
      else
        zrow=$(python3 -c '
import json, sys
try:
    tt = json.load(open(sys.argv[1], encoding="utf-8-sig")).get("thresholds")
    assert isinstance(tt, list) and len(tt) == 3
    print("\t".join(str(x) for x in tt))
except Exception:
    print("")' "$cwd_in/.agents/context-budget.json" 2>/dev/null)
      fi
      # Валидация ровно та же, что в context-guard.sh (три целых 1–99 по
      # возрастанию; дробные и любой мусор — молча дефолт). Иначе бар красился
      # бы по одним границам, а guard слал директивы по другим. Разделитель —
      # табуляция, а не пробел: значение вида "60 70" внутри JSON иначе
      # распалось бы на два поля и проехало валидацию.
      if [ -n "$zrow" ]; then
        local c1 c2 c3
        IFS=$'\t' read -r c1 c2 c3 <<< "$zrow"
        case "$c1$c2$c3" in
          *[!0-9]*|'') : ;;
          *)
            if [ "$c1" -ge 1 ] 2>/dev/null && [ "$c1" -lt "$c2" ] 2>/dev/null \
               && [ "$c2" -lt "$c3" ] 2>/dev/null && [ "$c3" -le 99 ] 2>/dev/null; then
              z1="$c1"; z2="$c2"
            fi
            ;;
        esac
      fi
    fi
    # Budget mode (T-111; owner decision 2026-09-20 00:23 replaces 19.09):
    # `budget_tokens` in the same file — a positive integer (digits only). If
    # set, the line shows two indicators: "300k/1.0M (30%) · бюджет 75%/400k".
    # The bar, its colour and the state `pct` follow the CONTEXT WINDOW (the
    # physical limit the harness reports); the budget percent is plain text
    # next to it — context-guard.sh keeps announcing its thresholds against
    # the budget (it recomputes from the token count itself), so the two
    # sides deliberately differ in a budgeted project (threshold-parity.sh
    # asserts that split). Validation is identical to context-guard.sh:
    # anything else -> silently window mode.
    budget=""
    if [ -n "${cwd_in:-}" ] && [ -f "$cwd_in/.agents/context-budget.json" ] && [ -r "$cwd_in/.agents/context-budget.json" ]; then
      local brow=""
      if [ "$has_jq" = 1 ]; then
        brow=$(jq -r 'if has("budget_tokens") and (.budget_tokens|type) != "null" then (.budget_tokens|tostring) else "" end' "$cwd_in/.agents/context-budget.json" 2>/dev/null)
      else
        brow=$(python3 -c '
import json, sys
try:
    b = json.load(open(sys.argv[1], encoding="utf-8-sig")).get("budget_tokens")
    print("" if b is None or isinstance(b, bool) else str(b))
except Exception:
    print("")' "$cwd_in/.agents/context-budget.json" 2>/dev/null)
      fi
      case "$brow" in ''|*[!0-9]*) : ;; *) [ "$brow" -ge 1 ] 2>/dev/null && budget="$brow" ;; esac
    fi
    # Two indicators: the window percent drives bar/colour/state `pct`; the
    # budget percent is text only (owner decision 2026-09-20 00:23 — the bar
    # must show the real window, the budget is a planning number).
    if [ -n "$budget" ]; then
      budget_pct=$(( tokens_int * 100 / budget ))
      budget_label=$(awk -v w="$budget" 'BEGIN{ if (w>=1000000) printf "%.1fM", w/1000000; else printf "%dk", int(w/1000) }')
    fi
    filled=$(( pct_int * cfg_bw / 100 )); [ "$filled" -gt "$cfg_bw" ] && filled="$cfg_bw"; [ "$filled" -lt 0 ] && filled=0
    bar=$(PF_BF="$cfg_bf" PF_BE="$cfg_be" awk -v f="$filled" -v w="$cfg_bw" 'BEGIN{bf=ENVIRON["PF_BF"]; be=ENVIRON["PF_BE"]; for(i=1;i<=w;i++) printf "%s", (i<=f ? bf : be)}')
    if [ "$pct_int" -ge "$z2" ]; then zone="$C_RED"
    elif [ "$pct_int" -ge "$z1" ]; then zone="$C_YLW"
    else zone="$C_GRN"; fi
  fi

  # Ветка git и счётчик строк сессии
  local branch=""
  if [ -n "${cwd_in:-}" ] && [ -d "${cwd_in:-/nonexistent}" ]; then
    branch=$(git -C "$cwd_in" symbolic-ref --short HEAD 2>/dev/null | tr -d '\000-\037\177')
  fi
  case "${lines_add:-}" in ''|null|*[!0-9]*) lines_add=0 ;; esac
  case "${lines_del:-}" in ''|null|*[!0-9]*) lines_del=0 ;; esac

  # Виджеты. Каждый печатает свой текст или ничего (данных нет — сегмент исчезает).
  seg_model()   { [ -n "${model_name:-}" ] && printf '%s' "${C_LBL}Model:${C_RST} ${C_VAL}${model_name}${C_RST}"; }
  seg_effort()  { [ -n "${effort_lvl:-}" ] && printf '%s' "${C_LBL}Effort:${C_RST} ${C_VAL}${effort_lvl}${C_RST}"; }
  seg_context() {
    [ "$ctx_ok" = 1 ] || return 0
    if [ -n "$budget" ]; then
      printf '%s' "${C_LBL}Context:${C_RST} ${zone}[${bar}]${C_RST} ${tokens_k}k/${win_label} (${zone}${pct_int}%${C_RST}) ${C_DIM}· бюджет ${budget_pct}%/${budget_label}${C_RST}"
    else
      printf '%s' "${C_LBL}Context:${C_RST} ${zone}[${bar}]${C_RST} ${tokens_k}k/${win_label} (${zone}${pct_int}%${C_RST})"
    fi
  }
  seg_branch()  { [ -n "$branch" ] && printf '%s' "${C_YLW}⎇ ${branch}${C_RST}(${C_GRN}+${lines_add}${C_RST},${C_RED}-${lines_del}${C_RST})"; }
  seg_session() {
    [ "${five_pct:-null}" = "null" ] && return 0
    local s; s=$(awk -v v="$five_pct" 'BEGIN{printf "%.1f", v+0}')
    printf '%s' "${C_BLU}Session:${C_RST} ${s}%"
    [ "${five_reset:-null}" != "null" ] && printf '%s' "${SEP}${C_BLU}Reset:${C_RST} $(fmt_reset "$five_reset")"
  }
  seg_weekly() {
    [ "${seven_pct:-null}" = "null" ] && return 0
    local s; s=$(awk -v v="$seven_pct" 'BEGIN{printf "%.1f", v+0}')
    printf '%s' "${C_BLU}Weekly:${C_RST} ${s}%"
    [ "${seven_reset:-null}" != "null" ] && printf '%s' "${SEP}${C_BLU}Weekly Reset:${C_RST} $(fmt_reset "$seven_reset")"
  }
  seg_cost() {
    case "${cost_usd:-null}" in null|''|*[!0-9.]*) return 0 ;; esac
    printf '%s' "${C_BLU}Cost:${C_RST} \$$(awk -v v="$cost_usd" 'BEGIN{printf "%.2f", v+0}')"
  }
  # seg_helpers (T-136): `L: Cx 0 % · G 38 % · Gg 0 %` — Codex/Grok/Google
  # weekly(hour) usage from limits.sh --json. Claude 5h/7d is seg_session/
  # seg_weekly already — not duplicated here. Missing provider -> that one
  # part is dropped (limits.sh --line convention); no data at all -> segment
  # is empty (nothing to print, build_line drops it like every other seg_*).
  seg_helpers() {
    local json cx g gg parts=""
    json=$(get_limits_json) || return 0
    [ -n "${json:-}" ] || return 0
    if [ "$has_jq" = 1 ]; then
      cx=$(printf '%s' "$json" | jq -r 'if (.providers.codex.weekly.used|type)=="number" then (.providers.codex.weekly.used|floor|tostring) else "" end' 2>/dev/null)
      g=$(printf '%s' "$json" | jq -r 'if (.providers.grok.weekly.used|type)=="number" then (.providers.grok.weekly.used|floor|tostring) else "" end' 2>/dev/null)
      gg=$(printf '%s' "$json" | jq -r 'if (.providers.google.hour.used|type)=="number" then (.providers.google.hour.used|floor|tostring) else "" end' 2>/dev/null)
    else
      local row
      row=$(printf '%s' "$json" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    d = {}
prov = d.get("providers") if isinstance(d.get("providers"), dict) else {}
def used(name, key):
    p = prov.get(name) if isinstance(prov.get(name), dict) else {}
    w = p.get(key) if isinstance(p.get(key), dict) else {}
    u = w.get("used")
    return str(int(u)) if isinstance(u, (int, float)) and not isinstance(u, bool) else ""
print("\x1f".join([used("codex", "weekly"), used("grok", "weekly"), used("google", "hour")]))
' 2>/dev/null)
      IFS=$'\x1f' read -r cx g gg <<< "$row"
    fi
    [ -n "${cx:-}" ] && parts="Cx ${cx} %"
    if [ -n "${g:-}" ]; then [ -n "$parts" ] && parts="${parts} · G ${g} %" || parts="G ${g} %"; fi
    if [ -n "${gg:-}" ]; then [ -n "$parts" ] && parts="${parts} · Gg ${gg} %" || parts="Gg ${gg} %"; fi
    [ -n "$parts" ] || return 0
    printf '%s' "${C_LBL}L:${C_RST} ${C_VAL}${parts}${C_RST}"
  }
  seg_duration() {
    case "${dur_ms:-null}" in null|''|*[!0-9.]*) return 0 ;; esac
    local d_int="${dur_ms%%.*}"; [ -z "$d_int" ] && return 0
    [ "${#d_int}" -gt 12 ] && return 0
    local secs; secs=$(( 10#$d_int / 1000 ))
    local h=$(( secs / 3600 )) m=$(( (secs % 3600) / 60 ))
    if [ "$h" -gt 0 ]; then printf '%s' "${C_BLU}Time:${C_RST} ${h}hr ${m}m"; else printf '%s' "${C_BLU}Time:${C_RST} ${m}m"; fi
  }

  # Сборка строки из списка имён виджетов (белый список; неизвестные — молча мимо).
  build_line() {
    local names="$1" out="" seg="" n
    local IFS=','
    set -f
    for n in $names; do
      case "$n" in
        model) seg=$(seg_model) ;;
        effort) seg=$(seg_effort) ;;
        context) seg=$(seg_context) ;;
        branch) seg=$(seg_branch) ;;
        session) seg=$(seg_session) ;;
        weekly) seg=$(seg_weekly) ;;
        cost) seg=$(seg_cost) ;;
        duration) seg=$(seg_duration) ;;
        helpers) seg=$(seg_helpers) ;;
        *) seg="" ;;
      esac
      if [ -n "$seg" ]; then
        if [ -n "$out" ]; then out="${out}${SEP}${seg}"; else out="$seg"; fi
      fi
    done
    set +f
    printf '%s' "$out"
  }

  # T-136: seg_helpers is the first to go if a line is too wide (COLUMNS when
  # known, else 160 chars — ticket rule; review round 1, 💭 7: Claude Code does
  # not appear to export COLUMNS into the statusline process on this machine,
  # so the 160-char fallback is the one that actually applies in practice —
  # each line is still measured on its own, so a wide line1 never drops
  # "helpers" out of line2 or vice versa). ANSI colour codes don't count
  # toward width. Only the line that actually lists "helpers" is
  # re-measured/rebuilt.
  local sl_width_limit
  case "${COLUMNS:-}" in ''|*[!0-9]*) sl_width_limit=160 ;; *) sl_width_limit="$COLUMNS" ;; esac
  drop_helpers_if_wide() {
    local names="$1" rendered="$2" stripped width
    case "$names" in *helpers*) : ;; *) printf '%s' "$rendered"; return 0 ;; esac
    stripped=$(printf '%s' "$rendered" | sed 's/\x1b\[[0-9;]*m//g')
    # `export LC_ALL=C` (в шапке файла) делает bash-`${#stripped}` счётом
    # БАЙТ, а не кодовых точек — бар/·/⎇ многобайтные, счёт байт занизил бы
    # порог отсечения. UTF-8 continuation-байты (10xxxxxx, 0x80-0xBF) не
    # считаем — так `wc -c` даёт число кодовых точек без завязки на locale.
    width=$(printf '%s' "$stripped" | tr -d '\200-\277' | wc -c | tr -d '[:space:]')
    case "$width" in ''|*[!0-9]*) width=${#stripped} ;; esac
    if [ "$width" -gt "$sl_width_limit" ]; then
      # Codex-препасс P3: прежний sed без /g снял бы только ПЕРВОЕ
      # вхождение "helpers" — при пользовательском конфиге с повтором имени
      # (или именем, где "helpers" — подстрока другого сегмента) второе
      # осталось бы. awk по запятой-разделителю фильтрует ВСЕ вхождения и
      # не зависит от позиции (начало/середина/конец списка).
      local trimmed
      trimmed=$(printf '%s' "$names" | awk -v RS=',' '$0!="helpers"{a[n++]=$0} END{for(i=0;i<n;i++){printf "%s%s", (i>0?",":""), a[i]}}')
      build_line "$trimmed"
    else
      printf '%s' "$rendered"
    fi
  }

  local line1 line2
  line1=$(build_line "$cfg_l1")
  line2=$(build_line "$cfg_l2")
  line1=$(drop_helpers_if_wide "$cfg_l1" "$line1")
  line2=$(drop_helpers_if_wide "$cfg_l2" "$line2")
  [ -n "$line1" ] && printf '%s\n' "$line1"
  [ -n "$line2" ] && printf '%s\n' "$line2"
  [ "$ctx_ok" = 0 ] && return 0

  [ -z "$session_id" ] && return 0
  # session_id — только безопасные символы: он становится именем файла.
  case "$session_id" in
    *[!A-Za-z0-9._-]*) return 0 ;;
  esac
  [ "${#session_id}" -gt 200 ] && return 0

  local state_dir tmp now
  state_dir="$PF_EFFECTIVE_HOME/.claude/context-state"
  mkdir -p "$state_dir" 2>/dev/null
  now=$(date +%s)
  tmp="$state_dir/.tmp.$$.$RANDOM"

  # Поле announced (последний объявленный порог) принадлежит context-guard.sh —
  # при перезаписи state его обязательно ПЕРЕНОСИМ, иначе каждое обновление
  # статус-строки сбрасывало бы «уже объявлено» и guard спамил бы директивы.
  # Файл есть, но нечитаем (права/гонка) — не перезаписываем: потеряли бы announced,
  # и guard объявил бы порог повторно (QA №7).
  if [ -f "$state_dir/$session_id.json" ] && [ ! -r "$state_dir/$session_id.json" ]; then
    return 0
  fi
  local prev_announced prev_limits
  prev_announced=$(grep -oE '"announced":[[:space:]]*[0-9]+' "$state_dir/$session_id.json" 2>/dev/null | grep -oE '[0-9]+' | head -1)
  [ -z "${prev_announced:-}" ] && prev_announced=0
  # Same for announced_limits (T-111, "five=<n>;seven=<n>") — the guard's
  # once-per-step bookkeeping for the 5h/7d limits.
  prev_limits=$(grep -oE '"announced_limits":[[:space:]]*"five=[0-9]+;seven=[0-9]+"' "$state_dir/$session_id.json" 2>/dev/null | head -1 | sed -E 's/^"announced_limits":[[:space:]]*"//; s/"$//')
  [ -z "${prev_limits:-}" ] && prev_limits="five=0;seven=0"

  # Rate limits (T-111): stored for context-guard.sh, which announces them.
  # Integer part or null — a float "12.5" is fine for display but the guard
  # compares with `-ge`; anything non-numeric -> null.
  local f_pct f_reset s_pct s_reset
  f_pct=$(sl_int_or_null "${five_pct:-null}"); f_reset=$(sl_int_or_null "${five_reset:-null}")
  s_pct=$(sl_int_or_null "${seven_pct:-null}"); s_reset=$(sl_int_or_null "${seven_reset:-null}")

  if [ "$has_jq" = 1 ]; then
    jq -n --argjson pct "$pct_int" --argjson window "$window_raw" \
          --argjson input_tokens "$tokens_int" --argjson updated "$now" \
          --argjson announced "$prev_announced" \
          --argjson five_pct "$f_pct" --argjson five_reset "$f_reset" \
          --argjson seven_pct "$s_pct" --argjson seven_reset "$s_reset" \
          --arg announced_limits "$prev_limits" \
      '{pct: $pct, window: $window, input_tokens: $input_tokens, updated: $updated, announced: $announced, five_pct: $five_pct, five_reset: $five_reset, seven_pct: $seven_pct, seven_reset: $seven_reset, announced_limits: $announced_limits}' \
      > "$tmp" 2>/dev/null
  else
    python3 -c '
import json, sys
pct, window, tok, upd, ann, fp, fr, sp, sr, al = sys.argv[1:11]
def n(v):
    return None if v == "null" else int(v)
print(json.dumps({"pct": int(pct), "window": int(window), "input_tokens": int(tok), "updated": int(upd), "announced": int(ann),
                  "five_pct": n(fp), "five_reset": n(fr), "seven_pct": n(sp), "seven_reset": n(sr), "announced_limits": al}))
' "$pct_int" "$window_raw" "$tokens_int" "$now" "$prev_announced" "$f_pct" "$f_reset" "$s_pct" "$s_reset" "$prev_limits" > "$tmp" 2>/dev/null
  fi

  if [ -s "$tmp" ]; then
    mv -f "$tmp" "$state_dir/$session_id.json" 2>/dev/null || rm -f "$tmp" 2>/dev/null
  else
    rm -f "$tmp" 2>/dev/null
  fi
  return 0
}

# Предпросмотр: bash statusline.sh --preview — рендер с примерными данными
# (реальная ветка из текущего каталога), без Orca-телеметрии и без записи state
# (пустой session_id). Меняешь конфиг → сразу видишь результат.
if [ "${1:-}" = "--preview" ]; then
  ORCA_STATUSLINE="/nonexistent-preview-skip"
  __pv_now=$(date +%s)
  __pv_dir=$(printf '%s' "$PWD" | sed 's/\\/\\\\/g; s/"/\\"/g')
  printf '{"session_id":"","model":{"display_name":"Fable 5"},"effort":{"level":"medium"},"context_window":{"used_percentage":41,"context_window_size":1000000,"total_input_tokens":410000},"cost":{"total_lines_added":12,"total_lines_removed":3,"total_cost_usd":1.23,"total_duration_ms":4500000},"rate_limits":{"five_hour":{"used_percentage":12.5,"resets_at":%s},"seven_day":{"used_percentage":42.0,"resets_at":%s}},"workspace":{"current_dir":"%s"},"cwd":"%s"}' \
    "$(( __pv_now + 13620 ))" "$(( __pv_now + 282600 ))" "$__pv_dir" "$__pv_dir" | ( run ) 2>/dev/null
  exit 0
fi

( run ) 2>/dev/null
exit 0
