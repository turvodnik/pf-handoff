#!/bin/bash
# pf-handoff: one-command install — skills (as copies) + hooks + health check.
# Copies do not depend on the clone location: after installing you may move
# or delete the clone. Update: git pull && bash install.sh [--force]
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"

echo "== pf-handoff: install =="

# --uninstall goes straight to the hook installer: no skills copied, no config
# written, no doctor (it would FAIL on the hooks just removed).
case " $* " in
  *" --uninstall "*) exec bash "$HERE/hooks/install.sh" "$@" ;;
esac

# python3 is required by the hook installer (hooks/install.sh). Checked here,
# before the skills are copied: without it the install used to stop half-way —
# skills new, hooks old (QA 2.0.0, Y1). jq alone is enough for the hooks
# themselves, not for installing them.
if ! command -v python3 >/dev/null 2>&1; then
  echo "pf-handoff: python3 is required to install (not found on PATH) — nothing was changed." >&2
  echo "Install python3 (macOS: xcode-select --install; Debian/Ubuntu: sudo apt install python3) and re-run bash install.sh." >&2
  exit 1
fi

# 1) Skills — as copies, not symlinks.
install_skill_into() {
  local surface="$1" sk="$2"
  local dst="$surface/$sk"
  if [ -L "$dst" ]; then
    echo "SKIP: $dst is a symlink (managed by another mechanism; remove it manually if you want a copy)"
    return 0
  fi
  if [ -d "$dst" ]; then
    # Remove only OUR previous copy (SKILL.md carries our name) — a foreign
    # same-named directory is left alone: silently rm -rf'ing other people's
    # data is unacceptable.
    if grep -q "^name: $sk\$" "$dst/SKILL.md" 2>/dev/null; then
      rm -rf "$dst"
      echo "updating: $dst"
    else
      echo "SKIP: $dst — existing directory does not look like our skill (no \"name: $sk\" in SKILL.md); resolve manually"
      return 0
    fi
  fi
  mkdir -p "$surface"
  cp -R "$HERE/skills/$sk" "$dst"
  echo "OK: $dst"
}

for sk in pf-handoff pf-resume; do
  install_skill_into "$HOME/.claude/skills" "$sk"
  # Codex/Gemini — only if those CLIs exist on this machine: no junk directories.
  if [ -d "$HOME/.codex" ]; then install_skill_into "$HOME/.codex/skills" "$sk"; fi
  if [ -d "$HOME/.gemini" ]; then install_skill_into "$HOME/.gemini/skills" "$sk"; fi
done

# Where to keep SOLUTIONS.md (solved-problems log): own GitHub repo or local only.
# PF_HANDOFF_SOLUTIONS=local|github:<url> answers without a question; no terminal
# -> silently "local". Written BEFORE the hooks step: this script runs under
# `set -euo pipefail`, and a non-zero hooks/doctor on a clean HOME would abort
# it before the file is written. An existing config is kept unless the variable is set;
# an older config without `solutions_path` gets that one field added (T-180).
# solutions_path — the file the agent appends to at session close: local ->
# ~/.config/pf-handoff/SOLUTIONS.md; github -> ~/.config/pf-handoff/solutions/SOLUTIONS.md
# inside a clone of your repository (the installer prints the clone command, it does not clone).
choose_solutions_store() {
  local cfgdir="$HOME/.config/pf-handoff"
  local cfg="$cfgdir/config.json" ans="${PF_HANDOFF_SOLUTIONS:-}" store="local" repo=""
  if [ -z "$ans" ] && [ -f "$cfg" ]; then
    python3 -c 'import json,sys
p, d = sys.argv[1], sys.argv[2]
c = json.load(open(p))
if "solutions_path" not in c:
    c["solutions_path"] = d + ("/solutions/SOLUTIONS.md" if c.get("solutions_store") == "github" else "/SOLUTIONS.md")
    json.dump(c, open(p, "w"), indent=2); open(p, "a").write("\n")
    print("solutions_path added -> " + c["solutions_path"])' "$cfg" "$cfgdir" 2>/dev/null || echo "solutions store: $cfg could not be updated (not readable as JSON, or no write permission) — left as is" >&2
    return 0
  fi
  if [ -z "$ans" ] && [ -t 0 ]; then
    echo "Where to keep SOLUTIONS.md (solved problems)? 1 — in your own GitHub repository, 2 — locally [default]"
    read -r -p "1/2 [2]: " ans || ans=""
    case "$ans" in
      1) read -r -p "GitHub repository URL: " repo || repo=""; ans="github:$repo" ;;
      *) ans="local" ;;
    esac
  fi
  case "$ans" in
    github:?*) store="github"; repo="${ans#github:}" ;;
    local|"") ;;
    *) echo "pf-handoff: PF_HANDOFF_SOLUTIONS='$ans' not understood (use local or github:<url>) — using local" >&2 ;;
  esac
  local path="$cfgdir/SOLUTIONS.md"
  [ "$store" = github ] && path="$cfgdir/solutions/SOLUTIONS.md"
  # Not writable (~/.config owned by root after sudo, a managed machine): warn
  # and go on — the hooks below matter more than this file (QA 2.1.0, H3).
  if ! mkdir -p "$cfgdir" 2>/dev/null || ! python3 -c 'import json,sys; json.dump({"solutions_store": sys.argv[1], "solutions_repo": sys.argv[2], "solutions_path": sys.argv[3]}, open(sys.argv[4], "w"), indent=2); open(sys.argv[4], "a").write("\n")' "$store" "$repo" "$path" "$cfg" 2>/dev/null; then
    echo "WARN: cannot write $cfg — SOLUTIONS store not configured, the rest of the install goes on." >&2
    echo "      Fix the permissions (ls -ld '$HOME/.config'; e.g. sudo chown -R \"\$USER\" '$HOME/.config') and re-run bash install.sh." >&2
    return 0
  fi
  echo "solutions store: $store${repo:+ ($repo)} -> $cfg (file: $path)"
  if [ "$store" = github ] && [ ! -d "$cfgdir/solutions/.git" ]; then
    echo "Clone it once: git clone '$repo' '$cfgdir/solutions'"
  fi
}

choose_solutions_store

# 2) Hooks (settings.json is backed up automatically; a missing settings.json is created).
# A registration pointing at an existing file outside this clone is kept
# (KEPT: line); `bash install.sh --force` points it at this clone.
bash "$HERE/hooks/install.sh" "$@"

# 3) Health check. doctor.sh checks the Claude Code registrations; with --codex
# only the Codex hooks were installed, so it would FAIL on a clean machine (T-180).
case " $* " in
  *" --codex "*|*" --codex-home "*)
    echo "Codex hooks installed. Trust each one in Codex: open codex, type /hooks. (doctor.sh checks Claude Code only — skipped.)" ;;
  *) bash "$HERE/hooks/doctor.sh" ;;
esac

echo
echo "Done. One manual step left: paste docs/rules-section.md (EN) or docs/rules-section.ru.md (RU)"
echo "at the end of your ~/.claude/CLAUDE.md — these are the rules the agent keeps the HANDOFF by."
