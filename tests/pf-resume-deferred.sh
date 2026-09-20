#!/usr/bin/env bash
# tests/pf-resume-deferred.sh — table-driven tests for the pf-resume step 2a
# decision logic (T-140), fix round 1 (reviewer + Codex findings, 2026-09-20).
#
# pf-resume has no executable script of its own — it is agent-interpreted
# prose. This suite checks two independent things about that prose against
# fixtures, mechanically:
#   (a) the exact phrase templates and the guard/recovery rules are present,
#       verbatim, in pf-resume/SKILL.md (a T-043 regression guard: a
#       rewording, a dropped guard, or a re-hardcoded job list goes red here
#       instead of surviving to the next live probe);
#   (b) an independent re-implementation of the DECISION TABLE (which branch
#       fires, given `now`/`deferred.after`/`deferred.approved`/`deferred.jobs`,
#       including the `after: None` guard and the `jobs: []` recovery from
#       registry table rows) matches, on each fixture, what the table in the
#       skill text promises.
# It does NOT run an agent; the agent's own behavior on these fixtures is a
# separate reviewer probe (pf-do step 5b, T-043).
#
# One command: `bash tests/pf-resume-deferred.sh`. "Now" is pinned so every
# «Сб 01:00»/«Сб 02:00» expectation is a golden string. Runs under bash 3.2
# (macOS /bin/bash): no ${var,,}, no associative arrays, no `paste`/`mapfile`.
set -uo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FIXTURES="$TESTS_DIR/fixtures/pf-resume"
SKILL_MD="$TESTS_DIR/../skills/pf-resume/SKILL.md"
[ -f "$SKILL_MD" ] || { echo "cannot find SUT text at $SKILL_MD"; exit 90; }

NOW=1789832220   # 2026-09-19 15:37 UTC (Sat) — matches fixtures' asked_at

PASS=0; FAIL=0; FAILED=""
pass() { PASS=$((PASS + 1)); echo "PASS  $1"; }
fail() { FAIL=$((FAIL + 1)); echo "FAIL  $1"; [ -n "${2:-}" ] && echo "      $2"; FAILED="$FAILED
  - $1"; }
group() { echo; echo "=== $1 ==="; }

echo "pf-resume-deferred.sh test suite"
echo "SUT text: $SKILL_MD"

# --- harness: pull the `deferred: {...}` line out of a fixture and read one field ---
# The block always has exactly 6 keys (after, after_human, jobs, approved,
# asked_at, answer) — the producer's own bookkeeping (verbatim answer, plan
# tracking id) prints as separate lines above it, never inside (T-140 fix
# round 1, reviewer 🟡-1).
deferred_line() {
  grep -m1 '^deferred: {' "$1"
}

field_num() {  # unquoted field, e.g. after (may be an integer or "None"), approved
  local line="$1" key="$2"
  echo "$line" | sed -n "s/.*${key}: \\([a-zA-Z0-9]*\\).*/\\1/p"
}

field_str() {  # quoted string field, e.g. after_human, asked_at
  local line="$1" key="$2"
  echo "$line" | sed -n "s/.*${key}: \"\\([^\"]*\\)\".*/\\1/p"
}

field_jobs() {  # bracket list field, e.g. jobs: [C, D] or jobs: []
  local line="$1"
  echo "$line" | sed -n 's/.*jobs: \[\([^]]*\)\].*/\1/p'
}

# recover_jobs <fixture> <after_human> — Codex P2: when `deferred.jobs` is
# empty, pf-resume must recover the letters from this registry's table rows
# carrying the status «отложено до <after_human>» (pf-auto step 2 row
# format), not invent or skip them. No bash 3.2 arrays-of-lines needed: build
# the joined string directly.
recover_jobs() {
  local fx="$1" after_human="$2"
  local letters="" tok
  while IFS= read -r tok; do
    [ -z "$tok" ] && continue
    if [ -z "$letters" ]; then letters="$tok"; else letters="$letters, $tok"; fi
  done <<TOKENS
$(grep -F "отложено до ${after_human}" "$fx" | sed -n 's/^| *\([A-Za-zА-Яа-я]*\).*/\1/p')
TOKENS
  echo "$letters"
}

# --- harness: assert exact phrase/guard templates are present verbatim ---
check_template_present() {
  local label="$1" needle="$2"
  if grep -qF "$needle" "$SKILL_MD"; then
    pass "template present: $label"
  else
    fail "template present: $label" "not found verbatim in $SKILL_MD: $needle"
  fi
}

group "SKILL.md carries the exact phrase/guard templates (T-043 regression guard)"
check_template_present "wait"                'отложено до `<deferred.after_human>`, побудка поставлена'
check_template_present "start-now"           'Продолжаю: отложенный план (deferred, approved `<deferred.asked_at>`): задания `<deferred.jobs>`'
check_template_present "ask-human"           'Срок отложенного плана наступил (`<deferred.after_human>`). Запустить задания `<deferred.jobs>`? [да/нет]'
check_template_present "after-none guard"    'Отложенный план без известного срока (задания `<jobs>`) — запустить сейчас, подождать или отменить? [сейчас/подождать/отменить]'
check_template_present "jobs-empty guard"    'Отложенный план пуст и не восстановить по реестру — что делать?'
check_template_present "executed marker"     ', executed: "<now, YYYY-MM-DD HH:MM>"'
check_template_present "6-key block"         '`deferred: {after, after_human, jobs, approved, asked_at, answer}`'

group "SKILL.md fix pass 2026-09-20 (Fable 🟡-1/🟡-3/💭-g): executed rule, «да» on the false row, approved=false fork, step 2b pause"
check_template_present "executed rule: a marked block is «not found»"  'A `deferred:` line that carries `executed:`'
check_template_present "executed rule: start nothing, ask nothing"       'treat it exactly as «not found» — start nothing, ask nothing'
check_template_present "false row: «да» acts like the approved row"      '«да» → proceed exactly as the `approved: true` row'
check_template_present "not-due prompt: approved=false fork"             'deferred.approved=false → спроси «Срок отложенного плана наступил — запустить задания `<deferred.jobs>`? [да/нет]», сам не стартуй'
check_template_present "2b: the pause carrier line"                      '«пауза 5ч: N %, сброс чч:мм (задание X: …)»'
check_template_present "2b: the paused row status"                       '«пауза 5ч до чч:мм»'
check_template_present "2b: re-run the step 1b check, the script decides" 'bash "$PB" --job X --running <N> [--stage reviewer]'
check_template_present "2b: (ревью) mark → --stage reviewer"             '`--stage reviewer` exactly when the row or line carries «(ревью)»'
check_template_present "2b: no --yes-until carry-over"                   '`--yes-until` is not passed (its window is gone with the session)'
check_template_present "2b: START phrase (executor, step 3)"              '«Пауза 5ч снята (задание X, исполнитель): <строка скрипта> — продолжаю по шагу 3»'
check_template_present "2b: START phrase (reviewer, step 4)"              '«Пауза 5ч снята (задание X, ревью): <строка скрипта> — продолжаю по шагу 4»'
check_template_present "2b: PAUSE phrase"                                '«Пауза 5ч (задание X, исполнитель|ревью) продолжается: побудка поставлена на <wake at_human>»'
check_template_present "2b: ASK phrase"                                  '«Пауза 5ч (задание X, исполнитель|ревью): оценка не калибрована — спрашиваю»'

group "SKILL.md regression: no hardcoded example job list in the wake-up prompt (Codex P1)"
if grep -qF 'запусти задания C, D по шагу 3' "$SKILL_MD"; then
  fail "no hardcoded C,D in wake-up prompt" "found the old literal example list — the wake-up prompt must interpolate <deferred.jobs>"
else
  pass "no hardcoded C,D in wake-up prompt"
fi

group "SKILL.md regression: no 8-key deferred block anywhere (reviewer 🟡-1)"
if grep -qE 'answer_raw|plan_id' "$SKILL_MD"; then
  fail "no answer_raw/plan_id in the deferred description" "found — the block is 6 keys only, those two are separate producer lines"
else
  pass "no answer_raw/plan_id in the deferred description"
fi

# --- harness: structural row check (P3) — each branch's action cell must
# carry the markers that make it THAT branch, not a neighbor's. Catches a
# swap of actions between table rows, which a phrase-existence grep alone
# would miss (the phrases would still all be present in the file, just
# reachable from the wrong condition).
group "SKILL.md table rows: each branch's action carries its own markers, not a neighbor's (P3)"
ROW_NOTDUE="$(grep -n '| not due |' "$SKILL_MD" | head -1)"
ROW_TRUE="$(grep -n '| `true` ' "$SKILL_MD" | head -1)"
ROW_FALSE="$(grep -n 'missing/`false`' "$SKILL_MD" | head -1)"

check_row() {
  local label="$1" row="$2" must_have="$3" must_not_have="$4"
  if [ -z "$row" ]; then
    fail "$label: row found" "no table row matched in $SKILL_MD"
    return
  fi
  local ok=1
  if ! echo "$row" | grep -qF "$must_have"; then
    fail "$label: has '$must_have'" "row: $row"
    ok=0
  fi
  if [ -n "$must_not_have" ] && echo "$row" | grep -qF "$must_not_have"; then
    fail "$label: lacks '$must_not_have'" "row: $row"
    ok=0
  fi
  [ "$ok" = 1 ] && pass "$label"
}

check_row "not-due row sets CronCreate, not the start-now phrase" "$ROW_NOTDUE" "CronCreate" "Продолжаю: отложенный план"
check_row "approved=true row starts now and marks executed"      "$ROW_TRUE"   "executed"   "CronCreate"
check_row "approved=false row asks, never starts"                "$ROW_FALSE"  "Срок отложенного плана наступил" "CronCreate"

if [ -n "$ROW_NOTDUE" ] && [ -n "$ROW_TRUE" ] && [ -n "$ROW_FALSE" ]; then
  ln_notdue="${ROW_NOTDUE%%:*}"; ln_true="${ROW_TRUE%%:*}"; ln_false="${ROW_FALSE%%:*}"
  if [ "$ln_notdue" -lt "$ln_true" ] && [ "$ln_true" -lt "$ln_false" ]; then
    pass "table row order: not-due, then approved=true, then approved=false"
  else
    fail "table row order: not-due, then approved=true, then approved=false" "lines: $ln_notdue, $ln_true, $ln_false"
  fi
fi

# reviewer control question 2 (2026-09-20): an 8-day-old HANDOFF with
# `approved: true` and an overdue `after` must stop at step 3's staleness
# check BEFORE the approved=true row's autostart — prove it by line order:
# the staleness-check sentence must precede the approved=true row in the
# file, since pf-resume is agent-interpreted prose read top to bottom (there
# is no executable branch order to assert instead).
ROW_STALE_LN="$(grep -n "staleness check to the whole HANDOFF first" "$SKILL_MD" | head -1 | cut -d: -f1)"
if [ -n "$ROW_STALE_LN" ] && [ -n "$ROW_TRUE" ]; then
  ln_true="${ROW_TRUE%%:*}"
  if [ "$ROW_STALE_LN" -lt "$ln_true" ]; then
    pass "staleness check (step 3) is applied before the approved=true autostart row"
  else
    fail "staleness check (step 3) is applied before the approved=true autostart row" "staleness line $ROW_STALE_LN, approved=true row line $ln_true"
  fi
else
  fail "staleness check (step 3) is applied before the approved=true autostart row" "could not locate one of the two anchors in $SKILL_MD"
fi

# fix pass 2026-09-20: step 2b's own three-row table — each outcome row must
# carry ITS action markers (START continues by step 3/4, PAUSE re-arms the
# CronCreate and never continues, ASK asks) — same P3 logic as above.
group "SKILL.md step 2b table rows: START continues, PAUSE re-arms, ASK asks (P3)"
ROW_2B_START="$(grep -n '| `START` / `START-RESET-SOON` |' "$SKILL_MD" | head -1)"
ROW_2B_PAUSE="$(grep -n '| `PAUSE <epoch>` |' "$SKILL_MD" | head -1)"
ROW_2B_ASK="$(grep -n '| `ASK` |' "$SKILL_MD" | head -1)"
check_row "2b START row continues from step 3 (executor)"            "$ROW_2B_START" "from step 3 (executor)" "CronCreate"
check_row "2b START row continues from step 4 (reviewer)"            "$ROW_2B_START" "step 4 (reviewer, when \`--stage reviewer\`)" ""
check_row "2b PAUSE row re-arms the CronCreate, never continues"     "$ROW_2B_PAUSE" "CronCreate" "продолжаю по шагу"
check_row "2b ASK row asks verbatim, starts nothing"                 "$ROW_2B_ASK"   "start nothing until the answer" "продолжаю по шагу"
# The executed rule must be stated BEFORE the decision table (prose is read
# top to bottom): a reader reaching the approved=true row has already been
# told that a marked block is «not found».
ROW_EXEC_LN="$(grep -n 'A `deferred:` line that carries `executed:`' "$SKILL_MD" | head -1 | cut -d: -f1)"
if [ -n "$ROW_EXEC_LN" ] && [ -n "$ROW_TRUE" ] && [ "$ROW_EXEC_LN" -lt "${ROW_TRUE%%:*}" ]; then
  pass "executed rule is stated before the approved=true autostart row"
else
  fail "executed rule is stated before the approved=true autostart row" "executed rule line ${ROW_EXEC_LN:-none}, approved=true row line ${ROW_TRUE%%:*}"
fi

# decide <fixture-file> — prints "branch|phrase" for the scenario, mirroring
# pf-resume/SKILL.md step 2a's checks in order: staleness (not re-tested here,
# it is plain pf-resume step 3, unchanged by this ticket) → after:None guard →
# jobs:[] recovery → the three-row table.
decide() {
  local fx="$1"
  local line after after_human approved jobs asked_at
  line="$(deferred_line "$fx")"
  [ -n "$line" ] || { echo "no-deferred|"; return; }
  # fix pass 2026-09-20 (Fable 🟡-3): a block already marked `executed` is a
  # plan that has started — «not found»: no start, no question, no re-mark.
  case "$line" in *"executed:"*) echo "executed-skip|"; return ;; esac
  after="$(field_num "$line" after)"
  after_human="$(field_str "$line" after_human)"
  approved="$(field_num "$line" approved)"
  jobs="$(field_jobs "$line")"
  asked_at="$(field_str "$line" asked_at)"

  if [ -z "$after" ] || [ "$after" = "None" ]; then
    echo "ask-after-none|Отложенный план без известного срока (задания ${jobs}) — запустить сейчас, подождать или отменить? [сейчас/подождать/отменить]"
    return
  fi

  if [ -z "$jobs" ]; then
    local recovered
    recovered="$(recover_jobs "$fx" "$after_human")"
    if [ -z "$recovered" ]; then
      echo "ask-jobs-empty|Отложенный план пуст и не восстановить по реестру — что делать?"
      return
    fi
    jobs="$recovered"
  fi

  if [ "$NOW" -lt "$after" ]; then
    echo "wait|отложено до ${after_human}, побудка поставлена"
  elif [ "$approved" = "true" ]; then
    echo "start-now|Продолжаю: отложенный план (deferred, approved ${asked_at}): задания ${jobs}"
  else
    echo "ask-human|Срок отложенного плана наступил (${after_human}). Запустить задания ${jobs}? [да/нет]"
  fi
}

run_case() {
  local name="$1" fixture="$2" want_branch="$3" want_phrase="$4"
  local fx="$FIXTURES/$fixture"
  [ -f "$fx" ] || { fail "$name" "fixture missing: $fx"; return; }
  local got got_branch got_phrase
  got="$(decide "$fx")"
  got_branch="${got%%|*}"
  got_phrase="${got#*|}"
  if [ "$got_branch" != "$want_branch" ]; then
    fail "$name" "branch: want '$want_branch' got '$got_branch'"
    return
  fi
  if [ "$got_phrase" != "$want_phrase" ]; then
    fail "$name" "phrase: want '$want_phrase' got '$got_phrase'"
    return
  fi
  pass "$name ($got_branch)"
}

group "decision table (pf-resume/SKILL.md step 2a)"
run_case "просрочен + approved: true -> стартовать сам" \
  "handoff-overdue-approved.md" \
  "start-now" \
  "Продолжаю: отложенный план (deferred, approved 2026-09-19 15:37): задания C, D"

run_case "просрочен + approved: false -> спросить" \
  "handoff-overdue-not-approved.md" \
  "ask-human" \
  "Срок отложенного плана наступил (Сб 01:00). Запустить задания C, D? [да/нет]"

run_case "не просрочен -> ждать и переставить побудку" \
  "handoff-not-due.md" \
  "wait" \
  "отложено до Сб 02:00, побудка поставлена"

group "guards (Codex P2 fix round 1)"
run_case "after: None -> спросить (не гадать дату)" \
  "handoff-after-none.md" \
  "ask-after-none" \
  "Отложенный план без известного срока (задания F) — запустить сейчас, подождать или отменить? [сейчас/подождать/отменить]"

run_case "jobs: [] + строки «отложено до …» в реестре -> восстановить и стартовать" \
  "handoff-jobs-empty-recoverable.md" \
  "start-now" \
  "Продолжаю: отложенный план (deferred, approved 2026-09-19 15:37): задания C, D"

run_case "jobs: [] без строк в реестре -> спросить" \
  "handoff-jobs-empty-unrecoverable.md" \
  "ask-jobs-empty" \
  "Отложенный план пуст и не восстановить по реестру — что делать?"

group "executed marker (fix pass 2026-09-20, Fable 🟡-3): a started plan is never re-offered"
run_case "deferred с executed: -> как «не найден» (не стартовать, не спрашивать)" \
  "handoff-executed.md" \
  "executed-skip" \
  ""

# decide_pause <fixture-file> — prints "job|stage" for step 2b, mirroring the
# skill's carrier rules: a row «пауза 5ч до чч:мм» (and/or the line «пауза
# 5ч: …(задание X: …)») names the job; the «(ревью)» mark on either selects
# `--stage reviewer`. No carrier -> "none|". The чч:мм is NOT read: the skill
# re-runs plan-budget.sh --job and lets the script decide.
decide_pause() {
  local fx="$1" row job stage="executor" line
  row="$(grep -m1 '^| .* | пауза 5ч до ' "$fx")"
  line="$(grep -m1 '^пауза 5ч: ' "$fx")"
  [ -n "$row" ] || [ -n "$line" ] || { echo "none|"; return; }
  if [ -n "$row" ]; then
    job="$(printf '%s' "$row" | sed -n 's/^| *\([A-Za-z0-9-]*\).*/\1/p')"
  else
    job="$(printf '%s' "$line" | sed -n 's/.*(задание \([A-Za-z0-9-]*\):.*/\1/p')"
  fi
  case "$row$line" in *"(ревью)"*) stage="reviewer" ;; esac
  echo "${job}|${stage}"
}
run_pause_case() {
  local name="$1" fixture="$2" want="$3" fx="$FIXTURES/$2" got
  [ -f "$fx" ] || { fail "$name" "fixture missing: $fx"; return; }
  got="$(decide_pause "$fx")"
  if [ "$got" = "$want" ]; then pass "$name ($got)"; else fail "$name" "want '$want' got '$got'"; fi
}
group "step 2b 5h pause (fix pass 2026-09-20, Fable 🟡-1/🟡-2): carrier found, job and stage read, no time parsing"
run_pause_case "пауза перед исполнителем -> --job E, stage executor (шаг 3)"        "handoff-pause-5h.md"        "E|executor"
run_pause_case "пауза перед ревьюером (ASK: нет)(ревью) -> --job F --stage reviewer (шаг 4)" "handoff-pause-5h-review.md" "F|reviewer"
run_pause_case "deferred без паузы -> носителя нет, шаг 2b пропущен"                  "handoff-overdue-approved.md" "none|"
run_pause_case "пауза без deferred: шаг 2a ничего не находит"                         "handoff-pause-5h.md" "E|executor"
if [ "$(decide "$FIXTURES/handoff-pause-5h.md")" = "no-deferred|" ]; then
  pass "pause fixture carries no deferred block (a pause is not a deferred plan)"
else
  fail "pause fixture carries no deferred block" "$(decide "$FIXTURES/handoff-pause-5h.md")"
fi

echo
echo "----------------------------------------"
echo "PASS: $PASS  FAIL: $FAIL"
if [ "$FAIL" -gt 0 ]; then
  echo "Failed cases:$FAILED"
  exit 1
fi
exit 0
