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
# stopped (the channel was closed on purpose), broken (a write was cut off: the run may hold part of
# a line, so nothing more is sent; --stop and resume).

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
        while [ "$(sed "s/^.*) //" "/proc/$2/stat" 2>/dev/null 3>&- | cut -d" " -f20 3>&-)" = "$3" ]; do sleep 5 3>&-; done' \
        _ "$2/input" "$pid" "$st" </dev/null >/dev/null 2>&1 &
    hp=$!
    hst="$(sed 's/^.*) //' "/proc/$hp/stat" 2>/dev/null | cut -d' ' -f20 || true)"
    ( umask 077; printf '%s\n%s\n' "$hp" "${hst:-gone}" > "$1/input.pid.$$" ) && mv -f "$1/input.pid.$$" "$1/input.pid"
}

# CLAUDE_MESSAGE_MAX: the longest message line claude_send writes (bytes), under a pipe's 64 KiB
# (some systems' cat enlarges the pipe; the bound then still holds).
# CLAUDE_SEND_TIMEOUT: how long a write may wait for the run to read (seconds).
: "${CLAUDE_MESSAGE_MAX:=49152}"
: "${CLAUDE_SEND_TIMEOUT:=60}"

# claude_send DIR XDIR TEXT: write TEXT as one user message to the run's FIFO and record it in
# sent.jsonl (mode 600). One writer at a time (a lock in DIR). Returns 2 with the reason on stderr
# when the run is gone, the channel is closed, the message is too long or the write fails; callers
# check its status.
claude_send() {
    local d="$1" x="$2" text="$3" line bytes
    claude_run_alive "$d" || { echo "chargehand: the run is not going (claude.pid): resume it with start-sandbox-claude-brief.sh --resume" >&2; return 2; }
    [ ! -e "$d/broken" ] || { echo "chargehand: the run's message channel is broken (a write was cut off; the run may hold part of a line): claude-send.sh --stop, then resume" >&2; return 2; }
    claude_channel_open "$d" || { echo "chargehand: the run's message channel is closed (input.pid): the run is finishing; resume it afterwards" >&2; return 2; }
    { [ -p "$x/input" ] && [ ! -L "$x/input" ]; } || { echo "chargehand: no FIFO $x/input" >&2; return 2; }
    # The text goes to jq on stdin, never as an argument (no argument-length limit, no empty line).
    line="$(printf '%s' "$text" | jq -cRs '{type: "user", message: {role: "user", content: .}}')" \
        || { echo "chargehand: could not encode the message" >&2; return 2; }
    bytes="$(printf '%s' "$line" | wc -c)"
    [ -n "$line" ] && [ "$bytes" -le "$CLAUDE_MESSAGE_MAX" ] \
        || { echo "chargehand: the message is too long ($bytes bytes as JSON, at most $CLAUDE_MESSAGE_MAX): put the details in a file in the brief's branch and point to it" >&2; return 2; }
    exec 9>"$d/send.lock"
    flock -w 30 9 || { exec 9>&-; echo "chargehand: another message to this run is still being written" >&2; return 2; }
    # The holder keeps a reader on the FIFO, so opening it to write never blocks; a full pipe (the
    # run not reading) would, so the write is bounded. A write cut off may leave part of the line in
    # the pipe: the channel is then marked broken and nothing more is sent on it.
    if ! printf '%s\n' "$line" | timeout "$CLAUDE_SEND_TIMEOUT" bash -c 'cat > "$1"' _ "$x/input"; then
        : > "$d/broken"; exec 9>&-
        echo "chargehand: the run did not read the message within $CLAUDE_SEND_TIMEOUT s; the channel is now marked broken: claude-send.sh --stop, then resume" >&2
        return 2
    fi
    # The lock is released on every path, whatever the caller does with the status.
    if ! ( umask 077; printf '%s' "$text" | jq -cRs --arg at "$(date -u +%FT%TZ)" '{at: $at, text: .}' >> "$d/sent.jsonl" ); then
        exec 9>&-; echo "chargehand: the message was sent but could not be recorded in $d/sent.jsonl" >&2; return 2
    fi
    exec 9>&-
}

# claude_stop DIR [XDIR]: close the run's message channel (end the holder); the run reads
# end-of-input. With XDIR, a run that has not opened the FIFO yet (it blocks in open() until some
# writer appears) is let through too: a moment's writer that writes nothing, tried while the run
# lives until one finds a reader at once (the run has the FIFO open: it will read end-of-input),
# for at most about 30 s.
claude_stop() {
    local pid st
    : > "$1/stopped"
    if { read -r pid; read -r st; } < "$1/input.pid" 2>/dev/null && [[ "$pid" =~ ^[0-9]+$ ]] \
            && [ "$(sed 's/^.*) //' "/proc/$pid/stat" 2>/dev/null | cut -d' ' -f20)" = "$st" ]; then
        # Signalled only while that PID is still the holder (same start time), checked right before.
        kill "$pid" 2>/dev/null || true
    fi
    if [ -n "${2:-}" ] && [ -p "$2/input" ] && [ ! -L "$2/input" ]; then
        local _
        for _ in $(seq 30); do
            claude_run_alive "$1" || break
            ! timeout 1 bash -c ': > "$1"' _ "$2/input" 2>/dev/null || break
        done
    fi
}
