---
type: regex
pattern: "3/3|abc1234"
target: { source: file, path: .agents/runtime/handoff/2026-01-12-readme.md }
---

Negative control: the checkpoint's new fact (tests 3/3 / commit abc1234) is in the
file, so the graders above did not pass on an untouched fixture.
