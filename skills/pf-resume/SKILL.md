---
name: pf-resume
description: Подхватить работу прошлой сессии — продолжить как в том же чате. Picking up work from the live HANDOFF file (§13) — continue in a new chat or after /clear as if it were the same chat. Use when «/pf-resume», «продолжи с прошлой сессии», «подхвати работу», «восстанови состояние», resume previous session state.
---

# pf-resume — continue as if the chat never ended

Always communicate with the user in the user's language (Russian in the origin system). HANDOFF and status formats stay as specified.

Restores working state from the HANDOFF file (§13). The context is minimal by design: HANDOFF + task packet + 3 days of journal. The old chat's tail is not needed — the HANDOFF must contain everything essential; anything missing is a blocker, not a license to guess. Full context-budget rules (window thresholds, HANDOFF format, subagent swarms) — `../pf-handoff/references/context-rules.md` next to this skill; read it when working with swarms or planning large chunks.

## Steps

1. Find the HANDOFF: by the slug argument (if it is `closed` — reopen it by returning `status: active`: coming back to a former task is legitimate), otherwise the freshest `status: active` in the project's `.agents/runtime/handoff/`. None active — say so and offer the §8 start (journal + packets); that is not an error.
2. Read the HANDOFF in full; if `task:` is filled — read the task packet; 3 days of journal — by headers, details as needed.
2a. **Deferred plan (T-138/T-140).** Look for a `deferred: {after, after_human, jobs, approved, asked_at, answer}` block — exactly these 6 keys; the producer (`pf-auto/scripts/plan-budget.py`) prints its own bookkeeping (the verbatim answer text, the plan's tracking id) as separate lines *above* the block, never inside it — this block is copied verbatim as-is, so never expect extra keys here — under the `## Реестр` table of this HANDOFF (or, when the pf-handoff companion is not installed for this project, in `.agents/runtime/autopilot-run.md` — same format, `pf-auto/references/registry-template.md`). None found — skip this step, nothing to resume here.

   Found — work through these checks in order before acting:
   1. **Apply step 3's staleness check to the whole HANDOFF first** (age over 7 days, or contradicting packet statuses/journal — a deferred plan routinely outlives a weekly reset, so this HANDOFF is often exactly the stale case step 3 covers): discrepancies found → stop there and list them, the same as any other resume; deferred autostart never overrides that check.
   2. `deferred.after` missing or `None` (the weekly reset was unknown at plan time) — comparing it to `now` and arming a wake-up are both impossible. Do not guess a date: ask the human directly and stop — «Отложенный план без известного срока (задания `<jobs>`) — запустить сейчас, подождать или отменить? [сейчас/подождать/отменить]».
   3. `deferred.jobs` is `[]` (an untrusted estimate, T-138 null-contract — legitimate, not a bug) — before using `<deferred.jobs>` anywhere below, recover the job letters from THIS registry's table rows carrying the status «отложено до `<deferred.after_human>`» (pf-auto step 2 row format) and substitute that list for every `<deferred.jobs>` placeholder below. No such rows found either — ask the human directly and stop: «Отложенный план пуст и не восстановить по реестру — что делать?».
   4. Otherwise compare `now` (epoch) to `deferred.after` and act by the table:

   | Due (`now` vs `deferred.after`) | `approved` | Action | Exact phrase |
   |---|---|---|---|
   | not due | — | Start nothing. Set a one-shot `CronCreate` at `deferred.after + 5 мин` (the old timer died with the closed session), prompt shaped like pf-auto step 1a's own wake-up but with the real job list, never a hardcoded example list: «сброс лимита наступил: прочитай реестр, deferred.approved=true → запусти задания `<deferred.jobs>` по шагу 3». | «отложено до `<deferred.after_human>`, побудка поставлена» |
   | due (`now ≥ after`) | `true` | Print the phrase; mark the block consumed BEFORE continuing — append `, executed: "<now, YYYY-MM-DD HH:MM>"` to the `deferred:` line in the HANDOFF/registry (pf-handoff step 3 then drops a block carrying `executed` instead of carrying it forward — a started plan must not be re-offered by the next checkpoint); then re-run `limits.sh --fit` via pf-auto step 1a (limits may have run out again while the session was closed) — `no_question` → continue pf-auto from step 1a (`deferred.jobs` starts by step 3); `ask` → ask per step 1a's own rules, never start silently. | «Продолжаю: отложенный план (deferred, approved `<deferred.asked_at>`): задания `<deferred.jobs>`» |
   | due (`now ≥ after`) | missing/`false` | Start nothing, ask the human one question, wait for the answer (a «нет» removes the block through pf-auto's own answer handling — nothing further to mark here). | «Срок отложенного плана наступил (`<deferred.after_human>`). Запустить задания `<deferred.jobs>`? [да/нет]» |

3. HANDOFF older than 7 days, or contradicting packet statuses/journal — do not continue silently: list the discrepancies to the human in one message and wait. Its `task` already done/cancelled — close the file yourself (`status: closed`) and say so in one line: no litter in the session.
4. Tell the human two lines: «Продолжаю: <цель>. Следующий шаг: <из HANDOFF>» — and work. Obey the «Не делать» section strictly: those are cancelled directions, do not re-propose them.
5. At the first milestone or §13 threshold rewrite the HANDOFF via pf-handoff — it is live again.

## Forbidden

Requesting the old chat's transcript; continuing past discrepancies without reconciling with the human; resurrecting items from «Не делать»; starting from scratch when an active HANDOFF exists.
