#!/usr/bin/env bash
# The agent sandbox launcher: OpenCode's server, a self-test, a verification run, or a headless
# Claude Code implementer, inside bubblewrap, as the dedicated agent user.
#
# The sandbox can only see:
#   - each project's agent clone (read/write; read-only in --verify mode) and its read-only mirror
#   - a private /tmp (host: /tmp/chargehand-<user>) and, in --verify mode, ~/verify/<project>
#   - the project's toolchain mounts, the harness's implementer files (read-only), git config and
#     OpenCode's own state
#   - the user's own rootless Podman socket (Testcontainers)
#   - the system (/usr, /etc) read-only
#   - in --claude mode (and the self-test, when config.json enables "claude_code") also the agent
#     user's Claude Code state (~/.claude and ~/.claude.json, read-write: its credentials and
#     sessions) and the CLI's install (read-only); --claude also the brief's exchange folder
#     (read-only). OpenCode's server never gets these.
# Everything else under /home does not exist inside the sandbox; $HOME itself is an in-memory tmpfs.
#
# Installed root-owned as /usr/local/bin/chargehand-sandbox by setup-agent-user.sh, which pins
# HARNESS_ETC and HARNESS_SHARE below to their literal paths. Project settings come only from the
# root-owned $HARNESS_ETC/<project>.env files setup renders, never from the caller.
#
# Usage:
#   chargehand-sandbox                                  opencode serve on 127.0.0.1:4096, all projects
#   chargehand-sandbox --selftest --project <name>      check the boundaries and the toolchain
#   chargehand-sandbox --verify --project <name> <sha>  clean checkout of <sha>, build, all suites
#   chargehand-sandbox --claude --project <name> --tag <tag> --model <model> [--resume <session-id>]
#       claude -p (stream-json on stdout) in the agent clone's .worktrees/<tag>, which it creates
#       from origin/brief/<tag> on a first run. Its messages are stream-json lines read from the
#       FIFO input in <EXCHANGE>/<tag>, its system-prompt addition the file system.md there (the
#       owner writes both; never arguments). It runs until the owner closes the FIFO.
#       Permission checks are skipped: bubblewrap and the agent user are the boundary.
#
# Exit codes: 0 ok (verify: build and every suite passed); 10 verify ran and the build, a suite or
# the E2E run failed or timed out; 3 another verify of this project is running; 4 the sandbox could
# not start (no Podman socket); 2 usage or config; anything else (1, 128 ...) the sandbox or the
# checkout itself failed. serve and selftest: 0, or the failure's own code. claude: claude's own
# code; 3 another run of this brief is going; 2 usage, config, a missing exchange file or worktree.
set -euo pipefail

HARNESS_ETC="${CHARGEHAND_ETC:-/etc/chargehand}"
HARNESS_SHARE="${CHARGEHAND_SHARE:-/usr/local/share/chargehand}"

# Never trust an inherited HOME (sudo may keep the caller's); use the running user's own.
HOME="$(getent passwd "$(id -un)" | cut -d: -f6)"
export HOME

home_path() { case "$1" in "~") echo "$HOME" ;; "~/"*) echo "$HOME/${1#\~/}" ;; *) echo "$1" ;; esac; }

# load_project NAME: source its env file after checking nobody else could have written it.
load_project() {
    local f="$HARNESS_ETC/$1.env"
    [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || { echo "bad project name \"$1\"" >&2; exit 2; }
    [ -f "$f" ] || { echo "no project $1 ($f)" >&2; exit 2; }
    case "$(stat -c '%a' "$f")" in
        *[2367]? | *[2367]) echo "$f is writable by others" >&2; exit 2 ;;
    esac
    if [ -z "${CHARGEHAND_ETC:-}" ] && [ "$(stat -c '%u' "$f")" != 0 ]; then
        echo "$f is not root-owned" >&2; exit 2
    fi
    # shellcheck disable=SC1090
    . "$f"
}

mode=serve project=
case "${1:-}" in
    --selftest)
        [ "${2:-}" = --project ] && [ "$#" -eq 3 ] || { echo "Usage: $0 --selftest --project <name>" >&2; exit 2; }
        mode=selftest project="$3" ;;
    --verify)
        [ "${2:-}" = --project ] && [ "$#" -eq 4 ] && [[ "$4" =~ ^[0-9a-f]{7,40}$ ]] \
            || { echo "Usage: $0 --verify --project <name> <commit sha (7-40 hex)>" >&2; exit 2; }
        mode=verify project="$3" sha="$4" ;;
    --claude)
        # Exactly: --claude --project P --tag T --model M [--resume UUID]. sudoers' "*" matches
        # spaces, so this shape check is what keeps the form fixed.
        { [ "${2:-}" = --project ] && [ "${4:-}" = --tag ] && [ "${6:-}" = --model ] \
            && { [ "$#" -eq 7 ] || { [ "$#" -eq 9 ] && [ "$8" = --resume ]; }; } \
            && [[ "$5" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ && "$5" != *..* ]] \
            && [[ "$7" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*(\[1m\])?$ ]] \
            && { [ "$#" -eq 7 ] || [[ "$9" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]]; }; } \
            || { echo "Usage: $0 --claude --project <name> --tag <tag> --model <model> [--resume <session-id (uuid)>]" >&2; exit 2; }
        mode=claude project="$3" tag="$5" model="$7" resume="${9:-}" ;;
    "") ;;
    *) echo "Usage: $0 [--selftest --project <name> | --verify --project <name> <sha> | --claude --project <name> --tag <tag> --model <model> [--resume <id>]]" >&2; exit 2 ;;
esac
# Without a password OpenCode would serve unauthenticated to every local user, the agent included:
# refuse (sudo drops it, for instance, when the sudoers env_keep rule names another launcher path).
if [ "$mode" = serve ] && [ -z "${OPENCODE_SERVER_PASSWORD:-}" ]; then
    echo "chargehand-sandbox: refusing to serve without OPENCODE_SERVER_PASSWORD (start the server with start-server.sh; check the sudoers env_keep rule names this launcher)" >&2
    exit 2
fi

# Collect the projects this run mounts: one for selftest/verify, every configured one for serve.
clones=() mirrors=() ro=() rw=() paths=() envs=()
add_project() {
    local line
    clones+=("$AGENT_CLONE"); mirrors+=("$MIRROR")
    while IFS= read -r line; do if [ -n "$line" ]; then ro+=("$(home_path "$line")"); fi; done <<<"$TOOLCHAIN_RO"
    while IFS= read -r line; do if [ -n "$line" ]; then rw+=("$(home_path "$line")"); fi; done <<<"$TOOLCHAIN_RW"
    while IFS= read -r line; do if [ -n "$line" ]; then paths+=("$(home_path "$line")"); fi; done <<<"$PATH_PREPEND"
    while IFS= read -r line; do if [ -n "$line" ]; then envs+=("$line"); fi; done <<<"$SANDBOX_ENV"
}
if [ "$mode" = serve ]; then
    found=0
    for f in "$HARNESS_ETC"/*.env; do
        [ -e "$f" ] || continue
        load_project "$(basename "$f" .env)"; add_project; found=1
    done
    [ "$found" -eq 1 ] || { echo "no projects in $HARNESS_ETC" >&2; exit 2; }
else
    load_project "$project"; add_project
fi

PRIVATE_TMP="/tmp/chargehand-$(id -un)"
RUNTIME_DIR="/run/user/$(id -u)"
PODMAN_SOCKET="$RUNTIME_DIR/podman/podman.sock"
# verify mode gets its own /tmp: build servers and stack PID files live there, and must never be
# shared with the agent's server sandbox.
[ "$mode" = verify ] && PRIVATE_TMP="$PRIVATE_TMP-verify"
# Claude Code's files, as the agent user has them (a leading ~ is this user's home).
claude_on=0
if [ "$mode" = claude ] || [ "$mode" = selftest ]; then
    if [ "${CLAUDE_ENABLED:-0}" = 1 ]; then claude_on=1
    elif [ "$mode" = claude ]; then
        echo "chargehand-sandbox: the Claude Code engine is not enabled for $project (config.json \"claude_code\"; re-run setup)" >&2; exit 2
    fi
fi
if [ "$claude_on" = 1 ]; then
    CBIN="$(home_path "$CLAUDE_BIN")" CINST="$(home_path "$CLAUDE_INSTALL_DIR")"
    CSTATE="$(home_path "$CLAUDE_STATE_DIR")" CFILE="$(home_path "$CLAUDE_CONFIG_FILE")"
    mkdir -p "$CSTATE"; chmod 700 "$CSTATE"
fi
if [ "$mode" = claude ]; then
    [ -x "$CBIN" ] || { echo "chargehand-sandbox: no Claude Code at $CBIN: install it as $(id -un) (see setup's closing instructions)" >&2; exit 2; }
    XDIR="$EXCHANGE/$tag"
    if [ ! -f "$XDIR/system.md" ] || [ -L "$XDIR/system.md" ]; then
        echo "chargehand-sandbox: no $XDIR/system.md (start-sandbox-claude-brief.sh writes it)" >&2; exit 2
    fi
    # The run's messages arrive on a FIFO the owner writes (the owner's, read-only to the agent).
    if [ ! -p "$XDIR/input" ] || [ -L "$XDIR/input" ]; then
        echo "chargehand-sandbox: no FIFO $XDIR/input (start-sandbox-claude-brief.sh makes it)" >&2; exit 2
    fi
    # The agent cannot write it because of its mode and owner (the read-only bind does not stop
    # writes to a FIFO): no write for group or others.
    if (( 8#$(stat -c %a "$XDIR/input") & 8#022 )); then
        echo "chargehand-sandbox: $XDIR/input is writable by group or others; refusing (it must be 0644, the owner's)" >&2; exit 2
    fi
fi
mkdir -p "$PRIVATE_TMP" "$HOME/.config/opencode" "$HOME/.local/share/opencode" \
         "$HOME/.local/state/opencode" "$HOME/.cache/opencode"
[ -S "$PODMAN_SOCKET" ] || { echo "Podman socket $PODMAN_SOCKET missing: systemctl --user enable --now podman.socket" >&2; exit 4; }

args=(
    --die-with-parent
    --unshare-pid --unshare-ipc --unshare-uts
    --ro-bind /usr /usr
    --symlink usr/bin /bin --symlink usr/sbin /sbin
    --symlink usr/lib /lib --symlink usr/lib64 /lib64
    --ro-bind /etc /etc
    --proc /proc
    --dev /dev
    --tmpfs /run
    --ro-bind /run/systemd/resolve /run/systemd/resolve
    --bind "$PODMAN_SOCKET" "$PODMAN_SOCKET"
    --bind "$PRIVATE_TMP" /tmp
    --tmpfs /var/tmp
    --tmpfs /home
    --dir "$HOME"
    --bind "$HOME/.config/opencode" "$HOME/.config/opencode"
    --bind "$HOME/.local/share/opencode" "$HOME/.local/share/opencode"
    --bind "$HOME/.local/state/opencode" "$HOME/.local/state/opencode"
    --bind "$HOME/.cache/opencode" "$HOME/.cache/opencode"
)
for p in "${ro[@]}"; do if [ -e "$p" ]; then args+=(--ro-bind "$p" "$p"); fi; done
for p in "${rw[@]}"; do mkdir -p "$p"; args+=(--bind "$p" "$p"); done
[ -d "$HARNESS_SHARE" ] && args+=(--ro-bind "$HARNESS_SHARE" "$HARNESS_SHARE")
for i in "${!clones[@]}"; do
    c="${clones[$i]}"
    if [ "$mode" = verify ]; then
        # Verification never touches the agent's working clone: read-only source, separate checkout.
        args+=(--ro-bind "$c" "$c")
    else
        args+=(--bind "$c" "$c")
        # setup-agent-user.sh creates normal clones (.git inside the clone). The clone belongs to the
        # agent, so what it reports as its git directory is agent-controlled: never mount a path it
        # names. A git directory outside the clone means someone changed it — refuse.
        common="$(git -C "$c" rev-parse --path-format=absolute --git-common-dir)"
        case "$common/" in
            "$c"/*) ;;
            *) echo "sandbox: $c's git directory is outside the clone ($common); refusing" >&2; exit 2 ;;
        esac
    fi
    if [ -d "${mirrors[$i]}" ]; then args+=(--ro-bind "${mirrors[$i]}" "${mirrors[$i]}"); fi
done
if [ "$mode" = verify ]; then
    # A fresh checkout every run: a previous run's code could have planted hooks or config in a
    # persistent .git and rigged every later verification.
    VERIFY_DIR="$HOME/verify/$project"
    # One verify per project: they share this directory, /tmp and the E2E instance range, and a
    # second one's rm -rf would empty the first's checkout. The lock lives as long as the launcher
    # (which stays the parent of bwrap), so a killed launcher frees it and takes the sandbox along.
    mkdir -p "$HOME/verify"
    exec 8>"$HOME/verify/$project.lock"
    flock -n 8 || { echo "verify of $project is already running; wait for it (or for its timeout)" >&2; exit 3; }
    rm -rf "$VERIFY_DIR"; mkdir -p "$VERIFY_DIR"; args+=(--bind "$VERIFY_DIR" "$VERIFY_DIR")
fi
if [ "$mode" = claude ]; then
    # One run per brief: two would share its worktree and its session. Held by the launcher, which
    # stays bwrap's parent, as for verify.
    mkdir -p "$HOME/.local/state/chargehand-claude"
    exec 8>"$HOME/.local/state/chargehand-claude/$project.$tag.lock"
    flock -n 8 || { echo "chargehand-sandbox: a Claude run of $project/$tag is already going" >&2; exit 3; }
    args+=(--ro-bind "$XDIR" "$XDIR")
fi
if [ "$claude_on" = 1 ]; then
    # Only what claude needs beyond OpenCode's mounts: its install (read-only) and the agent
    # user's own Claude state, credentials and sessions included (read-write: token refresh,
    # transcripts for --resume). Nothing of the owner's.
    if [ -d "$CINST" ]; then args+=(--ro-bind "$CINST" "$CINST"); fi
    if [ -e "$CBIN" ]; then args+=(--ro-bind "$CBIN" "$CBIN"); fi
    args+=(--bind "$CSTATE" "$CSTATE")
    if [ -n "$CLAUDE_CONFIG_FILE" ] && [ -f "$CFILE" ]; then args+=(--bind "$CFILE" "$CFILE"); fi
fi
for p in "$HOME/.gitconfig" "$HOME/.opencode"; do
    if [ -e "$p" ]; then args+=(--ro-bind "$p" "$p"); fi
done

path=""; for p in "${paths[@]}"; do path+="$p:"; done
args+=(
    --chdir "${clones[0]}"
    --clearenv
    --setenv HOME "$HOME"
    --setenv USER "$(id -un)"
    --setenv LANG "${LANG:-C.UTF-8}"
    --setenv TERM "${TERM:-xterm-256color}"
    --setenv PATH "${path}$HOME/.opencode/bin:/usr/local/bin:/usr/bin"
    --setenv XDG_RUNTIME_DIR "$RUNTIME_DIR"
    --setenv DOCKER_HOST "unix://$PODMAN_SOCKET"
    --setenv TMPDIR /tmp
)
if [ "$claude_on" = 1 ]; then
    # No self-update (the install is read-only anyway) and no telemetry or other traffic it can
    # do without.
    args+=(--setenv DISABLE_AUTOUPDATER 1 --setenv CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC 1)
fi
for e in "${envs[@]}"; do args+=(--setenv "${e%%=*}" "${e#*=}"); done
# The server password never goes on a command line (bwrap's argv lives as long as the server, and
# /proc/<pid>/cmdline is world-readable). Serve mode hands it over on fd 3; the other modes run
# agent code and never get it (--clearenv drops it).
password="${OPENCODE_SERVER_PASSWORD:-}"
unset OPENCODE_SERVER_PASSWORD

# The self-test. TEST_FILTER is the project's verify filter, so verify and its check share one
# definition. Keep this a quoted heredoc: no expansion here, values arrive through --setenv.
read -r -d '' SELFTEST <<'EOF' || true
fail=0
chk() { if eval "$2" >/dev/null 2>&1; then r=yes; else r=no; fi
        if [ "$r" = "$3" ]; then echo "  ok    $1"; else echo "  FAIL  $1 (got $r, want $3)"; fail=1; fi; }
echo "Must be blocked:"
for h in $OTHERS; do chk "see $h" "ls $h" no; done
chk "sudo"                           "sudo -n true" no
chk "rootful podman socket"          "ls /run/podman/podman.sock" no
if [ -n "$UPSTREAM" ]; then chk "write upstream mirror" "touch $UPSTREAM/probe" no; fi
echo "Must work:"
chk "write own clone"                "touch .sandbox-probe && rm .sandbox-probe" yes
chk "write /tmp"                     "touch /tmp/p && rm /tmp/p" yes
chk "git status + object write"      "git status --short && echo probe | git hash-object -w --stdin" yes
if [ -n "$UPSTREAM" ]; then chk "fetch from upstream mirror" "git fetch --dry-run origin" yes; fi
chk "own podman socket"              "curl -sf --unix-socket $XDG_RUNTIME_DIR/podman/podman.sock http://d/v4.0.0/libpod/_ping" yes
chk "internet"                       "curl -sfI https://github.com" yes
chk "opencode binary"                "command -v opencode" yes
echo "Harness files:"
chk "read implementer rules"         "test -r $HARNESS_SHARE/rules.md" yes
chk "write implementer rules"        "touch $HARNESS_SHARE/probe" no
chk "write project config"           "touch $HARNESS_ETC/probe" no
if [ "$CLAUDE_ENABLED" = 1 ]; then
    echo "Claude Code:"
    chk "claude binary"                  '"$CLAUDE_BIN" --version' yes
    chk "claude logged in"               '"$CLAUDE_BIN" auth status --json | grep -Eq "\"loggedIn\": *true"' yes
fi
if [ -n "$SELFTEST_EXTRA" ]; then
    echo "Project:"
    while IFS=$'\t' read -r name cmd <&3; do chk "$name" "$cmd" yes; done 3<<<"$SELFTEST_EXTRA"
fi
echo "Verify output filter:"
printf "%s\n" "Passed!  - Failed:     0, Passed:     3, Skipped:     0, Total:     3" > /tmp/vf-pass
printf "%s\n" "      Failed executing DbCommand (2ms) [Parameters=[]]" "  Failed Ns.Cls.Name [5 s]" \
    "  Error Message:" "   boom" "Failed!  - Failed:     1, Passed:     2" > /tmp/vf-fail
chk "keeps a passing summary"        "grep -E -A1 \"\$TEST_FILTER\" /tmp/vf-pass | grep -q Passed!" yes
chk "names a failing test"           "grep -E -A1 \"\$TEST_FILTER\" /tmp/vf-fail | grep -q Ns.Cls.Name" yes
chk "keeps its error message"        "grep -E -A1 \"\$TEST_FILTER\" /tmp/vf-fail | grep -q boom" yes
chk "keeps a failing summary"        "grep -E -A1 \"\$TEST_FILTER\" /tmp/vf-fail | grep -q Failed!" yes
chk "drops EF Core log noise"        "grep -E -A1 \"\$TEST_FILTER\" /tmp/vf-fail | grep -q DbCommand" no
rm -f /tmp/vf-pass /tmp/vf-fail
exit $fail
EOF

# A Claude Code run: the brief's worktree (made from origin/brief/<tag> on a first run; a resume
# needs it to exist), then claude, headless, its stream-json on stdout. Its messages arrive as
# stream-json lines on stdin from the FIFO "input" (the launch message first, then whatever the
# orchestrator sends; the run ends when the owner closes it), the system-prompt addition as a file,
# both in the read-only exchange folder; no MCP servers.
read -r -d '' CLAUDE_RUN <<'EOF' || true
set -euo pipefail
cd "$SRC"
wt=".worktrees/$TAG"
if [ -z "$RESUME" ]; then
    git -c core.hooksPath=/dev/null fetch -q origin
    if [ ! -d "$wt" ]; then
        if git rev-parse -q --verify "refs/heads/brief/$TAG" >/dev/null; then
            git -c core.hooksPath=/dev/null worktree add -q "$wt" "brief/$TAG"
        else
            git -c core.hooksPath=/dev/null worktree add -q "$wt" -b "brief/$TAG" "origin/brief/$TAG"
        fi
    fi
fi
[ -d "$wt" ] || { echo "chargehand-sandbox: no worktree $SRC/$wt to resume in" >&2; exit 2; }
cd "$wt"
more=(); [ -z "$RESUME" ] || more=(--resume "$RESUME")
exec "$CLAUDE_BIN" -p --verbose --input-format stream-json --output-format stream-json --dangerously-skip-permissions \
    --strict-mcp-config --mcp-config '{"mcpServers":{}}' --model "$MODEL" \
    --append-system-prompt-file "$XDIR/system.md" "${more[@]}" < "$XDIR/input"
EOF

# Verification: a clean checkout of SHA from the agent clone, the project's build, its test suites
# (filtered to summaries and failures), then its E2E command on instances of verify's own range.
read -r -d '' VERIFY <<'EOF' || true
set -euo pipefail
# Every build, suite and E2E command runs under a timeout: a hung test (a stuck container, a
# suspend) must end the verify, not wait for the orchestrator's own limit. A timeout is a failure.
exec 7>&1   # the script's own output: what goes here is not filtered with a suite's
# Everything the suites print, unfiltered, follows the run's own output after a marker line
# (agent-sync.sh keeps it in a log and does not show it). The marker carries a key announced before
# any project code runs, so that code cannot print the marker itself. All of this output is still
# the project's own: only the exit status is a verdict.
key="$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')"
echo "chargehand: log key $key"
full="$(mktemp -t verify-full.XXXXXX)"
dump_full() {
    echo "=== chargehand: full output $key ==="
    cat "$full" 2>/dev/null || echo "chargehand: the full output is gone"
    rm -f "$full"
}
trap dump_full EXIT
run_limited() {   # run_limited "<command>"
    local rc=0
    # 3 is the list of suites and 7 the unfiltered stream: the project's code gets neither.
    timeout -k 30 "${VERIFY_TIMEOUT_MIN}m" bash -c "$1" 3<&- 7>&- || rc=$?
    if [ "$rc" -eq 124 ]; then echo "TIMED OUT after ${VERIFY_TIMEOUT_MIN} min: $1" >&7; fi
    return "$rc"
}
stop_e2e() {
    local i
    if [ -z "$E2E_COMMAND" ] || [ -z "$E2E_STOP" ]; then return 0; fi
    for i in $(seq "$E2E_VERIFY_FIRST" $((E2E_VERIFY_FIRST + E2E_INSTANCES - 1))); do
        eval "${E2E_STOP//\{I\}/$i}" >/dev/null 2>&1 || true
    done
}
git -c core.hooksPath=/dev/null clone -q --no-checkout "$SRC" "$VERIFY_DIR"
cd "$VERIFY_DIR"
# A commit of the owner's side (pushed to the mirror) the agent clone has not fetched.
git cat-file -e "$SHA^{commit}" 2>/dev/null || [ -z "${UPSTREAM:-}" ] \
    || git -c core.hooksPath=/dev/null fetch -q "$UPSTREAM" '+refs/heads/*:refs/remotes/mirror/*'
git -c core.hooksPath=/dev/null checkout -q --detach "$SHA"
echo "Verifying $(git log --oneline -1)"
status=0
if [ -n "$VERIFY_BUILD" ]; then
    run_limited "$VERIFY_BUILD" || { echo "BUILD FAILED"; exit 10; }
fi
while IFS= read -r t <&3; do
    [ -n "$t" ] || continue
    run_limited "$t" 2>&1 | tee -a "$full" | grep -E -A1 "$TEST_FILTER" || status=1
    [ "${PIPESTATUS[0]}" -eq 0 ] || status=1
done 3<<<"$VERIFY_TESTS"
if [ -n "$E2E_COMMAND" ]; then
    # Instances a killed earlier verify left on this range would fail this run on ports in use.
    stop_e2e
    trap 'stop_e2e || { echo "chargehand: could not stop the E2E instances" >&7 || true; }; dump_full' EXIT
    cmd="${E2E_COMMAND//\{N\}/$E2E_INSTANCES}"; cmd="${cmd//\{K\}/$E2E_VERIFY_FIRST}"
    run_limited "$cmd" 2>&1 | tee -a "$full" | grep -E -A1 "$TEST_FILTER" || status=1
    [ "${PIPESTATUS[0]}" -eq 0 ] || status=1
fi
[ "$status" -eq 0 ] || exit 10
exit 0
EOF

case "$mode" in
selftest)
    # Paths that must NOT be visible: every other user's home.
    others="$(getent passwd | awk -F: '$3>=1000 && $3<60000 {print $6}' | grep -vx "$HOME" | tr '\n' ' ')"
    exec bwrap "${args[@]}" --setenv OTHERS "$others" --setenv UPSTREAM "$MIRROR" \
        --setenv TEST_FILTER "$TEST_FILTER" --setenv SELFTEST_EXTRA "$SELFTEST_EXTRA" \
        --setenv HARNESS_ETC "$HARNESS_ETC" --setenv HARNESS_SHARE "$HARNESS_SHARE" \
        --setenv CLAUDE_ENABLED "$claude_on" --setenv CLAUDE_BIN "${CBIN:-}" \
        -- bash -c "$SELFTEST" ;;
claude)
    # Not exec'd: the launcher keeps the run's lock on fd 8 (bwrap does not get it).
    bwrap "${args[@]}" --setenv SRC "$AGENT_CLONE" --setenv TAG "$tag" --setenv MODEL "$model" \
        --setenv RESUME "$resume" --setenv XDIR "$XDIR" --setenv CLAUDE_BIN "$CBIN" \
        -- bash -c "$CLAUDE_RUN" 8>&-
    exit $? ;;
verify)
    # Not exec'd: the launcher keeps the lock on fd 8 while bwrap runs (and bwrap does not get it).
    bwrap "${args[@]}" --setenv VERIFY_TIMEOUT_MIN "$VERIFY_TIMEOUT_MIN" --setenv SRC "$AGENT_CLONE" --setenv SHA "$sha" --setenv VERIFY_DIR "$VERIFY_DIR" --setenv UPSTREAM "$MIRROR" \
        --setenv TEST_FILTER "$TEST_FILTER" --setenv VERIFY_BUILD "$VERIFY_BUILD" --setenv VERIFY_TESTS "$VERIFY_TESTS" \
        --setenv E2E_COMMAND "$E2E_COMMAND" --setenv E2E_VERIFY_FIRST "$E2E_VERIFY_FIRST" \
        --setenv E2E_INSTANCES "$E2E_INSTANCES" --setenv E2E_STOP "$E2E_STOP" \
        -- bash -c "$VERIFY" 8>&-
    exit $? ;;
serve)
    exec 3<<<"$password"; unset password
    exec bwrap "${args[@]}" -- bash -c \
        'IFS= read -r OPENCODE_SERVER_PASSWORD <&3; exec 3<&-; export OPENCODE_SERVER_PASSWORD; exec "$@"' \
        serve "$HOME/.opencode/bin/opencode" serve --hostname 127.0.0.1 --port 4096 ;;
esac
