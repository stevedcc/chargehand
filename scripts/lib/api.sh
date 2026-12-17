# OpenCode server calls. Source after harness.sh.
#
# oc_api METHOD PATH [BODY_FILE]: prints the response body; returns curl's status (22 for a
# non-2xx answer, 7 when the server is down). BODY_FILE is the path of a file holding the body,
# never the JSON text itself (status 2): write it with jq -n --rawfile ... > file. The password comes from config.json's
# "server_password" in one of four forms (env, file, command, wrapper). In the first three it
# reaches curl on stdin as a config line, never on a command line (server_url goes in with --url,
# so a value starting with "-" is never read as an option); "wrapper" hands the call to a
# token-substituting tool (e.g. a secret manager's "run" command), which then owns that exposure.
# Wrapper calls, and the command form's password command, queue on one lock; HARNESS_API_LOCK_WAIT (seconds, default 120) bounds the wait and
# a timeout returns 75 (watch.sh sets it below its poll interval).
oc_api() {
    local method="$1" path="$2" body="${3:-}" url user kind pw
    url="$(config_get server_url http://127.0.0.1:4096)$path" || return 2
    user="$(config_get server_user opencode)" || return 2
    # The user goes into curl's config line too (below), escaped like the password.
    [[ "$user" != *[$'\n\r']* ]] || die "config.json: server_user contains a line break"
    local args=(-sS -f --max-time 30 -X "$method" -H 'Content-Type: application/json')
    if [ -n "$body" ]; then
        [ -f "$body" ] && [ -r "$body" ] || { echo "chargehand: oc_api: no readable file \"${body:0:80}\": the body is a file path, not JSON text" >&2; return 2; }
        args+=(--data-binary "@$body")
    fi
    kind="$(server_password_form)" || exit 2
    if [ "$kind" = wrapper ]; then
        local wrap tok; mapfile -t wrap < <(_server_password_json | jq -r '.wrapper[]'); tok="$(_server_password_json | jq -r .token)"
        # TEMPORARY workaround for tswap (stevedcc/TokenSwap#173): overlapping unlocks make
        # `ykman list` return no serials ("No YubiKey detected"), so callers queue on a lock.
        # Remove once tswap serialises its own ykman calls.
        mkdir -p "$HARNESS_STATE_DIR"
        ( flock -w "${HARNESS_API_LOCK_WAIT:-120}" 9 || { echo "chargehand: timed out waiting for the API lock" >&2; exit 75; }
          "${wrap[@]}" curl "${args[@]}" -u "$user:$tok" --url "$url" ) 9>"$HARNESS_STATE_DIR/api.lock"
        return
    fi
    # server_password_value refuses line breaks, which would end this config line.
    local rc=0; pw="$(server_password_value)" || rc=$?
    [ "$rc" -ne 75 ] || return 75   # the lock was not had in time: nothing was sent
    [ "$rc" -eq 0 ] || exit 2
    pw="${pw//\\/\\\\}"; pw="${pw//\"/\\\"}"
    user="${user//\\/\\\\}"; user="${user//\"/\\\"}"
    printf 'user = "%s:%s"\n' "$user" "$pw" | curl -K - "${args[@]}" --url "$url"
}

# _server_password_json: config.json's "server_password" object, compact; dies when it is missing.
_server_password_json() {
    local form
    form="$(jq -c '.server_password // empty' "$HARNESS_CONFIG_DIR/config.json" 2>/dev/null)"
    [ -n "$form" ] || die "config.json: missing key \"server_password\""
    printf '%s\n' "$form"
}

# server_password_form: which form "server_password" uses: env, file, command or wrapper (wrapper
# wins when an object names several). Dies on anything else.
server_password_form() {
    local form kind
    form="$(_server_password_json)" || exit 2
    kind="$(jq -r 'if has("wrapper") then "wrapper" elif has("env") then "env"
                   elif has("file") then "file" elif has("command") then "command" else "" end' <<<"$form")"
    [ -n "$kind" ] || die "server_password: use one of env, file, command, wrapper"
    printf '%s\n' "$kind"
}

# server_password_value: the password itself on stdout (no newline added), for the env, file and command forms. Callers
# capture it into a variable and hand it on without a command line (curl's stdin, an environment
# variable). The wrapper form never yields the value to Chargehand, so it dies here. A value with a
# line break (CR or LF) dies too: oc_api's curl config would end the user line there and read the
# rest as more options. (A file's or a command's final newlines are dropped first, as $(...) does.)
server_password_value() {
    local form kind pw
    kind="$(server_password_form)" || exit 2
    form="$(_server_password_json)" || exit 2
    case "$kind" in
        env)
            local name; name="$(jq -r .env <<<"$form")"
            pw="${!name:-}"; [ -n "$pw" ] || die "server_password: \$$name is empty" ;;
        file)
            local f; f="$(expand_home "$(jq -r .file <<<"$form")")"
            [ -f "$f" ] || die "server_password: no file $f"
            [ "$(stat -c '%a %u' "$f")" = "600 $(id -u)" ] || die "server_password: $f must be mode 600 and yours"
            pw="$(<"$f")" ;;
        command)
            local cmd rc=0; mapfile -t cmd < <(jq -r '.command[]' <<<"$form")
            # A command may unlock a hardware vault, which fails when two calls overlap: the API
            # lock, as for the wrapper form. 9>&-: nothing it starts keeps the lock.
            mkdir -p "$HARNESS_STATE_DIR"
            pw="$( { flock -w "${HARNESS_API_LOCK_WAIT:-120}" 9 || exit 75; "${cmd[@]}" 9>&- || exit 1; } 9>"$HARNESS_STATE_DIR/api.lock")" || rc=$?
            if [ "$rc" -eq 75 ]; then echo "chargehand: timed out waiting for the API lock" >&2; exit 75; fi
            [ "$rc" -eq 0 ] || die "server_password: the command failed" ;;
        wrapper) die "server_password: the wrapper form has no value to read (the wrapper substitutes it into a command)" ;;
    esac
    [[ "$pw" != *[$'\n\r']* ]] || die "server_password: the value contains a line break"
    printf '%s' "$pw"
}

# oc_answers: whether server_url answers HTTP at all (any status, a 401 included); sends no
# credentials. Used to tell "not running" from "running".
oc_answers() {
    local url; url="$(config_get server_url http://127.0.0.1:4096)" || return 2
    curl -s -o /dev/null --max-time 5 --url "$url" && return 0
    return 1
}

# oc_launch DIR: create the session from DIR/session-request.json, send DIR/launch.txt to it, and
# only then record it as DIR/sid, so a sid always names a session that has its brief (a watcher on
# a sid that never got a prompt would run silently to its timeout). When the prompt fails the
# session is kept as DIR/sid.failed-<n> (brief-cost.sh counts it; resume can find it) and its id
# is in the error. Prints the session id. Needs harness.sh.
oc_launch() {
    local dir="$1" sid n
    sid="$(oc_api POST /api/session "$dir/session-request.json" | jq -r '.data.id // empty')"
    [ -n "$sid" ] || die "creating the session failed"
    jq -n --rawfile t "$dir/launch.txt" '{text: $t}' > "$dir/prompt-request.json"
    if ! oc_api POST "/api/session/$sid/prompt" "$dir/prompt-request.json" | jq -e '.data.id' >/dev/null; then
        n=1; while [ -e "$dir/sid.failed-$n" ]; do n=$((n + 1)); done
        printf '%s\n' "$sid" > "$dir/sid.failed-$n"
        die "sending the launch message to session $sid failed; the session is kept as $dir/sid.failed-$n (no sid written, so you can launch again)"
    fi
    printf '%s\n' "$sid" > "$dir/sid"
    echo "$sid"
}

# oc_sessions: the session list ({data: [...]}) on stdout, with oc_api's status. The server returns
# at most HARNESS_SESSION_LIMIT (1000) sessions; a list of exactly that size may have cut off
# children, so stderr says so (watching, busy counts and costs would miss them). oc_api's own stderr
# is discarded, as the callers did.
oc_sessions() {
    local limit="${HARNESS_SESSION_LIMIT:-1000}" out rc=0
    out="$(oc_api GET "/api/session?limit=$limit" 2>/dev/null)" || rc=$?
    printf '%s\n' "$out"
    if [ "$rc" -eq 0 ] && [ "$(jq '.data | length' <<<"$out" 2>/dev/null)" = "$limit" ]; then
        echo "chargehand: session list may be truncated: the server returned the limit of $limit sessions, so briefs and subagents beyond it are not seen" >&2
    fi
    return "$rc"
}

# oc_busy_session_ids [PROVIDER]: the ids of the busy sessions, one per line: updated in the last
# MODELS_BUSY_WINDOW_MIN minutes (20; a working session updates constantly), no "idle" message since
# its last prompt (the test watch.sh uses), and its newest reply not an error (a session that died on
# a 402 or a quota error holds no capacity). PROVIDER limits it to that provider's sessions; without
# it every session counts. Status 2 when the session list or a recent session's messages could not
# be read: the ids printed are then incomplete (a caller that must not miss one treats that as busy).
oc_busy_session_ids() {
    local provider="${1:-}" since s list msgs st rc=0
    since=$(( ($(date +%s) - ${MODELS_BUSY_WINDOW_MIN:-20} * 60) * 1000 ))
    list="$(oc_sessions)" || return 2
    while read -r s; do
        [ -n "$s" ] || continue
        msgs="$(oc_api GET "/api/session/$s/message" 2>/dev/null)" || { rc=2; continue; }
        # jq -e: 0 busy, 1 not busy; anything else (a body that is not a message list) is unknown.
        # "|| st=$?" keeps a failure from ending a caller that runs under set -e.
        st=0
        oc_newest_first <<<"$msgs" 2>/dev/null | jq -e '.data | (map(.type) | index("user")) as $u
            | .[0:$u] | (map(select(.type == "idle")) | length == 0)
              and ((map(select(.type == "assistant")) | first // {} | .error) == null)' >/dev/null 2>&1 || st=$?
        case $st in 0) echo "$s" ;; 1) ;; *) rc=2 ;; esac
    done < <(jq -r --arg p "$provider" --argjson t "$since" \
        '.data[]? | select(($p == "" or .model.providerID == $p) and (.time.updated // 0) >= $t) | .id' <<<"$list")
    return "$rc"
}

# oc_newest_first: filter a message-list response ({data: [...]}) to newest-first by time.created
# (stable: messages without a time keep their order). The watcher and oc_busy_session_ids read ".data[0]"
# and "everything before the last prompt" and so must not depend on the order the server answers in
# (not verified against a real server).
oc_newest_first() {
    jq -c 'if (.data | type) == "array" then .data |= sort_by(-(.time.created // 0 | tonumber? // 0)) else . end'
}

# oc_final_text: the text parts of the newest assistant reply since the last prompt, from a
# message-list response on stdin (any order), joined by newlines; empty when there is none.
# An assistant message carries its parts in "content" ({type: "text", text}, "reasoning", "tool"),
# per OpenCode's Session.Message.Assistant schema (read from the binary, not checked live).
oc_final_text() {
    oc_newest_first | jq -r '.data | if type == "array" then . else [] end
        | (map(.type) | index("user")) as $u | .[0:$u]
        | map(select(.type == "assistant")) | first // {}
        | [(.content // [])[]? | select(.type == "text") | .text // empty] | join("\n")'
}

# oc_reply_text: the text parts of every assistant message since the last prompt, oldest first,
# joined by newlines: a whole reply even when tool calls split it over several messages (a review
# report that checked a file midway). Empty when there is none.
oc_reply_text() {
    oc_newest_first | jq -r '.data | if type == "array" then . else [] end
        | (map(.type) | index("user")) as $u | .[0:$u]
        | map(select(.type == "assistant")) | reverse
        | [.[] | (.content // [])[]? | select(.type == "text") | .text // empty] | join("\n")'
}

# oc_has_tool_calls_as_text: whether the text on stdin holds a tool call written as text (a model
# that wrote its calls instead of making them, seen with MiMo): a "<tool_call>" tag followed, after
# white space, by "{", "</tool_call>" or the end of the text (cut off there). A report that merely quotes the tag in prose does not count.
oc_has_tool_calls_as_text() {
    # The pattern sits in a variable: unquoted there, "<" and ">" are plain characters (a "\<" in
    # the [[ ]] itself reads like GNU's word anchor, though bash quotes it to a literal).
    local text re='<tool_call>[[:space:]]*([{]|</tool_call>|$)'; text="$(cat)"
    [[ "$text" =~ $re ]]
}

# oc_require_project_mounted PROJECT: die when the server start-server.sh started (server.pid,
# PID and start time) is running but began before PROJECT's root-owned settings were installed
# ($CHARGEHAND_ETC, default /etc/chargehand, <project>.env): the launcher collects the projects
# it mounts when the server starts, so that server has no (or an outdated) mount of the project's
# clone. Without a live server.pid it says nothing (no server of start-server.sh's to judge).
oc_require_project_mounted() {
    local pidf="$HARNESS_STATE_DIR/server.pid" env="${CHARGEHAND_ETC:-/etc/chargehand}/$1.env" pid st now_st btime tck started
    [ -f "$pidf" ] || return 0
    { read -r pid; read -r st; } < "$pidf" || return 0
    [[ "$pid" =~ ^[0-9]+$ && "$st" =~ ^[0-9]+$ ]] || return 0
    now_st="$(sed 's/^.*) //' "/proc/$pid/stat" 2>/dev/null | cut -d' ' -f20)" || return 0
    [ "$now_st" = "$st" ] || return 0
    [ -f "$env" ] || die "project $1 is not set up for the sandbox ($env missing): run setup-agent-user.sh --project $1, then restart the OpenCode server (start-server.sh)"
    btime="$(awk '$1 == "btime" {print $2}' /proc/stat)"; tck="$(getconf CLK_TCK)"
    started=$(( btime + st / tck ))
    if [ "$(stat -c %Y "$env")" -gt "$started" ]; then
        die "the OpenCode server started before project $1 was set up (or set up again): it does not mount that project's clone as installed now; restart it (Ctrl-C in its terminal, then start-server.sh) and launch again"
    fi
}
