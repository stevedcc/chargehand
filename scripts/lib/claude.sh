# The sandbox-Claude engine's message channel. Source after harness.sh.
#
# A run reads its messages as stream-json lines from the FIFO <exchange>/<tag>/input (mode 0644, the
# owner's: the agent can read it, never write it). One owner process, the holder, keeps the FIFO open
# read-write for the run's life, so the run never sees end-of-input between messages; the holder
# watches the run and ends with it. Closing the channel (claude_stop) ends the holder, so the run
# reads end-of-input, finishes what it started, and exits.
#
# State in the brief's folder: claude.pid (the run: PID and start time), input.pid (the holder: PID
# and start time), sent.jsonl (one line per message sent: time and text, the launch message first),
# stopped (the channel was closed on purpose).

# _claude_same_proc PIDFILE: whether the process PIDFILE names (PID, start time) is still running.
_claude_same_proc() {
    local pid st
    [ -f "$1" ] || return 1
    { read -r pid; read -r st; } < "$1" || return 1
    [[ "$pid" =~ ^[0-9]+$ ]] || return 1
    [ "$(sed 's/^.*) //' "/proc/$pid/stat" 2>/dev/null | cut -d' ' -f20)" = "$st" ]
}
claude_run_alive() { _claude_same_proc "$1/claude.pid"; }
claude_channel_open() { _claude_same_proc "$1/input.pid"; }

# claude_make_fifo XDIR: a fresh FIFO XDIR/input (any old one, and anything left in it, goes).
claude_make_fifo() {
    rm -f "$1/input"
    ( umask 022; mkfifo -m 0644 "$1/input" ) || die "could not make the FIFO $1/input"
}

# claude_hold DIR XDIR: start the holder for the run claude.pid names (detached, its own session).
# It opens the FIFO read-write (which never blocks and never reads), then waits while the run lives.
claude_hold() {
    local pid st hp hst
    { read -r pid; read -r st; } < "$1/claude.pid" || die "no claude.pid in $1"
    # shellcheck disable=SC2016
    setsid nohup bash -c 'exec 3<>"$1"
        while [ "$(sed "s/^.*) //" "/proc/$2/stat" 2>/dev/null | cut -d" " -f20)" = "$3" ]; do sleep 5 3>&-; done' \
        _ "$2/input" "$pid" "$st" </dev/null >/dev/null 2>&1 &
    hp=$!
    hst="$(sed 's/^.*) //' "/proc/$hp/stat" 2>/dev/null | cut -d' ' -f20 || true)"
    ( umask 077; printf '%s\n%s\n' "$hp" "${hst:-gone}" > "$1/input.pid.$$" ) && mv -f "$1/input.pid.$$" "$1/input.pid"
}

# CLAUDE_MESSAGE_MAX: the longest message line claude_send writes (bytes), well under a pipe's
# 64 KiB, so a run that reads at all takes it whole and a bounded write never stops mid-line.
CLAUDE_MESSAGE_MAX=49152

# claude_send DIR XDIR TEXT: write TEXT as one user message to the run's FIFO and record it in
# sent.jsonl (mode 600). One writer at a time (a lock in DIR). Returns 2 with the reason on stderr
# when the run is gone, the channel is closed, the message is too long or the write fails; callers
# check its status.
claude_send() {
    local d="$1" x="$2" text="$3" line
    claude_run_alive "$d" || { echo "chargehand: the run is not going (claude.pid): resume it with start-sandbox-claude-brief.sh --resume" >&2; return 2; }
    claude_channel_open "$d" || { echo "chargehand: the run's message channel is closed (input.pid): the run is finishing; resume it afterwards" >&2; return 2; }
    { [ -p "$x/input" ] && [ ! -L "$x/input" ]; } || { echo "chargehand: no FIFO $x/input" >&2; return 2; }
    line="$(jq -cn --arg t "$text" '{type: "user", message: {role: "user", content: $t}}')"
    [ "${#line}" -le "$CLAUDE_MESSAGE_MAX" ] \
        || { echo "chargehand: the message is too long (${#line} bytes as JSON, at most $CLAUDE_MESSAGE_MAX): put the details in a file in the brief's branch and point to it" >&2; return 2; }
    exec 9>"$d/send.lock"
    flock -w 30 9 || { exec 9>&-; echo "chargehand: another message to this run is still being written" >&2; return 2; }
    # The holder keeps a reader on the FIFO, so opening it to write never blocks; a full pipe (the
    # run not reading) would, so the write is bounded.
    if ! timeout 60 bash -c 'printf "%s\n" "$1" > "$2"' _ "$line" "$x/input"; then
        exec 9>&-; echo "chargehand: could not write the message to $x/input within 60 s (the run is not reading)" >&2; return 2
    fi
    ( umask 077; jq -cn --arg t "$text" --arg at "$(date -u +%FT%TZ)" '{at: $at, text: $t}' >> "$d/sent.jsonl" )
    exec 9>&-
}

# claude_stop DIR: close the run's message channel (end the holder); the run reads end-of-input.
claude_stop() {
    local pid st
    : > "$1/stopped"
    { read -r pid; read -r st; } < "$1/input.pid" 2>/dev/null || return 0
    [[ "$pid" =~ ^[0-9]+$ ]] || return 0
    # Signalled only while that PID is still the holder (same start time), checked right before.
    [ "$(sed 's/^.*) //' "/proc/$pid/stat" 2>/dev/null | cut -d' ' -f20)" = "$st" ] || return 0
    kill "$pid" 2>/dev/null || true
}
