. "$(dirname "$0")/lib.sh"
SCRIPT="$HARNESS_ROOT/skills/running-briefs/scripts/read-review.sh"

session() {   # session JSON_DATA: the brief folder 07a-review on ses_r with that message list
    start_api; mkdir -p "$HARNESS_STATE_DIR/demo/briefs/07a-review"; echo ses_r > "$HARNESS_STATE_DIR/demo/briefs/07a-review/sid"
    fixture GET /api/session/ses_r/message "{\"data\": $1}"
}
read_review() { bash "$SCRIPT" --project demo "$@"; }

test_prints_the_whole_reply_since_the_last_prompt() {
    session '[{"type":"idle","outcome":"succeeded","time":{"created":50}},
        {"type":"assistant","time":{"created":40},"content":[{"type":"reasoning","text":"hmm"},{"type":"text","text":"Ready to merge: yes"}]},
        {"type":"assistant","time":{"created":30},"content":[{"type":"text","text":"I1 Important: x \u001b[2Jhidden"},{"type":"tool"}]},
        {"type":"user","time":{"created":20}},
        {"type":"assistant","time":{"created":10},"content":[{"type":"text","text":"the round before"}]}]'
    out="$(read_review 07a-review 2>"$TEST_TMP/err")"; assert_eq "exit 0" "$?" "0"
    assert_eq "oldest first, agent escapes stripped" "$out" $'I1 Important: x hidden\nReady to merge: yes'
    assert_eq "nothing on stderr" "$(cat "$TEST_TMP/err")" ""
    assert_contains "asks for no more than the server's maximum, 200 (more is refused)" "$(requests)" '"query": "limit=200"'
}
test_says_when_the_reply_is_unfinished_or_empty() {
    session '[{"type":"assistant","time":{"created":30},"content":[{"type":"text","text":"so far"}]},{"type":"user","time":{"created":20}}]'
    out="$(read_review 07a-review 2>"$TEST_TMP/err")"; assert_eq "exit 3" "$?" "3"
    assert_eq "what there is" "$out" "so far"; assert_contains "says so" "$(cat "$TEST_TMP/err")" "still working"
    fixture GET /api/session/ses_r/message '{"data": [{"type":"user","time":{"created":20}}]}'
    out="$(read_review 07a-review 2>&1)"; assert_eq "exit 1" "$?" "1"; assert_contains "says why" "$out" "no reply yet"
    out="$(read_review nope 2>&1)"; assert_eq "no such brief: exit 2" "$?" "2"
    out="$(read_review 2>&1)"; assert_eq "no tag: exit 2" "$?" "2"
}

test_a_turn_that_did_not_succeed_is_not_a_report() {
    session '[{"type":"idle","outcome":"failed","time":{"created":50}},{"type":"assistant","time":{"created":30},"content":[{"type":"text","text":"half"}]},{"type":"user","time":{"created":20}}]'
    out="$(read_review 07a-review 2>"$TEST_TMP/err")"; assert_eq "exit 4" "$?" "4"
    assert_eq "what there is" "$out" "half"; assert_contains "names the outcome" "$(cat "$TEST_TMP/err")" "failed"
}
test_project_without_a_name_is_usage() {
    out="$(bash "$SCRIPT" 07a --project 2>&1)"; assert_eq "exit 2" "$?" "2"; assert_not_contains "no shell error" "$out" "unbound"
}

test_a_reply_longer_than_what_was_fetched_is_said() {
    session '[{"type":"idle","outcome":"succeeded","time":{"created":50}},{"type":"assistant","time":{"created":30},"content":[{"type":"text","text":"the end"}]}]'
    out="$(read_review 07a-review 2>"$TEST_TMP/err")"; assert_eq "exit 5" "$?" "5"
    assert_eq "what there is" "$out" "the end"; assert_contains "says so" "$(cat "$TEST_TMP/err")" "its beginning is not shown"
}
run_tests
