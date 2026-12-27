#!/usr/bin/env bash
# The agent sandbox launcher: OpenCode's server, a self-test, a verification run, or a headless
# Claude Code implementer, inside bubblewrap, as the dedicated agent user.
#
# The sandbox can only see:
#   - each project's agent clone (read/write; read-only in --verify mode) and its read-only mirror
#   - a private /tmp (host: /var/tmp/chargehand-<user>, on disk; config.json "private_tmp" names
#     another parent folder) and, in --verify mode, ~/verify/<project>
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
#   chargehand-sandbox --clean-tmp [--dry-run]          delete old entries of the private /tmp folders
#       (config.json "private_tmp".max_age_days, default 2; 0 never deletes). Kept: what a running
#       process has open, and git work that exists nowhere else, which is named. The server does
#       this when it starts and every hour while it runs.
#
# Exit codes: 0 ok (verify: build and every suite passed); 10 verify ran and the build, a suite or
# the E2E run failed or timed out; 3 another verify of this project is running; 4 the sandbox could
# not start (no Podman socket); 2 usage or config; anything else (1, 128 ...) the sandbox or the
# checkout itself failed. clean-tmp: 0; 1 something could not be checked or deleted. serve and selftest: 0, or the failure's own code. claude: claude's own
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
    # An env file of before these keys must not take over another project's values.
    PRIVATE_TMP_PARENT='' PRIVATE_TMP_MAX_AGE_MIN=''
    # shellcheck disable=SC1090
    . "$f"
    PRIVATE_TMP_PARENT="$(home_path "${PRIVATE_TMP_PARENT:-/var/tmp}")"
    PRIVATE_TMP_MAX_AGE_MIN="${PRIVATE_TMP_MAX_AGE_MIN:-2880}"
}

mode=serve project='' dry='' until_exit=''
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
    --clean-tmp)
        case "$#:${2:-}" in
            1:) ;;
            2:--dry-run) dry=1 ;;
            # Internal: the server's own cleaner, which ends with the server (not in the sudoers rule).
            3:--until-exit) until_exit="$3"; [[ "$until_exit" =~ ^[0-9]+$ ]] || exit 2 ;;
            *) echo "Usage: $0 --clean-tmp [--dry-run]" >&2; exit 2 ;;
        esac
        mode=clean ;;
    "") ;;
    *) echo "Usage: $0 [--clean-tmp [--dry-run] | --selftest --project <name> | --verify --project <name> <sha> | --claude --project <name> --tag <tag> --model <model> [--resume <id>]]" >&2; exit 2 ;;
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
if [ "$mode" = serve ] || [ "$mode" = clean ]; then
    found=0 tmp_parent='' tmp_age=''
    for f in "$HARNESS_ETC"/*.env; do
        [ -e "$f" ] || continue
        load_project "$(basename "$f" .env)"; add_project; found=1
        [ -n "$tmp_parent" ] || { tmp_parent="$PRIVATE_TMP_PARENT" tmp_age="$PRIVATE_TMP_MAX_AGE_MIN"; }
        [ "$tmp_parent:$tmp_age" = "$PRIVATE_TMP_PARENT:$PRIVATE_TMP_MAX_AGE_MIN" ] \
            || echo "chargehand-sandbox: warning: $f has other private_tmp settings; using $tmp_parent (run setup-agent-user.sh for every project)" >&2
    done
    PRIVATE_TMP_PARENT="$tmp_parent" PRIVATE_TMP_MAX_AGE_MIN="$tmp_age"
    [ "$found" -eq 1 ] || { echo "no projects in $HARNESS_ETC" >&2; exit 2; }
else
    load_project "$project"; add_project
fi

PRIVATE_TMP="$PRIVATE_TMP_PARENT/chargehand-$(id -un)"
# own_tmp DIR: DIR is a real folder of this user's. The default parent is world-writable, so another
# user could have made the folder, or a link in its place, first.
own_tmp() { [ -d "$1" ] && [ ! -L "$1" ] && [ -O "$1" ]; }

# The cleaner's inner half, run in a sandbox of its own by clean_tmp below: /tmp is the folder to
# clean, the clones and mirrors are read-only, there is no network. It has to run there because it
# runs git on repositories agents made, whose config can name commands to run.
# stdin: the entries in use, NUL-separated. REPOS: the clones and mirrors, one per line.
read -r -d '' CLEAN <<'EOS' || true
set -uo pipefail
cd /tmp || exit 1
# Everything below deletes: only ever in the folder meant, whatever /tmp turned out to be here.
[ "$(stat -c %d:%i .)" = "$FOLDER" ] || { echo "/tmp is not the folder to clean; nothing deleted"; exit 1; }
export GIT_OPTIONAL_LOCKS=0 GIT_NO_LAZY_FETCH=1 GIT_TERMINAL_PROMPT=0 GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
g() { local d="$1"; shift; timeout -k 5 120 git --git-dir="$d" -c core.fsmonitor=false -c core.hooksPath=/dev/null "$@" 2>/dev/null; }
declare -A busy=()
while IFS= read -r -d '' n; do busy["$n"]="in use by a running process"; done
# A repository another one borrows objects from (git clone --shared or --reference).
while IFS= read -r -d '' f; do
    while IFS= read -r a; do
        case "$a" in /tmp/*) ;; *) continue ;; esac
        IFS=/ read -r one two _ <<<"${a#/tmp/}"
        IFS=/ read -r own_one own_two _ <<<"${f#./}"
        [ "$one" = "$own_one" ] || busy["$one"]="another repository in /tmp uses its objects"
        [ "$one/$two" = "$own_one/$own_two" ] || busy["$one/$two"]="another repository in /tmp uses its objects"
    done < "$f"
done < <(find . -path '*/objects/info/alternates' -type f -print0 2>/dev/null)

# elsewhere: reads commits on stdin; true when every one is on a ref of a clone or mirror.
elsewhere() {
    local left here loose r; left="$(cat)"
    while IFS= read -r r; do
        [ -n "$left" ] || return 0
        [ -d "$r" ] || continue
        [ ! -d "$r/.git" ] || r="$r/.git"
        here="$(g "$r" cat-file --batch-check='%(objectname)' <<<"$left" | grep -v ' missing$')" || continue
        # Present is not enough: an object no ref reaches is garbage-collected there. Not --all: that
        # counts the HEADs of linked worktrees, the one being judged among them.
        loose="$(g "$r" rev-list --stdin --not --glob='refs/*' <<<"$here")" || continue
        left="$( { printf '%s\n' "$left" | grep -vxFf <(printf '%s\n' "$here"); printf '%s\n' "$loose"; } | grep . )"
    done <<<"$REPOS"
    [ -z "$left" ]
}
# hold ENTRY REPO: prints why the repository must be kept, or nothing. REPO is a .git (folder or
# file) or a bare repository. Whatever cannot be read is kept.
hold() {
    local e="/tmp/$1" d="/tmp/$2" wt='' common st p index
    [ "${d##*/}" != .git ] || wt="${d%/.git}"
    common="$(g "$d" rev-parse --path-format=absolute --git-common-dir)" || { echo "cannot read the repository"; return; }
    if [ -n "$wt" ]; then
        index="$(g "$d" rev-parse --path-format=absolute --git-path index)" || { echo "cannot read the repository"; return; }
        if [ -e "$index" ]; then
            st="$(g "$d" --work-tree="$wt" status --porcelain --untracked-files=normal | head -c 1; exit "${PIPESTATUS[0]}")"
            case "$?:$st" in 0:) ;; *:?*) echo "uncommitted changes"; return ;; *) echo "cannot read its status"; return ;; esac
        elif [ -n "$(find "$wt" -mindepth 1 -maxdepth 1 ! -name .git -print -quit)" ]; then
            echo "files, but no index"; return
        fi
    fi
    if ! g "$d" rev-parse -q --verify 'HEAD^{commit}' >/dev/null && ! g "$d" symbolic-ref -q HEAD >/dev/null; then
        echo "cannot read its HEAD"; return
    fi
    case "$common/" in
        "$e"/*)
            if g "$d" rev-parse -q --verify refs/stash >/dev/null; then echo "a stash"; return; fi
            while IFS= read -r p; do
                case "$p/" in "$e"/*) continue ;; esac
                [ ! -e "$p" ] || { echo "a worktree elsewhere belongs to it"; return; }
            done < <(g "$d" worktree list --porcelain | sed -n 's/^worktree //p')
            st="$(g "$d" rev-list --all --not --remotes)" ;;
        *)  # A linked worktree: its branches and stash live in the other repository, but a detached
            # HEAD does not.
            if g "$d" rev-parse -q --verify HEAD >/dev/null; then st="$(g "$d" rev-list HEAD --not --glob='refs/*')"; else st=; fi ;;
    esac || { echo "cannot list its commits"; return; }
    [ -z "$st" ] || elsewhere <<<"$st" || echo "commits that exist nowhere else"
}

deleted=0 recent=0 kept=0 kb=0 status=0
now="$(date +%s)"; cut="@$((now - MAX_AGE_MIN * 60))"
consider() {   # consider ENTRY
    local e="$1" new why='' repo size q repos
    q="$(printf '%q' "$e")"
    # Its age is that of the newest thing in it. A hard-linked file's ctime moves whenever another
    # clone links to it, so only its mtime counts.
    new="$(find "./$e" \( -newermt "$cut" -o \( -newerct "$cut" \( -type d -o -links 1 \) \) \) -print -quit 2>/dev/null)" \
        || { echo "kept $q: cannot read all of it"; kept=$((kept + 1)); return; }
    if [ -n "$new" ]; then recent=$((recent + 1)); return; fi
    why="${busy["$e"]:-}"
    if [ -z "$why" ] && [ -d "$e" ] && [ ! -L "$e" ]; then
        mapfile -d '' -t repos < <(find "./$e" -name .git -prune -print0 -o -type f -name HEAD -print0)
        for repo in "${repos[@]}"; do
            repo="${repo#./}"
            if [ "${repo##*/}" = HEAD ]; then
                repo="${repo%/HEAD}"
                [ -d "$repo/objects" ] && [ -d "$repo/refs" ] || continue
            fi
            why="$(hold "$e" "$repo")"
            [ -z "$why" ] || { [ "$repo" = "$e/.git" ] || why+=" ($(printf '%q' "$repo"))"; break; }
        done
    fi
    if [ -n "$why" ]; then echo "kept $q: $why"; kept=$((kept + 1)); return; fi
    size="$(du -skx -- "./$e" 2>/dev/null | cut -f1)"
    if [ -n "$DRY" ]; then echo "would delete $q"
    else
        # Read-only folders (a Go module cache) refuse rm. Only folders: a file may be hard-linked.
        [ -L "$e" ] || find "./$e" -type d ! -perm -u+rwx -exec chmod u+rwx {} + 2>/dev/null
        if ! rm -rf --one-file-system -- "./$e" 2>/dev/null; then echo "could not delete $q"; status=1; return; fi
    fi
    deleted=$((deleted + 1)) kb=$((kb + ${size:-0}))
}
while IFS= read -r -d '' e; do
    e="${e#./}"
    case "$e" in
        # Folders every session of the tool shares: something in them is always recent, so what they
        # hold is judged one by one.
        opencode | claude-[0-9]*)
            if [ -d "$e" ] && [ ! -L "$e" ] && [ ! -e "$e/.git" ]; then
                while IFS= read -r -d '' s; do consider "${s#./}"; done < <(find "./$e" -mindepth 1 -maxdepth 1 -print0)
                continue
            fi ;;
    esac
    consider "$e"
done < <(find . -mindepth 1 -maxdepth 1 -print0)
if [ -n "$DRY" ]; then verb="would delete"; else verb="deleted"; fi
echo "$verb $deleted (about $((kb / 1024)) MB), kept $kept, $recent recent"
exit "$status"
EOS

# tmp_in_use: the entries of a private /tmp that a process of this user has open, runs or stands in,
# or that is a listening socket's path; NUL-separated, one and two levels deep. A sandboxed process
# shows the path it sees, /tmp/..., whichever private folder that is, so it counts for all of them.
tmp_in_use() {
    { find /proc/[0-9]*/cwd /proc/[0-9]*/exe /proc/[0-9]*/fd -maxdepth 1 -type l -printf '%l\n' 2>/dev/null || true
      sed -n 's|^[^/]* \(/.*\)$|\1|p' /proc/[0-9]*/maps /proc/net/unix 2>/dev/null || true
    } | sort -u | while IFS= read -r p; do
        case "$p" in
            "$1"/*) p="${p#"$1"/}" ;;
            /tmp/*) p="${p#/tmp/}" ;;
            *) continue ;;
        esac
        p="${p% (deleted)}"
        IFS=/ read -r one two _ <<<"$p"
        printf '%s\0' "$one"; [ -z "$two" ] || printf '%s\0' "$one/$two"
    done
}

# clean_tmp: every private /tmp of this user, and those of a version that kept them in /tmp
# (CHARGEHAND_LEGACY_TMP: for the tests; sudo drops it, like CHARGEHAND_ETC).
clean_tmp() {
    local d p out rc status=0 binds=() repos=''
    [ "$PRIVATE_TMP_MAX_AGE_MIN" != 0 ] || { echo "chargehand-sandbox: private_tmp.max_age_days is 0: nothing is deleted"; return 0; }
    for p in "${clones[@]}" "${mirrors[@]}"; do
        if [ -d "$p" ]; then binds+=(--ro-bind "$p" "$p"); repos+="$p"$'\n'; fi
    done
    while IFS= read -r d; do
        own_tmp "$d" || continue
        # One cleaner at a time. The lock is the folder's own, so nothing is left behind.
        exec 9<"$d"; flock -n 9 || { echo "chargehand-sandbox: $d is being cleaned already"; continue; }
        rc=0
        out="$(tmp_in_use "$d" | bwrap --die-with-parent --unshare-all --ro-bind /usr /usr \
            --symlink usr/bin /bin --symlink usr/sbin /sbin --symlink usr/lib /lib --symlink usr/lib64 /lib64 \
            --ro-bind /etc /etc --proc /proc --dev /dev --bind "$d" /tmp "${binds[@]}" \
            --clearenv --setenv PATH /usr/bin --setenv HOME /nonexistent --setenv LC_ALL C.UTF-8 \
            --setenv REPOS "$repos" --setenv MAX_AGE_MIN "$PRIVATE_TMP_MAX_AGE_MIN" --setenv DRY "$dry" \
            --setenv FOLDER "$(stat -c %d:%i "$d")" \
            -- bash -c "$CLEAN" 9<&-)" || rc=$?
        exec 9<&-
        [ -z "$out" ] || printf '%s\n' "$out" | sed "s|^|chargehand-sandbox: $d: |"
        [ "$rc" -eq 0 ] || { echo "chargehand-sandbox: $d: cleaning failed (status $rc)"; status=1; }
    done < <(printf '%s\n' "$PRIVATE_TMP" "$PRIVATE_TMP-verify" "${CHARGEHAND_LEGACY_TMP:-/tmp}/chargehand-$(id -un)"{,-verify} | sort -u)
    return "$status"
}
if [ "$mode" = clean ]; then
    [ -n "$until_exit" ] || { clean_tmp; exit $?; }
    # Beside the server: now and every hour, gone within seconds of the server (tail watches it).
    while kill -0 "$until_exit" 2>/dev/null; do
        clean_tmp >&2 || true
        timeout 3600 tail --pid="$until_exit" -s 5 -f /dev/null || true
    done
    exit 0
fi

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
own_tmp "$PRIVATE_TMP" || { echo "chargehand-sandbox: $PRIVATE_TMP is not a folder owned by $(id -un); refusing to use it as /tmp" >&2; exit 2; }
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
chk "/tmp in memory (private_tmp)"   "stat -f -c %T /tmp | grep -Eqx 'tmpfs|ramfs'" no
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
    # Its own process with a clean environment: the password stays out of it. It ends with this PID,
    # which the server keeps.
    env -i PATH="$PATH" ${CHARGEHAND_ETC:+CHARGEHAND_ETC="$CHARGEHAND_ETC"} \
        ${CHARGEHAND_LEGACY_TMP:+CHARGEHAND_LEGACY_TMP="$CHARGEHAND_LEGACY_TMP"} bash "$0" --clean-tmp --until-exit "$$" </dev/null &
    exec 3<<<"$password"; unset password
    exec bwrap "${args[@]}" -- bash -c \
        'IFS= read -r OPENCODE_SERVER_PASSWORD <&3; exec 3<&-; export OPENCODE_SERVER_PASSWORD; exec "$@"' \
        serve "$HOME/.opencode/bin/opencode" serve --hostname 127.0.0.1 --port 4096 ;;
esac
