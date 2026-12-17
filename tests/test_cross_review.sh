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
    assert_contains "the report" "$tb" "cache key"
    assert_contains "the whole reply since the prompt, earlier steps too" "$tb" "working on it"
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
    setup_two
    fixture GET /api/session/ses_a/message '{"data": [{"type": "user", "id": "u1", "time": {"created": 10}},
        {"type": "assistant", "id": "a2", "time": {"created": 30}, "content": [{"type": "reasoning", "text": "hidden"}, {"type": "text", "text": "   "}]},
        {"type": "idle", "outcome": "succeeded", "time": {"created": 40}}]}'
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
test_a_report_that_only_quotes_the_tag_is_used() {
    setup_two; msgs ses_b 'B1 Minor: the watcher matches `<tool_call>` as a bare substring.'
    cross >/dev/null 2>&1; assert_eq "exit 0" "$?" "0"
    assert_contains "A gets it" "$(sent_text ses_a)" 'matches `<tool_call>` as a bare substring'
}
test_collect_refuses_a_follow_up_that_reached_one_reviewer() {
    setup_two; cross >/dev/null 2>&1
    cross_reply ses_a "$CROSS_A"; cross_reply ses_b "$CROSS_B"; cross --collect >/dev/null 2>&1
    rm "$API_DIR/fixtures/POST/api/session/ses_b/prompt.json"
    cross --second >/dev/null 2>&1; assert_eq "B's follow-up fails" "$?" "2"
    out="$(cross --collect 2>&1)"; assert_eq "collect refused" "$?" "2"
    assert_contains "says rerun --second" "$out" "reached one reviewer only: run --second again"
    assert_eq "no .sending left after a refused POST" "$(ls "$HARNESS_STATE_DIR/demo/briefs/07a-review-kimi/cross2.sending" 2>/dev/null)" ""
}
test_a_send_whose_answer_was_lost_is_not_repeated() {
    setup_two; d="$HARNESS_STATE_DIR/demo/briefs/07a-review-kimi"
    # A run that stopped after the POST went out but before its answer came back.
    : > "$d/cross.sending"
    out="$(cross 2>&1)"; assert_eq "exit 2" "$?" "2"
    assert_contains "says how to check" "$out" "may have arrived: compare the session's last prompt"
    assert_eq "nothing sent" "$(requests | jq -r 'select(.method == "POST") | .path' | wc -l)" "0"
}
test_collect_stops_on_a_follow_up_that_may_have_gone_out() {
    setup_two; cross >/dev/null 2>&1
    cross_reply ses_a "$CROSS_A"; cross_reply ses_b "$CROSS_B"; cross --collect >/dev/null 2>&1
    : > "$HARNESS_STATE_DIR/demo/briefs/07a-review/cross2.sending"
    out="$(cross --collect 2>&1)"; assert_eq "exit 2" "$?" "2"
    assert_contains "says run --second" "$out" "cross2.sending, no cross2.sent): run --second again"
}
test_the_same_tip_spelled_differently_is_not_a_new_exchange() {
    setup_two; cross >/dev/null 2>&1
    cross_reply ses_a "$CROSS_A"; cross_reply ses_b "$CROSS_B"   # the server lists both cross prompts
    n="$(requests | jq -r 'select(.method == "POST")' | jq -s length)"
    out="$(cross --tip abc1234 2>&1)"; assert_eq "refused: already sent to both" "$?" "2"
    assert_not_contains "nothing moved" "$out" "moved to"
    assert_eq "no prompt sent" "$(requests | jq -r 'select(.method == "POST")' | jq -s length)" "$n"
}
test_a_new_tip_starts_a_new_exchange() {
    setup_two; cross >/dev/null 2>&1
    cross_reply ses_a "$CROSS_A"; cross_reply ses_b "$CROSS_B"; cross --collect >/dev/null 2>&1
    d="$HARNESS_STATE_DIR/demo/briefs"
    for r in 07a-review 07a-review-kimi; do echo review/07a-def5678 > "$d/$r/review-ref.txt"; done
    msgs ses_a "A2 Minor: new tip."; msgs ses_b "B2 Minor: new tip."
    fixture POST /api/session/ses_a/prompt '{"data": {"id": "msg_pa2"}}'; fixture POST /api/session/ses_b/prompt '{"data": {"id": "msg_pb2"}}'
    out="$(cross 2>&1)"; assert_eq "exit 0" "$?" "0"
    assert_contains "says where the old one went" "$out" "the exchange about review/07a-abc1234 moved to"
    assert_eq "old reply kept" "$(cat "$d/07a-review/round-abc1234/cross.md")" "$CROSS_A"
    assert_eq "new prompt recorded" "$(cat "$d/07a-review/cross.sent")" "msg_pa2"
    assert_contains "new report sent" "$(sent_text ses_b)" "A2 Minor: new tip."
}
test_a_report_split_by_a_tool_call_is_sent_whole() {
    setup_two
    fixture GET /api/session/ses_a/message '{"data": [
        {"type": "idle", "outcome": "succeeded", "time": {"created": 40}},
        {"type": "assistant", "id": "a3", "time": {"created": 35}, "content": [{"type": "text", "text": "Confirmed at :12."}]},
        {"type": "assistant", "id": "a2", "time": {"created": 30}, "content": [{"type": "text", "text": "A1 Critical: cache key ignores the locale. Let me look again."}, {"type": "tool", "tool": "read"}]},
        {"type": "user", "id": "u1", "time": {"created": 10}}]}'
    cross >/dev/null 2>&1; assert_eq "exit 0" "$?" "0"
    tb="$(sent_text ses_b)"
    assert_contains "the finding before the tool call" "$tb" "A1 Critical: cache key ignores the locale."
    assert_contains "and the part after it" "$tb" "Confirmed at :12."
}
test_second_never_resends_when_the_messages_cannot_be_read() {
    setup_two; cross >/dev/null 2>&1
    cross_reply ses_a "$CROSS_A"; cross_reply ses_b "$CROSS_B"; cross --collect >/dev/null 2>&1
    cross --second >/dev/null 2>&1
    n="$(requests | jq -r 'select(.path == "/api/session/ses_a/prompt") | .path' | wc -l)"
    rm "$API_DIR/fixtures/GET/api/session/ses_a/message.json"
    out="$(cross --second 2>&1)"; assert_eq "exit 2" "$?" "2"
    assert_contains "says it could not read" "$out" "could not read the messages of 07a-review"
    assert_eq "A not prompted again" "$(requests | jq -r 'select(.path == "/api/session/ses_a/prompt") | .path' | wc -l)" "$n"
}
test_second_refuses_a_cross_reply_without_the_disagreements_section() {
    setup_two; cross >/dev/null 2>&1
    cross_reply ses_a "$CROSS_A"; cross_reply ses_b 'A1: agree.'; cross --collect >/dev/null 2>&1
    out="$(cross --second 2>&1)"; assert_eq "exit 2" "$?" "2"
    assert_contains "says which section" "$out" "07a-review-kimi's cross.md has no \"Remaining disagreements\" section"
}
test_section_keeps_bold_notes_and_fenced_headings() {
    setup_two; cross >/dev/null 2>&1
    cross_reply ses_a "$CROSS_A"
    cross_reply ses_b 'x
## Withdrawn
B1, fixed already.
**Note**
B2, also withdrawn.
```
# not a heading
```
## Remaining disagreements
none'
    out="$(cross --collect 2>&1)"; assert_eq "exit 0" "$?" "0"
    assert_contains "after a bold note" "$out" "  B2, also withdrawn."
    assert_contains "fence kept inside" "$out" "  # not a heading"
}
test_cross_examination_replies_need_no_verdict_line() {
    setup_two; echo "Ready to merge" > "$HARNESS_STATE_DIR/demo/briefs/07a-review/verdict"
    cross >/dev/null 2>&1
    assert_eq "cleared by the send" "$([ -e "$HARNESS_STATE_DIR/demo/briefs/07a-review/verdict" ] && echo there || echo gone)" "gone"
}
# A cross reply cut off as a text tool call: keep it, and collect from the "continue" prompt (#38).
test_collect_recovers_from_a_continuation() {
    setup_two; cross >/dev/null 2>&1
    cross_reply ses_b "$CROSS_B"
    fixture GET /api/session/ses_a/message "$(jq -nc --arg ok "$CROSS_A" '{data: [
        {type: "user", id: "msg_pa", time: {created: 10}},
        {type: "assistant", time: {created: 20}, content: [{type: "text", text: "Checking. <tool_call>{\"name\": \"bash\"}"}]},
        {type: "idle", outcome: "succeeded", time: {created: 30}},
        {type: "user", id: "msg_cont", time: {created: 40}},
        {type: "assistant", time: {created: 50}, content: [{type: "text", text: $ok}]},
        {type: "idle", outcome: "succeeded", time: {created: 60}}]}')"
    d="$HARNESS_STATE_DIR/demo/briefs/07a-review"
    out="$(cross --collect 2>&1)"; assert_eq "refused" "$?" "2"
    assert_contains "keeps the refused text" "$(cat "$d/cross.refused.md")" "Checking."
    assert_contains "says how to recover" "$out" "--collect --prompt <id"
    out="$(cross --collect --prompt msg_cont 2>&1)"; assert_eq "collected" "$?" "0"
    assert_eq "from the continuation" "$(cat "$d/cross.md")" "$CROSS_A"
    assert_eq "the other from its own prompt" "$(cat "$d-kimi/cross.md")" "$CROSS_B"
    out="$(cross --collect --prompt msg_nope 2>&1)"; assert_eq "unknown id refused" "$?" "2"
    assert_contains "names it" "$out" "msg_nope"
}
test_collect_prompt_must_be_newer_than_the_sent_one() {
    setup_two; cross >/dev/null 2>&1
    cross_reply ses_a "$CROSS_A"; cross_reply ses_b "$CROSS_B"
    out="$(cross --collect --prompt u1 2>&1)"; assert_eq "older prompt refused" "$?" "2"
    assert_contains "says why" "$out" "older than"
}

test_a_send_recovered_by_hand_drops_the_old_verdict_expectation() {
    setup_two; local d="$HARNESS_STATE_DIR/demo/briefs/07a-review"
    printf '%s\n' "$REP_A" > "$d/report.md"; echo u1 > "$d/cross.sent"; echo "Ready to merge" > "$d/verdict"
    cross >/dev/null 2>&1; assert_eq "exit 0" "$?" "0"
    if [ -e "$d/verdict" ]; then fail "verdict expectation removed"; else ok "verdict expectation removed"; fi
}
test_a_full_sha_is_the_same_tip_as_its_short_form() {
    setup_two; cross >/dev/null 2>&1
    out="$(cross --tip abc1234def5678abc1234def5678abc1234def56 2>&1)"; assert_eq "exit 0" "$?" "0"
    assert_not_contains "same exchange" "$out" "moved to"
    if ls -d "$HARNESS_STATE_DIR"/demo/briefs/07a-review/round-* >/dev/null 2>&1; then fail "nothing moved"; else ok "nothing moved"; fi
}
run_tests
