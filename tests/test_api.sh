. "$(dirname "$0")/lib.sh"
. "$HARNESS_ROOT/scripts/lib/harness.sh"
. "$HARNESS_ROOT/scripts/lib/api.sh"

with_form() { write_config "{\"server_url\": \"$API_URL\", \"server_password\": $1}"; }

test_env_form() {
    start_api; fixture GET /api/session '{"data": [{"id": "s1"}]}'
    assert_eq "body returned" "$(oc_api GET '/api/session?limit=1000' | jq -r '.data[0].id')" "s1"
}
test_file_form_and_permissions() {
    start_api; fixture GET /api/agent '{"data": []}'
    printf 'test-password\n' > "$HOME/pw"; chmod 600 "$HOME/pw"
    with_form '{"file": "~/pw"}'
    assert_eq "0600 file works" "$(oc_api GET /api/agent)" '{"data": []}'
    chmod 644 "$HOME/pw"
    out="$( (oc_api GET /api/agent) 2>&1 )"; assert_eq "0644 refused" "$?" "2"
    assert_contains "says why" "$out" "must be mode 600"
}
test_command_form() {
    start_api; fixture GET /api/agent '{"data": []}'
    with_form '{"command": ["printf", "test-password"]}'
    assert_eq "command output is the password" "$(oc_api GET /api/agent)" '{"data": []}'
}
test_wrapper_form() {
    start_api; fixture GET /api/agent '{"data": []}'
    # A stand-in for a token-substituting tool: replaces TOKEN in its arguments with the password.
    cat > "$HOME/subst" <<'SH'
#!/usr/bin/env bash
args=(); for a in "$@"; do args+=("${a//TOKEN/test-password}"); done; exec "${args[@]}"
SH
    chmod +x "$HOME/subst"
    with_form "{\"wrapper\": [\"$HOME/subst\"], \"token\": \"TOKEN\"}"
    assert_eq "wrapper substitutes the token" "$(oc_api GET /api/agent)" '{"data": []}'
}
test_password_with_quote_and_backslash() {
    start_api 'p"w\x'; fixture GET /api/agent '{"data": []}'
    assert_eq "escaped for curl config" "$(oc_api GET /api/agent)" '{"data": []}'
}
test_password_with_a_line_break_is_refused_before_curl() {
    # curl's config would end the user line at the break and read the rest as more options.
    start_api; export TEST_SERVER_PASSWORD=$'pw\nurl = "http://127.0.0.1:1/"'
    out="$( (oc_api GET /api/agent) 2>&1)"; assert_eq "exit 2" "$?" "2"
    assert_contains "says why" "$out" "server_password: the value contains a line break"
    assert_eq "nothing sent" "$(requests)" ""
}
test_server_user_with_a_line_break_is_refused_before_curl() {
    start_api
    write_config "{\"server_url\": \"$API_URL\", \"server_user\": \"opencode\\nurl = \\\"http://127.0.0.1:1/\\\"\", \"server_password\": {\"env\": \"TEST_SERVER_PASSWORD\"}}"
    out="$( (oc_api GET /api/agent) 2>&1)"; assert_eq "exit 2" "$?" "2"
    assert_contains "says why" "$out" "server_user contains a line break"
    assert_eq "nothing sent" "$(requests)" ""
}
test_server_url_is_never_read_as_a_curl_option() {
    start_api; fixture GET /api/agent '{"data": []}'
    # As a curl option, "-K<file>" would read that file as curl config: here a URL and an output file.
    printf 'url = "%s/api/agent"\noutput = "%s/pwned"\n' "$API_URL" "$TEST_TMP" > "$TEST_TMP/evil.conf"
    write_config "{\"server_url\": \"-K$TEST_TMP/evil.conf\", \"server_password\": {\"env\": \"TEST_SERVER_PASSWORD\"}}"
    (oc_api GET "" >/dev/null 2>&1)
    assert_eq "oc_api: not read as config" "$([ -e "$TEST_TMP/pwned" ] && echo written || echo none)" "none"
    rm -f "$TEST_TMP/pwned"; oc_answers >/dev/null 2>&1
    assert_eq "oc_answers: not read as config" "$([ -e "$TEST_TMP/pwned" ] && echo written || echo none)" "none"
    rm -f "$TEST_TMP/pwned"
    write_config "{\"server_url\": \"-K$TEST_TMP/evil.conf\", \"server_password\": {\"wrapper\": [\"env\"], \"token\": \"test-password\"}}"
    (oc_api GET "" >/dev/null 2>&1)
    assert_eq "oc_api, wrapper form: not read as config" "$([ -e "$TEST_TMP/pwned" ] && echo written || echo none)" "none"
}
test_wrong_password_and_404_fail() {
    start_api; export TEST_SERVER_PASSWORD=wrong
    (oc_api GET /api/agent >/dev/null 2>&1); assert_eq "401 fails" "$?" "22"
    export TEST_SERVER_PASSWORD=test-password
    (oc_api GET /api/nothing >/dev/null 2>&1); assert_eq "404 fails" "$?" "22"
}
test_password_never_in_output_or_argv() {
    start_api; fixture GET /api/agent '{"data": []}'
    out="$(oc_api GET /api/agent 2>&1)"
    assert_not_contains "not in output" "$out" "test-password"
    # The server answers after a second, so curl is still running when the process list is read.
    echo 1.5 > "$API_DIR/delay"
    ( oc_api GET /api/agent >/dev/null & p=$!; sleep 0.5; ps -eo args > "$TEST_TMP/ps.txt"; wait $p )
    assert_contains "curl was running when sampled (the check is not vacuous)" "$(cat "$TEST_TMP/ps.txt")" "curl"
    assert_contains "and its argv held the url" "$(grep curl "$TEST_TMP/ps.txt")" "$API_URL/api/agent"
    # Only this test's curl (other processes on the machine may mention the word for their own reasons).
    assert_not_contains "not in curl's argv" "$(grep "^curl .*$API_URL" "$TEST_TMP/ps.txt")" "test-password"
    rm -f "$API_DIR/delay"
    assert_eq "only the wrapper line passes -u" "$(grep -c -- '-u "' "$HARNESS_ROOT/scripts/lib/api.sh")" "1"
}
test_post_sends_body() {
    start_api; fixture POST /api/session '{"data": {"id": "ses_1"}}'
    echo '{"title": "t"}' > "$TEST_TMP/body.json"
    assert_eq "post" "$(oc_api POST /api/session "$TEST_TMP/body.json" | jq -r .data.id)" "ses_1"
    assert_contains "body recorded" "$(requests)" '\"title\": \"t\"'
}
test_wrapper_calls_never_overlap() {
    start_api; fixture GET /api/agent '{"data": []}'
    # A stand-in for a hardware-backed secret tool that fails when two copies use the device at
    # once (a YubiKey-backed vault reports "No YubiKey detected" to the loser).
    cat > "$HOME/subst" <<SH
#!/usr/bin/env bash
mkdir "$TEST_TMP/device" 2>/dev/null || { echo "device busy" >&2; exit 1; }
sleep 0.3
args=(); for a in "\$@"; do args+=("\${a//TOKEN/test-password}"); done
"\${args[@]}"; rc=\$?; rmdir "$TEST_TMP/device"; exit \$rc
SH
    chmod +x "$HOME/subst"
    with_form "{\"wrapper\": [\"$HOME/subst\"], \"token\": \"TOKEN\"}"
    local pids=() i
    for i in 1 2 3 4; do (oc_api GET /api/agent > "$TEST_TMP/out$i" 2>&1; echo $? > "$TEST_TMP/rc$i") & pids+=($!); done
    wait "${pids[@]}"
    assert_eq "all four succeed" "$(cat "$TEST_TMP"/rc1 "$TEST_TMP"/rc2 "$TEST_TMP"/rc3 "$TEST_TMP"/rc4 | tr -d '\n')" "0000"
}
# Finding 11: the lock wait is configurable, and a timeout is its own status (75).
test_wrapper_lock_wait_is_configurable_and_times_out_with_75() {
    start_api; fixture GET /api/agent '{"data": []}'
    with_form '{"wrapper": ["env"], "token": "test-password"}'
    mkdir -p "$HARNESS_STATE_DIR"
    ( flock 9; sleep 4 ) 9>"$HARNESS_STATE_DIR/api.lock" & holder=$!
    sleep 0.3
    start=$SECONDS; out="$( (HARNESS_API_LOCK_WAIT=1 oc_api GET /api/agent) 2>&1 )"; rc=$?
    assert_eq "75 when the lock stays taken" "$rc" "75"
    assert_contains "says why" "$out" "timed out waiting for the API lock"
    assert_eq "waited about the configured second, not 120" "$(( SECONDS - start < 4 ))" "1"
    wait "$holder"
    assert_eq "works when free" "$(HARNESS_API_LOCK_WAIT=1 oc_api GET /api/agent)" '{"data": []}'
}
test_session_list_warns_when_it_may_be_truncated() {
    start_api; fixture GET /api/session '{"data": [{"id": "s1"}, {"id": "s2"}]}'
    out="$(HARNESS_SESSION_LIMIT=2 oc_sessions 2>"$TEST_TMP/err")"
    assert_eq "body returned" "$(jq -r '.data | length' <<<"$out")" "2"
    assert_contains "warns on stderr" "$(cat "$TEST_TMP/err")" "session list may be truncated"
    assert_eq "path carries the limit" "$(requests | jq -r '.query' | tail -1)" "limit=2"
    out="$(HARNESS_SESSION_LIMIT=3 oc_sessions 2>"$TEST_TMP/err")"
    assert_eq "no warning under the limit" "$(cat "$TEST_TMP/err")" ""
}
test_session_list_keeps_the_status_of_a_failed_call() {
    start_api; oc_sessions >/dev/null 2>&1; assert_eq "404 is curl's 22" "$?" "22"
}
# oc_final_text: the text parts of the newest assistant reply since the last prompt, in any order.
test_final_text_takes_the_newest_reply_since_the_last_prompt() {
    m='{"data": [
        {"type": "assistant", "time": {"created": 40}, "content": [{"type": "text", "text": "part one"}, {"type": "reasoning", "text": "hidden"}, {"type": "text", "text": "part two"}]},
        {"type": "user", "time": {"created": 20}},
        {"type": "assistant", "time": {"created": 30}, "content": [{"type": "text", "text": "an earlier step"}]},
        {"type": "assistant", "time": {"created": 10}, "content": [{"type": "text", "text": "before the prompt"}]}]}'
    assert_eq "newest reply, text parts joined" "$(oc_final_text <<<"$m")" "part one
part two"
    assert_eq "no user message: the newest reply" "$(oc_final_text <<<'{"data": [{"type": "assistant", "time": {"created": 1}, "content": [{"type": "text", "text": "x"}]}]}')" "x"
    assert_eq "no reply since the prompt: empty" "$(oc_final_text <<<'{"data": [{"type": "user", "time": {"created": 5}}, {"type": "assistant", "time": {"created": 1}, "content": [{"type": "text", "text": "old"}]}]}')" ""
    assert_eq "data not a list: empty" "$(oc_final_text <<<'{"data": {"error": "x"}}')" ""
}
test_tool_calls_as_text_need_a_call_not_a_mention() {
    for t in '<tool_call>{"name": "bash"}</tool_call>' $'Next:\n<tool_call>\n  {\n    "name": "bash"' '<tool_call></tool_call>'; do
        oc_has_tool_calls_as_text <<<"$t"; assert_eq "a call: $(head -c 30 <<<"$t" | tr '\n' ' ')" "$?" "0"
    done
    for t in 'tool_call {' 'x tool_call </tool_call>' 'the watcher looks for <tool_call> in the final text' 'quote the `<tool_call>` tag' 'a <tool_call> then later {'; do
        oc_has_tool_calls_as_text <<<"$t"; assert_eq "a mention: $t" "$?" "1"
    done
}
# The body is a file's path; JSON text there used to fail as curl's exit 26, naming nothing.
test_post_body_that_is_not_a_file_says_so() {
    start_api; fixture POST /api/session '{"data": {}}'
    out="$( (oc_api POST /api/session '{"title": "t"}') 2>&1 )"; assert_eq "exit 2" "$?" "2"
    assert_contains "says why" "$out" "the body is a file path, not JSON text"
    assert_eq "nothing sent" "$(requests)" ""
}

test_a_body_that_is_no_regular_file_is_refused() {
    start_api
    mkdir "$TEST_TMP/d"; mkfifo "$TEST_TMP/p"
    if [ -d "$TEST_TMP/d" ] && [ -p "$TEST_TMP/p" ]; then ok "a folder and a FIFO to try"; else fail "a folder and a FIFO to try"; fi
    for b in "$TEST_TMP/d" "$TEST_TMP/p" /dev/null; do
        out="$(timeout 10 bash -c '. "$0/scripts/lib/harness.sh"; . "$0/scripts/lib/api.sh"; oc_api POST /x "$1"' "$HARNESS_ROOT" "$b" 2>&1)"
        assert_eq "refused: ${b##*/}" "$?" "2"
    done
}
test_a_reply_cut_off_at_a_bare_tag_is_tool_calls_as_text() {
    . "$HARNESS_ROOT/scripts/lib/harness.sh"; . "$HARNESS_ROOT/scripts/lib/api.sh"
    printf 'Next I check the file.\n<tool_call>\n\n' | oc_has_tool_calls_as_text; assert_eq "ends at the tag" "$?" "0"
    echo 'It exits 9 when the text holds <tool_call> followed by a call.' | oc_has_tool_calls_as_text; assert_eq "prose" "$?" "1"
    echo 'The tag is `<tool_call>`' | oc_has_tool_calls_as_text; assert_eq "quoted at the end" "$?" "1"
}
run_tests
