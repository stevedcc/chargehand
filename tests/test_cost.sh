. "$(dirname "$0")/lib.sh"
SCRIPT="$HARNESS_ROOT/skills/writing-retros/scripts/brief-cost.sh"
# session ID PARENT PROVIDER MODEL COST INPUT OUTPUT REASONING CACHE_READ [DIRECTORY]
session() { echo "{\"id\": \"$1\", \"parentID\": \"$2\", \"model\": {\"providerID\": \"$3\", \"id\": \"$4\"}, \"cost\": $5,
  \"tokens\": {\"input\": $6, \"output\": $7, \"reasoning\": $8, \"cache\": {\"read\": $9, \"write\": 0}},
  \"location\": {\"directory\": \"${10:-/srv/agents/x}\"}}"; }
brief() { mkdir -p "$HARNESS_STATE_DIR/demo/briefs/$1"; echo "$2" > "$HARNESS_STATE_DIR/demo/briefs/$1/sid"; }
line() { jq -c --arg p "$1" ".lines[] | select(.provider == \$p) | $2" "$HARNESS_STATE_DIR/demo/briefs/03m/cost.json"; }

test_three_pricing_forms() {
    start_api; brief 03m s1
    write_models '{"subscriptions": {
        "xm": {"pricing": {"per_mtok": 0.024}},
        "km": {"pricing": {"per_mtok": {"input": 0.5, "output": 2, "cache_read": 0.05}}},
        "go": {"pricing": {"metered": {"plan_usd": 40, "model_limit_usd": {"deepseek-v4-pro": 60}}}}}, "roles": {}}'
    fixture GET /api/session "{\"data\": [
      $(session s1 '' xm mimo-v2.6-pro 0 1000000 0 0 9000000),
      $(session s2 s1 km kimi-for-coding 0 500000 0 0 500000),
      $(session s5 s2 go deepseek-v4-pro 1.5 0 0 0 0),
      $(session s3 '' xm mimo-v2.6-pro 0 0 0 0 2000000 /srv/agents/x/.worktrees/03m),
      $(session s4 '' xm mimo-v2.6-pro 0 7000000 0 0 0)]}"
    out="$(bash "$SCRIPT" --project demo --tag 03m)"
    assert_eq "blended: tree + worktree session, not s4" "$(line xm '[.sessions, .form, .usd]')" '[2,"blended",0.29]'
    assert_eq "per kind" "$(line km '[.form, .usd]')" '["per kind",0.28]'
    assert_eq "metered: reported cost / limit x plan" "$(line go '[.form, .usd]')" '["metered",1]'
    assert_eq "total" "$(jq .total_usd "$HARNESS_STATE_DIR/demo/briefs/03m/cost.json")" "1.57"
    assert_contains "table names the form" "$out" "metered"
}
test_cost_warns_when_the_session_list_may_be_truncated() {
    start_api; brief 03m s1; write_models '{"subscriptions": {"xm": {"pricing": {"per_mtok": 1}}}, "roles": {}}'
    fixture GET /api/session "{\"data\": [$(session s1 '' xm m 0 1000000 0 0 0)]}"
    HARNESS_SESSION_LIMIT=1 bash "$SCRIPT" --project demo --tag 03m 2>"$TEST_TMP/err" >/dev/null
    assert_contains "warns" "$(cat "$TEST_TMP/err")" "session list may be truncated"
}
test_reasoning_counts_as_output() {
    start_api; brief 03m s1
    write_models '{"subscriptions": {"km": {"pricing": {"per_mtok": {"output": 1}}}}, "roles": {}}'
    fixture GET /api/session "{\"data\": [$(session s1 '' km k-1 0 0 1000000 1000000 0)]}"
    bash "$SCRIPT" --project demo --tag 03m >/dev/null
    assert_eq "2M output tokens" "$(line km .usd)" "2"
}
test_missing_pricing_and_missing_limit_are_flagged() {
    start_api; brief 03m s1
    write_models '{"subscriptions": {"zz": {}, "go": {"pricing": {"metered": {"plan_usd": 40, "model_limit_usd": {}}}}}, "roles": {}}'
    fixture GET /api/session "{\"data\": [$(session s1 '' zz a-1 0 1 0 0 0), $(session s2 s1 go b-1 2 0 0 0 0)]}"
    out="$(bash "$SCRIPT" --project demo --tag 03m)"
    assert_contains "no pricing" "$out" "no rate"
    assert_contains "no limit for the model" "$out" "no limit for b-1"
}
test_large_session_list() {
    start_api; brief 03m s1
    write_models '{"subscriptions": {"xm": {"pricing": {"per_mtok": 1}}}, "roles": {}}'
    pad="$(head -c 200000 /dev/zero | tr '\0' x)"
    fixture GET /api/session "{\"data\": [$(session s1 '' xm m-1 0 1000000 0 0 0), {\"id\": \"big\", \"note\": \"$pad\", \"model\": {\"providerID\": \"xm\", \"id\": \"m-1\"}, \"tokens\": {\"input\": 5, \"output\": 0, \"reasoning\": 0, \"cache\": {\"read\": 0, \"write\": 0}}}]}"
    bash "$SCRIPT" --project demo --tag 03m >/dev/null 2>&1; assert_eq "runs" "$?" "0"
    assert_eq "priced" "$(line xm .usd)" "1"
}
test_failed_launch_sessions_count() {
    start_api; brief 03m s1; echo s0 > "$HARNESS_STATE_DIR/demo/briefs/03m/sid.failed-1"
    write_models '{"subscriptions": {"xm": {"pricing": {"per_mtok": 1}}}, "roles": {}}'
    fixture GET /api/session "{\"data\": [$(session s1 '' xm m-1 0 1000000 0 0 0), $(session s0 '' xm m-1 0 2000000 0 0 0)]}"
    bash "$SCRIPT" --project demo --tag 03m >/dev/null 2>&1
    assert_eq "both sessions priced" "$(line xm .usd)" "3"
}
test_needs_no_column_tool() {
    start_api; brief 03m s1
    write_models '{"subscriptions": {"xm": {"pricing": {"per_mtok": 1}}}, "roles": {}}'
    fixture GET /api/session "{\"data\": [$(session s1 '' xm m-1 0 1000000 0 0 0)]}"
    mkdir -p "$TEST_TMP/bin"; printf '#!/bin/sh\necho "column: not installed" >&2\nexit 127\n' > "$TEST_TMP/bin/column"; chmod +x "$TEST_TMP/bin/column"
    out="$(PATH="$TEST_TMP/bin:$PATH" bash "$SCRIPT" --project demo --tag 03m 2>&1)"; rc=$?
    assert_eq "exit 0 without column" "$rc" "0"
    assert_contains "table printed, columns aligned" "$out" "xm/m-1  1 sessions"
    assert_contains "total" "$out" "Total"
}
# A sandbox-Claude brief: costed from its runs' result events (no server). A resumed run's cost is the
# conversation's total, earlier runs included (measured): the newest run's counts, usage is summed.
test_claude_sandbox_brief_resumed_run_carries_the_total() {
    write_config '{}'; write_models '{"subscriptions": {}, "roles": {}}'
    d="$HARNESS_STATE_DIR/demo/briefs/03m"; mkdir -p "$d"; echo claude-sandbox > "$d/engine"; echo claude-sandbox/opus > "$d/model.txt"
    printf '%s\n' '{"type":"system","subtype":"init"}' \
        '{"type":"result","subtype":"success","total_cost_usd":1.25,"usage":{"input_tokens":1000,"output_tokens":2000,"cache_read_input_tokens":3000,"cache_creation_input_tokens":4000}}' > "$d/stream.jsonl.prev1"
    printf '%s\n' '{"type":"result","subtype":"success","total_cost_usd":1.75,"usage":{"input_tokens":10,"output_tokens":20}}' > "$d/stream.jsonl"
    out="$(bash "$SCRIPT" --project demo --tag 03m)"; assert_eq "exit 0" "$?" "0"
    assert_eq "two runs" "$(jq .runs "$d/cost.json")" "2"
    assert_eq "per model" "$(jq -c '.lines[0] | [.model, .sessions, .input, .output, .cache_read, .cache_write, .api_equivalent_usd]' "$d/cost.json")" '["opus",2,1010,2020,3000,4000,1.75]'
    assert_eq "not billed: total_usd null" "$(jq .total_usd "$d/cost.json")" "null"
    assert_contains "table says what the dollars are" "$out" "API-equivalent"
    printf '%s\n' '{"type":"result","subtype":"success","modelUsage":{"claude-opus-4-x":{"inputTokens":5,"outputTokens":6,"costUSD":0.25},"claude-haiku-y":{"inputTokens":1,"outputTokens":1,"costUSD":0.01}},"total_cost_usd":0.26}' > "$d/stream.jsonl"
    rm "$d/stream.jsonl.prev1"; bash "$SCRIPT" --project demo --tag 03m >/dev/null
    assert_eq "modelUsage splits by model" "$(jq -c '[.lines[] | [.model, .api_equivalent_usd]]' "$d/cost.json")" '[["claude-haiku-y",0.01],["claude-opus-4-x",0.25]]'
}
# An interactive run has one result per turn: cost and modelUsage are the run's totals so far, usage is
# the turn's own. So a run counts once, at its last result, with usage summed over its turns.
test_claude_interactive_run_counts_its_last_result_once() {
    write_config '{}'; write_models '{"subscriptions": {}, "roles": {}}'
    d="$HARNESS_STATE_DIR/demo/briefs/03m"; mkdir -p "$d"; echo claude-sandbox > "$d/engine"; echo claude-sandbox/opus > "$d/model.txt"
    printf '%s\n' '{"type":"result","subtype":"success","total_cost_usd":0.5,"usage":{"input_tokens":10,"output_tokens":20}}' \
        '{"type":"assistant"}' '{"type":"result","subtype":"success","total_cost_usd":0.8,"usage":{"input_tokens":5,"output_tokens":7}}' > "$d/stream.jsonl"
    bash "$SCRIPT" --project demo --tag 03m >/dev/null; assert_eq "exit 0" "$?" "0"
    assert_eq "one run" "$(jq .runs "$d/cost.json")" "1"
    assert_eq "cost: the last result's total" "$(jq .api_equivalent_usd "$d/cost.json")" "0.8"
    assert_eq "usage: summed over the turns" "$(jq -c '.lines[0] | [.input, .output]' "$d/cost.json")" "[15,27]"
    printf '%s\n' '{"type":"result","subtype":"success","modelUsage":{"m-1":{"inputTokens":2,"outputTokens":5,"costUSD":0.1}},"total_cost_usd":0.1}' \
        '{"type":"result","subtype":"success","modelUsage":{"m-1":{"inputTokens":4,"outputTokens":10,"costUSD":0.25}},"total_cost_usd":0.25}' > "$d/stream.jsonl"
    bash "$SCRIPT" --project demo --tag 03m >/dev/null
    assert_eq "modelUsage: the last result's totals" "$(jq -c '.lines[0] | [.model, .input, .output, .api_equivalent_usd]' "$d/cost.json")" '["m-1",4,10,0.25]'
}
test_claude_sandbox_brief_without_usage_cannot_be_costed() {
    write_config '{}'; write_models '{"subscriptions": {}, "roles": {}}'
    d="$HARNESS_STATE_DIR/demo/briefs/03m"; mkdir -p "$d"; echo claude-sandbox > "$d/engine"
    printf '%s\n' '{"type":"result","subtype":"success"}' > "$d/stream.jsonl"
    out="$(bash "$SCRIPT" --project demo --tag 03m 2>&1)"; assert_eq "exit 3" "$?" "3"
    assert_contains "says it can't" "$out" "cannot be measured"
    rm "$d/stream.jsonl"
    out="$(bash "$SCRIPT" --project demo --tag 03m 2>&1 </dev/null)"; assert_eq "no stream at all: exit 3" "$?" "3"
    printf '%s\n' '{"type":"result","subtype":"success","total_cost_usd":0.5,"usage":{"input_tokens":10,"output_tokens":20}}' > "$d/stream.jsonl.prev1"
    out="$(bash "$SCRIPT" --project demo --tag 03m 2>&1)"; assert_eq "only an earlier run's stream: exit 0" "$?" "0"
    assert_eq "that run counted" "$(jq .runs "$d/cost.json")" "1"
}
test_claude_sandbox_runs_are_ordered_by_number() {
    write_config '{}'; write_models '{"subscriptions": {}, "roles": {}}'
    d="$HARNESS_STATE_DIR/demo/briefs/03m"; mkdir -p "$d"; echo claude-sandbox > "$d/engine"
    for k in 1 2 10; do printf '%s\n' "{\"type\":\"result\",\"subtype\":\"success\",\"total_cost_usd\":$k}" > "$d/stream.jsonl.prev$k"; done
    bash "$SCRIPT" --project demo --tag 03m >/dev/null; assert_eq "exit 0" "$?" "0"
    assert_eq "prev10 is the newest, not prev2" "$(jq .api_equivalent_usd "$d/cost.json")" "10"
    assert_eq "three runs" "$(jq .runs "$d/cost.json")" "3"
}
run_tests
