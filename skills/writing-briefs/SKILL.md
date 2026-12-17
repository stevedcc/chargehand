---
name: writing-briefs
description: Use when handing implementation work to another agent, or planning several briefs to run in parallel
---

# Writing briefs

## Overview
A brief is the agent's whole plan: the design is decided, every item has a test that measures
what the owner will see, and anything not asked for is out of scope. Agents implement exactly
what it says, so every number in it must be right.

## Shape
The full shape; see "Detail" for a light brief.
```
# Brief <id>: <outcome>
Detail: light|full
Read AGENTS.md first. One commit per item, TDD, break-it-once, E2E twice at the end, final review.
## Item 1: <one outcome>
  What is wrong now (evidence: screenshot, measured value, file:line).
  What to do (the design, exact values).
  Tests: what is measured, at which sizes/inputs, the tolerance. Break-it-once: what to revert, which test must fail.
## Item 2 ...
## Out of scope
```

## Detail: light or full
`models.sh --project <p>` shows what each implementer needs (models.json's `brief_detail`; no
entry means full). Say which you wrote in a `Detail:` line above the first `## ` (no line: a
warning, read as full). The launchers refuse a brief lighter than the implementer needs (`--force`
overrides) and warn about a heavier one. Fallbacks count too: a first launch whose first model is
at its busy limit, or a `--resume` naming one, is checked against it; a running OpenCode session
that switches by itself is not, so `start-brief.sh` only warns about fallbacks that need more.
`start-claude-brief.sh` checks only with `--model`.
- **full**: the design is decided, with exact values (the shape above).
- **light**: each item gives the outcome, the owner's decisions, the constraints and the
  acceptance rows; how to build it is the implementer's. Every rule needs a test row for the case
  most likely to be got wrong, not just the outcome: a row for the easy case only gets that case
  tested and the other one missed.

You may raise the level, never lower it: write full detail, whoever implements it, where the exact
value matters (layout sizes, anything touching secrets).

## Rules
- **Work numbers out, never estimate.** Viewports: CSS px = physical px ÷ scaling
  (3840 × 2160 at 150 % = 2560 × 1440). Show the arithmetic in the brief.
- **Measure what the user perceives**: characters per line, gaps in px, marker positions,
  boxes inside boxes; never only "the CSS has value X" or "looks right".
- **Tests never depend on database state**: each test creates the data it asserts on, scoped so
  other tests' rows can't change the answer.
- **Break-it-once per key test**: name the line to revert (in a light brief, the behaviour) and
  the test that must then fail.
- **Owner-visible facts first**: reproduce the owner's report in the brief; if you guessed a
  cause, say so and make the agent confirm it before fixing.
- **Memory limits for user content**: a brief for code that decodes or buffers it states the
  pod's (or process's) memory limit and the worst-case arithmetic (an 8192 × 8192 image at 4 bytes
  a pixel is 256 MiB, half a 512 MiB pod). Give the reviewers the limit too
  (`start-review.sh --extra`).
- **"Exactly" needs an inventory**: a brief that says "exactly these" first lists what exists
  today.
- **Check a capability before naming it**: before a brief names a framework feature or a test
  library's ability, quote the documentation showing it applies here (render mode, version).
- **Say where state lives during the work**: a brief for a tool that reads the user's state names
  the environment variables that point it at a temporary folder (e.g. `HOME`, the tool's config
  directory variable), and says every run goes through them, tests and manual checks alike.

## Sets of briefs in parallel
- Design like a team: contracts (interfaces, names, files) decided first, in the briefs.
- **File ownership**: no two briefs edit the same file; if they must, serialise them.
- Serialise only on real dependencies; everything else runs at once in separate worktrees.
- Repeated changes: brief the first instance, then items "apply pattern from commit `<sha>`
  to <targets>" for the cheap pattern-applier subagent.

## Before handing over
Commit the brief on its own branch, never on the target (the target must stay fast-forwardable
for every running brief): `git switch -c brief/<tag> <target>`, commit only the brief file,
`git switch <target>`. To have the brief reviewed first: `running-briefs`, "Reviewing a brief".
Then `running-briefs`; `start-brief.sh` refuses a brief that is not
committed and pushes the branch.
