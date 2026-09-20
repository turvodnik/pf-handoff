#!/usr/bin/env bash
# limits-hooks.sh — T-136 regression suite: the `limits.sh --line` line on
# SessionStart and the `seg_helpers` segment (`L: Cx … · G … · Gg …`) on
# statusline. Style/harness copied from guard-cases.sh (self-contained, real
# hooks against a sandbox HOME, bash 3.2 compatible). One command:
#   bash tests/limits-hooks.sh
set -uo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HOOKS_DIR="$(cd "$TESTS_DIR/../hooks" && pwd)"
SESSIONSTART="$HOOKS_DIR/sessionstart.sh"
STATUSLINE="$HOOKS_DIR/statusline.sh"
BASH_BIN="$(command -v bash)"

for f in "$SESSIONSTART" "$STATUSLINE"; do
  [ -f "$f" ] || { echo "cannot find $f"; exit 90; }
done

PASS=0; FAIL=0; FAIL_LABELS=(); CURRENT_GROUP=""; GROUP_PASS=0; GROUP_FAIL=0
GROUP_SUMMARY=()
# Codex-препасс P3: `proj=$(mktempdir)` — вызов функции через command
# substitution выполняется в ПОДОБОЛОЧКЕ; `CLEANUP_DIRS+=(...)` внутри
# mktempdir() пишет в массив подоболочки, наружу это не доходит — родительский
# CLEANUP_DIRS остаётся пустым, и finish() ничего не удаляет. Вместо
# отслеживания директорий по одной — единый корень на весь прогон, стёртый
# целиком в конце: не зависит от того, где вызван mktempdir (top-level или
# внутри $(...)).
TEST_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/limits-hooks-root.XXXXXXXX")
group() {
  if [ -n "$CURRENT_GROUP" ]; then GROUP_SUMMARY+=("$CURRENT_GROUP: $GROUP_PASS/$((GROUP_PASS + GROUP_FAIL))"); fi
  CURRENT_GROUP="$1"; GROUP_PASS=0; GROUP_FAIL=0
  echo; echo "=== $1 ==="
}
pass() { PASS=$((PASS + 1)); GROUP_PASS=$((GROUP_PASS + 1)); echo "PASS  $1"; }
fail() {
  FAIL=$((FAIL + 1)); GROUP_FAIL=$((GROUP_FAIL + 1))
  echo "FAIL  $1"; [ -n "${2:-}" ] && echo "      $2"
  FAIL_LABELS+=("[$CURRENT_GROUP] $1")
}
finish() {
  if [ -n "$CURRENT_GROUP" ]; then GROUP_SUMMARY+=("$CURRENT_GROUP: $GROUP_PASS/$((GROUP_PASS + GROUP_FAIL))"); fi
  echo; echo "=== SUMMARY ==="
  local line; for line in "${GROUP_SUMMARY[@]+"${GROUP_SUMMARY[@]}"}"; do echo "$line"; done
  echo "TOTAL: $PASS/$((PASS + FAIL))"
  if [ "$FAIL" -gt 0 ]; then echo; echo "Failed:"; local l; for l in "${FAIL_LABELS[@]+"${FAIL_LABELS[@]}"}"; do echo "  - $l"; done; fi
  [ -d "$TEST_ROOT" ] && rm -rf "$TEST_ROOT"
  if [ "$FAIL" -eq 0 ]; then echo "RESULT: GREEN"; return 0; else echo "RESULT: RED"; return 1; fi
}
mktempdir() { mktemp -d "$TEST_ROOT/XXXXXXXX"; }

echo "limits-hooks.sh — SessionStart/statusline limits regression (T-136)"
echo "sessionstart: $SESSIONSTART"
echo "statusline:   $STATUSLINE"
echo "bash:         $BASH_BIN ($("$BASH_BIN" --version | head -1))"

# --- fixtures ---------------------------------------------------------------
LINE_TEXT="Лимиты: Claude 5ч 24 % · 7д 22 % (Fable 15 %) · Codex 2 % · Grok 43 % · Google 0 %"
write_fake_line() {
  # write_fake_line PATH — a fake limits.sh that answers --line only.
  cat > "$1" <<EOF
#!/bin/bash
if [ "\${1:-}" = "--line" ]; then printf '%s\n' "$LINE_TEXT"; fi
exit 0
EOF
  chmod +x "$1"
}
write_fake_json() {
  # write_fake_json PATH — a fake limits.sh that answers --json only, with
  # codex/grok/google usage (no claude — seg_session/seg_weekly cover that).
  cat > "$1" <<'EOF'
#!/bin/bash
if [ "${1:-}" = "--json" ]; then
  printf '%s' '{"providers":{"codex":{"weekly":{"used":0}},"grok":{"weekly":{"used":38}},"google":{"hour":{"used":0}}}}'
fi
exit 0
EOF
  chmod +x "$1"
}
write_fake_hang() {
  # write_fake_hang PATH — sleeps past the sessionstart 3s watchdog.
  cat > "$1" <<'EOF'
#!/bin/bash
sleep 30
exit 0
EOF
  chmod +x "$1"
}

# run_ss HOME PROJ SID SOURCE — SessionStart, prints additionalContext (jq
# available on this machine; parse with it, matching the hook's own has_jq path).
run_ss() {
  local home="$1" proj="$2" sid="$3" src="$4" out
  out=$(printf '{"session_id":"%s","source":"%s","cwd":"%s"}' "$sid" "$src" "$proj" \
    | HOME="$home" "$BASH_BIN" "$SESSIONSTART" 2>/dev/null)
  printf '%s' "$out" | jq -r '.hookSpecificOutput.additionalContext // ""' 2>/dev/null
}

# run_sl HOME PROJ SID — statusline, both rendered lines (colour stripped).
run_sl() {
  local home="$1" proj="$2" sid="$3" out
  out=$(printf '{"session_id":"%s","context_window":{"used_percentage":30,"context_window_size":1000000,"total_input_tokens":300000},"workspace":{"current_dir":"%s"},"cwd":"%s"}' \
      "$sid" "$proj" "$proj" \
    | HOME="$home" PF_STATUSLINE_CONFIG=/nonexistent-limits-hooks-cfg.json CONTEXT_HOOKS_ORCA_STATUSLINE=/nonexistent-orca.sh \
      "$BASH_BIN" "$STATUSLINE" 2>/dev/null)
  printf '%s' "$out" | sed 's/\x1b\[[0-9;]*m//g'
}

# ===========================================================================
group "sessionstart.sh: limits.sh --line appended after existing output"
# ===========================================================================
proj=$(mktempdir); home=$(mktempdir)
printf 'x\n' > "$proj/AGENTS.md"
mkdir -p "$proj/.agents/runtime/handoff"
cat > "$proj/.agents/runtime/handoff/2026-09-19-t136.md" <<'EOF'
---
status: active
task: T-136
---
body
EOF
fake_line="$home/fake-limits-line.sh"; write_fake_line "$fake_line"

# now_s — sub-second epoch (python3, available on this machine; BSD `date`
# has no %N). Precision matters here: the whole point of the 🔴1 fix is that
# a fast answer must NOT cost the watcher's 3s sleep, and 1s-granularity
# `date +%s` could hide that under rounding.
now_s() { python3 -c 'import time; print(time.time())'; }
t0=$(now_s)
ctx=$(PF_LIMITS_SCRIPT="$fake_line" run_ss "$home" "$proj" "s1" "startup")
t1=$(now_s)
last_line=$(printf '%s' "$ctx" | tail -n1)
if [ "$last_line" = "$LINE_TEXT" ]; then
  pass "fake limits.sh --line -> appended, starts with Лимиты:"
else
  fail "line not appended" "ctx=$ctx"
fi
# Ревью 🔴1: watcher-подоболочка ( sleep 3; kill ... ) держала write-end
# пайпа command substitution открытым все 3 с, даже когда сам скрипт отвечает
# мгновенно — $(get_limits_line ...) не мог закрыться раньше watcher'а.
# Мутация sleep 3 -> sleep 300 ДОЛЖНА красить этот тест (а не вешать suite).
if awk -v a="$t0" -v b="$t1" 'BEGIN{exit !(b-a<1)}'; then
  pass "fast fake -> elapsed < 1s ($(awk -v a="$t0" -v b="$t1" 'BEGIN{printf "%.2f", b-a}')s, watcher subshell does not hold the pipe open on a fast answer)"
else
  fail "fast fake was NOT fast" "elapsed=$(awk -v a="$t0" -v b="$t1" 'BEGIN{printf "%.2f", b-a}')s"
fi

ctx_nodata=$(PF_LIMITS_SCRIPT=/nonexistent-limits.sh run_ss "$home" "$proj" "s1" "startup")
ctx_baseline=$(PF_LIMITS_SCRIPT=/nonexistent-limits.sh run_ss "$home" "$proj" "s1" "startup")
if [ -n "$ctx_nodata" ] && [ "$ctx_nodata" = "$ctx_baseline" ] && ! printf '%s' "$ctx_nodata" | grep -q 'Лимиты:'; then
  pass "no limits.sh -> unchanged, byte-for-byte stable across runs, no Лимиты: line"
else
  fail "no-script output not stable/clean" "ctx_nodata=$ctx_nodata"
fi

proj2=$(mktempdir); printf 'x\n' > "$proj2/AGENTS.md"
ctx_none=$(PF_LIMITS_SCRIPT=/nonexistent-limits.sh run_ss "$home" "$proj2" "s2" "startup")
if [ -z "$ctx_none" ]; then
  pass "no HANDOFF, no limits data -> no output at all (matches pre-T-136 byte-for-byte)"
else
  fail "unexpected output with no HANDOFF and no limits data" "ctx_none=$ctx_none"
fi

ctx_only_limits=$(PF_LIMITS_SCRIPT="$fake_line" run_ss "$home" "$proj2" "s2b" "startup")
if [ "$ctx_only_limits" = "$LINE_TEXT" ]; then
  pass "no HANDOFF but limits.sh has data -> Лимиты: line still appended (not gated on prior output existing)"
else
  fail "limits line not appended when there was nothing else to say" "ctx_only_limits=$ctx_only_limits"
fi

hang="$home/fake-limits-hang.sh"; write_fake_hang "$hang"
t0=$(date +%s)
ctx_hang=$(PF_LIMITS_SCRIPT="$hang" run_ss "$home" "$proj" "s3" "startup")
t1=$(date +%s)
elapsed=$(( t1 - t0 ))
if [ "$elapsed" -lt 10 ] && ! printf '%s' "$ctx_hang" | grep -q 'Лимиты:'; then
  pass "hung limits.sh -> killed by the 3s watchdog (elapsed ${elapsed}s), no Лимиты: line, rc unaffected"
else
  fail "watchdog did not cut the hang" "elapsed=${elapsed}s ctx=$ctx_hang"
fi

# The hung fake writes its own pid to a file before sleeping; after the
# watchdog fires, that pid must actually be dead (T-133 lesson: under
# /bin/bash 3.2 a plain subshell command does not collapse into exec, so a
# TERM to $pid can kill the subshell while the real script survives).
hang_pid_file="$home/hang.pid"
write_fake_hang_pidfile() {
  cat > "$1" <<EOF
#!/bin/bash
echo \$\$ > "$hang_pid_file"
sleep 30
exit 0
EOF
  chmod +x "$1"
}
hang2="$home/fake-limits-hang-pid.sh"; write_fake_hang_pidfile "$hang2"
rm -f "$hang_pid_file"
PF_LIMITS_SCRIPT="$hang2" run_ss "$home" "$proj" "s3b" "startup" >/dev/null
sleep 1
hp=$(cat "$hang_pid_file" 2>/dev/null || echo "")
if [ -n "$hp" ] && ! kill -0 "$hp" 2>/dev/null; then
  pass "watchdog kills the real script process (pid $hp dead), not just its subshell wrapper"
else
  fail "the timed-out script process is still alive" "pid=$hp"
fi

# ===========================================================================
group "statusline.sh: seg_helpers only with --json data, no duplication of Claude 5h/7d"
# ===========================================================================
proj=$(mktempdir); home=$(mktempdir)
fake_json="$home/fake-limits-json.sh"; write_fake_json "$fake_json"

out=$(PF_LIMITS_SCRIPT="$fake_json" run_sl "$home" "$proj" "sl1")
if printf '%s' "$out" | grep -qF 'L: Cx 0 % · G 38 % · Gg 0 %'; then
  pass "fake --json data -> seg_helpers renders Cx/G/Gg"
else
  fail "seg_helpers not rendered" "out=$out"
fi
if ! printf '%s' "$out" | grep -q 'Session:' && ! printf '%s' "$out" | grep -q 'Weekly:'; then
  pass "no rate_limits in payload -> Claude Session/Weekly segments absent (not duplicated by seg_helpers)"
else
  fail "unexpected Session/Weekly segment" "out=$out"
fi

out_nodata=$(PF_LIMITS_SCRIPT=/nonexistent-limits.sh run_sl "$home" "$proj" "sl2")
if ! printf '%s' "$out_nodata" | grep -q '^L:' && ! printf '%s' "$out_nodata" | grep -q ' L:'; then
  pass "no limits.sh -> no L: segment"
else
  fail "L: segment appeared without data" "out=$out_nodata"
fi

# Existing behaviour byte-for-byte unchanged when there is no helpers data —
# the Context: line must be identical to the pre-T-136 rendering.
ctx_line=$(printf '%s' "$out_nodata" | head -n1)
if printf '%s' "$ctx_line" | grep -q '^Context: \[' ; then
  pass "Context: line format untouched (still first line, unchanged shape)"
else
  fail "Context: line format changed" "line=$ctx_line"
fi

# ===========================================================================
group "statusline.sh: seg_helpers is the first thing dropped when the line is too wide"
# ===========================================================================
proj=$(mktempdir); home=$(mktempdir)
out_narrow=$(COLUMNS=10 PF_LIMITS_SCRIPT="$fake_json" run_sl "$home" "$proj" "sl3")
if ! printf '%s' "$out_narrow" | grep -q '^L:'; then
  pass "COLUMNS=10 -> seg_helpers line dropped (too wide), rest of statusline still renders"
else
  fail "seg_helpers not dropped under a narrow COLUMNS" "out=$out_narrow"
fi
if printf '%s' "$out_narrow" | grep -q '^Context: \['; then
  pass "Context: line still present under narrow COLUMNS (only the helpers line is dropped)"
else
  fail "Context: line missing under narrow COLUMNS" "out=$out_narrow"
fi

out_wide=$(COLUMNS=200 PF_LIMITS_SCRIPT="$fake_json" run_sl "$home" "$proj" "sl4")
if printf '%s' "$out_wide" | grep -qF 'L: Cx 0 % · G 38 % · Gg 0 %'; then
  pass "COLUMNS=200 -> seg_helpers still renders (wide enough)"
else
  fail "seg_helpers unexpectedly dropped under a wide COLUMNS" "out=$out_wide"
fi

# ===========================================================================
group "statusline.sh: seg_helpers full-line assertion against the guard-cases budget fixture (not just a prefix)"
# ===========================================================================
# guard-cases.sh fixes this exact rendering for budget_tokens=400000 with
# used_percentage=30/window=1000000/total_input_tokens=300000: the bar
# follows the WINDOW (owner decision 2026-09-20: 30 % -> '██████░░░░░░░░░░░░░░',
# 6/20 filled; the budget percent is text), '300k/1.0M (30%) · бюджет
# 75%/400k'. Asserting the FULL line (not a prefix like '^Context: [') means
# a shifted/wrong character anywhere after '[' would fail this test — the
# earlier version only checked the prefix (reviewer round-1 🟡 4).
proj=$(mktempdir); home=$(mktempdir)
mkdir -p "$proj/.agents"; printf '%s' '{"budget_tokens":400000}' > "$proj/.agents/context-budget.json"
EXPECTED_BUDGET_LINE="Context: [██████░░░░░░░░░░░░░░] 300k/1.0M (30%) · бюджет 75%/400k"
out_budget=$(PF_LIMITS_SCRIPT=/nonexistent-limits.sh run_sl "$home" "$proj" "slb")
line1_budget=$(printf '%s' "$out_budget" | head -n1)
if [ "$line1_budget" = "$EXPECTED_BUDGET_LINE" ]; then
  pass "Context: line is byte-for-byte the budget rendering (bar from the window, full-line match, not a prefix)"
else
  fail "Context: line differs from the guard-cases budget fixture" "got=[$line1_budget] want=[$EXPECTED_BUDGET_LINE]"
fi

# ===========================================================================
group "statusline.sh: get_limits_json cache — hit count and TTL (mutation-covered, review round 1, 🟡 3)"
# ===========================================================================
# A fake that counts its own invocations (one counter file per HOME/test) —
# proves the cache actually skips the second call within 60s, and that a
# stale (>60s old) cache file forces a second call.
write_fake_json_counter() {
  # write_fake_json_counter PATH COUNTER_FILE
  cat > "$1" <<EOF
#!/bin/bash
if [ "\${1:-}" = "--json" ]; then
  n=\$(cat "$2" 2>/dev/null || echo 0)
  echo \$(( n + 1 )) > "$2"
  printf '%s' '{"providers":{"codex":{"weekly":{"used":7}}}}'
fi
exit 0
EOF
  chmod +x "$1"
}
proj=$(mktempdir); home=$(mktempdir)
counter_file="$home/calls.count"
fake_counter="$home/fake-limits-json-counter.sh"
write_fake_json_counter "$fake_counter" "$counter_file"

PF_LIMITS_SCRIPT="$fake_counter" run_sl "$home" "$proj" "slc1" >/dev/null
PF_LIMITS_SCRIPT="$fake_counter" run_sl "$home" "$proj" "slc2" >/dev/null
calls_within_ttl=$(cat "$counter_file" 2>/dev/null || echo 0)
if [ "$calls_within_ttl" = "1" ]; then
  pass "two statusline runs within 60s -> limits.sh --json called exactly once (cache hit on the second)"
else
  fail "cache did not dedupe the second call" "calls=$calls_within_ttl"
fi

cache_file="$home/.claude/context-state/limits-line.txt"
if [ -f "$cache_file" ]; then
  # Backdate the cache file's mtime past the 60s TTL — forces a third call.
  touch -t "$(date -v-61S '+%Y%m%d%H%M.%S' 2>/dev/null || date -d '-61 seconds' '+%Y%m%d%H%M.%S')" "$cache_file" 2>/dev/null
fi
PF_LIMITS_SCRIPT="$fake_counter" run_sl "$home" "$proj" "slc3" >/dev/null
# The refresh of a stale cache is asynchronous since the 2026-09-20 fix pass
# (spawn_limits_refresh): give it up to 3 s before reading the counter.
wait_for_count() { # wait_for_count FILE WANT [SECONDS×10] — FILE holds a number (counter fake) or one line per call (slow fake)
  local i=0 n; while [ "$i" -lt "${3:-30}" ]; do n=$(count_of "$1"); [ "$n" = "$2" ] && return 0; sleep 0.1; i=$((i + 1)); done; return 1; }
count_of() { # a number on one line -> that number; otherwise the line count; missing/empty -> 0
  local c; [ -s "$1" ] || { echo 0; return; }
  c=$(cat "$1" 2>/dev/null); case "$c" in *[!0-9]*|'') wc -l < "$1" | tr -d ' ' ;; *) [ "$(wc -l < "$1" | tr -d ' ')" -le 1 ] && echo "$c" || wc -l < "$1" | tr -d ' ' ;; esac; }
if wait_for_count "$counter_file" 2; then
  pass "cache file backdated 61s -> limits.sh --json called again (TTL respected, not cached forever; refresh runs in the background)"
else
  fail "stale cache was not refreshed" "calls=$(cat "$counter_file" 2>/dev/null)"
fi

# ===========================================================================
group "background cache refresh (owner decision 2026-09-20, T-134 🟡(к)): render never waits, one refresh at a time, rc gate, HOME-less"
# ===========================================================================
# A slow fake (2 s > the 1 s watchdog) that counts its calls: `all` counts
# every invocation, `bg` only those spawned by spawn_limits_refresh
# (PF_LIMITS_BG=1). The 2 s answer is a valid --json.
write_fake_slow() {
  # write_fake_slow PATH COUNT_ALL COUNT_BG DELAY [RC]
  # Counters are append-only (one line per call, O_APPEND — atomic for a
  # short write) and read with wc -l: a cat/echo pair could let parallel
  # callers all write «1» and hide a broken lock (Codex P3).
  cat > "$1" <<EOF
#!/bin/bash
printf 'x\\n' >> "$2"
if [ "\${PF_LIMITS_BG:-}" = 1 ]; then printf 'x\\n' >> "$3"; fi
sleep $4
if [ "\${1:-}" = "--json" ]; then printf '%s' '{"providers":{"codex":{"weekly":{"used":42}}}}'; fi
exit ${5:-0}
EOF
  chmod +x "$1"
}
now_ms() { python3 -c 'import time; print(int(time.time()*1000))'; }
proj=$(mktempdir); home=$(mktempdir)
c_all="$home/all.count"; c_bg="$home/bg.count"
slow="$home/fake-limits-slow.sh"; write_fake_slow "$slow" "$c_all" "$c_bg" 2
cache_bg="$home/.claude/context-state/limits-line.txt"
t0=$(now_ms); out=$(PF_LIMITS_SCRIPT="$slow" run_sl "$home" "$proj" "bg1"); t1=$(now_ms)
el=$(( t1 - t0 ))
if [ "$el" -lt 1800 ] && ! printf '%s' "$out" | grep -q 'L:' && printf '%s' "$out" | grep -q 'Context:'; then
  pass "no cache + 2 s script: render returned in ${el} ms (< 1.8 s), line rendered without the L: segment"
else
  fail "render blocked or printed a stale segment" "elapsed=${el}ms out=$out"
fi
# While that refresh runs, a second cold render must NOT pay another sync
# attempt (Codex P2): the call count stays at 1 (the killed attempt) + 1 (bg).
out=$(PF_LIMITS_SCRIPT="$slow" run_sl "$home" "$proj" "bg1b")
if [ "$(count_of "$c_all")" = 2 ] && ! printf '%s' "$out" | grep -q 'L:'; then
  pass "second cold render while the refresh runs: no extra synchronous call (all=2), still no segment"
else
  fail "cold render duplicated the call under a live refresh" "all=$(count_of "$c_all") out=$out"
fi
if wait_for_count "$c_bg" 1 50 && sleep 2.5 && [ -s "$cache_bg" ] && grep -q '"used":42' "$cache_bg"; then
  pass "…the timed-out attempt spawned ONE background refresh (bg=1) that filled the cache within ~4 s"
else
  fail "background refresh did not fill the cache" "bg=$(cat "$c_bg" 2>/dev/null) all=$(cat "$c_all" 2>/dev/null) cache=$( [ -f "$cache_bg" ] && cat "$cache_bg")"
fi
if [ ! -d "$cache_bg.refresh.lock" ]; then
  pass "…lock released after the refresh (no orphaned lock)"
else
  fail "refresh lock left behind" "$(ls -la "$cache_bg.refresh.lock")"
fi
t0=$(now_ms); out=$(PF_LIMITS_SCRIPT="$slow" run_sl "$home" "$proj" "bg2"); t1=$(now_ms)
if printf '%s' "$out" | grep -q 'L: Cx 42 %' && [ $(( t1 - t0 )) -lt 1500 ] && [ "$(count_of "$c_all")" = 2 ]; then
  pass "next render: L: Cx 42 % from the cache, no new call (all=2: one killed sync + one bg)"
else
  fail "second render did not use the warmed cache" "elapsed=$(( t1 - t0 ))ms all=$(count_of "$c_all") out=$out"
fi
# Stale cache: served immediately, refreshed in the background; five parallel
# renders spawn exactly one refresh (the lock), none of them waits.
touch -t "$(date -v-61S '+%Y%m%d%H%M.%S' 2>/dev/null || date -d '-61 seconds' '+%Y%m%d%H%M.%S')" "$cache_bg" 2>/dev/null
: > "$c_all"; : > "$c_bg"
t0=$(now_ms)
for k in 1 2 3 4 5; do PF_LIMITS_SCRIPT="$slow" run_sl "$home" "$proj" "par$k" > "$home/par$k.out" & done
wait
t1=$(now_ms)
par_ok=1; for k in 1 2 3 4 5; do grep -q 'L: Cx 42 %' "$home/par$k.out" || par_ok=0; done
sleep 2.5
if [ "$par_ok" = 1 ] && [ $(( t1 - t0 )) -lt 1500 ] && [ "$(count_of "$c_bg")" = 1 ] && [ "$(count_of "$c_all")" = 1 ]; then
  pass "stale cache × 5 parallel renders: all 5 served from the stale cache in $(( t1 - t0 )) ms, exactly ONE background refresh (lock), no synchronous call"
else
  fail "parallel renders on a stale cache multiplied refreshes or waited" "elapsed=$(( t1 - t0 ))ms bg=$(count_of "$c_bg") all=$(count_of "$c_all") ok=$par_ok"
fi
# A live lock blocks a new refresh; an orphaned lock (> 120 s) is reclaimed.
touch -t "$(date -v-61S '+%Y%m%d%H%M.%S' 2>/dev/null || date -d '-61 seconds' '+%Y%m%d%H%M.%S')" "$cache_bg" 2>/dev/null
: > "$c_bg"; mkdir -p "$cache_bg.refresh.lock"
PF_LIMITS_SCRIPT="$slow" run_sl "$home" "$proj" "lock1" >/dev/null; sleep 0.5
bg_n=$(count_of "$c_bg")
if [ "$bg_n" = 0 ] && [ -d "$cache_bg.refresh.lock" ]; then
  pass "fresh lock held by another refresh -> no second refresh spawned"
else
  fail "a second refresh started under a live lock" "bg=$(count_of "$c_bg")"
fi
touch -t "$(date -v-130S '+%Y%m%d%H%M.%S' 2>/dev/null || date -d '-130 seconds' '+%Y%m%d%H%M.%S')" "$cache_bg.refresh.lock" 2>/dev/null
PF_LIMITS_SCRIPT="$slow" run_sl "$home" "$proj" "lock2" >/dev/null
if wait_for_count "$c_bg" 1 30; then
  pass "orphaned lock (130 s old) reclaimed -> refresh spawned"
else
  fail "orphaned lock was never reclaimed" "bg=$(count_of "$c_bg")"
fi
sleep 2.5
# rc gate on the background path: valid JSON + rc 1 must not touch the cache.
home_rc=$(mktempdir); c2a="$home_rc/all.count"; c2b="$home_rc/bg.count"
slow_rc1="$home_rc/fake-limits-slow-rc1.sh"; write_fake_slow "$slow_rc1" "$c2a" "$c2b" 0 1
mkdir -p "$home_rc/.claude/context-state"
printf '%s' '{"providers":{"codex":{"weekly":{"used":7}}}}' > "$home_rc/.claude/context-state/limits-line.txt"
touch -t "$(date -v-61S '+%Y%m%d%H%M.%S' 2>/dev/null || date -d '-61 seconds' '+%Y%m%d%H%M.%S')" "$home_rc/.claude/context-state/limits-line.txt" 2>/dev/null
PF_LIMITS_SCRIPT="$slow_rc1" run_sl "$home_rc" "$proj" "bgrc" >/dev/null
if wait_for_count "$c2b" 1 30 && sleep 1 && grep -q '"used":7' "$home_rc/.claude/context-state/limits-line.txt"; then
  pass "background refresh with rc 1: the old cache is kept untouched (rc gate on the bg path)"
else
  fail "rc 1 background answer overwrote the cache" "cache=$(cat "$home_rc/.claude/context-state/limits-line.txt")"
fi
# Back-off after a failed refresh (Codex P2): the next renders must not
# re-spawn every turn; after 60 s the stamp expires and a refresh runs again.
touch -t "$(date -v-61S '+%Y%m%d%H%M.%S' 2>/dev/null || date -d '-61 seconds' '+%Y%m%d%H%M.%S')" "$home_rc/.claude/context-state/limits-line.txt" 2>/dev/null
PF_LIMITS_SCRIPT="$slow_rc1" run_sl "$home_rc" "$proj" "bgrc2" >/dev/null
PF_LIMITS_SCRIPT="$slow_rc1" run_sl "$home_rc" "$proj" "bgrc3" >/dev/null; sleep 0.5
if [ "$(count_of "$c2b")" = 1 ] && [ -f "$home_rc/.claude/context-state/limits-line.txt.refresh.fail" ]; then
  pass "failed refresh leaves a .refresh.fail stamp: two more renders spawn nothing (back-off, bg still 1)"
else
  fail "no back-off after a failed refresh" "bg=$(count_of "$c2b")"
fi
touch -t "$(date -v-61S '+%Y%m%d%H%M.%S' 2>/dev/null || date -d '-61 seconds' '+%Y%m%d%H%M.%S')" "$home_rc/.claude/context-state/limits-line.txt.refresh.fail" 2>/dev/null
PF_LIMITS_SCRIPT="$slow_rc1" run_sl "$home_rc" "$proj" "bgrc4" >/dev/null
if wait_for_count "$c2b" 2 30; then
  pass "back-off stamp older than 60 s -> a refresh is attempted again (bg=2)"
else
  fail "back-off never expires" "bg=$(count_of "$c2b")"
fi
# HOME-less: the hook must still exit 0 and render; the refresh goes to TMPDIR.
tmp_nohome=$(mktempdir)
out=$(printf '{"session_id":"nh","context_window":{"used_percentage":30,"context_window_size":1000000,"total_input_tokens":300000},"workspace":{"current_dir":"%s"},"cwd":"%s"}' "$proj" "$proj" \
  | env -u HOME TMPDIR="$tmp_nohome" PF_LIMITS_SCRIPT="$slow" PF_STATUSLINE_CONFIG=/nonexistent-cfg.json CONTEXT_HOOKS_ORCA_STATUSLINE=/nonexistent-orca.sh "$BASH_BIN" "$STATUSLINE" 2>/dev/null); nh_rc=$?
if [ "$nh_rc" = 0 ] && printf '%s' "$out" | grep -q 'Context:'; then
  pass "env -u HOME + slow script: rc 0, line rendered (refresh falls back under TMPDIR)"
else
  fail "HOME-less render broke" "rc=$nh_rc out=$out"
fi
sleep 2.5

# ===========================================================================
group "rc gate (T-136 re-gate 💭-4, fix pass 2026-09-20): a non-zero exit never prints and never caches — even with a complete, valid answer"
# ===========================================================================
# The gate under test is `|| [ "$rc" -ne 0 ]` in both hooks (statusline.sh
# call_limits_json_with_watchdog, sessionstart.sh get_limits_line). A partial
# JSON + rc 1 would be caught by the `jq -e` validity check anyway, so the
# discriminating fixture is a COMPLETE valid answer with rc 1: only the rc
# gate can reject it. Mutation «remove || [ "$rc" -ne 0 ]» -> these go red.
write_fake_rc1() {
  # write_fake_rc1 PATH — full valid --json / --line output, then exit 1.
  cat > "$1" <<'EOF'
#!/bin/bash
if [ "${1:-}" = "--json" ]; then
  printf '%s' '{"providers":{"codex":{"weekly":{"used":55}},"grok":{"weekly":{"used":12}}}}'
elif [ "${1:-}" = "--line" ]; then
  printf '%s\n' "Лимиты: Claude 5ч 55 % · Codex 55 %"
fi
exit 1
EOF
  chmod +x "$1"
}
write_fake_partial_rc1() {
  # write_fake_partial_rc1 PATH — truncated JSON (as a crash mid-print would leave), exit 1.
  cat > "$1" <<'EOF'
#!/bin/bash
if [ "${1:-}" = "--json" ]; then printf '%s' '{"providers":{"codex":{"weekly":{"used":5'; fi
exit 1
EOF
  chmod +x "$1"
}
proj=$(mktempdir); home=$(mktempdir)
fake_rc1="$home/fake-limits-rc1.sh"; write_fake_rc1 "$fake_rc1"
out=$(PF_LIMITS_SCRIPT="$fake_rc1" run_sl "$home" "$proj" "rc1a")
cache_rc="$home/.claude/context-state/limits-line.txt"
if ! printf '%s' "$out" | grep -q 'L:' && ! printf '%s' "$out" | grep -q 'Cx 55'; then
  pass "statusline: valid full JSON + rc 1 -> no L: segment (rc gate, not the JSON check)"
else
  fail "statusline printed a segment from an rc 1 answer" "out=$out"
fi
if [ ! -f "$cache_rc" ]; then
  pass "statusline: valid full JSON + rc 1 -> limits-line.txt cache NOT written"
else
  fail "statusline cached an rc 1 answer" "cache=$(cat "$cache_rc")"
fi
fake_p1="$home/fake-limits-partial-rc1.sh"; write_fake_partial_rc1 "$fake_p1"
out=$(PF_LIMITS_SCRIPT="$fake_p1" run_sl "$home" "$proj" "rc1b")
if ! printf '%s' "$out" | grep -q 'L:' && [ ! -f "$cache_rc" ]; then
  pass "statusline: partial JSON + rc 1 -> no segment, no cache"
else
  fail "statusline: partial rc 1 answer leaked" "out=$out cache=$( [ -f "$cache_rc" ] && cat "$cache_rc")"
fi
# Positive control: the same JSON with rc 0 IS rendered and cached — proves
# the negative cases above fail for the rc, not for the fixture's shape.
write_fake_rc0() {
  cat > "$1" <<'EOF'
#!/bin/bash
if [ "${1:-}" = "--json" ]; then printf '%s' '{"providers":{"codex":{"weekly":{"used":55}},"grok":{"weekly":{"used":12}}}}'; fi
exit 0
EOF
  chmod +x "$1"
}
home0=$(mktempdir); fake_rc0="$home0/fake-limits-rc0.sh"; write_fake_rc0 "$fake_rc0"
out=$(PF_LIMITS_SCRIPT="$fake_rc0" run_sl "$home0" "$proj" "rc0")
if printf '%s' "$out" | grep -q 'L: Cx 55 % · G 12 %' && [ -f "$home0/.claude/context-state/limits-line.txt" ]; then
  pass "positive control: the same JSON with rc 0 -> segment rendered and cached"
else
  fail "positive control failed — the fixture shape, not the rc, is what the hook rejects" "out=$out"
fi
# sessionstart.sh: the same gate on --line.
proj2=$(mktempdir); home2=$(mktempdir)
printf 'x\n' > "$proj2/AGENTS.md"
ctx=$(PF_LIMITS_SCRIPT="$fake_rc1" run_ss "$home2" "$proj2" "ss-rc1" "startup")
if ! printf '%s' "$ctx" | grep -q 'Лимиты:'; then
  pass "sessionstart: valid --line + rc 1 -> no «Лимиты:» line (rc gate)"
else
  fail "sessionstart printed a line from an rc 1 answer" "ctx=$ctx"
fi
fake_line_ok="$home2/fake-limits-line-ok.sh"; write_fake_line "$fake_line_ok"
ctx=$(PF_LIMITS_SCRIPT="$fake_line_ok" run_ss "$home2" "$proj2" "ss-rc0" "startup")
if printf '%s' "$ctx" | grep -q 'Лимиты:'; then
  pass "sessionstart positive control: rc 0 -> the line is there"
else
  fail "sessionstart positive control failed" "ctx=$ctx"
fi

finish
