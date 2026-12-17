#!/usr/bin/env bash
# Launch a brief on the sandbox-Claude engine: Claude Code run headless (claude -p, stream-json) as
# the agent user inside the sandbox, in the brief's worktree of the agent clone. Pushes the target
# branch and brief/<tag> to the agents' mirror, writes the launch prompt and the system-prompt
# addition (the brief's launch message; the installed implementer rules with their Claude addendum)
# to the exchange folder, starts the launcher's --claude form detached, and records its state under
# ~/.local/state/chargehand: engine, claude.pid (PID and start time), stream.jsonl (stdout),
# stderr.log, launch.txt, sid (the session id from the stream's init event), and the message channel
# (scripts/lib/claude.sh): input.pid, sent.jsonl, send.err (why a launch message failed). The run is
# interactive: it reads its messages from the FIFO input in the exchange folder, the launch message
# first; after each turn it waits for the next (claude-send.sh) until the channel is closed
# (claude-send.sh --stop).
# Usage: start-sandbox-claude-brief.sh --project <name> --tag <tag> --brief <path in repo>
#        [--role implementer=claude-sandbox/<model>] [--first-instance K] [--extra <text>]
#        [--no-push] [--resume] [--dry-run] [--force]
# --force: launch although the brief's "Detail:" line is lighter than the implementer needs
# (models.json's brief_detail).
# --resume: a new run that continues the recorded session (claude --resume <sid>), for findings to
# fix (put them in --extra) or after an error or quota stop. The previous run's files become
# stream.jsonl.prev<n>, stderr.log.prev<n>, sid.prev<n> and launch.txt.prev<n>. A run that ended
# before its init event has no session to resume: launch it again without --resume (same rotation).
# Prints the session id (nothing when the init event has not come within CLAUDE_INIT_WAIT seconds,
# 60; watch.sh records it then). --dry-run prints the prompt, the system prompt and the command.
# Exit 2 on a usage, config or launch problem (a run that ends before its init event included).
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HARNESS_ROOT="$(cd "$here/../../.." && pwd)"
for lib in harness models render claude; do . "$HARNESS_ROOT/scripts/lib/$lib.sh"; done

project= tag= brief= extra= first= push=1 dry=0 resume=0 relaunch=0 force=0; roles=()
while [ $# -gt 0 ]; do
    case "$1" in
        --project) project="$2"; shift 2 ;;
        --tag) tag="$2"; shift 2 ;;
        --brief) brief="$2"; shift 2 ;;
        --role) roles+=("$2"); shift 2 ;;
        --first-instance) first="$2"; shift 2 ;;
        --extra) extra="$2"; shift 2 ;;
        --no-push) push=0; shift ;;
        --resume) resume=1; shift ;;
        --dry-run) dry=1; shift ;;
        --force) force=1; shift ;;
        -h|--help) sed -n '2,24p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) die "unknown argument \"$1\"" ;;
    esac
done
[ -n "$project" ] && [ -n "$tag" ] && [ -n "$brief" ] || die "--project, --tag and --brief are required"
dir="$(brief_dir "$project" "$tag")"
pfile="$(project_file "$project")"
UUID_RE='^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'

# run_alive: whether the run claude.pid names is still going (same PID and start time).
run_alive() {
    local pid st
    [ -f "$dir/claude.pid" ] || return 1
    { read -r pid; read -r st; } < "$dir/claude.pid" || return 1
    [[ "$pid" =~ ^[0-9]+$ ]] || return 1
    [ "$(sed 's/^.*) //' "/proc/$pid/stat" 2>/dev/null | cut -d' ' -f20)" = "$st" ]
}
# init_sid FILE: the session id of FILE's init event, if any (lines that are not JSON, or not
# yet whole, are skipped).
init_sid() {
    { jq -rR 'fromjson? // empty | select(.type == "system" and .subtype == "init") | .session_id // empty' "$1" 2>/dev/null || true; } | head -1
}

if [ "$resume" -eq 1 ]; then
    [ "$(cat "$dir/engine" 2>/dev/null)" = claude-sandbox ] \
        || die "brief $tag is not a sandbox-Claude brief ($dir/engine); an OpenCode brief resumes with start-brief.sh --resume"
    run_alive && die "brief $tag's run is still going (claude.pid): close its channel first (claude-send.sh --project $project --tag $tag --stop), then wait for the watcher"
    prev="$(cat "$dir/sid" 2>/dev/null || true)"
    [ -n "$prev" ] || prev="$(init_sid "$dir/stream.jsonl")"
    [[ "$prev" =~ $UUID_RE ]] || die "brief $tag has no session id to resume (sid, or an init event in stream.jsonl); launch it without --resume"
    [ ! -s "$dir/brief.txt" ] || [ "$(<"$dir/brief.txt")" = "$brief" ] \
        || die "brief $tag was launched with $(<"$dir/brief.txt"), not $brief: resume with the same --brief"
elif [ -e "$dir/engine" ] || [ -s "$dir/sid" ]; then
    # A run that ended before its init event (or with one whose id is no session id) has no
    # session to resume: launching again is the way on (its files are kept as *.prev<n>, below).
    # Anything else was launched already.
    [ ! -s "$dir/sid" ] && ! [[ "$(init_sid "$dir/stream.jsonl")" =~ $UUID_RE ]] && ! run_alive \
        || die "brief $tag was launched already ($dir); to talk to a live run use claude-send.sh, to continue an ended one use --resume (close a live run first with claude-send.sh --stop)"
    relaunch=1
fi

repo="$(project_get "$project" owner_worktree)"
target="$(project_get "$project" target_branch)"
if ! git -C "$repo" cat-file -e "refs/heads/brief/$tag:$brief" 2>/dev/null; then
    git -C "$repo" cat-file -e "refs/heads/$target:$brief" 2>/dev/null \
        || die "no brief $brief committed in $repo: commit it on brief/$tag (created from $target), not as an uncommitted file"
    echo "chargehand: warning: brief $brief is on $target, not on its own brief/$tag commit; launching from the target" >&2
fi

eff="$(models_effective "$project" "${roles[@]}")"
problems="$(models_check "$eff" "$(bash "$HARNESS_ROOT/skills/configuring-chargehand/scripts/check-config.sh" --families)")"
[ -z "$problems" ] || die "model allocation: $problems (see models.sh --project $project)"
impl="$(models_claude_pick "$eff")"
model="${impl#"$CLAUDE_ENGINE"/}"
brief_detail_check "$impl" "$repo" "$tag" "$target" "$brief" "$force"

e2e="$(project_get "$project" e2e_command "")"
n="$(project_get "$project" e2e_instances_per_run 3)"
if [ -z "$e2e" ]; then
    e2e_text=""
elif [ -n "$first" ]; then
    cmd="${e2e//\{N\}/$n}"; e2e_text="Run E2E with \`${cmd//\{K\}/$first}\` (the orchestrator chose these instances)."
else
    range="$(project_get "$project" e2e_agent_instances)"
    lo="$(jq '.[0]' <<<"$range")"; hi="$(jq '.[1]' <<<"$range")"
    check="$(project_get "$project" port_check "")"
    e2e_text="Run E2E with \`${e2e//\{N\}/$n}\`, choosing K so instances K..K+$((n - 1)) lie within $lo..$hi and nothing else uses them${check:+ ($check)}."
fi

template=sandbox-claude-launch.md; [ "$resume" -eq 0 ] || template=sandbox-claude-resume.md
msg="$(<"$here/../$template")"
msg="${msg//\{PREVIOUS\}/${prev:-}}"
msg="${msg//\{TARGET\}/$target}"; msg="${msg//\{BRIEF\}/$brief}"; msg="${msg//\{TAG\}/$tag}"
msg="${msg//\{E2E\}/$e2e_text}"; msg="${msg//\{MODELS\}/$(models_render_claude "$eff" "$impl")}"; msg="${msg//\{EXTRA\}/$extra}"
# The system-prompt addition: the Claude addendum, then the harness rules, both as installed for
# the agent (the paths in them are the installed copies, which Task subagents read).
share="${CHARGEHAND_SHARE:-/usr/local/share/chargehand}"
system="$(render_rules "$HARNESS_ROOT/implementer/sandbox-claude-rules.md" "$share/rules.md")

---

$(render_rules "$HARNESS_ROOT/implementer/rules.md" "$share/rules.md")"

agent="$(config_get agent_user opencode)"
launcher="$(config_get launcher /usr/local/bin/chargehand-sandbox)"
cmd=(sudo -n -u "$agent" "$launcher" --claude --project "$project" --tag "$tag" --model "$model")
[ "$resume" -eq 0 ] || cmd+=(--resume "$prev")
if [ "$dry" -eq 1 ]; then printf '%s\n\n--- system prompt addition ---\n%s\n\n--- command ---\n%s\n' "$msg" "$system" "${cmd[*]}"; exit 0; fi

xroot="$(exchange_dir "$pfile" "$project")"
[ -d "$xroot" ] || die "no exchange folder $xroot: re-run setup-agent-user.sh --project $project (it creates it)"

git -C "$repo" rev-parse -q --verify "refs/heads/brief/$tag" >/dev/null || git -C "$repo" branch "brief/$tag" "$target"
if [ "$push" -eq 1 ]; then
    bash "$HARNESS_ROOT/skills/verifying-and-accepting/scripts/agent-sync.sh" --project "$project" push >&2
    git -C "$repo" push -q agent-upstream "+refs/heads/brief/$tag:refs/heads/brief/$tag" >&2
fi

# The launch files, readable by the agent user (the exchange folder is the owner's; the agent can
# only read it). Whole files: a temporary file, then mv.
xdir="$xroot/$tag"
( umask 022; mkdir -p "$xdir" || exit 1
  printf '%s\n' "$msg" > "$xdir/prompt.md.$$" && mv -f "$xdir/prompt.md.$$" "$xdir/prompt.md" || exit 1
  printf '%s\n' "$system" > "$xdir/system.md.$$" && mv -f "$xdir/system.md.$$" "$xdir/system.md" || exit 1 ) \
    || { rm -f "$xdir/prompt.md.$$" "$xdir/system.md.$$"; die "could not write the launch files in $xdir"; }
# The message channel: the launch message goes through it first, follow-ups with claude-send.sh.
claude_make_fifo "$xdir"

mkdir -p "$dir"
if [ "$resume" -eq 1 ] || [ "$relaunch" -eq 1 ]; then
    # Keep the earlier run: its stream (cost, the record of what happened) and the way back to it.
    k=1; while [ -e "$dir/stream.jsonl.prev$k" ] || [ -e "$dir/sid.prev$k" ]; do k=$((k + 1)); done
    for f in stream.jsonl stderr.log sid launch.txt sent.jsonl broken; do
        if [ -e "$dir/$f" ]; then mv "$dir/$f" "$dir/$f.prev$k"; fi
    done
    if [ "$resume" -eq 1 ]; then
        echo "chargehand: resuming $tag (session $prev) on $impl; previous run kept as *.prev$k" >&2
    else
        echo "chargehand: launching $tag again (the last run ended before its init event); that run kept as *.prev$k" >&2
    fi
fi
printf '%s\n' claude-sandbox > "$dir/engine"
printf '%s\n' "$brief" > "$dir/brief.txt"
printf '%s\n' "$msg" > "$dir/launch.txt"
printf '%s\n' "$impl" > "$dir/model.txt"
# A new run gets a new channel: a broken or stopped mark belonged to the last one.
rm -f "$dir/seen-errors" "$dir/stopped" "$dir/sent.jsonl" "$dir/broken"
: > "$dir/stream.jsonl"

# Detached: its own session (setsid), no terminal, no shell job; the run outlives this script.
# setsid execs (this script's background child leads no process group), so $! is the process that
# becomes sudo, which stays the launcher's parent for the run's lifetime.
setsid nohup "${cmd[@]}" </dev/null >>"$dir/stream.jsonl" 2>"$dir/stderr.log" &
pid=$!
# PID and start time (as start-server.sh records server.pid): a reused PID is never taken for the
# run. Mode 600, written whole.
st="$(sed 's/^.*) //' "/proc/$pid/stat" 2>/dev/null | cut -d' ' -f20 || true)"
( umask 077; printf '%s\n%s\n' "$pid" "${st:-gone}" > "$dir/claude.pid.$$" ) && mv -f "$dir/claude.pid.$$" "$dir/claude.pid"
echo "chargehand: started the sandbox-Claude run of $tag on $impl (PID $pid); stream in $dir/stream.jsonl" >&2
# The holder keeps the channel open while the run lives; then the launch message, the first line.
claude_hold "$dir" "$xdir"
# A launch message that does not reach the run ends it (closing the channel lets it through to
# end-of-input even if it never opened the FIFO); the wait below then reports why it ended.
sendfail=0
if ! claude_send "$dir" "$xdir" "$msg" 2>"$dir/send.err"; then
    sendfail=1
    echo "chargehand: the launch message did not reach the run: $(agent_text < "$dir/send.err")" >&2
    claude_stop "$dir" "$xdir"
fi

wait_s="${CLAUDE_INIT_WAIT:-60}" t=0
while :; do
    sid="$(init_sid "$dir/stream.jsonl")"
    # Without its launch message the run is never a success: wait for it to end and say why.
    if [ -n "$sid" ] && [ "$sendfail" -eq 0 ]; then
        [[ "$sid" =~ $UUID_RE ]] || die "the init event's session id is not a uuid: $(agent_text <<<"$sid")"
        printf '%s\n' "$sid" > "$dir/sid"; echo "$sid"; exit 0
    fi
    if ! run_alive; then
        sleep 0.2; sid="$(init_sid "$dir/stream.jsonl")"
        if [ "$sendfail" -eq 0 ] && [ -n "$sid" ] && [[ "$sid" =~ $UUID_RE ]]; then printf '%s\n' "$sid" > "$dir/sid"; echo "$sid"; exit 0; fi
        if [ "$sendfail" -eq 1 ]; then echo "chargehand: the run ended without its launch message; stderr.log says:" >&2
        else echo "chargehand: the run ended before its init event; stderr.log says:" >&2; fi
        tail -5 "$dir/stderr.log" 2>/dev/null | agent_text >&2
        exit 2
    fi
    [ "$t" -lt "$((wait_s * 5))" ] || break
    sleep 0.2; t=$((t + 1))
done
if [ "$sendfail" -eq 1 ]; then
    echo "chargehand: the run did not get its launch message and is still going after ${wait_s}s: close it (claude-send.sh --project $project --tag $tag --stop), then launch again" >&2
    exit 2
fi
echo "chargehand: no init event within ${wait_s}s; the run goes on, and watch.sh records the session id when it comes" >&2
