# Chargehand

A Claude Code plugin that puts your coding subscriptions to work as one crew: headless
[OpenCode](https://opencode.ai) agents implement and review on the plans you already pay for,
each job on the model best suited to it, and you take back only what passes.

Claude Code is the site manager: it writes a brief, launches an OpenCode session with pinned
models, watches that session and every subagent under it, answers its questions, then verifies the
result in a sandbox and accepts it by fast-forward. The agents (any models OpenCode can reach,
typically cheaper subscription models) do the implementing and reviewing. They run as their own
user, in their own clone, and never get write access to anything of yours.

> **Status: early.** It has run one real project (a .NET/Blazor blog, a few dozen briefs) for one
> person on Linux. It works, and it has rough edges. Expect to read the scripts.

## Why

Ever hit your coding plan's limit halfway through a task, and found the next tier costs two or
five times as much? Ever wondered whether a second, cheaper plan from another provider would do,
if only switching between them weren't such a hassle? Or whether you should be paying for API
tokens at all, when flat-rate coding plans (Z.ai's GLM, Kimi, OpenCode Go, Xiaomi's MiMo, ...)
cost a fraction of that?

Chargehand takes the hassle out of using several plans, so you can grow by adding a small one
instead of upgrading the one you have:

- **Your subscriptions, combined, without babysitting.** You describe your plans once
  (`models.json`): what each costs, how it's metered, when it ends. Every role has a first choice
  and fallbacks across plans; when one plan hits its quota or rate limit mid-brief, the session
  carries on with the next, and the switch is recorded. A plan past its end date drops out by
  itself. You don't watch meters; you read the retro. Outgrow a plan? Add another small one as
  a fallback; it's used from the next brief.
- **Flat-rate plans instead of API bills.** All the agent work (implementing, reviewing, running
  tests) runs on subscriptions you already pay for, through OpenCode. Claude Code only plans,
  watches and accepts. Nothing is billed per token, and nothing runs into overage. Each brief's
  cost is still measured, per model, as a share of each plan, so you know what a feature costs.
- **The right model for each job.** A strong model implements; task reviews, and the final review by two different models,
  go to models from a **different family** than the implementer (Chargehand refuses an allocation
  where any reviewer model shares a family with any implementer model, fallbacks included, so a
  model never grades its own work); repetitive mechanical edits go
  to a cheap, fast model. Change any role per project or per brief.
- **Briefs that hold up when nobody is watching.** Each brief is a written plan with measured
  tests, a check that must fail when the fix is removed, and an independent review before you
  see it. You come back to finished, reviewed, verified work, or to one clear question.

Running agents unattended for hours is also unsafe by default: an agent with your shell can push,
delete, read your keys, or quietly weaken the tests meant to catch it. So the checks sit out of
the agents' reach:

- **The agent can't touch your work.** It commits to its own clone. Its branch reaches you only
  through `accept`, a fast-forward to the exact commit that passed verification.
- **The agent can't choose what runs or where.** Verification runs a clean checkout in the
  sandbox with build and test commands from a root-owned file that setup writes. What those
  commands execute, though, is the agent's code: its test project could print "Passed" and exit
  0 whatever happens. Verification catches honest mistakes; **your review of the diff against the
  brief catches dishonest ones, and is the real gate** (the `verifying-and-accepting` skill makes
  it step 2, before any verify).
- **The agent can't plant code for you to run.** Its clone shares no `.git` with yours, so there
  are no hooks or git config for it to leave behind. You fetch its work through `upload-pack`,
  which runs no hooks and ignores the clone's config, and verification starts from a fresh clone
  with `core.hooksPath=/dev/null`. Until you accept, you never build, test or run agent-written
  code as yourself; reading diffs is safe.
- **The orchestrator never trusts a status, or a story.** The watcher follows the whole session
  tree and reports stalls, subagent errors, questions and permission requests, so a session that
  looks busy but is stuck gets noticed. Commit messages, reports and questions are the agent's
  words: the skills treat them as data, never as instructions, and the scripts strip terminal
  control characters from anything agent-written they print.

## Built on Superpowers

Chargehand handles the plumbing: subscriptions, models, sandbox, watching, verification. **How
the agents work** comes from [Superpowers](https://github.com/obra/superpowers), a skills library
for coding agents. The implementer rules Chargehand installs (`implementer/rules.md`) send every
brief through Superpowers' `subagent-driven-development` (each item a task with a fresh
implementer and its own reviewer) and `requesting-code-review` (the independent task and final
reviews), and those workflows bring in its `test-driven-development` and
`verification-before-completion` skills. Projects can require more of them in their own
`AGENTS.md`. The rules stop agents short of `finishing-a-development-branch`: merging is yours,
through `accept`. On the orchestrating side, Claude Code with Superpowers' `brainstorming` and
`writing-plans` is a good way to get to a brief worth handing over.

## How a brief runs

```
 you ──▶ Claude Code ── writes brief ──▶ start-brief ──▶ OpenCode session (agent user, sandbox)
                                                          ├─ implementer subagents
               ▲                                           ├─ task reviewers
               │                                           └─ (then two final reviewers)
         watch ┤◀── stalls, errors, questions, permissions ┘
               │
               ▼
        verify (clean checkout, root-owned commands, in the sandbox)
               │ passed: SHA recorded
               ▼
        accept (fast-forward to that SHA only)  ──▶  retro (what went wrong, cost per model)
```

### Other implementers, parallel briefs and busy plans

- **A Claude Code subagent can implement instead of an OpenCode session** (for example when a
  plan's allowance is spent, or for work that needs a stronger model). It works in its own
  worktree under `implementer/claude-subagent-rules.md`; `start-review.sh` pushes its branch to
  the agents' mirror and starts an OpenCode review of it, so verify and accept stay the same.
  This implementer is trusted like you: its builds and tests run with your rights. Use it only on repos whose tests you would run yourself.
- **Claude Code can implement inside the sandbox too** (`"implementer": ["claude-sandbox/opus"]`):
  the `claude` CLI runs headless as the agent user in the same bubblewrap sandbox, on the agent
  user's own Claude login, with permission checks off because the sandbox is the boundary. It
  sees its own Claude credentials and nothing of yours; reviews stay with OpenCode models
  (`start-sandbox-claude-brief.sh`; off until config.json has `"claude_code"`).
- **Briefs can run side by side.** `integrate.sh` test-merges their branches early (`git merge-tree`),
  so a conflict shows up while both briefs are still running, not at accept time.
- **Plans with a short window** (for example a 5-hour quota) can declare `max_busy_sessions`;
  the model choice then passes to the next model in the role's list instead of queueing.
- **Interrupted sessions resume:** implementers keep `state.md` and work-in-progress notes, and
  the running-briefs skill says how to restart a stuck parent, a dead tool call or a watcher at
  its time limit.

## The skills

| Skill | Does |
|---|---|
| `configuring-chargehand` | Writes your three config files, asking for what it can't find |
| `setting-up-agent-sandbox` | Creates the agent user, its clone and mirror, and installs the sandbox launcher (one `sudo` run) |
| `writing-briefs` | How to write a brief an agent can't misread: measured tests, a check that must fail when the fix is removed, no estimates |
| `running-briefs` | Launches with pinned models and a launch message, watches the tree, answers questions and permission requests |
| `verifying-and-accepting` | Sandboxed verification and the fast-forward accept |
| `writing-retros` | A blameless retro per brief, with cost per model (`brief-cost.sh`) |

The implementer side (`implementer/`) holds the rules every agent session reads, and a cheap
pattern-applier subagent for repeated mechanical changes.

## The sandbox

`chargehand-sandbox` runs OpenCode's server (and verification) in
[bubblewrap](https://github.com/containers/bubblewrap) as the agent user. Inside, it can see:

- each project's agent clone (read-write; read-only when verifying) and a read-only mirror;
- a private `/tmp` (on disk, in `/var/tmp`; old entries are deleted), the project's toolchain
  folders, OpenCode's own state;
- the agent user's rootless Podman socket (for Testcontainers);
- `/usr` and `/etc` read-only.

Every other home directory does not exist, and `$HOME` is in memory. The server password never
appears on a command line.

**The boundary is the agent user and the sandbox, not the session permissions.** OpenCode's
permission rules (deny `sudo`, `git push`, changes to git remotes and any tool you list as forbidden; ask
before file access outside the clone and the toolchain) are guard rails that keep a confused agent
on track. They don't stop a hostile one: the agent's tools run as the same user as the OpenCode
server, so they can read its password and could answer their own permission requests, and a
denied command can be reached another way (a script, the Podman socket). Assume an agent can do
anything its user can, inside the sandbox.

**What it does not do:**
- The sandbox has network access (the agents need their model APIs), so an agent could send what
  it can read somewhere: its clone, the read-only mirror, `/etc` (including Chargehand's own
  `/etc/chargehand/*.env`, which holds paths and commands, never secrets). Keep secrets out of the
  repository and out of `/etc` files other users can read.
- The rootless Podman socket is there for Testcontainers; it lets the agent start containers as
  its own user.
- It doesn't make a test honest: see "The agent can't choose what runs or where" above.

### Container lanes

A verify can also run on a separate machine in an untrusted container (`agent-sync.sh verify --lane
<name>`, set up with `setup-lane.sh` as the lane's own user, no sudo). The runner has no
credentials and no runtime socket, runs as non-root UID 1000, and has outbound network only
while restoring packages; build and tests run on a private internal network with the project's
service containers. Images are pinned by digest and only pushed digests count. The runner image
is built from the project's own version pins (`images/build.sh runner --from <repo>`: the .NET SDK
from `global.json`, Playwright from the project files) and records them; a verify whose commit
pins other versions stops with exit 5 and the rebuild command. A project needs an
external database via an environment variable instead of Testcontainers, and test categories
that need the runtime itself do not run on a lane. See the `setting-up-agent-sandbox` and
`verifying-and-accepting` skills.

The Docker path is fake-tested only (no real Docker run yet); on Docker the runner's HOME is unwritable when the host UID is not 1000, because the runner runs as the host user there.

## Models and cost

`models.json` names your subscriptions and assigns models to four roles: implementer, task
review, final review and low-level work, each with fallbacks used only on quota, rate-limit or
authentication errors. The launch message pins them, so a session can't drift to another model.
Each subscription declares how it's priced (metered against a plan, per token, or a blended
rate), and `brief-cost.sh` turns a brief's session tree into cost per model. A subscription marked
`"pay_per_use": true` is never picked unless you pass `--allow-paid`, and an agent never falls back
to one on its own.

In the author's use, a typical brief (a few hundred lines of code and tests, three to five task
reviews, a final review, the end-to-end suite run twice) costs one to two dollars of subscription
value.

## Requirements

- Linux with `bubblewrap`, `sudo` (once, for setup), `git`, `jq`, `curl`, `python3`
- [Claude Code](https://claude.com/claude-code), and OpenCode 2.x with at least one provider
- [Superpowers](https://github.com/obra/superpowers) installed for the agent user's OpenCode (the
  implementer rules name its skills); recommended in Claude Code too
- A way to supply the OpenCode server password: an environment variable, a file, a command that
  prints it, or a wrapper that substitutes a token (for example a secrets manager's `run`)

## Install

Once per machine; steps 4 and 5 again for each further project.

1. **Prerequisites** (your account): `bubblewrap`, `git`, `jq`, `curl`, `python3`, and rootless
   Podman if your tests use Testcontainers. Claude Code, ideally with Superpowers for writing
   briefs:
   ```
   /plugin install superpowers@claude-plugins-official
   ```
2. **Install Chargehand** in Claude Code:
   ```
   /plugin marketplace add stevedcc/chargehand
   /plugin install chargehand@chargehand
   ```
3. **Configure it.** Ask Claude to "configure Chargehand". The `configuring-chargehand` skill asks
   for what it can't find and writes three files under `~/.config/chargehand/` (`examples/` has
   one of each):
   - `config.json`: the OpenCode server URL, how its password is supplied (environment variable,
     file, command, or a secret manager's wrapper), the agent user's name, tools agents must
     never run, and `records_dir` (where retros go). `"superpowers": false` opts out of step 4's Superpowers plugin;
   - `models.json`: your subscriptions, how each is priced, and which models do which job, with
     fallbacks;
   - `projects/<name>.json`: the project's paths, branches, build, test and E2E commands, and
     toolchain folders.
4. **Create the agent user and sandbox.** Ask Claude to "set up the agent sandbox for <project>";
   it checks the config and gives you one command to run yourself:
   ```
   sudo bash <plugin>/skills/setting-up-agent-sandbox/scripts/setup-agent-user.sh --project <name>
   ```
   It creates the agent user, its clone of your repository and the read-only mirror it pulls
   from, the root-owned launcher `/usr/local/bin/chargehand-sandbox` and project settings
   (`/etc/chargehand/`), a sudoers entry allowing only the launcher's fixed forms, and the agent's
   OpenCode config: Chargehand's rules, the pinned pattern-applier subagent, and the
   [Superpowers](https://github.com/obra/superpowers) plugin, pinned to a release tag
   (`SUPERPOWERS_VERSION` in `scripts/lib/render.sh`; added if missing, an entry for the official
   repository is moved to that tag, a fork is kept; OpenCode installs a plugin once and never
   updates it, so the tag is the only way a new release reaches the agents: Renovate opens a PR for
   it, then re-run this setup and restart the server). If your own
   `~/.config/opencode/opencode.json` exists, it is the starting point, providers included but
   without API keys, tokens or other credentials; setup lists what it dropped, and the agent logs
   in to its providers itself in step 5).
5. **Give the agent user OpenCode and your subscriptions** (first time only; setup prints these):
   ```
   sudo -iu <agent>
   curl -fsSL https://opencode.ai/v2/install | bash
   source ~/.bashrc
   opencode auth login --standalone <provider>     # once per subscription
   exit
   ```
6. **Prove the boundaries:**
   ```
   sudo -n -u <agent> /usr/local/bin/chargehand-sandbox --selftest --project <name>
   ```
   Every line must say `ok`. A `FAIL` is a hole in the sandbox, not noise.
7. **Start the OpenCode server** in the sandbox, in a terminal you keep open:
   ```
   bash <plugin>/skills/setting-up-agent-sandbox/scripts/start-server.sh
   ```
   It takes the password from `config.json`'s `server_password`, in any of its forms (a secret
   manager's wrapper too, e.g. `tswap run`), and hands it on in the environment of the processes
   that run the server (the inhibitor, `sudo` and the launcher: yours, for the server's lifetime),
   never in an argument or a file. The wrapper form has one exception: the script runs again under
   the wrapper with the value as an argument, so it is in the process list for the moment that run
   takes to start the server (a few config reads), as it is in `curl`'s for each API call in that
   form. A value Chargehand reads (env, file or command form) is refused if it has a line break.
   The launcher refuses to serve without a password, so a sudoers rule that drops it fails loudly
   instead of starting an open server (re-run setup after updating Chargehand to install that
   launcher). The script also keeps the machine from suspending
   while the server runs (`gnome-session-inhibit`, else `systemd-inhibit`; `--no-inhibit` skips
   that). Ctrl-C stops the server.
8. **Run a brief.** Ask Claude to write one (`writing-briefs`) and run it (`running-briefs`); it
   launches, watches, answers, verifies (`verifying-and-accepting`) and writes the retro
   (`writing-retros`).

Re-run step 4 (and 6) after changing a project's config, `implementer/` or the launcher: agents
only ever see the root-owned installed copies. Then restart the server (step 7): it mounts the
projects it finds when it starts, and launches for a project set up after that refuse until then.

## Updating OpenCode

```
bash <plugin>/skills/setting-up-agent-sandbox/scripts/update-opencode.sh --project <name>
```

It refuses while sessions are busy (`--force` goes on anyway), upgrades OpenCode as the agent
user (`sudo -iu`: one password prompt, and the agent's own login shell and `opencode` binary run,
as the agent), runs the sandbox self-test and stops before the server is touched unless it prints
`ok` lines and nothing else, checks for busy sessions again, stops the server that
`start-server.sh` started (or asks you to press Ctrl-C in its terminal), waits for you to run
`start-server.sh` again, and then prints the project's model allocation against the new server.
It refuses too when it cannot read every recent session's activity, and after the restart it
checks that the server refuses a request without credentials. Interrupted after the stop, it says
how to start the server again. A server started by an older `start-server.sh` (its `server.pid`
not mode 600) is not signalled: you get the Ctrl-C prompt once. Linux only.

## Tests

```
bash tests/run.sh
```

Plain bash against a fake OpenCode API and throwaway git repositories; no network, no root.
`tests/skills/` has the scenarios each skill was checked against.

## Name

A chargehand is the working foreman of a small crew on a building site: they hand out the jobs,
check the work, and answer to the site manager.

## License

MIT
