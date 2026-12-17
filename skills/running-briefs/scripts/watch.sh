#!/usr/bin/env bash
# Watch running briefs and every subagent session under them until something needs you.
# Usage: watch.sh --project <name> [--max-min N (115)] [--stall-min M (15)] <tag>...
# Start it with Claude Code's run_in_background, never with "&". Exit codes:
#   0 a brief went idle           1 timeout, nothing happened      2 usage error
# Idle means the whole tree: the brief's session has ended its turn (time.busy not later than
# time.idle) with a final reply, no subagent session is working, and none finished less than
# WATCH_SETTLE_SECONDS (60) ago, after it (its result is still on the way).
#   4 a permission is pending      5 a question (form) is pending
#   6 a subagent session ended in an error (each error is reported once)
#   7 no new message anywhere in a brief for M minutes            8 the server stopped answering, or the API lock stayed taken 5 polls
#  10 the brief's messages could not be read for 3 polls (not on the server, empty, or the
#     message list fails): the watcher is blind, not the brief quiet
#  11 a review session went idle without the verdict line its prompt asked for (start-review.sh
#     records it): the report stopped short; ask the session to finish it
#   9 the brief's own session ended in an error (provider 402/quota/auth ...) or went idle with
#     an outcome that is not a success, or with a final message holding tool calls written as
#     text ("<tool_call>"): never verify; show the message
# A sandbox-Claude brief (its state folder's "engine" file says claude-sandbox) is watched from its
# stream.jsonl and claude.pid, not the server. The run is interactive (one result per turn): 0 the
# turn ended with a success result and every message sent has had its turn (the run waits, or has
# ended); 9 a result that is an error (once, if a later turn is under way), the run gone before
# answering its last message, or a rate-limit or authentication error event in the current turn
# (each reported once); 7 no new stream line for M minutes while the run lives.
set -uo pipefail
HARNESS_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
. "$HARNESS_ROOT/scripts/lib/harness.sh"
. "$HARNESS_ROOT/scripts/lib/api.sh"

project= max_min=115 stall_min=15; tags=()
while [ $# -gt 0 ]; do
    case "$1" in
        --project) project="$2"; shift 2 ;;
        --max-min) max_min="$2"; shift 2 ;;
        --stall-min) stall_min="$2"; shift 2 ;;
        -h|--help) sed -n '2,/^set /{/^set /!p}' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        -*) die "unknown argument \"$1\"" ;;
        *) tags+=("$1"); shift ;;
    esac
done
[ -n "$project" ] && [ "${#tags[@]}" -gt 0 ] || die "--project and at least one brief tag are required"
poll="${WATCH_POLL_SECONDS:-60}"
max="${WATCH_MAX_SECONDS:-$((max_min * 60))}"
stall="${WATCH_STALL_SECONDS:-$((stall_min * 60))}"
[[ "${WATCH_SETTLE_SECONDS:-60}" =~ ^[0-9]+$ ]] || die "WATCH_SETTLE_SECONDS must be a number of seconds"
declare -A root dirs lastupd childnew blind foreign waited
msglimit="${WATCH_MESSAGE_LIMIT:-50}"
octags=() cltags=()
for tag in "${tags[@]}"; do
    d="$(brief_dir "$project" "$tag")" || exit 2
    dirs[$tag]="$d"
    if [ "$(cat "$d/engine" 2>/dev/null)" = claude-sandbox ]; then
        [ -f "$d/stream.jsonl" ] && [ -f "$d/claude.pid" ] || die "no sandbox-Claude run for brief $tag ($d/stream.jsonl, claude.pid)"
        cltags+=("$tag")
    else
        [ -s "$d/sid" ] || die "no session for brief $tag ($d/sid)"
        root[$tag]="$(<"$d/sid")"; octags+=("$tag")
    fi
done

# Wrapper-form API calls queue on one lock: never wait longer for it than a poll takes.
export HARNESS_API_LOCK_WAIT="${HARNESS_API_LOCK_WAIT:-$(( poll > 3 ? poll * 2 / 3 : 1 ))}"
# One watcher per brief: two would report every event twice. A pid file, ignored when its owner is
# gone (a killed watcher leaves one) or is not a watch.sh any more (pid reuse).
for tag in "${tags[@]}"; do
    old="$(cat "${dirs[$tag]}/watch.pid" 2>/dev/null || true)"
    if [[ "$old" =~ ^[0-9]+$ ]] && [ "$old" != "$$" ] && kill -0 "$old" 2>/dev/null \
            && tr '\0' ' ' < "/proc/$old/cmdline" 2>/dev/null | grep -q 'watch\.sh'; then
        die "brief $tag is already being watched (pid $old, ${dirs[$tag]}/watch.pid); stop that watcher first"
    fi
done
for tag in "${tags[@]}"; do echo "$$" > "${dirs[$tag]}/watch.pid"; done
cleanup() { for tag in "${tags[@]}"; do [ "$(cat "${dirs[$tag]}/watch.pid" 2>/dev/null)" != "$$" ] || rm -f "${dirs[$tag]}/watch.pid"; done; }
trap cleanup EXIT
start=$(date +%s); misses=0 lockmisses=0 trunc_said=; trunc_file="${dirs[${tags[0]}]}/session-list.err"
say() { echo "[$(( ($(date +%s) - start) / 60 )) min] $*" | agent_text; }   # messages quote agent text

# check_claude TAG: one look at a sandbox-Claude brief; exits when something needs the orchestrator.
# Lines are parsed one by one (fromjson?), so a line still being written is skipped, not fatal.
check_claude() {
    local tag="$1" d="${dirs[$1]}" f="${dirs[$1]}/stream.jsonl" s ev key res ok pid st alive=0 age nres nsent last idle from sum
    if [ ! -s "$d/sid" ]; then
        s="$(jq -rR 'fromjson? // empty | select(.type == "system" and .subtype == "init") | .session_id // empty' "$f" 2>/dev/null | head -1)"
        if [[ "$s" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]]; then printf '%s\n' "$s" > "$d/sid"; fi
    fi
    # One pass over the stream: the number of results, the last result and the line it is on, the
    # last event's type. The run is interactive: one result per turn, one turn (at least) per message
    # sent. It waits for the next message when its last event is a result and every message sent has
    # had its turn (a background task's notification can start an extra turn, so more results than
    # messages is fine). A run from before the message channel has no sent.jsonl: its one message was
    # the launch. Errors count only in the current turn: the lines after the last result (an earlier
    # turn that recovered from them ended with its own result).
    sum="$(jq -cnR 'reduce (inputs | (fromjson? // empty) as $e | select($e | type == "object") | {e: $e, n: input_line_number}) as $x
        ({nres: 0, res: null, at: 0, last: ""};
         .last = ($x.e.type // "") | if $x.e.type == "result" then .nres += 1 | .res = $x.e | .at = $x.n else . end)' "$f" 2>/dev/null)"
    [ -n "$sum" ] || sum='{"nres":0,"res":null,"at":0,"last":""}'
    nres="$(jq -r .nres <<<"$sum")"; last="$(jq -r .last <<<"$sum")"; from=$(( $(jq -r .at <<<"$sum") + 1 ))
    res="$(jq -c '.res // empty' <<<"$sum")"
    nsent=0; [ ! -f "$d/sent.jsonl" ] || nsent="$(wc -l < "$d/sent.jsonl")"; [ "$nsent" -ge 1 ] || nsent=1
    idle=0; [ "$last" = result ] && [ "$nres" -ge "$nsent" ] && idle=1
    # A turn that ended with a success result recovered from whatever went wrong on the way (a
    # rejected rate-limit event it waited out, a retry that then worked): its errors do not count.
    ok=0; [ "$idle" -eq 0 ] || ! jq -e '.subtype == "success" and (.is_error // false) == false' <<<"$res" >/dev/null || ok=1
    # Rate-limit and authentication errors: a rejected rate_limit_event, an assistant message that
    # carries an error, an API retry because of authentication or billing. Each once (keyed by the
    # line), with its message.
    [ "$ok" -eq 1 ] || while IFS= read -r ev; do
        [ -n "$ev" ] || continue
        key="claude:$(printf '%s' "$ev" | sha1sum | cut -c1-20)"
        if ! grep -qxF "$key" "$d/seen-errors" 2>/dev/null; then
            echo "$key" >> "$d/seen-errors"
            say "$tag BRIEF SESSION ERROR: $ev"; exit 9
        fi
    done < <(jq -cR 'fromjson? // empty
        | if .type == "rate_limit_event" and ((.rate_limit_info.status // "") == "rejected") then
              {event: "rate_limit", status: .rate_limit_info.status, type: .rate_limit_info.rateLimitType, resets_at: .rate_limit_info.resetsAt}
          elif .type == "assistant" and (.error // null) != null then
              {event: "assistant error", error: .error, message: ([.message.content[]? | select(.type == "text") | .text] | join(" ") | .[0:400])}
          elif .type == "system" and .subtype == "api_retry" and ((.error // "") | tostring | test("auth|billing"; "i")) then
              {event: "api retry", error: .error, status: .error_status, attempt}
          else empty end' < <(tail -n +"$from" "$f") 2>/dev/null)
    if [ -f "$d/claude.pid" ] && { read -r pid; read -r st; } < "$d/claude.pid" && [[ "$pid" =~ ^[0-9]+$ ]] \
            && [ "$(sed 's/^.*) //' "/proc/$pid/stat" 2>/dev/null | cut -d' ' -f20)" = "$st" ]; then alive=1; fi
    # An error result with a later turn already under way (a task notification started it): reported
    # once, keyed by the result, so a watcher restarted after "continue" does not repeat it.
    if [ "$idle" -eq 0 ] && [ -n "$res" ] && ! jq -e '.subtype == "success" and (.is_error // false) == false' <<<"$res" >/dev/null; then
        key="claude-result:$(printf '%s' "$res" | sha1sum | cut -c1-20)"
        if ! grep -qxF "$key" "$d/seen-errors" 2>/dev/null; then
            echo "$key" >> "$d/seen-errors"
            say "$tag BRIEF SESSION ERROR: result $(jq -c '{subtype, is_error, result: ((.result // "") | tostring | .[0:400]), errors}' <<<"$res") (a later turn is under way)"; exit 9
        fi
    fi
    if [ "$idle" -eq 1 ]; then
        if [ "$ok" -eq 1 ]; then
            # The <tool_call>-as-text failure applies to any model that writes its calls as text.
            if jq -r '.result // "" | tostring' <<<"$res" | oc_has_tool_calls_as_text; then
                say "$tag BRIEF SESSION ERROR (result success): final message holds tool calls written as text; resume the session to continue with real tool calls"; exit 9
            fi
            if [ "$alive" -eq 1 ] && [ -e "$d/stopped" ]; then
                say "$tag IDLE: result=success (turn $nres, $(jq -r '"\(.num_turns // "?") steps"' <<<"$res")); its channel is closed, the run finishes its background work and exits"
            elif [ "$alive" -eq 1 ]; then
                say "$tag IDLE: result=success (turn $nres, $(jq -r '"\(.num_turns // "?") steps"' <<<"$res")); the run waits for a message (claude-send.sh), or --stop to end it"
            else
                say "$tag IDLE: result=success (turn $nres, $(jq -r '"\(.num_turns // "?") steps"' <<<"$res")); the run has ended"
            fi
            exit 0
        fi
        # Recorded, so the same result is not reported again once a later turn starts ("continue").
        key="claude-result:$(printf '%s' "$res" | sha1sum | cut -c1-20)"
        grep -qxF "$key" "$d/seen-errors" 2>/dev/null || echo "$key" >> "$d/seen-errors"
        say "$tag BRIEF SESSION ERROR: result $(jq -c '{subtype, is_error, result: ((.result // "") | tostring | .[0:400]), errors}' <<<"$res")"; exit 9
    fi
    if [ "$alive" -eq 0 ]; then
        say "$tag BRIEF SESSION ERROR: the run is gone without a result for its last message ($nres result(s), $nsent message(s)); stderr.log: $(tail -3 "$d/stderr.log" 2>/dev/null | tr '\n' ' ')"; exit 9
    fi
    age=$(( $(date +%s) - $(stat -c %Y "$f") ))
    if [ "$age" -ge "$stall" ]; then say "$tag STALLED: no new stream line for $(( age / 60 )) min"; exit 7; fi
}

# has_verdict LABEL: whether the reply on stdin ends with "LABEL: yes" or "LABEL: no": on one of its
# last 5 non-empty lines, or as the label alone on one and the bare answer on the next. "yes or no"
# and "yes/no" are the instruction quoted, not an answer.
has_verdict() {
    local want="$1" lines
    lines="$(grep -v '^[[:space:]]*$' | tail -n 5)"
    grep -viE "(yes|no)[*_ ]*(or|/)[*_ ]*(yes|no)" <<<"$lines" \
        | grep -iE "$want[^[:alnum:]]{0,8}(yes|no)([^[:alnum:]/]|$)" >/dev/null && return 0
    awk -v w="${want,,}" '
        { l = tolower($0) }
        label && l ~ /^[^[:alnum:]]*(yes|no)[^[:alnum:]]*$/ { found = 1 }
        { i = index(l, w); label = i && substr(l, i + length(w)) !~ /[[:alnum:]]/ }
        END { exit !found }' <<<"$lines"
}
# waiting TAG WHY: say why an idle brief is not reported yet, once until the reason changes.
waiting() { [ "${waited[$1]:-}" = "$2" ] || { waited[$1]="$2"; say "$1 waiting: $2"; }; }
# busy_count ID...: how many of those sessions have a turn under way, by the session list ($all).
busy_count() {
    jq -r --args '[.data[]? | select(.id as $i | $ARGS.positional | index($i))
        | select((.time.busy // 0 | tonumber? // 0) > (.time.idle // 0 | tonumber? // 0))] | length' "$@" <<<"$all"
}
# just_finished ROOT CHILD...: how many of the children ended their turn after ROOT ended its own,
# less than WATCH_SETTLE_SECONDS (60) ago.
just_finished() {
    jq -r --arg r "$1" --argjson since $(( ($(date +%s) - ${WATCH_SETTLE_SECONDS:-60}) * 1000 )) --args '
        def idle: .time.idle // 0 | tonumber? // 0;
        ([.data[]? | select(.id == $r) | idle] | first // 0) as $root
        | [.data[]? | select(.id as $i | $ARGS.positional | index($i))
           | select(idle > $root and idle > $since)] | length' "${@:2}" <<<"$all"
}

while :; do
    for tag in "${cltags[@]}"; do check_claude "$tag"; done
    if [ "${#octags[@]}" -eq 0 ]; then
        if [ $(( $(date +%s) - start )) -ge "$max" ]; then say "TIMEOUT"; exit 1; fi
        sleep "$poll"; continue
    fi
    all="$(oc_sessions 2>"$trunc_file")" && listrc=0 || listrc=$?
    if [ -s "$trunc_file" ] && [ -z "$trunc_said" ]; then trunc_said=1; say "$(head -1 "$trunc_file")"; fi
    if [ "$listrc" -eq 75 ]; then
        # Another script holds the API lock (not a server problem): try again next poll.
        lockmisses=$((lockmisses + 1)); say "API lock busy ($lockmisses)"
        if [ "$lockmisses" -ge 5 ]; then say "API LOCK STUCK: another script has held the API lock for $lockmisses polls (state dir api.lock)"; exit 8; fi
        sleep "$poll"; continue
    fi
    lockmisses=0
    if [ "$listrc" -eq 2 ]; then   # oc_api's own die (config): not a server problem, and retrying will not help
        say "cannot call the API: $(oc_api GET /api/session 2>&1 >/dev/null | head -1)"; exit 2
    fi
    if [ "$listrc" -ne 0 ]; then
        misses=$((misses + 1)); say "server did not answer ($misses)"
        if [ "$misses" -ge 3 ]; then say "SERVER DOWN"; exit 8; fi
        sleep "$poll"; continue
    fi
    misses=0
    # Permission requests are server-wide: only those from the watched trees stop the watcher.
    watched="$(for tag in "${octags[@]}"; do jq -r --arg r "${root[$tag]}" '.data as $d
        | def kids($id): $d[] | select(.parentID == $id) | .id, kids(.id);
        $r, kids($r)' <<<"$all"; done | jq -R . | jq -sc .)"
    allperms="$(oc_api GET /api/permission/request 2>/dev/null | jq -c '[(.data // [])[] | {id, sessionID, action, resources}]')"
    perms="$(jq -c --argjson w "$watched" '[.[]? | select(.sessionID == null or (.sessionID as $s | $w | index($s)))]' <<<"${allperms:-[]}")"
    if [ -n "$perms" ] && [ "$perms" != "[]" ]; then say "PENDING PERMISSION: $perms"; exit 4; fi
    while IFS= read -r f; do
        [ -n "$f" ] || continue
        fid="$(jq -r .id <<<"$f")"
        if [ -z "${foreign[$fid]:-}" ]; then foreign[$fid]=1; say "permission request from a session outside these briefs (not for this watcher, not stopping): $f"; fi
    done < <(jq -c --argjson w "$watched" '.[]? | select(.sessionID != null and (.sessionID as $s | $w | index($s) | not))' <<<"${allperms:-[]}")
    now=$(date +%s)
    for tag in "${octags[@]}"; do
        r="${root[$tag]}"; newest=0; rootok=0; why="the brief's session is not on the server"
        mapfile -t tree < <(jq -r --arg r "$r" '.data as $d
            | def kids($id): $d[] | select(.parentID == $id) | .id, kids(.id);
            $r, kids($r)' <<<"$all")
        for s in "${tree[@]}"; do
            forms="$(oc_api GET "/api/session/$s/form" 2>/dev/null | jq -c '[(.data // [])[] | {id, sessionID, title, fields: [.fields[]?.title]}]')"
            if [ -n "$forms" ] && [ "$forms" != "[]" ]; then say "$tag PENDING QUESTION: $forms"; exit 5; fi
            # The session list's own time.updated moves on every part write: a streaming step is
            # alive, a dead one is not. Message lists are fetched for the root every poll and for
            # a child only when its updated time changed.
            upd="$(jq -r --arg s "$s" '[.data[]? | select(.id == $s) | (.time.updated // 0 | tonumber? // 0)] | first // 0' <<<"$all")"
            [ "$upd" -gt "$newest" ] && newest="$upd"
            if [ "$s" != "$r" ] && [ "${lastupd[$s]:-}" = "$upd" ]; then
                [ "${childnew[$s]:-0}" -gt "$newest" ] && newest="${childnew[$s]}"
                continue
            fi
            msgs="$(oc_api GET "/api/session/$s/message?limit=$msglimit" 2>/dev/null)" && mrc=0 || mrc=$?
            if [ "$mrc" -ne 0 ]; then
                if [ "$s" = "$r" ]; then
                    why="the brief's message list did not answer"; [ "$mrc" -ne 75 ] || why="the API lock was busy (another script holds it)"
                fi
                continue
            fi
            msgs="$(oc_newest_first <<<"$msgs")"   # idle/error checks below read the newest message first
            t="$(jq '[.data[]? | (.time.created // 0 | tonumber? // 0)] | max // 0' <<<"$msgs")"
            [ "$t" -gt "$newest" ] && newest="$t"
            if [ "$s" = "$r" ]; then
                if [ "$(jq '.data | length' <<<"$msgs")" -eq 0 ]; then why="the brief's message list is empty"; continue; fi
                rootok=1
                # Only messages newer than the last prompt count.
                rerr="$(jq -c --arg s "$s" '.data | (map(.type) | index("user")) as $u | .[0:$u]
                              | map(select(.type == "assistant")) | first // empty | select(.error != null)
                              | {session: $s, id, error: .error.type, message: .error.message,
                                 at: ((.time.created / 1000) | floor | todate)}' <<<"$msgs")"
                idle="$(jq -r '.data | (map(.type) | index("user")) as $u | .[0:$u]
                               | map(select(.type == "idle")) | first | .outcome // empty' <<<"$msgs")"
                # A turn under way: time.busy later than time.idle (the newest idle message is then an
                # earlier turn's, e.g. a second prompt on a review session).
                [ "$(busy_count "$r")" -eq 0 ] || idle=
                if [ -n "$rerr" ]; then
                    id="$(jq -r .id <<<"$rerr")"
                    if [ -n "$idle" ] || ! grep -qxF "$id" "${dirs[$tag]}/seen-errors" 2>/dev/null; then
                        echo "$id" >> "${dirs[$tag]}/seen-errors"
                        say "$tag BRIEF SESSION ERROR${idle:+ (idle, outcome=$idle)}: $rerr"; exit 9
                    fi
                fi
                if [ -n "$idle" ]; then
                    # A model that writes its tool calls as plain text (seen with MiMo) goes idle as
                    # "succeeded" without having run them: the brief did not finish.
                    if oc_final_text <<<"$msgs" | oc_has_tool_calls_as_text; then
                        say "$tag BRIEF SESSION ERROR (idle, outcome=$idle): final message holds tool calls written as text; prompt the session to continue with real tool calls"; exit 9
                    fi
                    case "$idle" in
                        succeeded|success|completed)
                            # Idle only when the whole tree is (#11): the last reply is final, no
                            # subagent session works, and none finished so recently that the brief's
                            # session has not yet taken up its result.
                            # Each "continue" here goes on to this tree's subagent sessions: their errors
                            # still count while the brief waits.
                            if [ "$(jq -r '.data | (map(.type) | index("user")) as $u | .[0:$u]
                                  | map(select(.type == "assistant")) | first | .finish // empty' <<<"$msgs")" = tool-calls ]; then
                                waiting "$tag" "the last reply ended in tool calls and no turn is under way; a follow-up is expected"; continue
                            fi
                            n="$(busy_count "${tree[@]:1}")"
                            if [ "$n" -gt 0 ]; then
                                waiting "$tag" "the brief's session is idle, but $n subagent session(s) still work"; continue
                            fi
                            [ "$(just_finished "$r" "${tree[@]:1}")" -eq 0 ] || continue
                            want="$(cat "${dirs[$tag]}/verdict" 2>/dev/null || true)"
                            if [ -n "$want" ] && ! oc_reply_text <<<"$msgs" | has_verdict "$want"; then
                                say "$tag NO VERDICT (idle, outcome=$idle): the reply has no \"$want: yes/no\" line; ask the session for the rest of its report"; exit 11
                            fi
                            say "$tag IDLE: outcome=$idle"; exit 0 ;;
                        *) say "$tag BRIEF SESSION ERROR: idle with outcome=$idle (not a success; read the last messages)"; exit 9 ;;
                    esac
                fi
            else
                lastupd[$s]="$upd"; childnew[$s]="$t"
                err="$(jq -c --arg s "$s" '.data[0] | select(.error != null)
                              | {session: $s, id, error: .error.type, message: .error.message,
                                 at: ((.time.created / 1000) | floor | todate)}' <<<"$msgs")"
                if [ -n "$err" ]; then
                    id="$(jq -r .id <<<"$err")"
                    if ! grep -qxF "$id" "${dirs[$tag]}/seen-errors" 2>/dev/null; then
                        echo "$id" >> "${dirs[$tag]}/seen-errors"
                        say "$tag SUBAGENT ERROR: $err"; exit 6
                    fi
                fi
            fi
        done
        # A brief whose messages cannot be read is a blind watch, not a quiet brief: say so.
        if [ "$rootok" -eq 1 ]; then blind[$tag]=0; else
            blind[$tag]=$(( ${blind[$tag]:-0} + 1 ))
            say "$tag cannot read the brief: $why (${blind[$tag]})"
            if [ "${blind[$tag]}" -ge 3 ]; then say "$tag WATCHER BLIND: $why, 3 polls in a row"; exit 10; fi
            continue
        fi
        if [ "$newest" -gt 0 ] && [ $(( now - newest / 1000 )) -ge "$stall" ]; then
            say "$tag STALLED: no new message for $(( (now - newest / 1000) / 60 )) min"; exit 7
        fi
    done
    if [ $(( $(date +%s) - start )) -ge "$max" ]; then say "TIMEOUT"; exit 1; fi
    sleep "$poll"
done
