#!/usr/bin/env bash
# Talk to a running sandbox-Claude brief: send it a message (it reads it after its current tool
# calls, or starts a new turn when it is waiting), or close its message channel so it finishes.
# Usage: claude-send.sh --project <name> --tag <tag> (--text <message> | --file <path> | --stop)
# --text / --file: one user message (a file's whole text). Recorded in sent.jsonl; restart the
# watcher afterwards, which reports the turn's end.
# --stop: close the channel. The run reads end-of-input, finishes the work it started and exits;
# the watcher then reports its last result.
# Exit 2 on a usage problem, or when the run is not going or its channel is closed.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HARNESS_ROOT="$(cd "$here/../../.." && pwd)"
for lib in harness claude; do . "$HARNESS_ROOT/scripts/lib/$lib.sh"; done

project= tag= text= file= stop=0
while [ $# -gt 0 ]; do
    case "$1" in
        --project) project="$2"; shift 2 ;;
        --tag) tag="$2"; shift 2 ;;
        --text) text="$2"; shift 2 ;;
        --file) file="$2"; shift 2 ;;
        --stop) stop=1; shift ;;
        -h|--help) sed -n '2,9p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) die "unknown argument \"$1\"" ;;
    esac
done
[ -n "$project" ] && [ -n "$tag" ] || die "--project and --tag are required"
n=0; [ -z "$text" ] || n=$((n + 1)); [ -z "$file" ] || n=$((n + 1)); [ "$stop" -eq 0 ] || n=$((n + 1))
[ "$n" -eq 1 ] || die "give exactly one of --text, --file, --stop"
dir="$(brief_dir "$project" "$tag")"
[ "$(cat "$dir/engine" 2>/dev/null)" = claude-sandbox ] \
    || die "brief $tag is not a sandbox-Claude brief ($dir/engine): prompt an OpenCode session through the API"

if [ "$stop" -eq 1 ]; then
    was_open=0; ! claude_channel_open "$dir" || was_open=1
    # Always through claude_stop: it also lets a run that never reached the FIFO through to its end.
    claude_stop "$dir" "$(exchange_dir "$(project_file "$project")" "$project")/$tag"
    if [ "$was_open" -eq 1 ]; then echo "chargehand: closed the message channel of $tag; the run finishes what it started and exits"
    else echo "chargehand: the message channel of $tag was already closed"; fi
    exit 0
fi

if [ -n "$file" ]; then
    [ -f "$file" ] || die "no file $file"
    text="$(<"$file")"
fi
[ -n "${text//[[:space:]]/}" ] || die "the message is empty"
xdir="$(exchange_dir "$(project_file "$project")" "$project")/$tag"
claude_send "$dir" "$xdir" "$text" || exit 2
echo "chargehand: sent message $(wc -l < "$dir/sent.jsonl") to $tag; restart the watcher"
