# The implementer's report, for the review prompt. Source after harness.sh and api.sh.
#
# implementer_report BRIEF_DIR: what the brief's implementer reported, oldest first, one block per
# turn (every turn, because a reply to a follow-up can leave out the earlier rulings). Sandbox-Claude:
# each successful result of stream.jsonl.prev<n> and stream.jsonl. OpenCode: each turn's last reply
# with text, from sid.prev<n> and sid (the newest REPORT_MESSAGE_LIMIT messages of each; that the
# server keeps the newest ones is not verified). Prints nothing when there is none; status 1 when a
# session could not be read. The text is agent-authored: control characters are stripped.
implementer_report() {
    local d="$1" f s msgs rc=0
    [ -d "$d" ] || return 0
    if [ "$(cat "$d/engine" 2>/dev/null)" = claude-sandbox ]; then
        while IFS= read -r f; do
            [ -f "$f" ] || continue
            jq -rR 'fromjson? // empty | select(.type == "result" and .subtype == "success" and (.is_error // false) == false)
                    | .result // empty | tostring | select(test("\\S")) | . + "\n"' "$f"
        done < <(ls -1v "$d"/stream.jsonl.prev* 2>/dev/null; echo "$d/stream.jsonl") | agent_text
        return 0
    fi
    while IFS= read -r f; do
        [ -s "$f" ] || continue
        s="$(<"$f")"
        msgs="$(oc_api GET "/api/session/$s/message?limit=${REPORT_MESSAGE_LIMIT:-200}" 2>/dev/null)" || { rc=1; continue; }
        oc_newest_first <<<"$msgs" | jq -r 'reduce ((.data // []) | reverse | .[]) as $m ({turns: [], last: ""};
                if $m.type == "user" then .turns += [.last] | .last = ""
                elif $m.type == "assistant" then
                    ([($m.content // [])[] | select(.type == "text") | .text // empty] | join("\n")) as $t
                    | if ($t | test("\\S")) then .last = $t else . end
                else . end)
            | (.turns + [.last])[] | select(. != "") | . + "\n"' | agent_text || rc=1
    done < <(ls -1v "$d"/sid.prev* 2>/dev/null; echo "$d/sid")
    return "$rc"
}
