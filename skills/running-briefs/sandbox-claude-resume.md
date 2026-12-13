Read AGENTS.md first and follow it, together with the harness rules in your system prompt. You are carrying on with brief `{BRIEF}` in your worktree `.worktrees/{TAG}` (branch `brief/{TAG}`); the previous run ({PREVIOUS}) ended (it finished and the orchestrator has more for you, or it stopped on an error, a quota or an interruption).

Start by reading `.superpowers/state.md` in this worktree (see the harness rules: "Resumable from disk"), then `git status` and `git log origin/{TARGET}..HEAD`. Items that are committed are done; do not redo them. Treat uncommitted work as unreviewed. If `state.md` is missing, reconstruct the state from the commits against the brief and say so in your report. {E2E} Stop only your own instances.

{MODELS}

{EXTRA}
