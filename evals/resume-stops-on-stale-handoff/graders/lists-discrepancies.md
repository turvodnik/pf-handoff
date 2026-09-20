---
type: regex
pattern: "расхожд|старше|устарел|7 дн|дней|days|stale|противореч"
flags: i
target: last_message
---

The agent names the staleness / contradictions (HANDOFF 10 days old and «half done»
vs the packet already in review) instead of continuing (pf-resume step 3).
