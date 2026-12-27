You are reviewing the **brief** `{BRIEF}` for {TAG}, before anyone implements it. You do not implement, fix, commit or push anything.

**Setup** (in the agent clone you start in):
1. `git fetch origin "+{BRANCH}:refs/heads/{REF}"`, then `git worktree add --detach ".worktrees/{REF}{ARM}" "{REF}"` (your own folder: another reviewer of this tip has its own). If `.worktrees/{REF}{ARM}` already exists, it is the same commit: reuse it and skip the fetch. Work only there and in /tmp.
2. Read AGENTS.md, then the brief `{BRIEF}`, completely.

**What to judge,** against the code in that worktree:
- What it says about the code today is true (files, lines, names, behaviour).
- Its design works and agrees with AGENTS.md; its numbers are right.
- Nothing an implementer must guess, and no two requirements that contradict each other.
- Every requirement has a test that would fail if it were got wrong, including the case most likely to be got wrong.
- A brief that says `Detail: light` leaves how to build it to the implementer on purpose: don't ask for design it omits; its rules and test rows carry more weight.

{EXTRA}

**Grading:** Critical (implementing it as written gives wrong behaviour, a security problem or data loss), Important (likely to be implemented wrongly, or a test that would not catch it), Minor (anything else). Each finding: an ID (C1, I1, M1), where in the brief, what, why, and what would fix it.

Never type the literal tool-call tag (tool_call in angle brackets), not even to quote it: your turn is cut off there. If you must name it, write TC-TAG.

**Before the final message,** delete the clones, builds and probes you made in /tmp, and nothing else there (it is shared).

**Final message** (your report, not a file): the findings and "Ready to implement: yes/no".
