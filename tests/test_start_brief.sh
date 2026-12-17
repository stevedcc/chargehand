. "$(dirname "$0")/lib.sh"
SCRIPT="$HARNESS_ROOT/skills/running-briefs/scripts/start-brief.sh"
MODELS='{"subscriptions": {"go": {}, "km": {}},
         "roles": {"implementer": ["go/mimo-v2.6-pro"], "task_review": ["km/kimi-for-coding"],
                   "final_review": ["go/deepseek-v4-pro"], "low_level": ["go/mimo-v2.6-flash"]}}'
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
g() { git -c init.defaultBranch=main "$@"; }
# The owner's repo: main, and the brief committed as the first commit of its own branch brief/07a.
setup_project() {
    g init -q "$HOME/repo"; g -C "$HOME/repo" commit -q --allow-empty -m base
    g -C "$HOME/repo" switch -q -c brief/07a; mkdir -p "$HOME/repo/docs/briefs"; echo "# Brief" > "$HOME/repo/docs/briefs/07a.md"
    g -C "$HOME/repo" add docs; g -C "$HOME/repo" commit -q -m "brief 07a"; g -C "$HOME/repo" switch -q main
    g init -q --bare "$TEST_TMP/mirror.git"; g -C "$HOME/repo" remote add agent-upstream "$TEST_TMP/mirror.git"
    write_project demo "{\"owner_worktree\": \"~/repo\", \"target_branch\": \"main\", \"agent_clone\": \"$TEST_TMP/clone\",
      \"e2e_command\": \"dev/start.sh && dev/run-e2e.sh --instances {N} --first-instance {K}\",
      \"e2e_agent_instances\": [1, 20], \"e2e_instances_per_run\": 3, \"port_check\": \"ss -ltn on ports 5000-5199\"}"
    write_models "$MODELS"
    jq '. + {forbidden_tools: ["kubectl"]}' "$HARNESS_CONFIG_DIR/config.json" > "$TEST_TMP/c" && mv "$TEST_TMP/c" "$HARNESS_CONFIG_DIR/config.json"
}

test_launch_creates_session_and_state() {
    start_api; setup_project
    fixture POST /api/session '{"data": {"id": "ses_new"}}'
    fixture POST /api/session/ses_new/prompt '{"data": {"id": "msg_1"}}'
    sid="$(bash "$SCRIPT" --project demo --tag 07a --brief docs/briefs/07a.md --no-push --extra "Owner note.")"
    assert_eq "prints the session id" "$sid" "ses_new"
    d="$HARNESS_STATE_DIR/demo/briefs/07a"
    assert_eq "sid saved" "$(cat "$d/sid")" "ses_new"
    req="$(jq -c . "$d/session-request.json")"
    assert_contains "model pinned" "$req" '"model":{"providerID":"go","id":"mimo-v2.6-pro"}'
    assert_contains "starts in the project's clone" "$req" "\"location\":{\"directory\":\"$TEST_TMP/clone\"}"
    assert_contains "sudo denied" "$req" '{"action":"shell","resource":"sudo*","effect":"deny"}'
    assert_contains "forbidden tool denied" "$req" '{"action":"shell","resource":"kubectl*","effect":"deny"}'
    msg="$(cat "$d/launch.txt")"
    assert_contains "brief named" "$msg" '`docs/briefs/07a.md`'
    assert_contains "worktree" "$msg" "git worktree add .worktrees/07a -b brief/07a origin/brief/07a"
    assert_contains "instance range" "$msg" "within 1..20"
    assert_contains "models block" "$msg" '`km/kimi-for-coding`'
    assert_contains "extra text" "$msg" "Owner note."
    assert_contains "prompt sent" "$(requests | jq -r 'select(.path == "/api/session/ses_new/prompt") | .body')" "Owner note."
}
test_fixed_first_instance() {
    start_api; setup_project
    out="$(bash "$SCRIPT" --project demo --tag 07a --brief docs/briefs/07a.md --first-instance 4 --dry-run)"
    assert_contains "command filled in" "$out" "dev/start.sh && dev/run-e2e.sh --instances 3 --first-instance 4"
}
test_refuses_bad_models_and_relaunch_and_missing_brief() {
    start_api; setup_project
    out="$(bash "$SCRIPT" --project demo --tag 07a --brief docs/briefs/07a.md --role final_review=go/mimo-v2.6-pro --dry-run 2>&1)"
    assert_eq "same family refused" "$?" "2"
    mkdir -p "$HARNESS_STATE_DIR/demo/briefs/07a"; echo ses_old > "$HARNESS_STATE_DIR/demo/briefs/07a/sid"
    out="$(bash "$SCRIPT" --project demo --tag 07a --brief docs/briefs/07a.md --dry-run 2>&1)"
    assert_contains "relaunch refused" "$out" "already has a session (ses_old)"
    out="$(bash "$SCRIPT" --project demo --tag 07b --brief docs/briefs/nope.md --dry-run 2>&1)"
    assert_contains "missing brief refused" "$out" "no brief docs/briefs/nope.md"
}
test_toolchain_dirs_allowed() {
    start_api; setup_project
    jq '. + {toolchain: {ro: ["/opt/sdk", "~/.cache/pw"], rw: ["~/.nuget"]}}' "$HARNESS_CONFIG_DIR/projects/demo.json" > "$TEST_TMP/p" \
        && mv "$TEST_TMP/p" "$HARNESS_CONFIG_DIR/projects/demo.json"
    jq '. + {agent_user: "nosuchagent"}' "$HARNESS_CONFIG_DIR/config.json" > "$TEST_TMP/c" && mv "$TEST_TMP/c" "$HARNESS_CONFIG_DIR/config.json"
    out="$(bash "$SCRIPT" --project demo --tag 07a --brief docs/briefs/07a.md --dry-run | sed -n '/^{/,$p' | jq -c .permissions)"
    assert_contains "absolute dir" "$out" '{"action":"external_directory","resource":"/opt/sdk/**","effect":"allow"}'
    assert_contains "agent home dir" "$out" '{"action":"external_directory","resource":"/home/nosuchagent/.cache/pw/**","effect":"allow"}'
    assert_contains "rw dir" "$out" '{"action":"external_directory","resource":"/home/nosuchagent/.nuget/**","effect":"allow"}'
    assert_contains "agent opencode cache" "$out" '{"action":"external_directory","resource":"/home/nosuchagent/.cache/opencode/**","effect":"allow"}'
    case "$out" in *dotnet*) fail "no project-specific dirs built in" ;; *) ok "no project-specific dirs built in" ;; esac
}
test_failed_launch_message_leaves_no_sid_but_keeps_the_session_findable() {
    start_api; setup_project
    fixture POST /api/session '{"data": {"id": "ses_new"}}'     # no prompt fixture: the prompt POST gets 404
    out="$(bash "$SCRIPT" --project demo --tag 07a --brief docs/briefs/07a.md --no-push 2>&1)"; rc=$?
    d="$HARNESS_STATE_DIR/demo/briefs/07a"
    assert_eq "fails" "$rc" "2"
    assert_contains "names the session" "$out" "ses_new"
    assert_eq "no sid for a session that never got the brief" "$(cat "$d/sid" 2>/dev/null)" ""
    assert_eq "kept for cost and resume" "$(cat "$d/sid.failed-1" 2>/dev/null)" "ses_new"
    fixture POST /api/session/ses_new/prompt '{"data": {"id": "msg_1"}}'
    out="$(bash "$SCRIPT" --project demo --tag 07a --brief docs/briefs/07a.md --no-push 2>&1)"
    assert_eq "relaunch allowed" "$?" "0"
}
test_ampersand_in_values_survives_substitution() {
    start_api; setup_project
    out="$(bash "$SCRIPT" --project demo --tag 07a --brief docs/briefs/07a.md --no-push --dry-run --extra "Q&A: ask first, a|b \\1")"
    assert_contains "&& in the e2e command (range form)" "$out" 'dev/start.sh && dev/run-e2e.sh --instances 3 --first-instance {K}'
    assert_contains "& in --extra" "$out" 'Q&A: ask first, a|b \1'
    assert_not_contains "no placeholder echoed" "$out" "{E2E}"
}
test_resume_after_a_dead_parent() {
    start_api; setup_project
    d="$HARNESS_STATE_DIR/demo/briefs/07a"; mkdir -p "$d"; echo ses_old > "$d/sid"; echo "original launch" > "$d/launch.txt"
    fixture POST /api/session '{"data": {"id": "ses_new"}}'
    fixture POST /api/session/ses_new/prompt '{"data": {"id": "msg_1"}}'
    out="$(bash "$SCRIPT" --project demo --tag 07a --brief docs/briefs/07a.md --no-push --resume --role implementer=go/glm-5.3 2>/dev/null)"
    assert_eq "prints the new sid" "$out" "ses_new"
    assert_eq "new sid" "$(cat "$d/sid")" "ses_new"
    assert_eq "old session kept for cost" "$(cat "$d/sid.prev1")" "ses_old"
    assert_eq "old launch message kept" "$(cat "$d/launch.txt.prev1")" "original launch"
    assert_contains "fallback model pinned" "$(jq -c . "$d/session-request.json")" '"model":{"providerID":"go","id":"glm-5.3"}'
    msg="$(cat "$d/launch.txt")"
    assert_contains "names the dead session" "$msg" "ses_old"
    assert_contains "existing worktree, state.md" "$msg" '.worktrees/07a'; assert_contains "state.md" "$msg" "state.md"
    assert_not_contains "no new worktree" "$msg" "git worktree add"
    assert_contains "prompt sent" "$(requests | jq -r 'select(.path == "/api/session/ses_new/prompt") | .body')" "state.md"
}
test_launch_records_the_brief_and_resume_refuses_another() {
    start_api; setup_project
    fixture POST /api/session '{"data": {"id": "ses_one"}}'
    fixture POST /api/session/ses_one/prompt '{"data": {"id": "msg_1"}}'
    bash "$SCRIPT" --project demo --tag 07a --brief docs/briefs/07a.md --no-push >/dev/null 2>&1
    d="$HARNESS_STATE_DIR/demo/briefs/07a"
    assert_eq "brief.txt" "$(cat "$d/brief.txt")" "docs/briefs/07a.md"
    out="$(bash "$SCRIPT" --project demo --tag 07a --brief docs/briefs/07b.md --resume --dry-run 2>&1)"
    assert_eq "different brief refused" "$?" "2"
    assert_contains "says both" "$out" "launched with docs/briefs/07a.md, not docs/briefs/07b.md"
    out="$(bash "$SCRIPT" --project demo --tag 07a --brief docs/briefs/07a.md --resume --dry-run 2>&1)"
    assert_eq "same brief resumes" "$?" "0"
}
test_resume_needs_a_session_and_plain_launch_points_to_resume() {
    start_api; setup_project
    out="$(bash "$SCRIPT" --project demo --tag 07a --brief docs/briefs/07a.md --resume --dry-run 2>&1)"
    assert_eq "no session to resume" "$?" "2"; assert_contains "says so" "$out" "no session to resume"
    mkdir -p "$HARNESS_STATE_DIR/demo/briefs/07a"; echo ses_old > "$HARNESS_STATE_DIR/demo/briefs/07a/sid"
    out="$(bash "$SCRIPT" --project demo --tag 07a --brief docs/briefs/07a.md --dry-run 2>&1)"
    assert_contains "points to --resume" "$out" "--resume"
}
test_chosen_model_is_reported_on_stderr_and_stdout_stays_the_sid() {
    start_api; setup_project
    fixture POST /api/session '{"data": {"id": "ses_new"}}'
    fixture POST /api/session/ses_new/prompt '{"data": {"id": "msg_1"}}'
    out="$(bash "$SCRIPT" --project demo --tag 07a --brief docs/briefs/07a.md --no-push 2>"$TEST_TMP/err")"
    assert_eq "stdout is the sid" "$out" "ses_new"
    assert_contains "model on stderr" "$(cat "$TEST_TMP/err")" "implementer model: go/mimo-v2.6-pro"
}
PAID='{"subscriptions": {"go": {}, "api": {"pay_per_use": true}},
       "roles": {"implementer": ["api/big-1"], "task_review": ["go/deepseek-v4-pro"], "final_review": ["go/deepseek-v4-pro"], "low_level": ["go/mimo-v2.6-flash"]}}'
test_a_pay_per_use_implementer_needs_allow_paid() {
    start_api; setup_project; write_models "$PAID"
    fixture POST /api/session '{"data": {"id": "ses_new"}}'
    fixture POST /api/session/ses_new/prompt '{"data": {"id": "msg_1"}}'
    out="$(bash "$SCRIPT" --project demo --tag 07a --brief docs/briefs/07a.md --no-push 2>&1)"
    assert_eq "refused" "$?" "2"; assert_contains "says how" "$out" "needs --allow-paid"
    assert_eq "no session created" "$(requests | jq -r 'select(.path == "/api/session") | .method' | wc -l)" "0"
    out="$(bash "$SCRIPT" --project demo --tag 07a --brief docs/briefs/07a.md --no-push --allow-paid 2>/dev/null)"
    assert_eq "launched with the owner's yes" "$out" "ses_new"
    assert_contains "model pinned" "$(jq -c . "$HARNESS_STATE_DIR/demo/briefs/07a/session-request.json")" '"model":{"providerID":"api","id":"big-1"}'
    assert_contains "message says it was allowed" "$(cat "$HARNESS_STATE_DIR/demo/briefs/07a/launch.txt")" "allowed by the owner for this brief"
}
test_the_brief_must_be_committed_on_its_branch() {
    start_api; setup_project
    mkdir -p "$HOME/repo/docs/briefs"; echo "# Two" > "$HOME/repo/docs/briefs/07b.md"    # written, not committed anywhere
    out="$(bash "$SCRIPT" --project demo --tag 07b --brief docs/briefs/07b.md --dry-run 2>&1)"
    assert_eq "uncommitted brief refused" "$?" "2"
    assert_contains "says where to commit it" "$out" "commit it on brief/07b"
    g -C "$HOME/repo" add docs/briefs/07b.md; g -C "$HOME/repo" commit -q -m "brief 07b on main"
    out="$(bash "$SCRIPT" --project demo --tag 07b --brief docs/briefs/07b.md --dry-run 2>&1)"
    assert_eq "a brief already on the target is accepted" "$?" "0"
}
test_a_brief_only_on_the_target_warns_and_the_text_stays_true() {
    start_api; setup_project
    mkdir -p "$HOME/repo/docs/briefs"; echo "# Two" > "$HOME/repo/docs/briefs/07b.md"; g -C "$HOME/repo" add docs/briefs/07b.md; g -C "$HOME/repo" commit -q -m "brief 07b on main"
    bash "$SCRIPT" --project demo --tag 07b --brief docs/briefs/07b.md --dry-run >"$TEST_TMP/out" 2>"$TEST_TMP/err"
    assert_contains "warns" "$(cat "$TEST_TMP/err")" "brief docs/briefs/07b.md is on main, not on its own brief/07b commit; launching from the target"
    assert_contains "neutral text" "$(cat "$TEST_TMP/out")" "the brief is on origin/brief/07b"
    assert_not_contains "no first-commit claim" "$(cat "$TEST_TMP/out")" "first commit"
    bash "$SCRIPT" --project demo --tag 07a --brief docs/briefs/07a.md --dry-run >/dev/null 2>"$TEST_TMP/err"
    assert_not_contains "no warning when the brief has its own commit" "$(cat "$TEST_TMP/err")" "not on its own"
}
test_the_brief_branch_goes_to_the_mirror() {
    start_api; setup_project
    fixture POST /api/session '{"data": {"id": "ses_new"}}'
    fixture POST /api/session/ses_new/prompt '{"data": {"id": "msg_1"}}'
    bash "$SCRIPT" --project demo --tag 07a --brief docs/briefs/07a.md >/dev/null 2>&1
    assert_eq "mirror has the brief branch with the brief commit" "$(g -C "$TEST_TMP/mirror.git" show -s --format=%s brief/07a 2>&1)" "brief 07a"
    assert_eq "and the target" "$(g -C "$TEST_TMP/mirror.git" show -s --format=%s main 2>&1)" "base"
}
test_a_brief_on_the_target_gets_a_branch_at_launch() {
    start_api; setup_project
    mkdir -p "$HOME/repo/docs/briefs"; echo "# Two" > "$HOME/repo/docs/briefs/07b.md"; g -C "$HOME/repo" add docs/briefs/07b.md; g -C "$HOME/repo" commit -q -m "brief 07b on main"
    fixture POST /api/session '{"data": {"id": "ses_new"}}'
    fixture POST /api/session/ses_new/prompt '{"data": {"id": "msg_1"}}'
    bash "$SCRIPT" --project demo --tag 07b --brief docs/briefs/07b.md >/dev/null 2>&1
    assert_eq "branch created at the target and pushed" "$(g -C "$TEST_TMP/mirror.git" show -s --format=%s brief/07b 2>&1)" "brief 07b on main"
}
test_a_claude_sandbox_implementer_is_refused_here() {
    start_api; setup_project
    out="$(bash "$SCRIPT" --project demo --tag 07a --brief docs/briefs/07a.md --role implementer=claude-sandbox/opus --dry-run 2>&1)"
    assert_eq "exit 2" "$?" "2"; assert_contains "points to the right script" "$out" "launch with start-sandbox-claude-brief.sh"
}

# brief_text TEXT: replace the brief on brief/07a.
brief_text() {
    g -C "$HOME/repo" switch -q brief/07a; printf '%b\n' "$1" > "$HOME/repo/docs/briefs/07a.md"
    g -C "$HOME/repo" commit -q -am detail; g -C "$HOME/repo" switch -q main
}
launch() { bash "$SCRIPT" --project demo --tag 07a --brief docs/briefs/07a.md --no-push "$@" 2>&1; }
level() { write_models "$(jq --arg m "$1" --arg l "$2" '.brief_detail[$m] = $l' "$HARNESS_CONFIG_DIR/models.json")"; }

test_a_light_brief_to_a_full_implementer_is_refused_unless_forced() {
    start_api; setup_project; brief_text '# Brief\nDetail: light\n\n## Item 1'
    fixture POST /api/session '{"data": {"id": "ses_new"}}'; fixture POST /api/session/ses_new/prompt '{"data": {"id": "msg_1"}}'
    out="$(launch)"; assert_eq "refused" "$?" "2"
    assert_contains "names both levels" "$out" "the brief is light but go/mimo-v2.6-pro needs full"
    assert_contains "names --force" "$out" "--force"
    assert_not_contains "no session created" "$(requests)" '"/api/session'
    out="$(launch --dry-run)"; assert_eq "dry run says so too" "$?" "2"
    out="$(launch --force)"; assert_eq "forced" "$?" "0"
    assert_contains "still says so" "$out" "the brief is light but go/mimo-v2.6-pro needs full"
}
test_a_full_brief_to_a_light_implementer_warns_and_launches() {
    start_api; setup_project; level go/mimo-v2.6-pro light; brief_text '# Brief\nDetail: full\n\n## Item 1'
    out="$(launch --dry-run)"; assert_eq "launches" "$?" "0"
    assert_eq "one warning line" "$(grep -c 'more detail than go/mimo-v2.6-pro needs' <<<"$out")" "1"
    brief_text '# Brief\nDetail: light\n\n## Item 1'
    out="$(launch --dry-run)"; assert_eq "light to light" "$?" "0"
    assert_not_contains "no detail warning" "$out" "chargehand: warning:"
}
test_a_brief_without_a_detail_line_warns_and_reads_as_full() {
    start_api; setup_project
    out="$(launch --dry-run)"; assert_eq "launches" "$?" "0"
    assert_contains "warns" "$out" 'has no "Detail:" line'
    brief_text '# Brief\n\n## Item 1\nDetail: light'      # below the header: not a declaration
    out="$(launch --dry-run)"; assert_eq "still full" "$?" "0"
    assert_contains "warns" "$out" 'has no "Detail:" line'
    brief_text '# Brief\nDetail: lite\n'
    out="$(launch --dry-run)"; assert_eq "an unknown level is refused" "$?" "2"
    assert_contains "says which" "$out" '"Detail: lite"'
}
test_resume_on_a_fallback_checks_the_fallback() {
    start_api; setup_project; level go/mimo-v2.6-pro light; brief_text '# Brief\r\nDetail: light\r\n'
    fixture POST /api/session '{"data": {"id": "ses_new"}}'; fixture POST /api/session/ses_new/prompt '{"data": {"id": "msg_1"}}'
    launch >/dev/null; assert_eq "launched" "$?" "0"
    out="$(launch --resume --role implementer=km/glm-5.4)"; assert_eq "refused" "$?" "2"
    assert_contains "names the fallback" "$out" "km/glm-5.4 needs full"
    assert_eq "old session kept" "$(cat "$HARNESS_STATE_DIR/demo/briefs/07a/sid")" "ses_new"
}

test_a_detail_line_that_is_nearly_right_is_refused() {
    start_api; setup_project
    for t in '# Brief\ndetail: light' '# Brief\n**Detail:** light' '# Brief\n Detail: light' '# Brief\n- Detail : light' '# Brief\nDetails: light' \
             '# Brief\nDetail: medium' '# Brief\n  ## Item 1\nDetail: light\n## Item 2\nx' '# Brief\n### Item 1\nDetail: light'; do
        brief_text "$t"; out="$(launch --dry-run)"; rc=$?
        case "$t" in *'## Item 1'*) assert_eq "launches: $t" "$rc" "0"
                assert_contains "an indented or deeper heading ends the header" "$out" 'has no "Detail:" line' ;;
            *) assert_eq "refused: $t" "$rc" "2"; assert_contains "for the line: $t" "$out" "chargehand: the brief says" ;; esac
    done
    brief_text '# Brief\nThe details: see below.\n'
    out="$(launch --dry-run)"; assert_eq "prose is not a declaration" "$?" "0"
}
test_a_fallback_that_needs_more_detail_is_named_at_launch() {
    start_api; setup_project; brief_text '# Brief\nDetail:light '
    write_models "$(jq '.roles.implementer = ["go/mimo-v2.6-pro", "km/glm-5.4"] | .brief_detail = {"go/mimo-v2.6-pro": "light"}' <<<"$MODELS")"
    out="$(launch --dry-run)"; assert_eq "launches" "$?" "0"
    assert_contains "warns" "$out" "the brief is light but fallback km/glm-5.4 needs full"
    write_models "$(jq '.brief_detail["km/glm-5.4"] = "light"' "$HARNESS_CONFIG_DIR/models.json")"
    out="$(launch --dry-run)"; assert_not_contains "a light fallback" "$out" "needs full"
}
run_tests
