---
name: running-briefs
description: Use when launching an agent brief session, watching running briefs, when a watcher reports, or when an agent session asks a question, needs a permission, stalls or errors
---

# Running briefs

## Overview
Launch with the scripts, watch the whole session tree in the background, and act on what the
watcher reports. A parent session that looks busy proves nothing: a watcher that polls only the
parent misses a dead subagent.

## Launch
1. `bash scripts/models.sh --project <p>`: the allocation must print with no problems
   (per-brief changes: `--role role=provider/model`).
2. `bash scripts/start-brief.sh --project <p> --tag <tag> --brief <path>` (the brief must be
   committed on `brief/<tag>` in the owner repo, see `writing-briefs`; pushes the target branch
   and `brief/<tag>` first, pins models, sends the launch message, saves the session id). `--help` for the
   rest; `--dry-run` shows the message.
   All launchers refuse a brief whose `Detail:` line is lighter than the implementer needs
   (`writing-briefs`, "Detail"): add the detail or name another implementer; `--force` only if
   the owner or you accept the drift risk. `start-claude-brief.sh` checks only with `--model`.
   Every session `start-brief.sh` and `start-review.sh` create starts in the project's agent clone
   (`location.directory` in the create request; without it OpenCode uses the server's own
   directory, the first project it mounted). Both refuse (exit 2) when the server that
   `start-server.sh` started is older than the project's installed settings
   (`/etc/chargehand/<p>.env`): the launcher mounts the projects it finds when the server starts,
   so a project set up (or set up again) later is not mounted as installed. Restart the server
   (Ctrl-C in its terminal, then `start-server.sh`), then launch again.

## Read a review
`bash scripts/read-review.sh --project <p> <tag>` prints a review session's report (the whole reply
since its last prompt; exit 3 while it is still working, 4 when the turn failed, 5 when the reply is too long to fetch whole). Don't hand-write `jq` over the messages.

## Resume a dead brief
A parent session whose provider refuses it (402, quota, authentication) cannot be moved to another
model: its model is pinned, and a "continue" prompt fails the same way. The way on is a new
session that carries on from the worktree and `state.md` (implementer rules: "Resumable from
disk"):
`bash scripts/start-brief.sh --project <p> --tag <tag> --brief <path> --resume --role implementer=<provider/model>`
(add `--no-push` if the target branch is unchanged). The old session id becomes `sid.prev<n>`, so
`brief-cost.sh` keeps counting it and the watcher follows the new `sid`; the old launch message is
kept as `launch.txt.prev<n>`. Restart the watcher afterwards. Check first that the worktree
exists in the agent clone and that the fallback's subscription is live (`models.sh`). If the
session never got its launch message, the launcher keeps it as `sid.failed-<n>` and writes no
`sid`: just launch again.

## Reviewing a brief
Before launch, with the brief committed on `brief/<tag>` (it is pushed to the agents' mirror only):
`bash scripts/start-review.sh --project <p> --tag <tag> --role brief_review --brief <path>
[--extra "<what to judge>"]`. State goes to `<tag>-brief-review`; watch that tag. A second reviewer:
`--arm <name> --model <provider/model>`, then `cross-review.sh` as for code. After revising the
brief, commit it on `brief/<tag>` and run the same command with `--refetch` and `--extra` to have the
revision re-reviewed. The model is models.json's `brief_review` role, else `final_review`'s.

## Claude Code in the sandbox (sandbox-Claude engine)
For a project whose `roles.implementer` names `claude-sandbox/<model>` (e.g.
`"implementer": ["claude-sandbox/opus"]`; reviewer roles stay OpenCode models, and `models.sh`
refuses a Claude reviewer for a Claude implementer), or per brief with
`--role implementer=claude-sandbox/<model>`. Set up first: `setting-up-agent-sandbox`, "Claude Code
as the implementer". `start-brief.sh` refuses such an implementer.
- **Launch:** `bash scripts/start-sandbox-claude-brief.sh --project <p> --tag <tag> --brief <path>`
  (same preconditions as `start-brief.sh`: the brief committed on `brief/<tag>`; it pushes the
  target and `brief/<tag>` unless `--no-push`; `--first-instance`, `--extra`, `--dry-run`). It
  makes the message FIFO `input`, writes `prompt.md` (the launch message: brief, E2E range, model pin; a record) and `system.md` (the
  installed rules with the Claude addendum `implementer/sandbox-claude-rules.md`) to the exchange
  folder, starts `chargehand-sandbox --claude` detached as the agent user, and records in the
  brief's state folder `engine` (`claude-sandbox`), `claude.pid` (PID and start time),
  `stream.jsonl` (the stream-json), `stderr.log`, `launch.txt`, `model.txt` and `sid` (from the
  stream's init event; it prints it). The launcher makes the worktree `.worktrees/<tag>` in the
  agent clone from `origin/brief/<tag>`. The implementer may use Claude Code's Task subagents; the
  only reviews it runs are its skill's task reviews.
- **The run is interactive:** it reads its messages from the FIFO, the launch message first, and
  after each turn waits for the next. `bash scripts/claude-send.sh --project <p> --tag <tag> --text
  "<message>"` (or `--file <path>`) sends one: findings to fix, an answer, "continue" when a turn
  ended early. It reaches the run after its current tool calls, or starts a new turn. Restart the
  watcher after sending. `claude-send.sh ... --stop` closes the channel when the brief is done:
  the run finishes what it started and exits. Close it before resuming or relaunching. A message
  is at most 48 KiB as JSON: put longer material in a file on the brief's branch and point to it.
  A write the run does not take within 60 s marks the channel broken (part of a line may be in the
  pipe), and nothing more is sent: `--stop`, then `--resume`, which gives the new run a new channel.
- **Watch:** `watch.sh` as for any brief (the `engine` file switches it to the stream; no server
  needed): 0 = the turn ended with a success `result` and every message sent has had its turn (the
  run waits for a message, or has ended after `--stop`); 9 = a `result` that is an error, the run
  gone before answering its last message, a final result holding `<tool_call>` text, or a rate-limit (`rate_limit_event`
  rejected) or authentication error event, its message in the report (each event reported once);
  a run that ends with a success `result` recovered from such events, so they do not count then;
  7 = no new stream line for the stall threshold while the run lives. Never verify after a 9.
  To stop a run the watcher gave up on (7, or 9 while it lives): `kill` the PID in `claude.pid`
  (first line; check the start time on the second line still matches `/proc/<pid>/stat` field 22),
  then resume.
- **Reviews:** after exit 0, the two-model final review (below), which also says how to bring the
  tip into the owner repo; after fixes, its step 4, not a new review. Verify and accept the `review/<tag>-<sha7>` ref it prints, as for any
  branch reviewed this way.
- **Resume** (after the run ended: an error, a quota stop, `--stop`; findings to a live run go by
  `claude-send.sh`): `bash
  scripts/start-sandbox-claude-brief.sh --project <p> --tag <tag> --brief <path> --resume --extra
  "<findings, verbatim>"`. It refuses while the run lives, runs `claude --resume <sid>` in the same
  worktree, and keeps the earlier run as `stream.jsonl.prev<n>`, `stderr.log.prev<n>`,
  `sid.prev<n>`, `launch.txt.prev<n>`. Restart the watcher afterwards. A pinned model cannot
  switch providers: on a quota error, wait for the window or relaunch the brief on another engine.
- **Cost:** `brief-cost.sh` reads the `result` events: the newest run's last one carries the
  conversation's cost and per-model usage (a resumed run's include the earlier runs'), and token
  usage is summed over every turn of every run. The cost is the CLI's API-equivalent
  `total_cost_usd`, not billed on a subscription; exit 3 when no result carries cost or usage.
- **Model:** the launcher passes `--model`, but Claude Code also reads settings files the agent can
  write (`~/.claude/settings.json`, the worktree's `.claude/settings*.json`), which can set `env`
  or subagent models. The pin is the launch's and the rules', not a boundary; the boundary is the
  sandbox below.
- **Boundary:** the agent runs as the agent user in bubblewrap with permission checks off; it can
  read its own Claude credentials (as OpenCode agents read their provider logins) and nothing of
  the owner's.

## Branches implemented outside the sandbox
A Claude subagent implements in the owner's repo (rules: `implementer/claude-subagent-rules.md`).
This implementer is trusted like you: its builds and tests run with your rights. Use it only on
repos whose tests you would run yourself.
`bash scripts/start-claude-brief.sh --project <p> --tag <tag> --brief <path> --first-instance K`
creates its worktree on `brief/<tag>` and prints the prompt to give to the Agent tool (stderr
has the review base). Its reviews run sandboxed: `bash scripts/start-review.sh --project <p>
--tag <tag> --branch brief/<tag> --base <sha> --role task_review|final_review --brief <path>
[--extra "<what to judge in particular>"]` (`--prompt <file>` for your own prompt; `--help`). The
review session fetches the tip into the agent clone as `review/<tag>-<sha7>`; the script prints
`verify and accept: review/<tag>-<sha7>` on stderr and writes it to `review-ref.txt` in the
`<tag>-review` state folder. Use that name, never a guess: `agent-sync.sh fetch`, `diff` and `verify`
take `agent/review/<tag>-<sha7>`, `accept` takes `review/<tag>-<sha7>`. (An OpenCode implementer's
branch is `agent/brief/<tag>` / `accept brief/<tag>`.) After the implementer fixes findings, never
start a new review for the new tip (and refetch each arm): run `bash scripts/start-review.sh --refetch --project <p>
--tag <tag> --branch brief/<tag> --extra "<what to check>"` (or `--prompt <file>`), which pushes it,
sends the existing review session the re-review (the delta `<old>..<new>` since the tip it last
reviewed, and the implementer's report), and prints the new ref; use that one (the old one is stale).
Without `--extra` or `--prompt` it only has the session fetch the new tip, for verify.

**Busy limits:** a subscription with `"max_busy_sessions"` in models.json (Z.ai: 1, its 5-hour
window can't take two heavy sessions) is skipped while that many of its sessions are busy;
start-brief.sh and start-review.sh take the role's next model and say so.

**The implementer's report** goes into the shipped review prompt by itself: every turn's, from the
brief `<tag>`'s stream (sandbox-Claude) or sessions (OpenCode), so give the review the brief's tag.
For a Claude subagent, save its report to a file and pass `--report <file>`. A `--prompt` file gets
it only where it says `{REPORT}`. The script warns when there is none.

## The final review: two models, one round
Every brief (OpenCode or Claude) gets one round of final review of the whole branch, run by you
when the brief is done, by **two** models of different families that are also not the
implementer's: they complement each other. Implementers don't run their own final review.
1. `start-review.sh ... --role final_review` for the first.
2. The same again with `--arm second --model <provider/model>` for the second: the next model in
   `final_review` (else `task_review`) of a family the first did not use. Each script says which
   model it took; a busy limit can change the first's, so choose the second after it.
3. When both have reported, cross-examine (below), then send the implementer one merged list.
4. Fixes go back to **both** sessions: `start-review.sh --refetch ...` and again with `--arm second`.
   Without the arm the second reviewer never sees them.

`--branch` is always a branch of the owner repo, and an implementer's commits are in the agent
clone, so bring the tip over first, for OpenCode and sandbox-Claude alike: `agent-sync.sh --project
<p> fetch`, `git -C <owner repo> branch -f review-of/<tag> agent/brief/<tag>`, then
`--branch review-of/<tag> --base <brief commit>` (again before each `--refetch`). For those two, never pass
`brief/<tag>`: in the owner repo it holds only the brief. (A Claude subagent commits in the owner
repo, so its own branch is the one to pass: "Branches implemented outside the sandbox".) A brief is not
reviewed until both have reported: if one dies, restart it or take another model; if no second
model of another family is left, stop and tell the owner (pay-per-use needs their yes).
Task reviews are the implementer's skill's (a Claude subagent can start no reviewer, so has none):
add none of your own after each item. `--role task_review` is for a brief that asks for a review of a named item before going on.

## Two reviewers: cross-examine after the first round
The second reviewer is `start-review.sh ... --arm <name>`; each arm works in its own worktree of the
one review ref, so their temporary edits cannot disturb each other.
When two reviewers from different model families review the same tip, run this once both have
sent their first report, not before (each must review on its own first):
`bash scripts/cross-review.sh --project <p> --a <tag>-review --b <tag>-review-<arm>` sends each
review session the other's report (template `cross-review.md`) in its existing, cached session.
Watch both tags; when both are idle, `cross-review.sh ... --collect` saves each reply as
`cross.md` and prints each reviewer's withdrawn findings and remaining disagreements. Only if
disputes remain, `--second` once (each answers only the disputes about its own findings, keep or
withdraw with evidence), then `--collect` again; there is no third exchange. A cross reply cut off as a text tool call is kept as
`cross.refused.md`: prompt that session to continue, then `--collect --prompt <id of that message>`. It refuses a report
that is empty or holds a tool call written as text (a `<tool_call>` tag followed by `{` or `</tool_call>`; a report that only quotes the tag is fine). A rerun also finishes a partial send of `--second`; `--collect` refuses while the follow-up has reached only one reviewer. A rerun after the review moved to a new tip starts a new exchange (the old one moves to `round-<sha7>/`). If a send was cut off after the server may have taken it, the rerun stops and says how to check (`<stage>.sending`). Fold the result into one list for the implementer:
- Fix every finding both agree on, and every finding one raised that the other did not dispute.
- A finding is dropped only when its own author withdraws it.
- Severity disputes of one step (Critical/Important, Important/Minor) are ignored.
- Design disagreements go to the owner, not to another round.
- In the next round both reviewers check all the fixes: `start-review.sh --refetch ... --extra "<the merged list>"` for each arm sends the re-review of the delta since its last tip.
- A reviewer's report is all its text since its last prompt (tool calls in between are fine). A report split over a "continue" prompt is not: ask the reviewer for the whole report in one message before cross-examining.

## Watch
Run `bash scripts/watch.sh --project <p> <tag>...` with Claude Code's **`run_in_background`**
and **`timeout: 7200000`** (the default background limit is 30 min; the watcher runs 115), never with `&` (a `&` job is invisible to the harness and dies with the shell). It covers every
running brief and every subagent below it. Restart it after every exit you have handled.
Claude Code stops background commands at 2 hours (the maximum `timeout`) and then advises not to
restart; for a watcher, ignore that advice. If a brief's latest session or subagent has activity
in the last 15 minutes (the watcher's stall threshold, `--stall-min`), restart the watcher at
once, without asking, as often as needed until the brief finishes; mention the restart in one
line. If nothing has moved for 15 minutes, treat it as exit 7 (stalled) instead.

Never `sleep` or poll in a foreground call to wait for an agent, the watcher or verify; start
the watcher or verify with `run_in_background` and act when it exits. The harness wakes you.

A wait of your own (an `until` loop on a background command's output, a CI or review wait) needs two
exits besides success: a deadline (`timeout` in the loop, never longer than the call's own), and
the end of what it waits for, whatever that printed (Claude Code ends a finished background
command's output file with `[exited with code N]`; test for that line, not only the text you hope
for). A subagent's background loops outlive it: before a subagent hands back, it stops its own.

Only tags that are still running: drop a tag that has gone idle (exit 0, 9) or been accepted
before restarting, or the watcher exits again at once on its idle. One watcher per brief: a second
one for the same tag refuses to start (exit 2, pid file `watch.pid` in the brief's state folder);
stop the old one first. The watcher reads messages newest-first by `time.created`, so it does not
depend on the order the server lists them in.

| 0 idle | The outcome is a success (`succeeded`) and the whole session tree is idle (it says "waiting" while the brief's session is idle but subagents still work): for an implementer, the final review (above; after fixes, its step 4), then `verifying-and-accepting`. Exit 0 is never an idle that ended in an error: those are exit 9. |
| 1 timeout | nothing happened; restart the watcher |
| 2 usage error | the watcher did not start: no `sid` for a tag, a bad tag or project, bad config, or the brief is already being watched. The message says which; fix it, then start the watcher. (A script `die` anywhere uses 2.) |
| 4 permission | (only requests from the watched briefs' sessions stop the watcher; a request from any other session is printed once as information and answered by whoever runs that session) read the resource; `bash scripts/answer.sh permission <s> <id> once\|reject "<why>"`. Never allow paths outside the clone and `/tmp`. These rules are guard rails, not a boundary: the agent runs as the same user as the OpenCode server and can read its password, so it could answer its own requests. The boundary is the agent user, the sandbox and your diff review. |
| 5 question | answer from the brief and the rules with `answer.sh form`; ask the owner only for decisions below |
| 6 subagent error | read that child's last messages first, then prompt the brief's session: "Subagent `<s>` ended with `<error>` at `<time>`; check its work in git and continue." Quota errors: the fallback model in the launch message applies. |
| 7 stalled | inspect the children. A child whose last tool calls completed with no model reply since is a hung model request: `bash scripts/answer.sh interrupt <child>`; the parent sees the subagent cancelled and retries. A tool call shown as `running` for 15 minutes is usually an unanswered permission request or question: run `bash scripts/answer.sh pending <brief's session>` first and answer what it lists (only `watch.sh` reports permissions; a home-made watcher misses them). Only if nothing is pending and the tool's process is gone: `answer.sh interrupt` the session, wait for `idle`, then prompt it; a prompt sent while it is busy is queued and dropped by the interrupt. Otherwise as 6. |
| 8 server down | tell the owner; nothing else works until it is back. If the report says `API LOCK STUCK`, the server is fine: another script (a second watcher, a `brief-cost.sh`, a hung wrapper) holds `<state dir>/api.lock`; find and end it, then restart. |
| 9 brief session error | The brief's own session failed (provider error such as 402, quota or authentication), went idle with an outcome that is not a success, or went idle after a final message that holds tool calls written as text (`<tool_call>`, seen with MiMo: it never ran them; the report says "final message holds tool calls written as text"; prompt the session to continue with real tool calls; if the same session does it again, resume the brief on the fallback model). **Never verify it.** Show the owner the provider and the message from the report. On 402 or a quota error tell the owner at once: the session's model is pinned and the provider refuses it, so prompting the same session fails again; resume on the fallback model from the launch message (see Resume a dead brief); a pay-per-use fallback needs the owner's yes and `--allow-paid`. Other errors: read the last messages, then prompt the session to continue (if it errors again, resume). |
| 10 watcher blind | The watcher could not read the brief's messages for 3 polls (the report says why: session not on the server, empty message list, list fetch failing). The brief may be fine; restarting will not help until the cause is fixed. Check the server and `sid` (`start-brief.sh` writes `sid` only after the launch message is accepted), then restart. |
| 11 no verdict | A review session went idle without the "Ready to merge: yes/no" (or "Ready to implement") line its prompt asked for: the report stopped short (seen with MiMo). Prompt the session to finish the report, ending with that line; restart the watcher. A follow-up you send a review session by hand must ask for that line again: the expectation stays until the next `--refetch` or cross-examination. |

Send prompts with the API (`POST /api/session/<sid>/prompt` `{text}`, via `oc_api` in
`scripts/lib/api.sh`). Its third argument is a **file** holding the body, not the JSON text:
`jq -n --arg t "<message>" '{text: $t}' > body.json; oc_api POST /api/session/<sid>/prompt body.json`.

## Parallel briefs: integrate early
While two or more briefs run, run `bash scripts/integrate.sh --project <p>` after each watcher
exit (it exits 1 on a conflict, 2 when it could not run, e.g. the fetch failed; it shares a lock with `agent-sync.sh fetch`). It checks, in git's object database only (no build,
no agent code run), that each brief merges into the target and every pair merges with each other.
On a conflict: tell both agents which files and lines clash and how to keep their changes apart,
before either is accepted.

## Decide or ask
Decide yourself: anything the brief, the project's AGENTS.md or the harness rules answer.
Ask the owner: outward or irreversible steps (pushes to shared remotes, merges to main,
deleting data), pay-per-use models (`--allow-paid` only with their yes), design changes the brief didn't settle.

## Updating a brief's branch
When the target branch moved: the agent runs `git fetch origin` and
`git merge --no-edit origin/<target>` into its branch, re-runs the suites, and reports.
**Never tell an agent to rebase**: rebase is denied by the session rules, and accept needs the
agent's commits unchanged.
