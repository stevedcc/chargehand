---
name: setting-up-agent-sandbox
description: Use when giving headless coding agents their own user and sandbox for a repo, adding a project to it, or after editing the sandbox launcher, the implementer rules or a project's config
---

# Setting up the agent sandbox

## Overview
Agents are untrusted contributors. They run as their own unprivileged user, in their own clone,
inside bubblewrap, and **nothing they write is ever executed as the owner before accept**.
Shared repos the agent can write to, and running the agent's tests as yourself, are the two
mistakes this skill prevents.

## The fork model
```
owner repo --push--> mirror (bare, owned by the owner, read-only to the agent)
                       | agent pulls (origin)
                       v
                  agent clone (owned by the agent user; agent commits here, never pushes)
owner repo <--fetch-- agent clone   (git fetch with upload-pack only: no hooks, no config)
```
- The owner fetches agent branches into `agent/*` and **reads** diffs; that is safe.
- Agent code runs only inside the sandbox: OpenCode's server, and `verify` (a separate clean
  checkout, as the agent user). Never `build`/`test`/start agent commits as the owner, not even
  in a throwaway worktree: the code runs with the owner's rights.
- No shared group-writable repo, no shared `.git`, no agent push anywhere.
- Work reaches the owner's branch only through `verifying-and-accepting`: fetch, read, sandboxed
  verify, then a **fast-forward** of exactly the verified commits. Never merge, squash or
  cherry-pick agent work. The owner pushes only the target branch to the mirror
  (`agent-sync.sh push`), never `--all`.

## Steps
1. Config first: `bash ../configuring-chargehand/scripts/check-config.sh --project <name>`
   must pass.
2. The owner runs (one `sudo` step; give it ready to paste, never run sudo yourself):
   `sudo bash <plugin>/skills/setting-up-agent-sandbox/scripts/setup-agent-user.sh --project <name>`
   It creates the user, mirror, clone, root-owned launcher (`/usr/local/bin/chargehand-sandbox`),
   root-owned project env (`/etc/chargehand/`), rules (`/usr/local/share/chargehand/`),
   sudoers (launcher's fixed forms only) and the agent's OpenCode config. If the owner has an
   `opencode.json`, it is copied without credentials (setup lists the dropped paths): providers log
   in as the agent user, step 3.
3. First time only, as the agent user: install OpenCode and log in to each subscription provider
   (setup prints the commands).
4. Proof: `sudo -n -u <agent> /usr/local/bin/chargehand-sandbox --selftest --project <name>`
   must print only `ok` lines. Read every line; a `FAIL` is a broken boundary, not noise.
5. The owner starts the server in a terminal they keep open:
   `bash <plugin>/skills/setting-up-agent-sandbox/scripts/start-server.sh`. It reads the
   password from `config.json`'s `server_password` (any form, the wrapper too; a value read in the
   env, file or command form is refused if it has a line break), passes it on in the environment of the inhibitor, sudo and the launcher (in
   the wrapper form it is also in one argument while the script starts again under the wrapper),
   and inhibits suspend while the server runs. Exit 1 means a
   server already answers at `server_url`.
   The server mounts the projects set up when it starts. **After setting up a new project (or
   re-running setup for one), restart the server**: until then it has no mount of that project's
   clone, and `start-brief.sh` and `start-review.sh` refuse to launch for it.

**Re-run step 2 and 4 after any change** (the launcher's verify exit codes, lock and timeout, and `verify_timeout_min` in a project's config, only reach the agent after step 2) to `sandbox.sh`, `implementer/` or a project config:
agents only see the root-owned installed copies.

## Claude Code as the implementer (sandbox-Claude engine)
Briefs can be implemented by Claude Code run headless (`claude -p`) as the agent user, inside the
same bubblewrap sandbox, on the agent user's own Claude subscription login. It is off until
config.json has a `"claude_code"` object (`{}` takes the defaults; keys, `~` meaning the agent's
home: `bin` `~/.local/bin/claude`, `install_dir` `~/.local/share/claude`, `config_dir`
`~/.claude`, `config_file` `~/.claude.json`, `""` to not bind it).
1. Add `"claude_code": {}` to config.json, then the owner re-runs setup (step 2). It renders the
   Claude settings into each project's env, adds the launcher form `--claude --project <p> --tag *`
   to the sudoers rule (the launcher refuses anything but `--claude --project <p> --tag <tag>
   --model <model> [--resume <uuid>]`), creates the exchange folder (`<mirror's folder>/exchange/<p>`,
   or the project's `exchange` key; the owner's, read-only to the agent) and installs
   `sandbox-claude-rules.md` beside `rules.md`.
2. First time only, as the agent user (setup prints these; never with the owner's login):
   `sudo -iu <agent>`, `curl -fsSL https://claude.ai/install.sh | bash`,
   `~/.local/bin/claude auth login` (open the URL it prints, sign in with the subscription for the
   agents), `~/.local/bin/claude auth status --text`, `exit`.
3. Self-test (step 4): with `claude_code` set it adds a `Claude Code:` section, and both lines must
   say ok: `claude binary` (runs `--version` inside the sandbox) and `claude logged in`
   (`claude auth status --json` reports `"loggedIn": true`).

**The boundary:** the run sees what OpenCode's server sees, plus the agent user's Claude Code
install (read-only), its `~/.claude` and `~/.claude.json` (read-write: credentials, token
refresh, session transcripts for `--resume`) and the brief's exchange folder (read-only; its
messages arrive on the FIFO `input` there, mode 0644, the owner's: the agent cannot write it
because it is neither its owner nor in a group with write, not because of the read-only bind, which
does not stop writes to a FIFO; the launcher refuses a FIFO writable by group or others). So the
agent can read its own Claude credentials, as an OpenCode agent can read its providers' logins;
nothing of the owner's is mounted, the owner's `~/.claude` included. Permission checks are
skipped (`--dangerously-skip-permissions`): bubblewrap and the agent user are the boundary, as for
OpenCode. No MCP servers (`--strict-mcp-config`, empty config); `DISABLE_AUTOUPDATER=1` and
`CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1`. OpenCode's server never gets the Claude mounts.
Updating Claude Code: as the agent user, `~/.local/bin/claude update`, then the self-test.

## The private /tmp
The agents' `/tmp` is `/var/tmp/chargehand-<agent>` on the host, and verify's is the same with
`-verify`: on disk, because `/tmp` is memory on many systems. The self-test fails if it is in memory.
The server deletes old entries when it starts and every hour (it says what in its terminal).

- **Settings:** `config.json`'s `"private_tmp": {"parent": "/var/tmp", "max_age_days": 2}` (these are
  the defaults; `0` never deletes). They reach the sandbox with setup, run for every project, and a
  restart of the server.
- **Age** is that of the newest thing inside an entry. The folders `opencode` and `claude-<uid>`,
  which all sessions share, are judged by what they hold.
- **Kept whatever its age, and named:** what a running process has open, and a repository with
  uncommitted changes, a stash, or commits that no ref of a clone or mirror has, those only its
  reflog still has included. So is one that cannot be read, that a worktree elsewhere belongs to, or
  whose git filters need to write (Git LFS). These pile up: look at them now and then.
- **By hand:** `sudo -n -u <agent> /usr/local/bin/chargehand-sandbox --clean-tmp --dry-run` lists what
  would go; without `--dry-run` it goes.
- Setup tells systemd-tmpfiles to leave the folders alone (`/etc/tmpfiles.d/chargehand.conf`).
- After the update that moved them, sessions no longer see what they had in the old
  `/tmp/chargehand-<agent>`. The cleaner empties that folder by the same rules.

## Updating OpenCode
The owner runs `bash <plugin>/skills/setting-up-agent-sandbox/scripts/update-opencode.sh --project <name>`
(it asks for their sudo password for the upgrade; give it ready to paste, never run it yourself).
It refuses while sessions are busy (`--force` only with the owner's yes: their work stops), upgrades,
self-tests (no `ok` line, or a `FAIL` or any other line but a section header, stops it before the server is touched), checks for busy
sessions again (a brief may have started meanwhile; activity it cannot read counts as busy), stops the server, waits
for `start-server.sh` to be run again, checks the server refuses a request with no password, and prints the model allocation. Read the self-test lines
and the allocation as in steps 4 and 1.

## Updating the agents' Superpowers
The agents' OpenCode loads the Superpowers plugin pinned to `SUPERPOWERS_VERSION`
(`scripts/lib/render.sh`). OpenCode installs a plugin once and never fetches it again, so the pin is
the only way a new release reaches the agents. Renovate opens a PR when Superpowers tags a release
(no automerge: it changes how the agents work). After the owner merges it, the owner re-runs the
agent setup (step 2; it moves the official plugin entry to the new tag and says so), then restarts
the OpenCode server when no session is busy: a running server keeps the old version until then.
Only a **string** plugin entry for the official repository is moved. An object entry
(`{"package": ..., "options": ...}`) that names superpowers, or a fork, is left as it is and stops the
pin from being added: pin such an entry by hand.

## Container lane
A lane is a machine (or a dedicated user on one) that verifies commits in an untrusted runner
container, as an alternative to the bubblewrap verify above. The runner has no credentials and no
runtime socket, runs as non-root UID 1000 (the controller fixes folder ownership), and has
outbound network only while restoring. Bind mounts are relabelled on SELinux hosts. The runner
and service images are pinned by digest, and only a pushed digest counts. A project needs an
external database through an env var instead of Testcontainers, and its trusted-only test
categories (`Container`, `ReadyToRun` for the reference project) do not run on a lane. Details:
skill `verifying-and-accepting`, "Verifying on a lane".
The Docker path is fake-tested only (no real Docker run yet); on Docker the runner's HOME is unwritable when the host UID is not 1000, because the runner runs as the host user there.

Owner steps (sudo, on the lane machine): the dedicated user with rootless Podman (lingering, so
its socket is up without a login), the RAM, a registry login to push the runner image. Then:
1. Build and push the runner image from the project's own pins:
   `images/build.sh runner --from <project repo> --browsers "<list>" --tag <registry/repo:tag> --push`
   (`--rev <rev>` for another commit than HEAD; `--platforms linux/amd64` when every lane is x86,
   the emulated arm64 build takes long). It reads the .NET SDK from `global.json` and the
   `Microsoft.Playwright` version from the project files, and the image records both as labels.
   A project that pins only the SDK passes `--sdk` and `--playwright` by hand instead (`--from`
   needs both). Put its digest and the services' digests in
   `~/.config/chargehand/lane.json` (shape: `examples/lane.json`, whose all-zero digests are
   placeholders that pass `lane_check` and run nothing).
2. As the lane user, no sudo: `bash <plugin>/skills/setting-up-agent-sandbox/scripts/setup-lane.sh --project <name>`.
   It checks `lane.json` and the runtime, installs `~/.local/bin/chargehand-lane`, creates the
   bare repo and work folder, and prints the `lanes.json` entry. Exit 2 is a config problem
   (read its message), 4 the runtime does not answer. Re-run after updating Chargehand.

Keeping the image current: when a project's Renovate bumps its SDK or Playwright, the next lane
verify of such a commit exits 5 before any container starts, names the version that differs and
prints the `build.sh --from` command to rebuild; the owner rebuilds, pushes and updates
`runner_image`. An image built before images carried their versions has no labels, so expect one
rebuild after updating Chargehand. A `global.json` with comments (legal for `dotnet`) makes every
lane verify of that project refuse with "pins cannot be read" until the comments go. The Debian
base updates through Renovate in Chargehand (digest pins, merged by themselves); a rebuild picks
it up.
3. On the requester: add that entry to `lanes.json` and `<lane-user>@<box>` to `~/.ssh/config`.

## Red flags
| Thought | Reality |
|---|---|
| "I'll just run their tests in a worktree" | That executes untrusted code as the owner. Use `verify`. |
| "A shared hand-off repo is simpler" | The agent could then write refs and hooks the owner fetches. |
| "Self-test mostly passed" | Every FAIL is a hole. Fix before any brief. |
| "I'll merge or cherry-pick their branch" | Accept is a fast-forward of what verify ran, nothing else. |
