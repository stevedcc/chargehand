. "$(dirname "$0")/lib.sh"
SCRIPT="$HARNESS_ROOT/skills/running-briefs/scripts/cross-review.sh"

review() {   # review NAME SID [REF]: a review state folder as start-review.sh leaves it
    local d="$HARNESS_STATE_DIR/demo/briefs/$1"; mkdir -p "$d"; echo "$2" > "$d/sid"
    [ -z "${3:-}" ] || echo "$3" > "$d/review-ref.txt"
}
# msgs SID TEXT [IDLE]: a finished session, listed newest-last (the script must sort by time):
# prompt, an older assistant step, the report, idle.
msgs() {
    local idle=""; [ "${3:-1}" = 1 ] && idle=", {\"type\": \"idle\", \"outcome\": \"succeeded\", \"time\": {\"created\": 40}}"
    fixture GET "/api/session/$1/message" "$(jq -nc --arg t "$2" --argjson idle "[${idle#, }]" '{data: ([
        {type: "user", id: "u1", time: {created: 10}},
        {type: "assistant", id: "a1", time: {created: 20}, content: [{type: "text", text: "working on it"}]},
        {type: "assistant", id: "a2", time: {created: 30}, content: [{type: "reasoning", text: "hidden"}, {type: "text", text: $t}]}
    ] + $idle)}')"
}
REP_A='A1 Critical: cache key ignores the locale (src/cache.cs:12).'
REP_B='B1 Minor: typo in README.'
setup_two() {
    start_api; review 07a-review ses_a review/07a-abc1234; review 07a-review-kimi ses_b review/07a-abc1234
    msgs ses_a "$REP_A"; msgs ses_b "$REP_B"
    fixture POST /api/session/ses_a/prompt '{"data": {"id": "msg_pa"}}'
    fixture POST /api/session/ses_b/prompt '{"data": {"id": "msg_pb"}}'
}
cross() { bash "$SCRIPT" --project demo --a 07a-review --b 07a-review-kimi "$@"; }
sent_text() { requests | jq -rs --arg p "/api/session/$1/prompt" 'map(select(.path == $p)) | last // empty | .body | fromjson | .text'; }

test_each_reviewer_gets_the_others_report() {
    setup_two
    out="$(cross 2>/dev/null)"; assert_eq "exit 0" "$?" "0"
    ta="$(sent_text ses_a)"; tb="$(sent_text ses_b)"
    assert_contains "A gets B's report" "$ta" "$REP_B"
    assert_not_contains "A does not get its own" "$ta" "$REP_A"
    assert_contains "B gets A's report" "$tb" "$REP_A"
    assert_contains "newest message only" "$tb" "cache key"
    assert_not_contains "not an older step" "$tb" "working on it"
    assert_not_contains "text parts only" "$tb" "hidden"
    assert_contains "tip from review-ref.txt" "$ta" "review/07a-abc1234"
    assert_contains "template rules: evidence" "$ta" '"I don'"'"'t think so" is not evidence'
    assert_contains "template rules: outnumbered" "$ta" "Being outnumbered is not a reason"
    assert_contains "template rules: one step" "$ta" "differs from yours by one step"
    assert_contains "template ends with the lists" "$ta" "## Remaining disagreements"
    for ph in TIP REPORT; do assert_not_contains "no {$ph} left" "$ta" "{$ph}"; done
    d="$HARNESS_STATE_DIR/demo/briefs"
    assert_eq "request saved" "$(jq -r .text "$d/07a-review/cross-request.json")" "$ta"
    assert_eq "message id recorded (A)" "$(cat "$d/07a-review/cross.sent")" "msg_pa"
    assert_eq "message id recorded (B)" "$(cat "$d/07a-review-kimi/cross.sent")" "msg_pb"
    assert_contains "prints what it sent" "$out" "sent 07a-review ses_a msg_pa"
}
test_explicit_tip_and_a_folder_path() {
    setup_two
    bash "$SCRIPT" --project demo --a "$HARNESS_STATE_DIR/demo/briefs/07a-review" --b 07a-review-kimi --tip deadbee >/dev/null 2>&1
    assert_eq "exit 0" "$?" "0"; assert_contains "tip filled" "$(sent_text ses_a)" "deadbee"
}
test_a_report_with_tool_calls_as_text_is_refused() {
    setup_two; msgs ses_b 'Let me check. <tool_call>{"name": "bash"}</tool_call>'
    out="$(cross 2>&1)"; assert_eq "exit 2" "$?" "2"
    assert_contains "names the cause" "$out" "tool calls written as text"
    assert_eq "nothing sent to either" "$(requests | jq -r 'select(.method == "POST") | .path' | wc -l)" "0"
}
test_an_empty_report_is_refused() {
    setup_two; msgs ses_a '   '
    out="$(cross 2>&1)"; assert_eq "exit 2" "$?" "2"; assert_contains "says which" "$out" "07a-review (session ses_a)"
    assert_contains "says why" "$out" "no text"
}
test_a_busy_reviewer_is_refused() {
    setup_two; msgs ses_b "$REP_B" 0
    out="$(cross 2>&1)"; assert_eq "exit 2" "$?" "2"; assert_contains "says why" "$out" "has not finished"
}
test_reviews_of_different_tips_are_refused() {
    setup_two; echo review/07a-fff0000 > "$HARNESS_STATE_DIR/demo/briefs/07a-review-kimi/review-ref.txt"
    out="$(cross 2>&1)"; assert_eq "exit 2" "$?" "2"; assert_contains "says why" "$out" "different tips"
}
test_missing_sid_is_refused() {
    start_api; review 07a-review ses_a
    out="$(cross 2>&1)"; assert_eq "exit 2" "$?" "2"; assert_contains "says which" "$out" "no review session"
}
cross_reply() {   # cross_reply SID TEXT: the session after its cross reply (prompt msg_p<x> at 50, reply, idle)
    fixture GET "/api/session/$1/message" "$(jq -nc --arg t "$2" --arg p "msg_p${1#ses_}" '{data: [
        {type: "idle", outcome: "succeeded", time: {created: 70}},
        {type: "assistant", id: "c1", time: {created: 60}, content: [{type: "text", text: $t}]},
        {type: "user", id: $p, time: {created: 50}},
        {type: "idle", outcome: "succeeded", time: {created: 40}},
        {type: "assistant", id: "a2", time: {created: 30}, content: [{type: "text", text: "old report"}]},
        {type: "user", id: "u1", time: {created: 10}}]}')"
}
CROSS_A='B1: agree, README:3.

## Withdrawn
none

## Remaining disagreements
none'
CROSS_B='A1: disagree: src/cache.cs:9 adds the locale before line 12.

## Withdrawn
B1, A showed README:3 is already fixed.

## Remaining disagreements
**cache key** | locale missing | locale added at :9'
test_collect_saves_replies_and_prints_the_lists() {
    setup_two; cross >/dev/null 2>&1
    cross_reply ses_a "$CROSS_A"; cross_reply ses_b "$CROSS_B"
    out="$(cross --collect 2>&1)"; assert_eq "exit 0" "$?" "0"
    d="$HARNESS_STATE_DIR/demo/briefs"
    assert_eq "A's reply saved" "$(cat "$d/07a-review/cross.md")" "$CROSS_A"
    assert_eq "B's reply saved" "$(cat "$d/07a-review-kimi/cross.md")" "$CROSS_B"
    assert_contains "B withdrew" "$out" "  B1, A showed README:3 is already fixed."
    assert_contains "B's dispute, bold topic kept as a line" "$out" "  **cache key** | locale missing | locale added at :9"
    assert_not_contains "only the reply since the prompt" "$out" "old report"
    assert_eq "both reviewers listed" "$(grep -c '^== ' <<<"$out")" "2"
}
test_collect_before_the_reply_is_refused() {
    setup_two; cross >/dev/null 2>&1
    fixture GET /api/session/ses_a/message '{"data": [{"type": "user", "id": "msg_pa", "time": {"created": 50}}, {"type": "idle", "outcome": "succeeded", "time": {"created": 40}}]}'
    cross_reply ses_b "$CROSS_B"
    out="$(cross --collect 2>&1)"; assert_eq "exit 2" "$?" "2"; assert_contains "says why" "$out" "has not finished"
}
test_collect_with_nothing_sent_is_refused() {
    setup_two; out="$(cross --collect 2>&1)"; assert_eq "exit 2" "$?" "2"; assert_contains "says why" "$out" "nothing to collect"
}
test_second_sends_the_cross_replies_once() {
    setup_two; cross >/dev/null 2>&1
    cross_reply ses_a "$CROSS_A"; cross_reply ses_b "$CROSS_B"; cross --collect >/dev/null 2>&1
    out="$(cross --second 2>/dev/null)"; assert_eq "exit 0" "$?" "0"
    ta="$(sent_text ses_a)"
    assert_contains "A gets B's cross reply" "$ta" "src/cache.cs:9 adds the locale"
    assert_contains "only disputes about its own findings" "$ta" "Answer only its disputes about your own findings"
    assert_contains "B gets A's cross reply" "$(sent_text ses_b)" "B1: agree, README:3."
    assert_eq "recorded" "$(cat "$HARNESS_STATE_DIR/demo/briefs/07a-review/cross2.sent")" "msg_pa"
    out="$(cross --second 2>&1)"; assert_eq "never a third exchange" "$?" "2"; assert_contains "says so" "$out" "never more than one extra exchange"
    cross_reply ses_a "x
## Withdrawn
none
## Remaining disagreements
none"; cross_reply ses_b "y
## Withdrawn
none
## Remaining disagreements
**cache key** | locale missing | locale added at :9"
    out="$(cross --collect 2>&1)"; assert_eq "collects the follow-up" "$?" "0"
    assert_contains "into cross2.md" "$out" "cross2.md"
    assert_eq "cross.md kept" "$(cat "$HARNESS_STATE_DIR/demo/briefs/07a-review/cross.md")" "$CROSS_A"
}
test_second_with_no_disagreements_sends_nothing() {
    setup_two; cross >/dev/null 2>&1
    cross_reply ses_a "$CROSS_A"; cross_reply ses_b "$CROSS_A"; cross --collect >/dev/null 2>&1
    n="$(requests | jq -r 'select(.method == "POST")' | jq -s length)"
    out="$(cross --second 2>&1)"; assert_eq "exit 0" "$?" "0"; assert_contains "says so" "$out" "nothing to follow up"
    assert_eq "no prompt sent" "$(requests | jq -r 'select(.method == "POST")' | jq -s length)" "$n"
}
test_second_before_collect_is_refused() {
    setup_two; cross >/dev/null 2>&1
    out="$(cross --second 2>&1)"; assert_eq "exit 2" "$?" "2"; assert_contains "says why" "$out" "--collect first"
}
test_collect_anchors_on_the_sent_prompt_not_a_later_one() {
    setup_two; cross >/dev/null 2>&1
    cross_reply ses_b "$CROSS_B"
    # Someone prompted A again after the cross prompt; A answered that too.
    fixture GET /api/session/ses_a/message "$(jq -nc --arg t "$CROSS_A" '{data: [
        {type: "user", id: "u1", time: {created: 10}},
        {type: "assistant", id: "a2", time: {created: 30}, content: [{type: "text", text: "old report"}]},
        {type: "idle", outcome: "succeeded", time: {created: 40}},
        {type: "user", id: "msg_pa", time: {created: 50}},
        {type: "assistant", id: "c1", time: {created: 60}, content: [{type: "text", text: $t}]},
        {type: "idle", outcome: "succeeded", time: {created: 70}},
        {type: "user", id: "u3", time: {created: 80}},
        {type: "assistant", id: "c2", time: {created: 90}, content: [{type: "text", text: "fetched the new tip"}]},
        {type: "idle", outcome: "succeeded", time: {created: 95}}]}')"
    out="$(cross --collect 2>&1)"; assert_eq "exit 0" "$?" "0"
    assert_eq "the reply to the sent prompt, not the later one" "$(cat "$HARNESS_STATE_DIR/demo/briefs/07a-review/cross.md")" "$CROSS_A"
}
test_collect_refuses_when_the_sent_prompt_is_not_on_the_server() {
    setup_two; cross >/dev/null 2>&1
    cross_reply ses_a "$CROSS_A"; cross_reply ses_b "$CROSS_B"
    echo msg_gone > "$HARNESS_STATE_DIR/demo/briefs/07a-review-kimi/cross.sent"
    out="$(cross --collect 2>&1)"; assert_eq "exit 2" "$?" "2"
    assert_contains "says which and why" "$out" "07a-review-kimi (session ses_b): the prompt msg_gone (from its .sent file) is not in its message list"
}
test_a_partial_send_is_finished_by_a_rerun() {
    setup_two; rm "$API_DIR/fixtures/POST/api/session/ses_b/prompt.json"
    out="$(cross 2>&1)"; assert_eq "B's send fails" "$?" "2"
    d="$HARNESS_STATE_DIR/demo/briefs"
    assert_eq "A has its prompt" "$(cat "$d/07a-review/cross.sent")" "msg_pa"
    assert_eq "B has none" "$(ls "$d/07a-review-kimi/cross.sent" 2>/dev/null)" ""
    # A's session has moved on: the server lists the cross prompt and A is busy answering it.
    fixture GET /api/session/ses_a/message "$(jq -nc --arg t "$REP_A" '{data: [
        {type: "user", id: "u1", time: {created: 10}},
        {type: "assistant", id: "a2", time: {created: 30}, content: [{type: "text", text: $t}]},
        {type: "idle", outcome: "succeeded", time: {created: 40}},
        {type: "user", id: "msg_pa", time: {created: 50}}]}')"
    fixture POST /api/session/ses_b/prompt '{"data": {"id": "msg_pb"}}'
    out="$(cross 2>/dev/null)"; assert_eq "rerun: exit 0" "$?" "0"
    assert_contains "A skipped" "$out" "already sent 07a-review ses_a msg_pa"
    assert_eq "A prompted only once" "$(requests | jq -r 'select(.path == "/api/session/ses_a/prompt") | .path' | wc -l)" "1"
    assert_contains "B gets A's report from report.md" "$(sent_text ses_b)" "$REP_A"
    assert_eq "B recorded" "$(cat "$d/07a-review-kimi/cross.sent")" "msg_pb"
    fixture GET /api/session/ses_b/message "$(jq -nc --arg t "$REP_B" '{data: [
        {type: "user", id: "u1", time: {created: 10}},
        {type: "assistant", id: "a2", time: {created: 30}, content: [{type: "text", text: $t}]},
        {type: "idle", outcome: "succeeded", time: {created: 40}},
        {type: "user", id: "msg_pb", time: {created: 50}}]}')"
    out="$(cross 2>&1)"; assert_eq "both delivered: refused" "$?" "2"; assert_contains "says why" "$out" "already sent to both"
}
test_a_sent_file_whose_prompt_never_arrived_is_resent() {
    setup_two; mkdir -p "$HARNESS_STATE_DIR/demo/briefs/07a-review"; echo msg_lost > "$HARNESS_STATE_DIR/demo/briefs/07a-review/cross.sent"
    out="$(cross 2>/dev/null)"; assert_eq "exit 0" "$?" "0"
    assert_contains "A sent again" "$out" "sent 07a-review ses_a msg_pa"
    assert_eq "new id recorded" "$(cat "$HARNESS_STATE_DIR/demo/briefs/07a-review/cross.sent")" "msg_pa"
}
run_tests
