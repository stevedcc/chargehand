. "$(dirname "$0")/lib.sh"
SCRIPT="$HARNESS_ROOT/skills/running-briefs/scripts/watch.sh"
export WATCH_POLL_SECONDS=0 WATCH_MAX_SECONDS=0

brief() { mkdir -p "$HARNESS_STATE_DIR/demo/briefs/$1"; echo "$2" > "$HARNESS_STATE_DIR/demo/briefs/$1/sid"; }
# A healthy tree: s1 (brief) -> s2 (subagent) -> s3 (its subagent); messages a minute old.
healthy() {
    start_api; brief 07a s1
    fixture GET /api/session '{"data": [{"id": "s1"}, {"id": "s2", "parentID": "s1"}, {"id": "s3", "parentID": "s2"}, {"id": "x9"}]}'
    fixture GET /api/permission/request '{"location": {}, "data": []}'
    local t=$(( $(now_ms) - 60000 ))
    for s in s1 s2 s3; do
        fixture GET /api/session/$s/message "{\"data\": [{\"type\": \"assistant\", \"id\": \"m_$s\", \"time\": {\"created\": $t}}, {\"type\": \"user\", \"time\": {\"created\": $t}}]}"
        fixture GET /api/session/$s/form '{"data": []}'
    done
}
watch() { bash "$SCRIPT" --project demo "$@"; }

test_a_possibly_truncated_session_list_is_said_once() {
    healthy
    out="$(HARNESS_SESSION_LIMIT=4 WATCH_MAX_SECONDS=1 WATCH_POLL_SECONDS=0 watch 07a 2>&1)"
    assert_eq "one warning" "$(grep -c 'session list may be truncated' <<<"$out")" "1"
    out="$(watch 07a 2>&1)"; assert_not_contains "no warning below the limit" "$out" "truncated"
}
test_timeout_when_healthy() {
    healthy; out="$(watch 07a)"; assert_eq "exit 1" "$?" "1"; assert_contains "says so" "$out" "TIMEOUT"
}
test_idle() {
    healthy
    fixture GET /api/session/s1/message "{\"data\": [{\"type\": \"idle\", \"outcome\": \"succeeded\", \"time\": {\"created\": $(now_ms)}}, {\"type\": \"user\", \"time\": {\"created\": 1}}]}"
    out="$(watch 07a)"; assert_eq "exit 0" "$?" "0"; assert_contains "outcome" "$out" "07a IDLE: outcome=succeeded"
}
test_old_idle_before_a_newer_prompt_is_not_idle() {
    healthy
    fixture GET /api/session/s1/message "{\"data\": [{\"type\": \"assistant\", \"time\": {\"created\": $(now_ms)}}, {\"type\": \"user\", \"time\": {\"created\": 2}}, {\"type\": \"idle\", \"outcome\": \"succeeded\", \"time\": {\"created\": 1}}]}"
    watch 07a >/dev/null; assert_eq "still running" "$?" "1"
}
# Tool calls written as plain text (seen with MiMo): the session goes idle "succeeded" without
# running them, so the brief did not finish.
text_reply() {   # text_reply TEXT: s1 idle succeeded after an assistant reply with TEXT, listed oldest-first
    fixture GET /api/session/s1/message "$(jq -nc --arg t "$1" --argjson n "$(now_ms)" '{data: [
        {type: "user", time: {created: ($n - 3000)}},
        {type: "assistant", id: "m_t", time: {created: ($n - 2000)}, content: [{type: "reasoning", text: "thinking"}, {type: "text", text: $t}]},
        {type: "idle", outcome: "succeeded", time: {created: ($n - 1000)}}]}')"
}
test_idle_after_tool_calls_written_as_text_is_exit_9() {
    healthy; text_reply 'Next I run the tests. <tool_call>{"name": "bash", "arguments": {"command": "make test"}}</tool_call>'
    out="$(watch 07a)"; assert_eq "exit 9, not 0" "$?" "9"
    assert_contains "brief session error" "$out" "07a BRIEF SESSION ERROR"
    assert_contains "names the cause and the step" "$out" "final message holds tool calls written as text; prompt the session to continue with real tool calls"
    assert_not_contains "never reported as idle" "$out" "07a IDLE"
}
test_idle_with_a_normal_final_message_is_exit_0() {
    healthy; text_reply 'All items done; tests pass.'
    out="$(watch 07a)"; assert_eq "exit 0" "$?" "0"; assert_contains "idle" "$out" "07a IDLE: outcome=succeeded"
}
test_a_report_that_only_quotes_the_tag_is_exit_0() {
    healthy; text_reply 'Done. The watcher now exits 9 when the final text holds `<tool_call>` followed by a call.'
    out="$(watch 07a)"; assert_eq "exit 0" "$?" "0"; assert_contains "idle" "$out" "07a IDLE: outcome=succeeded"
}
test_tool_call_text_before_the_last_prompt_does_not_count() {
    healthy; local n; n=$(now_ms)
    fixture GET /api/session/s1/message "$(jq -nc --argjson n "$n" '{data: [
        {type: "assistant", time: {created: ($n - 5000)}, content: [{type: "text", text: "<tool_call>{}</tool_call>"}]},
        {type: "user", time: {created: ($n - 4000)}},
        {type: "assistant", time: {created: ($n - 2000)}, content: [{type: "text", text: "Done."}]},
        {type: "idle", outcome: "succeeded", time: {created: ($n - 1000)}}]}')"
    watch 07a >/dev/null; assert_eq "exit 0" "$?" "0"
}
# Finding 1: the brief's own session can end in a provider error (402, quota, auth).
root_error_msg() { echo "{\"type\": \"assistant\", \"id\": \"msg_err\", \"time\": {\"created\": $(now_ms)}, \"error\": {\"type\": \"APIError\", \"message\": \"402 insufficient funds\"}}"; }
test_root_error_without_idle_is_reported() {
    healthy
    fixture GET /api/session/s1/message "{\"data\": [$(root_error_msg), {\"type\": \"user\", \"time\": {\"created\": 1}}]}"
    out="$(watch 07a)"; assert_eq "exit 9" "$?" "9"
    assert_contains "says so" "$out" "07a BRIEF SESSION ERROR"
    assert_contains "provider message" "$out" "402 insufficient funds"
}
test_idle_after_an_error_is_never_exit_0() {
    healthy
    fixture GET /api/session/s1/message "{\"data\": [{\"type\": \"idle\", \"outcome\": \"error\", \"time\": {\"created\": $(now_ms)}}, $(root_error_msg), {\"type\": \"user\", \"time\": {\"created\": 1}}]}"
    out="$(watch 07a)"; assert_eq "exit 9" "$?" "9"
    watch 07a >/dev/null; assert_eq "still 9 on a restart, never 0" "$?" "9"
}
test_idle_succeeded_with_an_errored_last_message_is_not_exit_0() {
    healthy
    fixture GET /api/session/s1/message "{\"data\": [{\"type\": \"idle\", \"outcome\": \"succeeded\", \"time\": {\"created\": $(now_ms)}}, $(root_error_msg), {\"type\": \"user\", \"time\": {\"created\": 1}}]}"
    watch 07a >/dev/null; assert_eq "exit 9" "$?" "9"
}
test_old_root_error_before_a_newer_prompt_is_ignored() {
    healthy
    fixture GET /api/session/s1/message "{\"data\": [{\"type\": \"assistant\", \"time\": {\"created\": $(now_ms)}}, {\"type\": \"user\", \"time\": {\"created\": 5}}, {\"type\": \"assistant\", \"id\": \"old\", \"time\": {\"created\": 2}, \"error\": {\"type\": \"APIError\", \"message\": \"402\"}}]}"
    watch 07a >/dev/null; assert_eq "still running" "$?" "1"
}
test_unknown_idle_outcome_is_not_success() {
    healthy
    fixture GET /api/session/s1/message "{\"data\": [{\"type\": \"idle\", \"outcome\": \"weird\", \"time\": {\"created\": $(now_ms)}}, {\"type\": \"user\", \"time\": {\"created\": 1}}]}"
    watch 07a >/dev/null; assert_eq "exit 9" "$?" "9"
}
# Finding 2: a watcher that cannot read a brief's messages must say so, not time out silently.
test_empty_root_messages_exit_10() {
    healthy; fixture GET /api/session/s1/message '{"data": []}'
    out="$(WATCH_MAX_SECONDS=20 watch 07a)"; assert_eq "exit 10" "$?" "10"
    assert_contains "says which" "$out" "07a WATCHER BLIND"
}
test_root_message_fetch_failing_exit_10() {
    healthy; rm "$API_DIR/fixtures/GET/api/session/s1/message.json"
    out="$(WATCH_MAX_SECONDS=20 watch 07a)"; assert_eq "exit 10" "$?" "10"
    assert_contains "reason" "$out" "message list did not answer"
}
test_root_gone_from_the_server_exit_10() {
    healthy; fixture GET /api/session '{"data": [{"id": "x9"}]}'; rm "$API_DIR/fixtures/GET/api/session/s1/message.json"
    out="$(WATCH_MAX_SECONDS=20 watch 07a)"; assert_eq "exit 10" "$?" "10"
}
test_session_updated_time_prevents_a_stall() {
    healthy; local old=$(( $(now_ms) - 20 * 60000 ))
    fixture GET /api/session "{\"data\": [{\"id\": \"s1\", \"time\": {\"updated\": $old}}, {\"id\": \"s2\", \"parentID\": \"s1\", \"time\": {\"updated\": $(now_ms)}}]}"
    for s in s1 s2; do fixture GET /api/session/$s/message "{\"data\": [{\"type\": \"assistant\", \"time\": {\"created\": $old}}]}"; done
    watch 07a >/dev/null; assert_eq "streaming child is not stalled" "$?" "1"
}
test_non_integer_message_time_does_not_break_the_stall_check() {
    healthy; local old=$(( $(now_ms) - 20 * 60000 ))
    fixture GET /api/session/s1/message "{\"data\": [{\"type\": \"assistant\", \"time\": {\"created\": \"soon\"}}, {\"type\": \"user\", \"time\": {\"created\": $old}}]}"
    for s in s2 s3; do fixture GET /api/session/$s/message "{\"data\": [{\"type\": \"assistant\", \"time\": {\"created\": $old}}]}"; done
    out="$(watch 07a 2>&1)"; assert_eq "stall check still runs" "$?" "7"
    assert_not_contains "no shell error" "$out" "integer expression"
}
test_message_lists_are_limited() {
    healthy; watch 07a >/dev/null
    assert_contains "limit passed" "$(requests | jq -r 'select(.path == "/api/session/s1/message") | .query' | head -1)" "limit="
}
test_permission() {
    healthy
    fixture GET /api/permission/request '{"location": {}, "data": [{"id": "per_1", "sessionID": "s2", "action": "external_directory", "resources": ["/home/x/*"]}]}'
    out="$(watch 07a)"; assert_eq "exit 4" "$?" "4"; assert_contains "shows it" "$out" "per_1"
}
test_permission_from_a_session_outside_the_watched_trees_is_information_only() {
    healthy
    fixture GET /api/permission/request '{"location": {}, "data": [{"id": "per_9", "sessionID": "x9", "action": "external_directory", "resources": ["/home/x/*"]}]}'
    out="$(watch 07a)"; assert_eq "keeps watching: timeout" "$?" "1"
    assert_contains "mentioned once as information" "$out" "per_9"
    assert_eq "only once" "$(grep -c per_9 <<<"$out")" "1"
}
test_permission_without_a_session_id_still_stops_the_watcher() {
    healthy
    fixture GET /api/permission/request '{"location": {}, "data": [{"id": "per_n", "action": "external_directory", "resources": ["/x"]}]}'
    watch 07a >/dev/null; assert_eq "exit 4" "$?" "4"
}
test_question_in_a_subagent() {
    healthy; fixture GET /api/session/s3/form '{"data": [{"id": "frm_1", "sessionID": "s3", "title": "Which?", "fields": [{"title": "Pick"}]}]}'
    out="$(watch 07a)"; assert_eq "exit 5" "$?" "5"; assert_contains "shows it" "$out" "frm_1"
}
test_aborted_grandchild_reported_once() {
    healthy
    fixture GET /api/session/s3/message "{\"data\": [{\"type\": \"assistant\", \"id\": \"msg_x\", \"time\": {\"created\": 1791624990139}, \"error\": {\"type\": \"aborted\", \"message\": \"Step interrupted\"}}]}"
    out="$(watch 07a)"; assert_eq "exit 6" "$?" "6"
    assert_contains "error type" "$out" '"error":"aborted"'
    assert_contains "message's own time, UTC" "$out" "2026-10-10T"
    watch 07a >/dev/null; assert_eq "not again on the next run" "$?" "1"
}
test_stall() {
    healthy; local old=$(( $(now_ms) - 20 * 60000 ))
    for s in s1 s2 s3; do fixture GET /api/session/$s/message "{\"data\": [{\"type\": \"assistant\", \"time\": {\"created\": $old}}]}"; done
    out="$(watch 07a)"; assert_eq "exit 7" "$?" "7"; assert_contains "minutes" "$out" "no new message for 20 min"
}
test_missing_forms_endpoint_is_not_a_failure() {
    healthy; rm "$API_DIR/fixtures/GET/api/session/s2/form.json"
    watch 07a >/dev/null; assert_eq "still a timeout" "$?" "1"
}
test_server_down() {
    healthy; rm "$API_DIR/fixtures/GET/api/session.json"
    out="$(watch 07a)"; assert_eq "exit 8" "$?" "8"; assert_contains "says so" "$out" "SERVER DOWN"
}
test_unknown_brief() {
    start_api; out="$(watch nope 2>&1)"; assert_eq "exit 2" "$?" "2"; assert_contains "says which" "$out" "no session for brief nope"
}
test_api_lock_contention_is_not_reported_as_server_down() {
    healthy; write_config "{\"server_url\": \"$API_URL\", \"server_password\": {\"wrapper\": [\"env\"], \"token\": \"test-password\"}}"
    mkdir -p "$HARNESS_STATE_DIR"
    ( flock 9; sleep 8 ) 9>"$HARNESS_STATE_DIR/api.lock" & holder=$!
    sleep 0.3
    out="$(HARNESS_API_LOCK_WAIT=1 WATCH_MAX_SECONDS=6 watch 07a)"; rc=$?
    kill "$holder" 2>/dev/null; wait "$holder" 2>/dev/null
    assert_not_contains "not SERVER DOWN" "$out" "SERVER DOWN"
    assert_contains "says the lock is busy" "$out" "API lock busy"
    assert_eq "exit 8 only after repeated contention, with its own text" "$(grep -c 'API LOCK STUCK' <<<"$out")" "1"
}
# Finding 12: contract gaps.
test_message_order_does_not_matter() {
    healthy; local n; n=$(now_ms)
    fixture GET /api/session/s1/message "{\"data\": [{\"type\": \"user\", \"time\": {\"created\": $((n - 3000))}}, {\"type\": \"assistant\", \"time\": {\"created\": $((n - 2000))}}, {\"type\": \"idle\", \"outcome\": \"succeeded\", \"time\": {\"created\": $((n - 1000))}}]}"
    out="$(watch 07a)"; assert_eq "oldest-first list: idle found" "$?" "0"
}
test_a_second_watcher_for_the_same_brief_is_refused() {
    healthy
    ( WATCH_POLL_SECONDS=1 WATCH_MAX_SECONDS=4 watch 07a >/dev/null ) & first=$!
    sleep 1.5
    out="$(watch 07a 2>&1)"; assert_eq "exit 2" "$?" "2"; assert_contains "says who" "$out" "already being watched"
    wait "$first"
    watch 07a >/dev/null; assert_eq "free again afterwards" "$?" "1"
}
test_a_stale_pid_file_does_not_block() {
    healthy; echo 999999 > "$HARNESS_STATE_DIR/demo/briefs/07a/watch.pid"
    watch 07a >/dev/null; assert_eq "runs" "$?" "1"
}
test_a_config_error_is_exit_2_not_server_down() {
    healthy; write_config "{\"server_url\": \"$API_URL\"}"
    out="$(watch 07a 2>&1)"; assert_eq "exit 2" "$?" "2"
    assert_contains "says what" "$out" 'missing key "server_password"'
}
# The sandbox-Claude engine: watched from stream.jsonl and claude.pid, no server involved (these
# tests start none). A live run is a sleep process whose PID and start time claude.pid records.
CL_PID=
claude_brief() {   # claude_brief TAG live|dead LINE...: a sandbox-Claude brief whose stream holds LINEs
    local d="$HARNESS_STATE_DIR/demo/briefs/$1" pid st; mkdir -p "$d"; echo claude-sandbox > "$d/engine"
    if [ "$2" = live ]; then sleep 120 & CL_PID=$!; pid=$CL_PID; st="$(sed 's/^.*) //' "/proc/$pid/stat" | cut -d' ' -f20)"
    else pid=999999; st=1; fi
    printf '%s\n%s\n' "$pid" "$st" > "$d/claude.pid"
    shift 2; printf '%s\n' "$@" > "$d/stream.jsonl"; echo 'chargehand-sandbox: stopped here' > "$d/stderr.log"
}
after_each() { if [ -n "$CL_PID" ]; then kill "$CL_PID" 2>/dev/null; wait "$CL_PID" 2>/dev/null; CL_PID=; fi; }
CL_INIT='{"type":"system","subtype":"init","session_id":"11111111-2222-3333-4444-555555555555"}'
test_claude_success_result_is_exit_0() {
    write_config '{}'
    claude_brief 09c dead "$CL_INIT" '{"type":"assistant","message":{"content":[]}}' '{"type":"result","subtype":"success","is_error":false,"result":"All items done.","num_turns":12}'
    out="$(watch 09c)"; assert_eq "exit 0" "$?" "0"; assert_contains "says so" "$out" "09c IDLE: result=success (turn 1, 12 steps)"
    assert_eq "session id recorded from init" "$(cat "$HARNESS_STATE_DIR/demo/briefs/09c/sid")" "11111111-2222-3333-4444-555555555555"
}
test_claude_error_result_is_exit_9() {
    claude_brief 09c dead "$CL_INIT" '{"type":"result","subtype":"error_during_execution","is_error":true,"result":"API Error: 500 overloaded"}'
    out="$(watch 09c)"; assert_eq "exit 9" "$?" "9"; assert_contains "with its text" "$out" "API Error: 500 overloaded"
    claude_brief 09d dead '{"type":"result","subtype":"success","is_error":true,"result":"usage limit reached"}'
    watch 09d >/dev/null; assert_eq "success subtype with is_error is 9 too" "$?" "9"
}
test_claude_tool_calls_as_text_is_exit_9() {
    claude_brief 09c dead '{"type":"result","subtype":"success","is_error":false,"result":"Next: <tool_call>{\"name\":\"bash\"}</tool_call>"}'
    out="$(watch 09c)"; assert_eq "exit 9" "$?" "9"; assert_contains "names it" "$out" "tool calls written as text"
}
test_claude_run_gone_without_result_is_exit_9() {
    claude_brief 09c dead "$CL_INIT" '{"type":"assistant","message":{"content":[]}}'
    out="$(watch 09c)"; assert_eq "exit 9" "$?" "9"; assert_contains "says so" "$out" "gone without a result for its last message"
    assert_contains "stderr tail" "$out" "stopped here"
}
test_claude_rate_limit_is_exit_9_once() {
    claude_brief 09c live "$CL_INIT" '{"type":"rate_limit_event","rate_limit_info":{"status":"allowed","rateLimitType":"five_hour"}}' \
        '{"type":"rate_limit_event","rate_limit_info":{"status":"rejected","rateLimitType":"five_hour","resetsAt":1790000000}}'
    out="$(watch 09c)"; assert_eq "exit 9" "$?" "9"; assert_contains "says which" "$out" '"event":"rate_limit"'
    assert_contains "and the limit" "$out" "five_hour"
    watch 09c >/dev/null; assert_eq "reported once: then still running" "$?" "1"
}
test_claude_success_after_a_rejected_rate_limit_is_exit_0() {
    claude_brief 09c dead "$CL_INIT" '{"type":"rate_limit_event","rate_limit_info":{"status":"rejected","rateLimitType":"five_hour","resetsAt":1790000000}}' \
        '{"type":"result","subtype":"success","is_error":false,"result":"All items done.","num_turns":40}'
    out="$(watch 09c)"; assert_eq "exit 0: the run recovered" "$?" "0"; assert_contains "idle" "$out" "09c IDLE: result=success"
}
test_claude_result_that_only_quotes_the_tag_is_exit_0() {
    claude_brief 09c dead '{"type":"result","subtype":"success","is_error":false,"result":"Done; the watcher now checks for `<tool_call>` followed by a call."}'
    watch 09c >/dev/null; assert_eq "exit 0" "$?" "0"
}
# Interactive runs: a result ends a turn; the run waits when every message sent has had its turn.
sent() { local d="$HARNESS_STATE_DIR/demo/briefs/$1"; : > "$d/sent.jsonl"; for _ in $(seq "$2"); do echo '{"text":"m"}' >> "$d/sent.jsonl"; done; }
CL_OK='{"type":"result","subtype":"success","is_error":false,"result":"done","num_turns":3}'
test_claude_turn_end_with_the_run_alive_is_idle_waiting() {
    claude_brief 09c live "$CL_INIT" '{"type":"assistant","message":{"content":[]}}' "$CL_OK"; sent 09c 1
    out="$(watch 09c)"; assert_eq "exit 0" "$?" "0"; assert_contains "waits for a message" "$out" "09c IDLE: result=success (turn 1, 3 steps); the run waits for a message"
}
test_claude_a_message_not_yet_answered_is_busy() {
    claude_brief 09c live "$CL_INIT" "$CL_OK"; sent 09c 2
    watch 09c >/dev/null; assert_eq "still running" "$?" "1"
}
test_claude_second_turn_answered_is_idle() {
    claude_brief 09c live "$CL_INIT" "$CL_OK" '{"type":"assistant","message":{"content":[]}}' "$CL_OK"; sent 09c 2
    out="$(watch 09c)"; assert_eq "exit 0" "$?" "0"; assert_contains "turn 2" "$out" "(turn 2,"
}
test_claude_a_turn_after_the_last_result_is_busy() {
    # A background task's notification started another turn after the reply to the only message.
    claude_brief 09c live "$CL_INIT" "$CL_OK" '{"type":"assistant","message":{"content":[]}}'; sent 09c 1
    watch 09c >/dev/null; assert_eq "still running" "$?" "1"
}
test_claude_an_error_an_earlier_turn_recovered_from_does_not_count() {
    claude_brief 09c live "$CL_INIT" '{"type":"rate_limit_event","rate_limit_info":{"status":"rejected","rateLimitType":"five_hour","resetsAt":1}}' \
        "$CL_OK" '{"type":"assistant","message":{"content":[]}}'; sent 09c 2
    watch 09c >/dev/null; assert_eq "busy, not exit 9" "$?" "1"
}
test_claude_turn_boundary_holds_for_spaced_json() {
    claude_brief 09c live "$CL_INIT" '{"type":"rate_limit_event","rate_limit_info":{"status":"rejected","rateLimitType":"five_hour","resetsAt":1}}' \
        '{"type": "result", "subtype": "success", "is_error": false, "result": "done"}' '{"type":"assistant","message":{"content":[]}}'; sent 09c 2
    watch 09c >/dev/null; assert_eq "busy, not exit 9" "$?" "1"
}
test_claude_an_empty_sent_record_counts_as_the_launch_message() {
    claude_brief 09c live "$CL_INIT" '{"type":"assistant","message":{"content":[]}}'; : > "$HARNESS_STATE_DIR/demo/briefs/09c/sent.jsonl"
    watch 09c >/dev/null; assert_eq "busy: the launch message has no result yet" "$?" "1"
}
test_claude_an_error_result_with_a_later_turn_is_reported_once() {
    claude_brief 09c live "$CL_INIT" '{"type":"result","subtype":"error_during_execution","is_error":true,"result":"API Error: 500 overloaded"}' \
        '{"type":"assistant","message":{"content":[]}}'; sent 09c 1
    out="$(watch 09c)"; assert_eq "exit 9" "$?" "9"; assert_contains "with its text" "$out" "API Error: 500 overloaded"
    watch 09c >/dev/null; assert_eq "once: then busy" "$?" "1"
}
test_claude_an_idle_error_is_not_reported_again_after_continue() {
    claude_brief 09c live "$CL_INIT" '{"type":"result","subtype":"error_during_execution","is_error":true,"result":"API Error: 500 overloaded"}'; sent 09c 1
    watch 09c >/dev/null; assert_eq "idle error: exit 9" "$?" "9"
    echo '{"type":"assistant","message":{"content":[]}}' >> "$HARNESS_STATE_DIR/demo/briefs/09c/stream.jsonl"; sent 09c 2
    watch 09c >/dev/null; assert_eq "after continue: busy, not reported again" "$?" "1"
}
test_claude_a_json_line_that_is_not_an_object_is_skipped() {
    claude_brief 09c live "$CL_INIT" '42' '["x"]' "$CL_OK"; sent 09c 1
    out="$(watch 09c)"; assert_eq "exit 0" "$?" "0"; assert_contains "idle" "$out" "IDLE: result=success"
}
test_claude_a_closed_channel_says_the_run_is_finishing() {
    claude_brief 09c live "$CL_INIT" "$CL_OK"; sent 09c 1; : > "$HARNESS_STATE_DIR/demo/briefs/09c/stopped"
    out="$(watch 09c)"; assert_eq "exit 0" "$?" "0"; assert_contains "says so" "$out" "its channel is closed"
}
test_claude_run_gone_before_answering_its_last_message_is_exit_9() {
    claude_brief 09c dead "$CL_INIT" "$CL_OK"; sent 09c 2
    out="$(watch 09c)"; assert_eq "exit 9" "$?" "9"; assert_contains "says which" "$out" "without a result for its last message (1 result(s), 2 message(s))"
}
test_claude_stopped_run_after_its_last_turn_is_idle_ended() {
    claude_brief 09c dead "$CL_INIT" "$CL_OK"; sent 09c 1
    out="$(watch 09c)"; assert_eq "exit 0" "$?" "0"; assert_contains "ended" "$out" "the run has ended"
}
test_claude_authentication_error_is_exit_9() {
    claude_brief 09c live "$CL_INIT" '{"type":"assistant","error":"authentication_failed","message":{"content":[{"type":"text","text":"Invalid API key · Please run /login"}]}}'
    out="$(watch 09c)"; assert_eq "exit 9" "$?" "9"; assert_contains "message in the report" "$out" "Please run /login"
}
test_claude_stall_is_exit_7() {
    claude_brief 09c live "$CL_INIT"
    touch -d '20 minutes ago' "$HARNESS_STATE_DIR/demo/briefs/09c/stream.jsonl"
    out="$(watch 09c)"; assert_eq "exit 7" "$?" "7"; assert_contains "says so" "$out" "09c STALLED: no new stream line for 20 min"
    touch "$HARNESS_STATE_DIR/demo/briefs/09c/stream.jsonl"
    watch 09c >/dev/null; assert_eq "fresh line: running" "$?" "1"
}
test_claude_resumed_run_ignores_the_previous_stream() {
    claude_brief 09c live '{"type":"system","subtype":"init","session_id":"99999999-2222-3333-4444-555555555555"}'
    d="$HARNESS_STATE_DIR/demo/briefs/09c"
    printf '%s\n' "$CL_INIT" '{"type":"result","subtype":"success","is_error":false,"result":"done"}' > "$d/stream.jsonl.prev1"
    out="$(watch 09c)"; assert_eq "the new run is still going" "$?" "1"
    assert_eq "new session id recorded" "$(cat "$d/sid")" "99999999-2222-3333-4444-555555555555"
}
test_claude_brief_needs_its_run_files() {
    mkdir -p "$HARNESS_STATE_DIR/demo/briefs/09c"; echo claude-sandbox > "$HARNESS_STATE_DIR/demo/briefs/09c/engine"
    out="$(watch 09c 2>&1)"; assert_eq "exit 2" "$?" "2"; assert_contains "says which" "$out" "no sandbox-Claude run for brief 09c"
}
# A review session that stops mid-report (chargehand#38): idle "succeeded" with no verdict line.
expects() { echo "Ready to merge" > "$HARNESS_STATE_DIR/demo/briefs/07a/verdict"; }
test_a_review_without_its_verdict_line_is_exit_11() {
    healthy; expects; text_reply 'I2: the lock is never'
    out="$(watch 07a)"; assert_eq "exit 11" "$?" "11"
    assert_contains "says why" "$out" "07a NO VERDICT"
    assert_not_contains "not reported as idle" "$out" "07a IDLE"
}
test_a_review_with_its_verdict_line_is_exit_0() {
    healthy; expects
    for v in 'Ready to merge: yes' '**Ready to merge:** No, see I1.' '- Ready to merge? **yes**'; do
        text_reply "Findings: none. $v"
        watch 07a >/dev/null; assert_eq "verdict: $v" "$?" "0"
    done
}
test_a_verdict_must_be_a_whole_yes_or_no() {
    healthy; expects
    for v in 'ending with "Ready to merge: yes/no".' 'Ready to merge: not yet, one more check' 'Ready to merge: yesterday'; do
        text_reply "$v"; watch 07a >/dev/null; assert_eq "no verdict: $v" "$?" "11"
    done
    text_reply $'Ready to merge:\nyes'; watch 07a >/dev/null; assert_eq "split over two lines" "$?" "0"
    echo "Ready to implement" > "$HARNESS_STATE_DIR/demo/briefs/07a/verdict"
    text_reply 'Ready to implement: no'; watch 07a >/dev/null; assert_eq "brief verdict" "$?" "0"
}

# A session is working while its time.busy is later than its time.idle (checked on a live server);
# its outcome and idle messages are then still the previous turn's.
tree_times() {   # tree_times S1_BUSY S1_IDLE S2_BUSY S2_IDLE (milliseconds)
    fixture GET /api/session "{\"data\": [{\"id\": \"s1\", \"time\": {\"busy\": $1, \"idle\": $2}},
        {\"id\": \"s2\", \"parentID\": \"s1\", \"time\": {\"busy\": $3, \"idle\": $4}}, {\"id\": \"s3\", \"parentID\": \"s2\"}]}"
}
root_reply() {   # root_reply FINISH: s1's newest turn ended with an idle message after an assistant reply
    local n; n=$(now_ms)
    fixture GET /api/session/s1/message "{\"data\": [{\"type\": \"idle\", \"outcome\": \"succeeded\", \"time\": {\"created\": $n}},
        {\"type\": \"assistant\", \"finish\": \"$1\", \"time\": {\"created\": $((n - 10))}}, {\"type\": \"user\", \"time\": {\"created\": 1}}]}"
}
test_a_parent_waiting_on_a_busy_subagent_is_not_idle() {
    healthy; local n; n=$(now_ms); root_reply stop; tree_times $((n - 9000)) $((n - 5000)) $((n - 8000)) 0
    out="$(watch 07a)"; assert_eq "keeps watching" "$?" "1"; assert_not_contains "no idle" "$out" "07a IDLE"
    assert_contains "says why" "$out" "07a waiting: the brief's session is idle, but 1 subagent session(s) still work"
    tree_times $((n - 9000)) $((n - 5000)) $((n - 800000)) $((n - 700000))
    out="$(watch 07a)"; assert_eq "all idle: exit 0" "$?" "0"; assert_contains "idle" "$out" "07a IDLE: outcome=succeeded"
}
test_a_subagent_that_just_finished_gives_the_parent_time_to_resume() {
    healthy; local n; n=$(now_ms); root_reply stop; tree_times $((n - 90000)) $((n - 50000)) $((n - 80000)) $((n - 1000))
    out="$(watch 07a)"; assert_eq "keeps watching" "$?" "1"
    out="$(WATCH_SETTLE_SECONDS=0 watch 07a)"; assert_eq "after the settling time" "$?" "0"
}
test_a_new_turn_on_an_old_idle_is_not_idle() {
    healthy; local n; n=$(now_ms); root_reply stop; tree_times $((n - 500)) $((n - 5000)) 0 0
    out="$(watch 07a)"; assert_eq "the session is busy again" "$?" "1"; assert_not_contains "no idle" "$out" "07a IDLE"
}
test_an_idle_after_a_reply_that_called_tools_is_not_final() {
    healthy; root_reply tool-calls
    out="$(watch 07a)"; assert_eq "keeps watching" "$?" "1"; assert_not_contains "no idle" "$out" "07a IDLE"
}
test_a_failed_turn_is_reported_though_a_subagent_works() {
    healthy; local n; n=$(now_ms); tree_times $((n - 9000)) $((n - 5000)) $((n - 8000)) 0
    fixture GET /api/session/s1/message "{\"data\": [{\"type\": \"idle\", \"outcome\": \"failed\", \"time\": {\"created\": $n}}, {\"type\": \"user\", \"time\": {\"created\": 1}}]}"
    out="$(watch 07a)"; assert_eq "exit 9 at once" "$?" "9"
}

test_a_verdict_counts_only_near_the_end_of_the_reply() {
    healthy; expects
    for v in $'End your report with "Ready to merge: yes or no".\nI found two things.' $'Ready to merge: no\nWait, I should check the diff first.\nLooking at it.\nStill reading.\nTwo files to go.\nThe report was cut' \
             $'Ready to merge:\nNo further output was produced, the file\nwas too long'; do
        text_reply "$v"; watch 07a >/dev/null; assert_eq "no verdict: ${v:0:40}" "$?" "11"
    done
    text_reply $'Findings: none.\n\nReady to merge: yes\n\nThe minors can follow.'; watch 07a >/dev/null; assert_eq "a line after the verdict" "$?" "0"
}

test_a_verdict_split_over_two_lines() {
    healthy; expects
    for v in $'Ready to merge:\nyes.' $'**Ready to merge:**\n**No.**'; do
        text_reply "$v"; watch 07a >/dev/null; assert_eq "verdict: ${v//$'\n'/ }" "$?" "0"
    done
    text_reply $'Ready to merge:\nyes.\n1\n2\n3\n4\n5'; watch 07a >/dev/null; assert_eq "too far from the end" "$?" "11"
}
test_a_wait_for_a_reply_that_called_tools_is_said_once() {
    healthy; root_reply tool-calls
    out="$(WATCH_MAX_SECONDS=2 WATCH_POLL_SECONDS=0 watch 07a)"
    assert_eq "said once" "$(grep -c 'waiting: the last reply ended in tool calls' <<<"$out")" "1"
}
test_waiting_on_subagents_is_said_once_per_count_and_their_errors_still_count() {
    healthy; local n; n=$(now_ms); root_reply stop; tree_times $((n - 9000)) $((n - 5000)) $((n - 8000)) 0
    out="$(WATCH_MAX_SECONDS=2 watch 07a)"; assert_eq "said once" "$(grep -c 'subagent session(s) still work' <<<"$out")" "1"
    fixture GET /api/session/s2/message "{\"data\": [{\"type\": \"assistant\", \"id\": \"m_e\", \"error\": {\"type\": \"x\", \"message\": \"boom\"}, \"time\": {\"created\": $n}}]}"
    watch 07a >/dev/null; assert_eq "a subagent error is reported while the brief waits" "$?" "6"
}
test_a_settling_time_that_is_no_number_is_refused() {
    healthy; out="$(WATCH_SETTLE_SECONDS=1m watch 07a 2>&1)"; assert_eq "exit 2" "$?" "2"; assert_contains "says why" "$out" "WATCH_SETTLE_SECONDS"
}
run_tests
