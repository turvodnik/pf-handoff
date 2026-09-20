#!/usr/bin/env bash
# guard-cases.sh — regression suite for the T-111 additions to the context
# hooks: `budget_tokens`, the 5h/7d rate-limit announcements, the advisor
# usage spike (emwoody 2026-09-16, 51 % -> "100 %" in one turn) and the
# PreCompact log field. One command: `bash tests/guard-cases.sh`.
#
# Every case runs the REAL hooks against a sandbox HOME and a temp project —
# the operator's ~/.claude/context-state is never touched. Bash 3.2 compatible
# (macOS system bash floor): no associative arrays, no mapfile. Self-contained
# on purpose, same harness style as threshold-parity.sh (copied, not sourced).
set -uo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HOOKS_DIR="$(cd "$TESTS_DIR/../hooks" && pwd)"
STATUSLINE="$HOOKS_DIR/statusline.sh"
GUARD="$HOOKS_DIR/context-guard.sh"
PRECOMPACT="$HOOKS_DIR/precompact.sh"
FIXTURE="$TESTS_DIR/fixtures/emwoody-advisor-spike.jsonl"
BASH_BIN="$(command -v bash)"

for f in "$STATUSLINE" "$GUARD" "$PRECOMPACT" "$FIXTURE"; do
  [ -f "$f" ] || { echo "cannot find $f"; exit 90; }
done

PASS=0; FAIL=0; FAIL_LABELS=(); CURRENT_GROUP=""; GROUP_PASS=0; GROUP_FAIL=0
GROUP_SUMMARY=(); CLEANUP_DIRS=()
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
  local d; for d in "${CLEANUP_DIRS[@]+"${CLEANUP_DIRS[@]}"}"; do [ -n "$d" ] && [ -d "$d" ] && rm -rf "$d"; done
  if [ "$FAIL" -eq 0 ]; then echo "RESULT: GREEN"; return 0; else echo "RESULT: RED"; return 1; fi
}
mktempdir() { local d; d=$(mktemp -d "${TMPDIR:-/tmp}/guard-cases.XXXXXXXX"); CLEANUP_DIRS+=("$d"); printf '%s' "$d"; }

echo "guard-cases.sh — context-hooks regression suite (T-111)"
echo "guard:      $GUARD"
echo "statusline: $STATUSLINE"
echo "bash:       $BASH_BIN ($("$BASH_BIN" --version | head -1))"

# --- helpers ----------------------------------------------------------------
# seed_state HOME SID JSON-BODY — writes a fresh (updated=now) state file.
seed_state() {
  local home="$1" sid="$2" body="$3" now
  mkdir -p "$home/.claude/context-state"
  now=$(date +%s)
  printf '%s' "$body" | sed "s/@NOW@/$now/" > "$home/.claude/context-state/$sid.json"
}
# run_guard HOME PROJ SID [TRANSCRIPT] — prints the guard's stdout; the exit
# code lands in $home/.guard-rc (a $(...) capture runs in a subshell, so a
# plain variable would not reach the caller).
run_guard() {
  local home="$1" proj="$2" sid="$3" tp="${4:-/nonexistent.jsonl}" out
  out=$(printf '{"session_id":"%s","hook_event_name":"UserPromptSubmit","transcript_path":"%s","cwd":"%s"}' "$sid" "$tp" "$proj" \
    | HOME="$home" CLAUDE_SETTINGS_PATH=/nonexistent-guard-cases-settings.json "$BASH_BIN" "$GUARD" 2>/dev/null)
  echo $? > "$home/.guard-rc"
  printf '%s' "$out"
}
guard_rc() { cat "$1/.guard-rc" 2>/dev/null || echo 99; }
# run_statusline HOME PROJ SID FIVE_PCT [RESET_EPOCH] — feeds a status-line
# payload with rate_limits and returns rc; state lands in HOME.
run_statusline() {
  local home="$1" proj="$2" sid="$3" five="$4" reset="${5:-$(( $(date +%s) + 8000 ))}"
  printf '{"session_id":"%s","context_window":{"used_percentage":30,"context_window_size":1000000,"total_input_tokens":300000},"rate_limits":{"five_hour":{"used_percentage":%s,"resets_at":%s},"seven_day":{"used_percentage":12,"resets_at":%s}},"workspace":{"current_dir":"%s"},"cwd":"%s"}' \
    "$sid" "$five" "$reset" "$(( reset + 500000 ))" "$proj" "$proj" \
    | HOME="$home" PF_STATUSLINE_CONFIG=/nonexistent-guard-cases-cfg.json CONTEXT_HOOKS_ORCA_STATUSLINE=/nonexistent-orca.sh "$BASH_BIN" "$STATUSLINE" >/dev/null 2>&1
}
state_field() { # state_field FILE KEY -> raw value (number or "string")
  grep -oE "\"$2\":[[:space:]]*(\"[^\"]*\"|[-0-9.]+|null)" "$1" 2>/dev/null | head -1 | sed -E "s/^\"$2\":[[:space:]]*//"
}

# ===========================================================================
group "budget_tokens: percent of the project budget, not of the window"
# ===========================================================================
# Acceptance: state 300000/1M + budget 400000 -> "75 %" and the word "бюджет";
# without the key -> "30 %" (thresholds [20,40,70] so both readings land in a
# zone and the guard actually prints something).
proj=$(mktempdir); home=$(mktempdir); mkdir -p "$proj/.agents"
printf '%s' '{"thresholds":[20,40,70],"budget_tokens":400000}' > "$proj/.agents/context-budget.json"
seed_state "$home" "b1" '{"pct": 30, "window": 1000000, "input_tokens": 300000, "updated": @NOW@, "announced": 0}'
out=$(run_guard "$home" "$proj" "b1")
if [ "$(guard_rc "$home")" -eq 0 ] && printf '%s' "$out" | grep -q 'занято 75%' && printf '%s' "$out" | grep -q 'бюджет'; then
  pass "budget 400000, 300k used -> '75%' + 'бюджет' (zone 3 of [20,40,70])"
else
  fail "budget reading" "rc=$(guard_rc "$home") out=$out"
fi
proj=$(mktempdir); home=$(mktempdir); mkdir -p "$proj/.agents"
printf '%s' '{"thresholds":[20,40,70]}' > "$proj/.agents/context-budget.json"
seed_state "$home" "b2" '{"pct": 30, "window": 1000000, "input_tokens": 300000, "updated": @NOW@, "announced": 0}'
out=$(run_guard "$home" "$proj" "b2")
if [ "$(guard_rc "$home")" -eq 0 ] && printf '%s' "$out" | grep -q 'занято 30%' && ! printf '%s' "$out" | grep -q 'бюджет'; then
  pass "no budget key, same state -> '30%' of the window, no 'бюджет' wording"
else
  fail "window reading" "rc=$(guard_rc "$home") out=$out"
fi
# Default thresholds: 75 % of budget crosses t1=60 (prints), 30 % of window does not.
proj=$(mktempdir); home=$(mktempdir); mkdir -p "$proj/.agents"
printf '%s' '{"budget_tokens":400000}' > "$proj/.agents/context-budget.json"
seed_state "$home" "b3" '{"pct": 30, "window": 1000000, "input_tokens": 300000, "updated": @NOW@, "announced": 0}'
out=$(run_guard "$home" "$proj" "b3")
if printf '%s' "$out" | grep -q 'занято 75%' && printf '%s' "$out" | grep -q 'из 400k'; then
  pass "budget only (default thresholds): 75% announced at t1, budget shown as 'из 400k'"
else
  fail "budget with default thresholds" "out=$out"
fi
# Malformed budget -> window mode (same reading as no key).
proj=$(mktempdir); home=$(mktempdir); mkdir -p "$proj/.agents"
printf '%s' '{"thresholds":[20,40,70],"budget_tokens":"400k"}' > "$proj/.agents/context-budget.json"
seed_state "$home" "b4" '{"pct": 30, "window": 1000000, "input_tokens": 300000, "updated": @NOW@, "announced": 0}'
out=$(run_guard "$home" "$proj" "b4")
if printf '%s' "$out" | grep -q 'занято 30%' && ! printf '%s' "$out" | grep -q 'бюджет'; then
  pass "malformed budget_tokens (\"400k\") -> silently window mode (30%)"
else
  fail "malformed budget not rejected" "out=$out"
fi

# ===========================================================================
group "rate limits 5h/7d: announced once per step, survives a statusline rewrite"
# ===========================================================================
proj=$(mktempdir); home=$(mktempdir)
reset_at=$(( $(date +%s) + 7980 ))   # ~2hr 13m ahead
seed_state "$home" "l1" "{\"pct\": 10, \"window\": 1000000, \"input_tokens\": 100000, \"updated\": @NOW@, \"announced\": 0, \"five_pct\": 87, \"five_reset\": $reset_at, \"seven_pct\": 12, \"seven_reset\": null}"
out=$(run_guard "$home" "$proj" "l1")
if [ "$(guard_rc "$home")" -eq 0 ] && printf '%s' "$out" | grep -q 'Лимит 5h: 87 %' && printf '%s' "$out" | grep -q '85 %' && printf '%s' "$out" | grep -qE 'сброс через 2hr [0-9]+m'; then
  pass "five_pct 87 -> '[Лимит 5h: 87 %, порог 85 % …, сброс через 2hr Nm …]'"
else
  fail "5h limit announcement" "rc=$(guard_rc "$home") out=$out"
fi
out2=$(run_guard "$home" "$proj" "l1")
if [ "$(guard_rc "$home")" -eq 0 ] && [ -z "$out2" ]; then
  pass "second guard call, same state -> silent (announced_limits)"
else
  fail "repeat announcement" "out=$out2"
fi
# statusline rewrites the state file in between (it owns pct/window/limits) —
# the guard-owned announced_limits must survive exactly like `announced`.
run_statusline "$home" "$proj" "l1" 87 "$reset_at"
al=$(state_field "$home/.claude/context-state/l1.json" announced_limits)
out3=$(run_guard "$home" "$proj" "l1")
if [ -z "$out3" ] && [ -n "$al" ]; then
  pass "statusline rewrite in between keeps announced_limits ($al) -> guard still silent"
else
  fail "announced_limits lost across a statusline rewrite" "announced_limits=${al:-<missing>} out=$out3"
fi
# 7d limit, warn step (85 <= 90 < 95) mentions the stop threshold 95 %.
seed_state "$home" "l2" "{\"pct\": 10, \"window\": 1000000, \"input_tokens\": 100000, \"updated\": @NOW@, \"announced\": 0, \"five_pct\": 5, \"five_reset\": null, \"seven_pct\": 90, \"seven_reset\": $reset_at}"
out=$(run_guard "$home" "$proj" "l2")
if printf '%s' "$out" | grep -q 'Лимит 7d: 90 %' && printf '%s' "$out" | grep -q '95 %' && ! printf '%s' "$out" | grep -q 'Лимит 5h'; then
  pass "seven_pct 90 -> 7d warn step names 95 %, 5h at 5 % stays quiet"
else
  fail "7d limit announcement" "out=$out"
fi
# 5h at 72 -> warn step (mentions 85 %); then 87 -> stop step announced again (new step).
seed_state "$home" "l3" "{\"pct\": 10, \"window\": 1000000, \"input_tokens\": 100000, \"updated\": @NOW@, \"announced\": 0, \"five_pct\": 72.5, \"five_reset\": $reset_at, \"seven_pct\": null, \"seven_reset\": null}"
out=$(run_guard "$home" "$proj" "l3")
al=$(state_field "$home/.claude/context-state/l3.json" announced_limits)
seed_state "$home" "l3" "{\"pct\": 10, \"window\": 1000000, \"input_tokens\": 100000, \"updated\": @NOW@, \"announced\": 0, \"five_pct\": 87, \"five_reset\": $reset_at, \"seven_pct\": null, \"seven_reset\": null, \"announced_limits\": $al}"
out2=$(run_guard "$home" "$proj" "l3")
if printf '%s' "$out" | grep -q 'Лимит 5h: 72 %' && printf '%s' "$out" | grep -q 'не начинать выше 85 %' && printf '%s' "$out2" | grep -q 'не запускай новую волну'; then
  pass "72.5 -> warn step (int-truncated '72 %'); 87 after that -> stop step is a NEW announcement"
else
  fail "step escalation" "out=$out out2=$out2 al=$al"
fi

# ===========================================================================
group "statusline.sh writes five_pct/five_reset/seven_pct/seven_reset into state"
# ===========================================================================
proj=$(mktempdir); home=$(mktempdir)
reset_at=$(( $(date +%s) + 3600 ))
run_statusline "$home" "$proj" "s1" 87 "$reset_at"; rc=$?
sf="$home/.claude/context-state/s1.json"
if [ "$rc" -eq 0 ] && [ "$(state_field "$sf" five_pct)" = "87" ] && [ "$(state_field "$sf" five_reset)" = "$reset_at" ] && [ "$(state_field "$sf" seven_pct)" = "12" ]; then
  pass "rate_limits.five_hour.used_percentage 87 -> state has \"five_pct\": 87 (+ reset epoch, seven_pct)"
else
  fail "statusline state fields" "rc=$rc state=$(cat "$sf" 2>/dev/null)"
fi
# No rate_limits in the payload -> the four fields are null, not absent/garbage.
printf '{"session_id":"s2","context_window":{"used_percentage":30,"context_window_size":1000000,"total_input_tokens":300000},"cwd":"%s"}' "$proj" \
  | HOME="$home" PF_STATUSLINE_CONFIG=/nonexistent-guard-cases-cfg.json CONTEXT_HOOKS_ORCA_STATUSLINE=/nonexistent-orca.sh "$BASH_BIN" "$STATUSLINE" >/dev/null 2>&1
if [ "$(state_field "$home/.claude/context-state/s2.json" five_pct)" = "null" ]; then
  pass "payload without rate_limits -> \"five_pct\": null"
else
  fail "null limits" "state=$(cat "$home/.claude/context-state/s2.json" 2>/dev/null)"
fi
# budget_tokens in the project -> two indicators: window '300k/1.0M (30%)' + 'бюджет 75%/400k'.
# Owner decision 2026-09-20 00:23 (replaces 19.09): the bar, its colour and the
# state `pct` follow the WINDOW (30 % -> green at the default 60/80), the budget
# percent is plain (dim) text — the guard alone keeps announcing against the
# budget (it recomputes from tokens; see context-guard.sh «Budget mode»).
mkdir -p "$proj/.agents"; printf '%s' '{"budget_tokens":400000}' > "$proj/.agents/context-budget.json"
sl_out=$(printf '{"session_id":"s3","context_window":{"used_percentage":30,"context_window_size":1000000,"total_input_tokens":300000},"cwd":"%s","workspace":{"current_dir":"%s"}}' "$proj" "$proj" \
  | HOME="$home" PF_STATUSLINE_CONFIG=/nonexistent-guard-cases-cfg.json CONTEXT_HOOKS_ORCA_STATUSLINE=/nonexistent-orca.sh "$BASH_BIN" "$STATUSLINE" 2>/dev/null)
sl_plain=$(printf '%s' "$sl_out" | sed $'s/\033\[[0-9;]*m//g')
if printf '%s' "$sl_plain" | grep -q '300k/1.0M (30%) · бюджет 75%/400k' && printf '%s' "$sl_out" | grep -q $'\033\[32m30%' && ! printf '%s' "$sl_out" | grep -q $'\033\[3[13]m' && [ "$(state_field "$home/.claude/context-state/s3.json" pct)" = "30" ]; then
  pass "budget_tokens 400000: line shows '300k/1.0M (30%) · бюджет 75%/400k', window 30% green, budget as text, state pct=30 (window)"
else
  fail "statusline budget rendering" "out=$sl_out state=$(cat "$home/.claude/context-state/s3.json" 2>/dev/null)"
fi
# The same 300k against a 200k budget (150 %): the window bar stays green, the
# budget text says 150% — the bar never reddens from the budget alone.
printf '%s' '{"budget_tokens":200000}' > "$proj/.agents/context-budget.json"
sl_out=$(printf '{"session_id":"s3b","context_window":{"used_percentage":30,"context_window_size":1000000,"total_input_tokens":300000},"cwd":"%s","workspace":{"current_dir":"%s"}}' "$proj" "$proj" \
  | HOME="$home" PF_STATUSLINE_CONFIG=/nonexistent-guard-cases-cfg.json CONTEXT_HOOKS_ORCA_STATUSLINE=/nonexistent-orca.sh "$BASH_BIN" "$STATUSLINE" 2>/dev/null)
sl_plain=$(printf '%s' "$sl_out" | sed $'s/\033\[[0-9;]*m//g')
if printf '%s' "$sl_plain" | grep -q 'бюджет 150%/200k' && printf '%s' "$sl_out" | grep -q $'\033\[32m30%' && ! printf '%s' "$sl_out" | grep -q $'\033\[31m'; then
  pass "budget_tokens 200000 (150 % spent): bar/colour still from the window (green 30%), 'бюджет 150%/200k' as text"
else
  fail "budget overrun must not colour the window bar" "out=$sl_out"
fi

# ===========================================================================
group "advisor usage spike (emwoody f797418f, 2026-09-16 12:45): 51% must not read as 100%"
# ===========================================================================
# The fixture is transcript lines 2994–3003 stripped to service fields: the
# honest turn (515 357 tokens) followed by an advisor turn whose top-level
# usage sums two main-model iterations (1 033 942). statusline had already
# written pct=100 / input_tokens=1033942 into state (the harness reports the
# same top-level sum), so the guard must recognise the spike from the
# transcript and read the last `type: message` iteration instead.
proj=$(mktempdir); home=$(mktempdir)
seed_state "$home" "spike" '{"pct": 100, "window": 1000000, "input_tokens": 1033942, "updated": @NOW@, "announced": 0}'
out=$(run_guard "$home" "$proj" "spike" "$FIXTURE")
if [ "$(guard_rc "$home")" -eq 0 ] && [ -z "$out" ]; then
  pass "state 100%/1033942 + advisor fixture -> guard silent (real context 51% < t1)"
else
  fail "advisor spike announced as a real threshold" "rc=$(guard_rc "$home") out=$out"
fi
# Fallback path (stale state): same fixture, guard estimates from the transcript.
seed_state "$home" "spike2" '{"pct": 100, "window": 1000000, "input_tokens": 1033942, "updated": 1000, "announced": 0}'
out=$(run_guard "$home" "$proj" "spike2" "$FIXTURE")
if [ "$(guard_rc "$home")" -eq 0 ] && [ -z "$out" ] && [ "$(state_field "$home/.claude/context-state/spike2.json" pct)" = "100" ]; then
  pass "stale state (fallback by transcript) + advisor fixture -> silent, state untouched"
else
  fail "fallback path still trusts the doubled usage" "rc=$(guard_rc "$home") out=$out state=$(cat "$home/.claude/context-state/spike2.json")"
fi
# Negative control: the same numbers WITHOUT iterations (an honest 1.03M turn)
# must still be announced — the filter is specific to multi-iteration usage.
ctrl=$(mktempdir)/honest.jsonl
python3 - "$FIXTURE" "$ctrl" <<'EOF'
import json, sys
with open(sys.argv[1]) as f, open(sys.argv[2], "w") as g:
    for line in f:
        d = json.loads(line)
        u = (d.get("message") or {}).get("usage")
        if u: u.pop("iterations", None)
        g.write(json.dumps(d, separators=(",", ":")) + "\n")
EOF
seed_state "$home" "ctrl" '{"pct": 100, "window": 1000000, "input_tokens": 1033942, "updated": @NOW@, "announced": 0}'
out=$(run_guard "$home" "$proj" "ctrl" "$ctrl")
if printf '%s' "$out" | grep -q 'занято 100%'; then
  pass "negative control: same usage without iterations -> 100% announced (filter is specific)"
else
  fail "negative control: honest 100% was suppressed" "out=$out"
fi
# With a budget the corrected reading (last main-model iteration: 2 + 2278 +
# 515 830 = 518 110 tokens) is 518k/400k = 129 % -> zone 3 of the budget.
mkdir -p "$proj/.agents"; printf '%s' '{"budget_tokens":400000}' > "$proj/.agents/context-budget.json"
seed_state "$home" "spike3" '{"pct": 100, "window": 1000000, "input_tokens": 1033942, "updated": @NOW@, "announced": 0}'
out=$(run_guard "$home" "$proj" "spike3" "$FIXTURE")
if printf '%s' "$out" | grep -q 'занято 129% бюджета'; then
  pass "spike + budget 400000 -> corrected 518k reads as 129% of budget (not 258%)"
else
  fail "budget + spike" "out=$out"
fi

# A usage line cut by `tail -c 200000`: the last turn wrote a >200 KB tool
# result, the state is stale (>300 s), so the fallback must still read the
# honest numbers that survive at the END of the cut line — not 0 (which would
# silently reset `announced`).
proj=$(mktempdir); home=$(mktempdir)   # fresh project: no budget from the case above
big=$(mktempdir)/big.jsonl
python3 - "$big" <<'EOF'
import json, sys
row = {"type": "assistant", "message": {"id": "msg_big", "role": "assistant",
       "content": [{"type": "text", "text": "x" * 250000}],
       "usage": {"input_tokens": 2, "cache_creation_input_tokens": 998, "cache_read_input_tokens": 849000}}}
with open(sys.argv[1], "w") as g:
    g.write(json.dumps(row, separators=(",", ":")) + "\n")
EOF
seed_state "$home" "big" '{"pct": 10, "window": 1000000, "input_tokens": 100000, "updated": 1000, "announced": 0}'
out=$(run_guard "$home" "$proj" "big" "$big")
if printf '%s' "$out" | grep -q 'занято 85%' && [ "$(state_field "$home/.claude/context-state/big.json" input_tokens)" = "850000" ]; then
  pass "usage line cut by tail -c (250 KB content): fallback still reads 850000 tokens -> 85%"
else
  fail "cut usage line read as 0" "out=$out state=$(cat "$home/.claude/context-state/big.json" 2>/dev/null)"
fi

# ===========================================================================
group "compatibility: old state (5 fields) and broken state never block the session"
# ===========================================================================
proj=$(mktempdir); home=$(mktempdir)
seed_state "$home" "old" '{"pct": 85, "window": 200000, "input_tokens": 170000, "updated": @NOW@, "announced": 0}'
out=$(run_guard "$home" "$proj" "old")
sf="$home/.claude/context-state/old.json"
if [ "$(guard_rc "$home")" -eq 0 ] && printf '%s' "$out" | grep -q 'занято 85%' && [ "$(state_field "$sf" announced)" = "80" ] && [ "$(state_field "$sf" five_pct)" = "null" ]; then
  pass "old 5-field state: read, zone 2 announced, rewritten with the new fields as null"
else
  fail "old state compatibility" "rc=$(guard_rc "$home") out=$out state=$(cat "$sf" 2>/dev/null)"
fi
mkdir -p "$home/.claude/context-state"; printf 'not json at all {{{' > "$home/.claude/context-state/broken.json"
out=$(run_guard "$home" "$proj" "broken")
if [ "$(guard_rc "$home")" -eq 0 ]; then
  pass "garbage state file -> rc=0 (session not blocked)"
else
  fail "garbage state crashed the hook" "rc=$(guard_rc "$home") out=$out"
fi
seed_state "$home" "junk" '{"pct": 10, "window": 1000000, "input_tokens": 100000, "updated": @NOW@, "announced": 0, "five_pct": "lots", "five_reset": "soon", "seven_pct": [1], "announced_limits": 42}'
out=$(run_guard "$home" "$proj" "junk")
if [ "$(guard_rc "$home")" -eq 0 ] && [ -z "$out" ]; then
  pass "junk limit fields (string/array/number) -> rc=0, nothing announced"
else
  fail "junk limit fields" "rc=$(guard_rc "$home") out=$out"
fi

# ===========================================================================
group "precompact.sh logs whether the guard had announced t2"
# ===========================================================================
proj=$(mktempdir); home=$(mktempdir); mkdir -p "$proj/.agents"
seed_state "$home" "pc1" '{"pct": 85, "window": 1000000, "input_tokens": 850000, "updated": @NOW@, "announced": 80}'
printf '{"session_id":"pc1","trigger":"auto","cwd":"%s","transcript_path":"/nonexistent.jsonl"}' "$proj" \
  | HOME="$home" "$BASH_BIN" "$PRECOMPACT" >/dev/null 2>&1
if grep -q 'pc1 auto .* OK .* guard announced t2: yes (announced=80)' "$home/.claude/context-state/compacts.log" 2>/dev/null; then
  pass "announced=80 (t2 default) -> 'guard announced t2: yes (announced=80)'"
else
  fail "precompact t2 field (yes)" "log=$(cat "$home/.claude/context-state/compacts.log" 2>/dev/null)"
fi
seed_state "$home" "pc2" '{"pct": 65, "window": 1000000, "input_tokens": 650000, "updated": @NOW@, "announced": 60}'
printf '{"session_id":"pc2","trigger":"auto","cwd":"%s","transcript_path":"/nonexistent.jsonl"}' "$proj" \
  | HOME="$home" "$BASH_BIN" "$PRECOMPACT" >/dev/null 2>&1
if grep -q 'pc2 auto .* OK .* guard announced t2: no (announced=60)' "$home/.claude/context-state/compacts.log" 2>/dev/null; then
  pass "announced=60 -> 'guard announced t2: no (announced=60)'"
else
  fail "precompact t2 field (no)" "log=$(cat "$home/.claude/context-state/compacts.log" 2>/dev/null)"
fi
# Project override [30,40,50]: announced=40 IS t2 there.
printf '%s' '{"thresholds":[30,40,50]}' > "$proj/.agents/context-budget.json"
seed_state "$home" "pc3" '{"pct": 45, "window": 1000000, "input_tokens": 450000, "updated": @NOW@, "announced": 40}'
printf '{"session_id":"pc3","trigger":"auto","cwd":"%s","transcript_path":"/nonexistent.jsonl"}' "$proj" \
  | HOME="$home" "$BASH_BIN" "$PRECOMPACT" >/dev/null 2>&1
if grep -q 'pc3 auto .* OK .* guard announced t2: yes (announced=40)' "$home/.claude/context-state/compacts.log" 2>/dev/null; then
  pass "project thresholds [30,40,50], announced=40 -> yes (follows the project t2)"
else
  fail "precompact t2 field (project override)" "log=$(cat "$home/.claude/context-state/compacts.log" 2>/dev/null)"
fi

finish
