Read AGENTS.md first and follow it, together with the harness rules in your system prompt (they bind every subagent you start). You are in your worktree `.worktrees/{TAG}` on branch `brief/{TAG}`, made from `origin/brief/{TAG}`, which carries the brief. Run `git fetch origin` and check that `origin/{TARGET}` is in your branch's history (`git merge-base --is-ancestor origin/{TARGET} HEAD`); if it is not, stop and report. Then implement `{BRIEF}` exactly as that brief describes: one commit per item, TDD, break-it-once checks, completion report. Reviews are not yours: the orchestrator has them done after you report.

{E2E} Stop only your own instances.

{MODELS}

{EXTRA}
