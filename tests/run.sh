#!/usr/bin/env bash
# tests/run.sh — one-command test suite for the pf-handoff distribution
# (T-016, F-14). Everything here runs against THIS repo's own files
# (hooks/, skills/) — never the _tools canon. Unlike pf-workflow's sibling
# suite, nothing here is expected to be red: this repo's hooks/*.sh have no
# pending canon fix that changes observable behavior (checked by hand before
# writing this file — F-20's PF_EFFECTIVE_HOME rename is internal-only, see
# journal). `RESULT: GREEN` here means exactly that: everything passed.
#
# Bash 3.2 compatible (macOS system bash floor, same constraint as every
# other script in this family): no associative arrays, no ${var,,}, no
# mapfile, no $BASHPID.
set -uo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$TESTS_DIR/.." && pwd)"
HOOKS_DIR="$ROOT/hooks"
BASH_BIN="$(command -v bash)"
FULL_PATH="$PATH"

PASS=0
FAIL=0
FAIL_LABELS=()
CURRENT_GROUP=""
GROUP_PASS=0
GROUP_FAIL=0
GROUP_SUMMARY=()

group() {
  if [ -n "$CURRENT_GROUP" ]; then
    GROUP_SUMMARY+=("$CURRENT_GROUP: $GROUP_PASS/$((GROUP_PASS + GROUP_FAIL))")
  fi
  CURRENT_GROUP="$1"; GROUP_PASS=0; GROUP_FAIL=0
  echo; echo "=== $1 ==="
}
pass() { PASS=$((PASS + 1)); GROUP_PASS=$((GROUP_PASS + 1)); echo "PASS  $1"; }
fail() {
  FAIL=$((FAIL + 1)); GROUP_FAIL=$((GROUP_FAIL + 1))
  echo "FAIL  $1"; [ -n "${2:-}" ] && echo "      $2"
  FAIL_LABELS+=("[$CURRENT_GROUP] $1")
}

echo "pf-handoff test suite"
echo "root: $ROOT"
echo "bash: $BASH_BIN ($("$BASH_BIN" --version | head -1))"

CLEANUP_DIRS=()
cleanup() {
  local d
  for d in "${CLEANUP_DIRS[@]+"${CLEANUP_DIRS[@]}"}"; do [ -n "$d" ] && [ -d "$d" ] && rm -rf "$d"; done
}
trap cleanup EXIT

# Portable temp helpers: GNU mktemp (Linux, incl. ubuntu-latest — the CI
# runner this suite ships for) rejects `-t <prefix>` unless <prefix> itself
# contains literal X's ("too few X's in template"); BSD mktemp (macOS, this
# suite's other target) accepts a bare prefix and appends randomness itself.
# An explicit template with X's is accepted, identically, by both. Verified
# on macOS and in `ubuntu:24.04` (docker) before relying on it everywhere.
pf_mktemp_file() { mktemp "${TMPDIR:-/tmp}/$1.XXXXXXXX"; }
pf_mktemp_dir()  { mktemp -d "${TMPDIR:-/tmp}/$1.XXXXXXXX"; }

mktempdir() { local d; d=$(pf_mktemp_dir pfho-tests); CLEANUP_DIRS+=("$d"); printf '%s' "$d"; }

# ===========================================================================
# --- reusable sweeps (parameterized by root, so the negative controls below
#     can point them at a mutated temp copy instead of the real repo) -------
# ===========================================================================

# find, not `git ls-files`: must also work against a temp copy with no .git.
list_sh_files() { find "$1" -name '*.sh' -not -path '*/.git/*' | sort; }

# bash_n_sweep <root> -> prints PASS/FAIL lines via the caller's pass/fail,
# returns 0 if every file is syntax-clean, 1 otherwise.
bash_n_sweep() {
  local root="$1" f bad=0 n=0 err
  err=$(pf_mktemp_file pfho-bashn-err)
  while IFS= read -r f; do
    [ -z "$f" ] && continue
    n=$((n + 1))
    if ! "$BASH_BIN" -n "$f" 2>"$err"; then
      echo "      bash -n: ${f#"$root"/}: $(cat "$err")"
      bad=1
    fi
  done < <(list_sh_files "$root")
  rm -f "$err"
  echo "$n files checked"
  return "$bad"
}

# Runs ShellCheck across every .sh file under <root>: 0 = clean or
# unavailable, 1 = findings (also printed to stdout by the caller).
shellcheck_sweep() {
  local root="$1" files=()
  command -v shellcheck >/dev/null 2>&1 || { echo "shellcheck not installed"; return 2; }
  while IFS= read -r f; do files+=("$f"); done < <(list_sh_files "$root")
  [ "${#files[@]}" -eq 0 ] && return 0
  shellcheck -S warning "${files[@]}"
}

group "bash -n (syntax) on every .sh file"
out=$(bash_n_sweep "$ROOT"); rc=$?
echo "$out" | tail -1
if [ "$rc" = 0 ]; then
  pass "bash -n clean on all files ($(echo "$out" | tail -1 | grep -oE '^[0-9]+'))"
else
  fail "bash -n found syntax error(s)" "$(echo "$out" | grep '^      ')"
fi

group "shellcheck -S warning on every .sh file"
sc_out=$(shellcheck_sweep "$ROOT" 2>&1); sc_rc=$?
case "$sc_rc" in
  0) pass "shellcheck clean on all files" ;;
  2) echo "SKIP  shellcheck not installed on this machine — install: brew install shellcheck" ;;
  *) fail "shellcheck found issue(s)" "$sc_out" ;;
esac

group "GitHub Actions workflow YAML is valid"
WF="$ROOT/.github/workflows/tests.yml"
if [ ! -f "$WF" ]; then
  fail "tests.yml not found at $WF"
else
  # Two independent sub-checks (strict-parse, actionlint) with separate
  # tools: neither's absence may swallow the other (T-017 fix round, 🔴 B).
  if ! command -v python3 >/dev/null 2>&1; then
    echo "SKIP  python3 not available — cannot strict-parse the workflow YAML"
  elif ! python3 -c "import yaml" >/dev/null 2>&1; then
    # python3 present, PyYAML missing: the stock python3 on ubuntu-24.04 and
    # on macOS's Command Line Tools both lack it. Previously this fell
    # through to the strict-parse below, which raised ModuleNotFoundError
    # and reported "tests.yml is not valid YAML" — blaming a valid file for
    # a missing third-party module, contradicting this exact SKIP contract.
    echo "SKIP  PyYAML not installed (python3 -c 'import yaml' failed) — cannot strict-parse the workflow YAML"
  else
    if err=$(python3 -c "import yaml,sys; yaml.safe_load(open(sys.argv[1], encoding='utf-8'))" "$WF" 2>&1); then
      pass "tests.yml parses as valid YAML"
    else
      fail "tests.yml is not valid YAML" "$err"
    fi
  fi
  if command -v actionlint >/dev/null 2>&1; then
    if out=$(actionlint "$WF" 2>&1); then pass "actionlint clean"; else fail "actionlint finding(s)" "$out"; fi
  else
    echo "SKIP  actionlint not installed on this machine (optional per acceptance criteria)"
  fi
fi

# ===========================================================================
group "threshold-parity.sh (statusline <-> context-guard zone/HOME parity)"
# ===========================================================================
tp_out=$("$BASH_BIN" "$TESTS_DIR/threshold-parity.sh" 2>&1); tp_rc=$?
echo "$tp_out"
if [ "$tp_rc" = 0 ] && printf '%s' "$tp_out" | grep -q '^RESULT: GREEN$'; then
  pass "threshold-parity.sh: RESULT GREEN"
else
  fail "threshold-parity.sh: not green (rc=$tp_rc)"
fi

# ===========================================================================
group "guard-cases.sh (T-111/T-031): budget_tokens, rate-limit announcements, advisor spike, autocheckpoint"
# ===========================================================================
gc_out=$("$BASH_BIN" "$TESTS_DIR/guard-cases.sh" 2>&1); gc_rc=$?
echo "$gc_out" | tail -4
if [ "$gc_rc" = 0 ] && printf '%s' "$gc_out" | grep -q '^RESULT: GREEN$'; then
  pass "guard-cases.sh: RESULT GREEN"
else
  fail "guard-cases.sh: not green (rc=$gc_rc)" "$(printf '%s' "$gc_out" | grep '^FAIL' | head -5)"
fi

# ===========================================================================
group "limits-hooks.sh (T-136): SessionStart «Лимиты:» line, statusline L: segment, cache TTL, rc gate"
# ===========================================================================
lh_tests="$TESTS_DIR/limits-hooks.sh"
if [ ! -f "$lh_tests" ]; then
  fail "limits-hooks.sh missing — the limits line/segment would ship untested (sync-from-tools.sh carries it since the 2026-09-20 fix pass)"
else
  lh_out=$("$BASH_BIN" "$lh_tests" 2>&1); lh_rc=$?
  echo "$lh_out" | tail -4
  if [ "$lh_rc" = 0 ] && printf '%s' "$lh_out" | grep -q '^RESULT: GREEN$'; then
    pass "limits-hooks.sh: RESULT GREEN"
  else
    fail "limits-hooks.sh: not green (rc=$lh_rc)" "$(printf '%s' "$lh_out" | grep '^FAIL' | head -5)"
  fi
fi

# ===========================================================================
group "pf-resume-deferred.sh (T-140): deferred plan + 5h pause decision table against HANDOFF fixtures"
# ===========================================================================
pr_tests="$TESTS_DIR/pf-resume-deferred.sh"
if [ ! -f "$pr_tests" ]; then
  fail "pf-resume-deferred.sh missing — pf-resume step 2a/2b would ship untested"
else
  pr_out=$("$BASH_BIN" "$pr_tests" 2>&1); pr_rc=$?
  echo "$pr_out" | tail -2
  if [ "$pr_rc" = 0 ] && printf '%s' "$pr_out" | grep -q 'FAIL: 0$'; then
    pass "pf-resume-deferred.sh: $(printf '%s' "$pr_out" | grep '^PASS:' | tail -1)"
  else
    fail "pf-resume-deferred.sh: not green (rc=$pr_rc)" "$(printf '%s' "$pr_out" | grep '^FAIL' | head -5)"
  fi
fi

# ===========================================================================
group "claims-check-probes.sh (T-030): write-claim matching, hostile battery"
# ===========================================================================
cc_probes="$TESTS_DIR/claims-check-probes.sh"
if [ ! -f "$cc_probes" ]; then
  fail "claims-check-probes.sh missing — claims-check.sh would ship untested"
else
  cc_out=$("$BASH_BIN" "$cc_probes" 2>&1); cc_rc=$?
  echo "$cc_out" | tail -3
  if [ "$cc_rc" = 0 ] && printf '%s' "$cc_out" | grep -q 'провалено 0$'; then
    pass "claims-check-probes.sh: $(printf '%s' "$cc_out" | tail -1)"
  else
    fail "claims-check-probes.sh: not green (rc=$cc_rc)" "$(printf '%s' "$cc_out" | grep '❌' | head -5)"
  fi
fi

# ===========================================================================
group "drift-check.sh level 1 (T-022, I-024): this repo vs a fresh sync-from-tools.sh"
# ===========================================================================
# Only meaningful in a dev clone under _tools/repos/pf-handoff, where the
# canon (skill-library/, context-hooks/) sits two levels up — never true for
# an end-user clone of this public repo, which has no _tools at all. Absent
# canon is a SKIP, not a FAIL: this repo's own suite must stay green for
# people who never heard of _tools (same contract as the other SKIP
# branches above).
DC_CANON="$ROOT/../../skill-library/tests/drift-check.sh"
if [ -f "$DC_CANON" ]; then
  # --repo-dir, not --repo: the checker must inspect THIS checkout ($ROOT),
# not guess $TOOLS/repos/<name> — in a worktree or symlinked layout those
# are different directories, and the suite would silently report on the
# wrong one (and stay green forever if the directory were renamed).
dc_out=$("$BASH_BIN" "$DC_CANON" --level 1 --repo-dir "$ROOT" 2>&1); dc_rc=$?
  echo "$dc_out"
  if [ "$dc_rc" = 0 ]; then
    pass "drift-check level 1: repo matches a fresh sync-from-tools.sh from canon"
  else
    fail "drift-check level 1 found drift between canon and this repo" "$dc_out"
  fi
else
  echo "SKIP  no _tools canon found at $DC_CANON — expected outside a _tools/repos dev clone"
fi

# ===========================================================================
group "non-blocking hooks never crash: garbage stdin x {jq-only, python3-only, neither} x env -u HOME"
# ===========================================================================
# Three curated PATH variants isolate which JSON reader branch actually ran
# (context-guard.sh and statusline.sh both branch on `command -v jq`) — a dev
# machine with jq installed would otherwise never exercise the python3-only
# branch at all.
#
# precompact.sh is NOT in this group any more, and that is a contract change,
# not a relaxation. It is the one hook allowed to stop something: since the
# compaction gate landed, "the snapshot was not written" must produce exit 2
# (documented as "blocks compaction") instead of a silent rc=0. Its own
# group below asserts the stricter behavior — blocked AND loud — plus the
# positive control that it stays out of the way when the snapshot succeeds.
# The three hooks left here still owe the old promise: never interfere.
BASE_TOOLS="bash cat date dirname mkdir sed grep tr printf mv rm mktemp head tail sort wc find"
mkminpath() {
  local d="$1"; shift
  mkdir -p "$d"
  local t src
  for t in $BASE_TOOLS; do
    src="$(PATH="$FULL_PATH" command -v "$t" 2>/dev/null)" || { echo "harness setup: '$t' not found" >&2; exit 90; }
    ln -sf "$src" "$d/$t"
  done
  for t in "$@"; do
    src="$(PATH="$FULL_PATH" command -v "$t" 2>/dev/null)" || { echo "harness setup: '$t' not found, cannot build this PATH variant" >&2; exit 90; }
    ln -sf "$src" "$d/$t"
  done
}
MP_JQ="$(mktempdir)"; mkminpath "$MP_JQ" jq
MP_PY="$(mktempdir)"; mkminpath "$MP_PY" python3
MP_NONE="$(mktempdir)"; mkminpath "$MP_NONE"

for variant_name in jq-only python3-only neither; do
  case "$variant_name" in
    jq-only) mp="$MP_JQ" ;;
    python3-only) mp="$MP_PY" ;;
    neither) mp="$MP_NONE" ;;
  esac
  for hook in statusline.sh context-guard.sh sessionstart.sh; do
    home_ok="$(mktempdir)"
    out=$(printf 'garbage \x00 not json { [' | PATH="$mp" HOME="$home_ok" "$mp/bash" "$HOOKS_DIR/$hook" 2>&1)
    rc=$?
    if [ "$rc" = 0 ] && [ -z "$out" ]; then
      pass "$hook ($variant_name, garbage stdin, HOME set) -> rc=0, silent"
    else
      fail "$hook ($variant_name, garbage stdin, HOME set) -> rc=$rc" "$out"
    fi

    home_nohome="$(mktempdir)"
    out=$(printf 'more garbage' | env -u HOME PATH="$mp" TMPDIR="$home_nohome" "$mp/bash" "$HOOKS_DIR/$hook" 2>&1)
    rc=$?
    if [ "$rc" = 0 ] && [ -z "$out" ]; then
      pass "$hook ($variant_name, garbage stdin, env -u HOME) -> rc=0, silent"
    else
      fail "$hook ($variant_name, garbage stdin, env -u HOME) -> rc=$rc" "$out"
    fi
  done
done

# ===========================================================================
group "precompact.sh gate: blocks loudly without a snapshot, stays out of the way with one"
# ===========================================================================
# The contract this group pins down (decided in T-033, documented in
# docs/context-rules.md "Automatic snapshot and the gate before compaction"):
#
#   * snapshot written        -> rc=0, silent, compaction proceeds;
#   * snapshot NOT written    -> rc=2 AND a human-readable reason on stderr.
#     Silence would be the failure this gate exists to prevent: compacting
#     while nothing was preserved, and looking exactly like success.
#
# Unparseable stdin lands in the second case on purpose. Without a JSON
# reader (or with a payload that isn't JSON) there is no session id, so
# there is nothing to name a snapshot file after — "could not check" is not
# "checked, clean", so it blocks. That is also why the `neither` PATH
# variant below blocks even on a perfectly valid payload: jq or python3 is
# effectively a requirement of the gate, and this test states it out loud
# rather than leaving it to be discovered on a bare machine.
BLOCK_MARK="COMPACTION STOPPED"
GOOD_PAYLOAD='{"session_id":"t033-gate","trigger":"manual","cwd":"","transcript_path":""}'

for variant_name in jq-only python3-only neither; do
  case "$variant_name" in
    jq-only) mp="$MP_JQ" ;;
    python3-only) mp="$MP_PY" ;;
    neither) mp="$MP_NONE" ;;
  esac

  # --- garbage stdin: no session id -> no snapshot -> blocked, loudly ------
  home_ok="$(mktempdir)"
  out=$(printf 'garbage \x00 not json { [' | PATH="$mp" HOME="$home_ok" "$mp/bash" "$HOOKS_DIR/precompact.sh" 2>&1)
  rc=$?
  case "$out" in *"$BLOCK_MARK"*) loud=1 ;; *) loud=0 ;; esac
  if [ "$rc" = 2 ] && [ "$loud" = 1 ]; then
    pass "precompact.sh ($variant_name, garbage stdin, HOME set) -> rc=2 + reason on stderr"
  else
    fail "precompact.sh ($variant_name, garbage stdin, HOME set) -> rc=$rc, loud=$loud" "$out"
  fi

  home_nohome="$(mktempdir)"
  out=$(printf 'more garbage' | env -u HOME PATH="$mp" TMPDIR="$home_nohome" "$mp/bash" "$HOOKS_DIR/precompact.sh" 2>&1)
  rc=$?
  case "$out" in *"$BLOCK_MARK"*) loud=1 ;; *) loud=0 ;; esac
  if [ "$rc" = 2 ] && [ "$loud" = 1 ]; then
    pass "precompact.sh ($variant_name, garbage stdin, env -u HOME) -> rc=2 + reason on stderr"
  else
    fail "precompact.sh ($variant_name, garbage stdin, env -u HOME) -> rc=$rc, loud=$loud" "$out"
  fi

  # --- valid payload, writable HOME ---------------------------------------
  # With a parser: the snapshot lands in the emergency directory (cwd is
  # empty, so the project path is skipped) and compaction goes ahead.
  # Without one: same block as garbage, and for the same honest reason.
  home_good="$(mktempdir)"
  out=$(printf '%s' "$GOOD_PAYLOAD" | PATH="$mp" HOME="$home_good" "$mp/bash" "$HOOKS_DIR/precompact.sh" 2>&1)
  rc=$?
  snap_dir="$home_good/.claude/context-state/handoff"
  snap_count=$(find "$snap_dir" -name '*t033-gate*.md' 2>/dev/null | wc -l | tr -d ' ')
  if [ "$variant_name" = neither ]; then
    case "$out" in *"$BLOCK_MARK"*) loud=1 ;; *) loud=0 ;; esac
    if [ "$rc" = 2 ] && [ "$loud" = 1 ] && [ "$snap_count" = 0 ]; then
      pass "precompact.sh (neither, valid payload) -> rc=2 + reason: no jq/python3 means no snapshot is possible"
    else
      fail "precompact.sh (neither, valid payload) -> rc=$rc, loud=$loud, snapshots=$snap_count" "$out"
    fi
  else
    if [ "$rc" = 0 ] && [ -z "$out" ] && [ "$snap_count" = 1 ]; then
      pass "precompact.sh ($variant_name, valid payload, writable HOME) -> rc=0, silent, snapshot written"
    else
      fail "precompact.sh ($variant_name, valid payload) -> rc=$rc, snapshots=$snap_count" "$out"
    fi
  fi
done

# --- negative control: the gate must go red when writing is impossible -----
# Nothing about the payload changes — only the writability of the one place
# the snapshot could land. If this stayed rc=0, the passes above would be
# proving nothing but "the hook exits 0 a lot".
home_ro="$(mktempdir)"
chmod 500 "$home_ro"
out=$(printf '%s' "$GOOD_PAYLOAD" | PATH="$MP_JQ" HOME="$home_ro" "$MP_JQ/bash" "$HOOKS_DIR/precompact.sh" 2>&1)
rc=$?
chmod 700 "$home_ro"
case "$out" in *"$BLOCK_MARK"*) loud=1 ;; *) loud=0 ;; esac
if [ "$rc" = 2 ] && [ "$loud" = 1 ]; then
  pass "negative control: same valid payload into a read-only HOME -> rc=2 + reason on stderr"
else
  fail "negative control: read-only HOME -> rc=$rc, loud=$loud" "$out"
fi

# --- empty stdin: allowed through, but never without a trace ---------------
# Decided in T-033's fix round: a zero-length payload is not a compaction
# event (the harness always sends JSON; the registration wrapper drains stdin
# without calling the hook when the script is unavailable), and blocking here
# would recreate the very wedge the /bin/sh registration caused on Debian.
# Silence, though, was the old bug: no snapshot AND no log line meant nobody
# could tell afterwards that the safety net had not fired.
home_empty="$(mktempdir)"
out=$(printf '' | PATH="$MP_JQ" HOME="$home_empty" "$MP_JQ/bash" "$HOOKS_DIR/precompact.sh" 2>&1)
rc=$?
log_line=$(grep -c 'SKIPPED-empty-stdin' "$home_empty/.claude/context-state/compacts.log" 2>/dev/null || true)
if [ "$rc" = 0 ] && [ -z "$out" ] && [ "${log_line:-0}" -ge 1 ]; then
  pass "precompact.sh (empty stdin) -> rc=0, silent, but SKIPPED-empty-stdin logged"
else
  fail "precompact.sh (empty stdin) -> rc=$rc, log lines=$log_line" "$out"
fi

# --- subagent session: no snapshot by design, and the log must say so ------
# `OK ?` used to be logged here — indistinguishable from "snapshot written".
home_sub="$(mktempdir)"
out=$(printf '{"session_id":"agent-t033","trigger":"auto","cwd":"","transcript_path":""}' \
  | PATH="$MP_JQ" HOME="$home_sub" "$MP_JQ/bash" "$HOOKS_DIR/precompact.sh" 2>&1)
rc=$?
sub_line=$(grep -c 'SKIPPED-subagent' "$home_sub/.claude/context-state/compacts.log" 2>/dev/null || true)
if [ "$rc" = 0 ] && [ "${sub_line:-0}" -ge 1 ]; then
  pass "precompact.sh (subagent session) -> rc=0 and logged as SKIPPED-subagent, not 'OK ?'"
else
  fail "precompact.sh (subagent session) -> rc=$rc, SKIPPED-subagent lines=$sub_line" "$out"
fi

# ===========================================================================
group "sessionstart.sh picks up a live HANDOFF even with no HOME in the environment (F-20)"
# ===========================================================================
# The garbage-stdin sweep above never reaches the $HOME lines: it exits early
# on `case "$source"`. So an unset HOME under `set -u` killed the script right
# where it mattered, the error was swallowed by the wrapper, and the outcome
# looked exactly like "no live cheat-sheets" — the silent loss F-20 fixed in
# the other three hooks and missed in this one.
ss_proj="$(mktempdir)"
mkdir -p "$ss_proj/.agents/runtime/handoff"
printf -- '---\nstatus: active\ntask: T-000\n---\n\n## State\nprobe\n' \
  > "$ss_proj/.agents/runtime/handoff/$(date +%Y-%m-%d)-probe.md"
ss_tmp="$(mktempdir)"
ss_payload="$(printf '{"source":"startup","cwd":"%s","session_id":"t033-ss"}' "$ss_proj")"
out=$(printf '%s' "$ss_payload" | env -u HOME TMPDIR="$ss_tmp" "$BASH_BIN" "$HOOKS_DIR/sessionstart.sh" 2>&1)
rc=$?
if [ "$rc" = 0 ] && printf '%s' "$out" | grep -q 'additionalContext' && printf '%s' "$out" | grep -q 'probe.md'; then
  pass "sessionstart.sh (env -u HOME, live HANDOFF) -> the cheat-sheet is still reported"
else
  fail "sessionstart.sh (env -u HOME) -> rc=$rc, no HANDOFF in output" "$out"
fi
out=$(printf '%s' "$ss_payload" | HOME="$ss_tmp" "$BASH_BIN" "$HOOKS_DIR/sessionstart.sh" 2>&1)
rc=$?
if [ "$rc" = 0 ] && printf '%s' "$out" | grep -q 'probe.md'; then
  pass "sessionstart.sh (HOME set, live HANDOFF) -> the cheat-sheet is reported"
else
  fail "sessionstart.sh (HOME set) -> rc=$rc, no HANDOFF in output" "$out"
fi

# ===========================================================================
group "sessionstart.sh warns when cwd is not a project (Р14/I-077)"
# ===========================================================================
# A session started from a stray or empty folder used to work in total
# silence: no AGENTS.md, no .agents/ -> nothing tells the agent that
# checkpoints and claims are about to land in the global ~/.claude folders
# instead of the project. Inside a live Claude Code session CLAUDE_PROJECT_DIR
# is set and the payload's cwd is ignored, so every probe here must run with
# `env -u CLAUDE_PROJECT_DIR` — same pattern the HOME probes above use for HOME.
ss_warn_home="$(mktempdir)"
ss_bare="$(mktempdir)"
ss_bare_payload="$(printf '{"source":"startup","cwd":"%s","session_id":"t132-ss"}' "$ss_bare")"
out=$(printf '%s' "$ss_bare_payload" | env -u CLAUDE_PROJECT_DIR HOME="$ss_warn_home" "$BASH_BIN" "$HOOKS_DIR/sessionstart.sh" 2>&1)
rc=$?
if [ "$rc" = 0 ] && printf '%s' "$out" | grep -q 'cwd не проект'; then
  pass "sessionstart.sh (empty cwd, no AGENTS.md/.agents) -> warns 'cwd не проект'"
else
  fail "sessionstart.sh (empty cwd) -> rc=$rc, no warning in output" "$out"
fi

ss_named="$(mktempdir)"
: > "$ss_named/AGENTS.md"
ss_named_payload="$(printf '{"source":"startup","cwd":"%s","session_id":"t132-ss2"}' "$ss_named")"
out=$(printf '%s' "$ss_named_payload" | env -u CLAUDE_PROJECT_DIR HOME="$ss_warn_home" "$BASH_BIN" "$HOOKS_DIR/sessionstart.sh" 2>&1)
rc=$?
if [ "$rc" = 0 ] && ! printf '%s' "$out" | grep -q 'cwd не проект'; then
  pass "sessionstart.sh (cwd has AGENTS.md, negative control) -> no warning"
else
  fail "sessionstart.sh (cwd has AGENTS.md) -> rc=$rc, unexpected warning" "$out"
fi

# ===========================================================================
group "hooks run the way install.sh actually registers them (POSIX /bin/sh, i.e. dash on Debian/Ubuntu)"
# ===========================================================================
# The blind spot this group exists to close (found by the independent QA of
# v1.10.0): every other group here starts a hook with an explicit `bash …`,
# but Claude Code runs the registered command through the SYSTEM SHELL. On
# macOS /bin/sh is bash in POSIX mode, so nothing showed; on Debian/Ubuntu it
# is dash, and a wrapper that said `/bin/sh '<hook>'` ignored the #!/bin/bash
# shebang — every hook died on the first bash-ism with rc=2. rc=2 is not
# "did nothing": PreCompact rc=2 blocks the compaction, UserPromptSubmit rc=2
# erases the user's prompt. The whole Linux install was wedged while CI (on
# ubuntu-latest!) stayed green, because CI called `bash tests/run.sh`.
#
# So: take the command string OUT of a settings.json that install.sh just
# wrote (never a reconstruction — the reconstruction is what CI was testing),
# and execute it with a real POSIX shell.
SH_BIN=""
for cand in /bin/dash /bin/sh; do [ -x "$cand" ] && { SH_BIN="$cand"; break; }; done
if ! command -v python3 >/dev/null 2>&1; then
  echo "SKIP  python3 not available — cannot read commands back out of settings.json"
elif [ -z "$SH_BIN" ]; then
  echo "SKIP  no POSIX shell found at /bin/dash or /bin/sh"
else
  # Is this /bin/sh actually POSIX-only, or bash wearing the name? Decides
  # whether the negative control below can prove anything at all.
  if "$SH_BIN" -c 'cat <<< x' >/dev/null 2>&1; then posix_strict=0; else posix_strict=1; fi
  echo "shell under test: $SH_BIN (bash-isms rejected: $posix_strict)"

  sh_sandbox="$(mktempdir)"
  sh_settings="$sh_sandbox/settings.json"
  CLAUDE_SETTINGS_PATH="$sh_settings" "$BASH_BIN" "$HOOKS_DIR/install.sh" >/dev/null 2>&1

  # <event-or-statusLine> <marker> -> the registered command string
  reg_cmd() {
    python3 - "$sh_settings" "$1" "$2" <<'PYEOF'
import json, sys
path, key, marker = sys.argv[1:4]
d = json.load(open(path, encoding="utf-8"))
if key == "statusLine":
    print(d.get("statusLine", {}).get("command", ""))
    raise SystemExit
for item in d.get("hooks", {}).get(key, []):
    for h in item.get("hooks", []):
        c = h.get("command") or ""
        if marker in c:
            print(c)
            raise SystemExit
print("")
PYEOF
  }

  # --- the one that can block: PreCompact on a healthy path ----------------
  pc_cmd="$(reg_cmd PreCompact /precompact.sh)"
  if [ -z "$pc_cmd" ]; then
    fail "no PreCompact command found in the settings.json install.sh just wrote"
  else
    home_sh="$(mktempdir)"
    out=$(printf '{"session_id":"t033-sh","trigger":"manual","cwd":"","transcript_path":""}' \
      | HOME="$home_sh" "$SH_BIN" -c "$pc_cmd" 2>&1)
    rc=$?
    snaps=$(find "$home_sh/.claude/context-state/handoff" -name '*t033-sh*.md' 2>/dev/null | wc -l | tr -d ' ')
    if [ "$rc" = 0 ] && [ -z "$out" ] && [ "$snaps" = 1 ]; then
      pass "registered PreCompact command under $SH_BIN -> rc=0, silent, snapshot written"
    else
      fail "registered PreCompact command under $SH_BIN -> rc=$rc, snapshots=$snaps" "$out"
    fi
  fi

  # --- the other three: registered form must not crash them -----------------
  sh_probe() {
    local label="$1" key="$2" marker="$3" payload="$4"
    local cmd home out rc
    cmd="$(reg_cmd "$key" "$marker")"
    if [ -z "$cmd" ]; then fail "no $key command found in settings.json ($marker)"; return; fi
    home="$(mktempdir)"
    out=$(printf '%s' "$payload" | HOME="$home" "$SH_BIN" -c "$cmd" 2>&1); rc=$?
    if [ "$rc" = 0 ]; then
      pass "registered $label command under $SH_BIN -> rc=0"
    else
      fail "registered $label command under $SH_BIN -> rc=$rc" "$out"
    fi
  }
  sh_probe "SessionStart"      SessionStart     /sessionstart.sh  '{"source":"startup","cwd":"","session_id":"t033-sh"}'
  sh_probe "UserPromptSubmit"  UserPromptSubmit /context-guard.sh '{"session_id":"t033-sh","cwd":"","transcript_path":""}'
  sh_probe "statusLine"        statusLine       /statusline.sh    '{"session_id":"t033-sh","workspace":{"current_dir":""}}'

  # --- negative control: the pre-fix wrapper must go red here --------------
  # Same hook, same payload, only the wrapper reverted to the old form — the
  # one that named no interpreter and let `/bin/sh` decide. $SH_BIN is written
  # in literally because that IS what /bin/sh resolves to on Debian/Ubuntu;
  # spelling `/bin/sh` here would silently re-enter bash on macOS and the
  # control would pass for the wrong reason (it did, on the first run of this
  # very group). If this stayed green, the passes above would be proving
  # nothing but "our hooks exit 0 a lot".
  if [ "$posix_strict" = 1 ]; then
    old_cmd="if [ -f '$HOOKS_DIR/precompact.sh' ]; then $SH_BIN '$HOOKS_DIR/precompact.sh'; fi"
    home_old="$(mktempdir)"
    out=$(printf '{"session_id":"t033-old","trigger":"manual","cwd":"","transcript_path":""}' \
      | HOME="$home_old" "$SH_BIN" -c "$old_cmd" 2>&1)
    rc=$?
    if [ "$rc" != 0 ]; then
      pass "negative control: the old /bin/sh wrapper under $SH_BIN -> rc=$rc (this is the Linux breakage)"
    else
      fail "negative control: old /bin/sh wrapper survived $SH_BIN — control is not sensitive" "$out"
    fi
  else
    echo "SKIP  $SH_BIN accepts bash-isms (it is bash in POSIX mode) — the old-wrapper negative control cannot prove anything here"
  fi
fi

# ===========================================================================
group "install.sh is idempotent (double run into a sandbox settings.json)"
# ===========================================================================
sandbox="$(mktempdir)"
settings="$sandbox/settings.json"
printf '{"existing":{"orca/agent-hooks":"marker, must survive untouched"}}\n' > "$settings"
run1_log="$(pf_mktemp_file pfho-install-run1)"
CLAUDE_SETTINGS_PATH="$settings" "$BASH_BIN" "$HOOKS_DIR/install.sh" > "$run1_log" 2>&1; run1_rc=$?
after1="$(pf_mktemp_file pfho-install-after1)"; cp "$settings" "$after1"
run2_log="$(pf_mktemp_file pfho-install-run2)"
CLAUDE_SETTINGS_PATH="$settings" "$BASH_BIN" "$HOOKS_DIR/install.sh" > "$run2_log" 2>&1; run2_rc=$?
after2="$(pf_mktemp_file pfho-install-after2)"; cp "$settings" "$after2"

if [ "$run1_rc" = 0 ] && [ "$run2_rc" = 0 ] && diff -q "$after1" "$after2" >/dev/null 2>&1; then
  pass "install.sh double run -> byte-identical settings.json (rc=$run1_rc, rc=$run2_rc)"
else
  fail "install.sh double run -> not idempotent (rc1=$run1_rc rc2=$run2_rc)" "$(diff "$after1" "$after2" 2>&1 | head -20)"
fi
if grep -q 'orca/agent-hooks' "$after2" 2>/dev/null; then
  pass "install.sh preserved the pre-existing (Orca) settings.json entry"
else
  fail "install.sh dropped an unrelated pre-existing settings.json entry"
fi
rm -f "$run1_log" "$run2_log" "$after1" "$after2"

# ===========================================================================
group "install.sh upgrades ITS OWN stale entry (the documented update path)"
# ===========================================================================
# `git pull && bash install.sh` is what README tells people to do to update.
# With add-if-missing it did nothing for someone who already had the old
# `/bin/sh` registration — "an entry mentioning precompact.sh exists" read as
# "installed", so the Linux breakage would have survived the fix that repairs
# it. The entry is now replaced; a foreign (Orca) entry still must not be.
upg_sandbox="$(mktempdir)"
upg_settings="$upg_sandbox/settings.json"
cat > "$upg_settings" <<'JSONEOF'
{
  "hooks": {
    "PreCompact": [
      {"hooks": [{"type": "command", "command": "if [ -f '/old/path/precompact.sh' ]; then /bin/sh '/old/path/precompact.sh'; fi", "timeout": 10}]}
    ],
    "UserPromptSubmit": [
      {"hooks": [{"type": "command", "command": "/bin/sh '/Users/x/.orca/agent-hooks/claude-hook.sh'", "timeout": 10}]}
    ]
  }
}
JSONEOF
CLAUDE_SETTINGS_PATH="$upg_settings" "$BASH_BIN" "$HOOKS_DIR/install.sh" >/dev/null 2>&1; upg_rc=$?
if command -v python3 >/dev/null 2>&1; then
  upg_report=$(python3 - "$upg_settings" <<'PYEOF'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
pc = [h.get("command", "") for it in d["hooks"]["PreCompact"] for h in it.get("hooks", [])]
ups = [h.get("command", "") for it in d["hooks"]["UserPromptSubmit"] for h in it.get("hooks", [])]
mine = [c for c in pc if "/precompact.sh" in c]
print("count=%d" % len(mine))
print("stale=%d" % len([c for c in mine if "/old/path" in c]))
print("bash=%d" % len([c for c in mine if "; then bash '" in c]))
print("orca=%d" % len([c for c in ups if "orca/agent-hooks" in c]))
PYEOF
)
  echo "$upg_report" | tr '\n' ' '; echo
  if [ "$upg_rc" = 0 ] \
     && printf '%s' "$upg_report" | grep -q 'count=1' \
     && printf '%s' "$upg_report" | grep -q 'stale=0' \
     && printf '%s' "$upg_report" | grep -q 'bash=1' \
     && printf '%s' "$upg_report" | grep -q 'orca=1'; then
    pass "install.sh replaced its own stale /bin/sh entry with the bash form, left Orca's alone"
  else
    fail "install.sh did not upgrade its stale entry (rc=$upg_rc)" "$upg_report"
  fi
else
  echo "SKIP  python3 not available — cannot inspect the merged settings.json"
fi

# ===========================================================================
group "doctor.sh on a single-line (minified) settings.json"
# ===========================================================================
sandbox2="$(mktempdir)"
settings2="$sandbox2/settings.json"
CLAUDE_SETTINGS_PATH="$settings2" "$BASH_BIN" "$HOOKS_DIR/install.sh" >/dev/null 2>&1
if command -v python3 >/dev/null 2>&1; then
  python3 -c "import json,sys; d=json.load(open(sys.argv[1])); open(sys.argv[1],'w').write(json.dumps(d))" "$settings2"
  home2="$(mktempdir)"
  doctor_out=$(CLAUDE_SETTINGS_PATH="$settings2" HOME="$home2" "$BASH_BIN" "$HOOKS_DIR/doctor.sh" 2>&1); doctor_rc=$?
  echo "$doctor_out"
  if [ "$doctor_rc" = 0 ] && ! printf '%s' "$doctor_out" | grep -q '^FAIL'; then
    pass "doctor.sh on single-line settings.json -> all OK, rc=0"
  else
    fail "doctor.sh on single-line settings.json -> unexpected FAIL/rc=$doctor_rc" "$doctor_out"
  fi
else
  echo "SKIP  python3 not available — cannot minify settings.json to one line"
fi

# ===========================================================================
group "Negative control 1/2: a syntax error MUST turn the bash -n section red"
# ===========================================================================
mut1="$(mktempdir)"
cp -R "$ROOT/hooks" "$ROOT/tests" "$mut1/"
printf 'if [ 1 = 1 ' >> "$mut1/hooks/install.sh"   # unterminated [ ] / if -> guaranteed syntax error
mut_out=$(bash_n_sweep "$mut1" 2>&1); mut_rc=$?
if [ "$mut_rc" != 0 ] && printf '%s' "$mut_out" | grep -q 'install.sh'; then
  pass "mutated copy (broken hooks/install.sh) -> bash -n correctly reports it broken"
else
  fail "mutated copy did NOT turn bash -n red — negative control is not sensitive" "$mut_out"
fi

# ===========================================================================
group "Negative control 2/2: a mutated default threshold MUST turn threshold-parity.sh red"
# ===========================================================================
mut2="$(mktempdir)"
cp -R "$ROOT/hooks" "$ROOT/tests" "$mut2/"
# Same mutation T-014 used to prove this suite isn't always-green: statusline's
# z1 default only (60 -> 40), guard's default left untouched on purpose.
sed -i.bak 's/local z1=60 z2=80/local z1=40 z2=80/' "$mut2/hooks/statusline.sh" && rm -f "$mut2/hooks/statusline.sh.bak"
mut_tp_out=$("$BASH_BIN" "$mut2/tests/threshold-parity.sh" 2>&1); mut_tp_rc=$?
if [ "$mut_tp_rc" != 0 ] && printf '%s' "$mut_tp_out" | grep -q '^RESULT: RED$'; then
  n_fail=$(printf '%s' "$mut_tp_out" | grep -oE '^TOTAL: [0-9]+/[0-9]+')
  pass "mutated copy (statusline z1=40, guard unchanged) -> threshold-parity.sh correctly reports RED ($n_fail)"
else
  fail "mutated copy did NOT turn threshold-parity.sh red — negative control is not sensitive" "$mut_tp_out"
fi

# ===========================================================================
group "No real network calls, no undeclared external processes in this suite"
# ===========================================================================
# curl/wget anywhere under tests/ would be a smell for a suite that must
# never touch the network. Excludes run.sh itself: this very check's own
# pattern text would otherwise self-match and always fail.
net_hits=$(grep -rnE '\bcurl\b|\bwget\b' "$TESTS_DIR" --include='*.sh' 2>/dev/null | grep -v '^[^:]*/run\.sh:' || true)
if [ -z "$net_hits" ]; then
  pass "grep -rnE 'curl|wget' tests/*.sh (excluding run.sh itself) -> no matches"
else
  fail "found a curl/wget reference under tests/" "$net_hits"
fi

echo
echo "=== SUMMARY ==="
if [ -n "$CURRENT_GROUP" ]; then
  GROUP_SUMMARY+=("$CURRENT_GROUP: $GROUP_PASS/$((GROUP_PASS + GROUP_FAIL))")
fi
for line in "${GROUP_SUMMARY[@]+"${GROUP_SUMMARY[@]}"}"; do echo "$line"; done
echo "TOTAL: $PASS/$((PASS + FAIL))"
if [ "$FAIL" -gt 0 ]; then
  echo
  echo "Failed:"
  for l in "${FAIL_LABELS[@]+"${FAIL_LABELS[@]}"}"; do echo "  - $l"; done
fi
if [ "$FAIL" -eq 0 ]; then
  echo "RESULT: GREEN"
  exit 0
else
  echo "RESULT: RED"
  exit 1
fi
