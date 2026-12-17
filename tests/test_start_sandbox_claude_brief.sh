. "$(dirname "$0")/lib.sh"
SCRIPT="$HARNESS_ROOT/skills/running-briefs/scripts/start-sandbox-claude-brief.sh"
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
MODELS='{"subscriptions": {"go": {}, "km": {}},
         "roles": {"implementer": ["claude-sandbox/opus"], "task_review": ["km/kimi-for-coding"],
                   "final_review": ["go/deepseek-v4-pro"], "low_level": ["go/mimo-v2.6-flash"]}}'
SID=11111111-2222-3333-4444-555555555555
g() { git -c init.defaultBranch=main "$@"; }
# The owner's repo with the brief on brief/07a; sudo and the launcher are fakes: sudo drops
# "-n -u <user>" and runs the rest, the launcher records its arguments, plays $FAKE_STREAM and reads
# its first message from the FIFO.
setup_project() {
    g init -q "$HOME/repo"; g -C "$HOME/repo" commit -q --allow-empty -m base
    g -C "$HOME/repo" switch -q -c brief/07a; mkdir -p "$HOME/repo/docs"; echo "# Brief" > "$HOME/repo/docs/07a.md"
    g -C "$HOME/repo" add docs; g -C "$HOME/repo" commit -q -m "brief 07a"; g -C "$HOME/repo" switch -q main
    mkdir -p "$TEST_TMP/exchange" "$TEST_TMP/bin"
    write_project demo "{\"owner_worktree\": \"~/repo\", \"target_branch\": \"main\", \"agent_clone\": \"/srv/a/demo\",
      \"mirror\": \"/srv/a/up/demo.git\", \"exchange\": \"$TEST_TMP/exchange\"}"
    write_models "$MODELS"
    write_config "{\"agent_user\": \"agentx\", \"launcher\": \"$TEST_TMP/launcher\", \"server_password\": {\"env\": \"NOPE\"}, \"forbidden_tools\": [\"tswap\"]}"
    cat > "$TEST_TMP/bin/sudo" <<'XEOF'
#!/usr/bin/env bash
[ "$1" = -n ] && [ "$2" = -u ] || exit 99
echo "$3" > "$FAKE_DIR/sudo.user"; shift 3; exec "$@"
XEOF
    cat > "$TEST_TMP/launcher" <<'XEOF'
#!/usr/bin/env bash
printf '%s\n' "$@" >> "$FAKE_DIR/launcher.args"; echo -- >> "$FAKE_DIR/launcher.args"
cat "$FAKE_STREAM"
# As the real run: its first message arrives as a stream-json line on the FIFO.
if [ -n "${FAKE_EXIT_EARLY:-}" ]; then exit 1; fi
# FAKE_LATE_OPEN: a run that opens its stdin only after that many seconds, then reads to the end.
if [ -n "${FAKE_LATE_OPEN:-}" ]; then sleep "$FAKE_LATE_OPEN"; timeout 20 cat < "$FAKE_FIFO" > "$FAKE_DIR/all.messages"; exit 0; fi
if [ -n "${FAKE_READ_ALL:-}" ]; then timeout 20 cat < "$FAKE_FIFO" > "$FAKE_DIR/all.messages"; exit 0; fi
timeout 10 head -n1 < "$FAKE_FIFO" > "$FAKE_DIR/first.message"
sleep "${FAKE_SLEEP:-0}"
XEOF
    chmod +x "$TEST_TMP/bin/sudo" "$TEST_TMP/launcher"
    printf '%s\n' "{\"type\":\"system\",\"subtype\":\"init\",\"session_id\":\"$SID\"}" '{"type":"assistant"}' > "$TEST_TMP/stream"
}
start() { FAKE_DIR="$TEST_TMP" FAKE_STREAM="$TEST_TMP/stream" FAKE_FIFO="$TEST_TMP/exchange/07a/input" PATH="$TEST_TMP/bin:$PATH" CLAUDE_INIT_WAIT="${CLAUDE_INIT_WAIT:-5}" \
          CHARGEHAND_SHARE=/usr/local/share/chargehand bash "$SCRIPT" --project demo --tag 07a --brief docs/07a.md --no-push "$@"; }
D() { echo "$HARNESS_STATE_DIR/demo/briefs/07a"; }

test_launch_writes_files_records_pid_and_session() {
    setup_project
    out="$(FAKE_SLEEP=3 start --extra "Owner note." 2>"$TEST_TMP/err")"
    assert_eq "exit 0" "$?" "0"
    assert_eq "prints the session id" "$out" "$SID"
    assert_eq "sid recorded" "$(cat "$(D)/sid")" "$SID"
    assert_eq "engine marker" "$(cat "$(D)/engine")" "claude-sandbox"
    assert_eq "launcher form" "$(head -9 "$TEST_TMP/launcher.args" | tr '\n' ' ')" "--claude --project demo --tag 07a --model opus -- "
    assert_eq "as the agent user" "$(cat "$TEST_TMP/sudo.user")" "agentx"
    p="$TEST_TMP/exchange/07a/prompt.md"
    assert_contains "prompt names the brief" "$(cat "$p")" '`docs/07a.md`'
    assert_contains "prompt pins the model" "$(cat "$p")" '`claude-sandbox/opus`'
    assert_contains "prompt names the reviewers" "$(cat "$p")" '`km/kimi-for-coding`'
    assert_contains "extra text" "$(cat "$p")" "Owner note."
    for ph in TAG BRIEF TARGET E2E MODELS EXTRA PREVIOUS; do assert_not_contains "no {$ph} left" "$(cat "$p")" "{$ph}"; done
    s="$(cat "$TEST_TMP/exchange/07a/system.md")"
    assert_contains "system: the Claude addendum" "$s" "Harness rules for Claude Code implementers in the sandbox"
    assert_contains "system: the harness rules" "$s" "# Harness rules for implementers"
    assert_contains "system: installed rules path" "$s" '`/usr/local/share/chargehand/rules.md`'
    assert_contains "system: forbidden tools" "$s" '`tswap`'
    assert_eq "readable by the agent" "$(stat -c %a "$p")" "644"
    assert_eq "launch.txt is the prompt" "$(cat "$(D)/launch.txt")" "$(cat "$p")"
    { read -r pid; read -r st; } < "$(D)/claude.pid"
    assert_eq "pid file mode 600" "$(stat -c %a "$(D)/claude.pid")" "600"
    assert_eq "start time of that pid" "$st" "$(sed 's/^.*) //' "/proc/$pid/stat" | cut -d' ' -f20)"
    assert_contains "detached: own session" "$(ps -o sid= -p "$pid" | tr -d ' ')" "$pid"
    assert_contains "stream captured" "$(cat "$(D)/stream.jsonl")" '"type":"assistant"'
    wait_gone "$pid"
}
wait_gone() { for _ in $(seq 50); do [ -e "/proc/$1" ] || return 0; sleep 0.1; done; }
test_relaunch_refused_and_resume_rotates_the_run() {
    setup_project
    start >/dev/null 2>&1
    out="$(start 2>&1)"; assert_eq "relaunch refused" "$?" "2"; assert_contains "points to resume" "$out" "--resume"
    printf '%s\n' '{"type":"system","subtype":"init","session_id":"99999999-2222-3333-4444-555555555555"}' > "$TEST_TMP/stream"
    out="$(start --resume --extra "Fix finding 1." 2>/dev/null)"
    assert_eq "new session id" "$out" "99999999-2222-3333-4444-555555555555"
    assert_eq "previous stream kept" "$(head -1 "$(D)/stream.jsonl.prev1" | jq -r .session_id)" "$SID"
    assert_eq "previous sid kept" "$(cat "$(D)/sid.prev1")" "$SID"
    assert_eq "resume form" "$(sed -n '/^--$/,$p' "$TEST_TMP/launcher.args" | sed 1d | head -10 | tr '\n' ' ')" \
        "--claude --project demo --tag 07a --model opus --resume $SID -- "
    assert_contains "resume prompt" "$(cat "$TEST_TMP/exchange/07a/prompt.md")" "previous run ($SID)"
    assert_contains "findings passed" "$(cat "$TEST_TMP/exchange/07a/prompt.md")" "Fix finding 1."
}
test_resume_refused_while_the_run_lives() {
    setup_project
    FAKE_SLEEP=5 start >/dev/null 2>&1
    out="$(start --resume 2>&1)"; assert_eq "exit 2" "$?" "2"; assert_contains "says so" "$out" "still going"
    { read -r pid; read -r _; } < "$(D)/claude.pid"; kill "$pid" 2>/dev/null; wait_gone "$pid"
}
test_a_run_that_dies_before_init_is_reported() {
    setup_project; echo 'not json' > "$TEST_TMP/stream"
    out="$(start 2>&1)"; assert_eq "exit 2" "$?" "2"; assert_contains "says so" "$out" "ended before its init event"
    assert_eq "no sid" "$(cat "$(D)/sid" 2>/dev/null)" ""
    out="$(start --resume 2>&1)"; assert_eq "nothing to resume: exit 2" "$?" "2"
    assert_contains "says launch without --resume" "$out" "launch it without --resume"
    printf '%s\n' '{"type":"system","subtype":"init","session_id":"99999999-2222-3333-4444-555555555555"}' > "$TEST_TMP/stream"
    out="$(start 2>/dev/null)"; assert_eq "launching again works" "$?" "0"
    assert_eq "new session id" "$out" "99999999-2222-3333-4444-555555555555"
    assert_eq "dead run's stream kept" "$(cat "$(D)/stream.jsonl.prev1")" "not json"
    assert_eq "plain launch form" "$(sed -n '/^--$/,$p' "$TEST_TMP/launcher.args" | sed 1d | head -9 | tr '\n' ' ')" \
        "--claude --project demo --tag 07a --model opus -- "
    out="$(start 2>&1)"; assert_eq "a run that started is still refused" "$?" "2"
}
test_relaunch_refused_while_a_run_without_init_still_lives() {
    setup_project; echo 'not json' > "$TEST_TMP/stream"
    out="$(CLAUDE_INIT_WAIT=1 FAKE_SLEEP=5 start 2>&1)"; assert_eq "first launch: no init yet, exit 0" "$?" "0"
    assert_contains "the run goes on" "$out" "no init event within 1s"
    out="$(start 2>&1)"; assert_eq "relaunch refused while it lives" "$?" "2"; assert_contains "says launched" "$out" "launched already"
    { read -r pid; read -r _; } < "$(D)/claude.pid"; kill "$pid" 2>/dev/null; wait_gone "$pid"
}
test_an_init_event_without_a_uuid_can_be_launched_again() {
    setup_project; echo '{"type":"system","subtype":"init","session_id":"not-a-uuid"}' > "$TEST_TMP/stream"
    start >/dev/null 2>&1; assert_eq "first launch: exit 2" "$?" "2"
    echo "{\"type\":\"system\",\"subtype\":\"init\",\"session_id\":\"$SID\"}" > "$TEST_TMP/stream"
    out="$(start 2>/dev/null)"; assert_eq "launching again works" "$?" "0"; assert_eq "session id" "$out" "$SID"
}
test_a_failed_prompt_write_stops_the_launch() {
    setup_project; mkdir -p "$TEST_TMP/exchange/07a/prompt.md"; chmod 555 "$TEST_TMP/exchange/07a/prompt.md"
    out="$(start 2>&1)"; rc=$?; chmod 755 "$TEST_TMP/exchange/07a/prompt.md"
    assert_eq "exit 2" "$rc" "2"; assert_contains "says so" "$out" "could not write the launch files"
    assert_eq "no run started" "$(ls "$(D)/claude.pid" 2>/dev/null)" ""
}
test_needs_a_claude_sandbox_implementer_and_the_exchange_folder() {
    setup_project
    write_models "$(jq '.roles.implementer = ["go/mimo-v2.6-pro"]' <<<"$MODELS")"
    out="$(start --dry-run 2>&1)"; assert_eq "no claude-sandbox model: exit 2" "$?" "2"; assert_contains "says so" "$out" "names no claude-sandbox"
    out="$(start --dry-run --role implementer=claude-sandbox/sonnet 2>&1)"; assert_eq "per-brief role works" "$?" "0"
    assert_contains "command" "$out" "--model sonnet"
    rm -rf "$TEST_TMP/exchange"
    out="$(start --role implementer=claude-sandbox/sonnet 2>&1)"; assert_eq "no exchange folder: exit 2" "$?" "2"
    assert_contains "says setup" "$out" "re-run setup-agent-user.sh"
}
# The message channel: the launch message is the first stream-json line on the FIFO; claude-send.sh
# adds more; --stop closes the channel and the run reads end-of-input.
SEND="$HARNESS_ROOT/skills/running-briefs/scripts/claude-send.sh"
send() { bash "$SEND" --project demo --tag 07a "$@"; }
test_the_launch_message_goes_through_the_fifo() {
    setup_project
    FAKE_SLEEP=2 start >/dev/null 2>&1; assert_eq "exit 0" "$?" "0"
    f="$TEST_TMP/exchange/07a/input"
    if [ -p "$f" ]; then ok "a FIFO"; else fail "a FIFO"; fi
    assert_eq "readable by the agent, writable only by the owner" "$(stat -c %a "$f")" "644"
    assert_eq "a user message line" "$(jq -r '[.type, .message.role] | join(" ")' "$TEST_TMP/first.message")" "user user"
    assert_contains "the launch message" "$(jq -r .message.content "$TEST_TMP/first.message")" "docs/07a.md"
    assert_eq "recorded once" "$(wc -l < "$(D)/sent.jsonl")" "1"
    assert_eq "recorded text = launch.txt" "$(jq -r .text "$(D)/sent.jsonl")" "$(cat "$(D)/launch.txt")"
    { read -r hp; read -r _; } < "$(D)/input.pid"
    if [ -e "/proc/$hp" ]; then ok "holder runs with the run"; else fail "holder runs with the run"; fi
    { read -r pid; read -r _; } < "$(D)/claude.pid"; wait_gone "$pid"
    for _ in $(seq 80); do [ -e "/proc/$hp" ] || break; sleep 0.1; done
    if [ -e "/proc/$hp" ]; then fail "holder ends with the run"; kill "$hp"; else ok "holder ends with the run"; fi
}
test_send_adds_messages_and_stop_ends_the_run() {
    setup_project
    FAKE_READ_ALL=1 start >/dev/null 2>&1; assert_eq "launch: exit 0" "$?" "0"
    out="$(send --text 'Fix finding 1: "quotes", $(no) `subst`' 2>&1)"; assert_eq "send: exit 0" "$?" "0"
    assert_contains "says which" "$out" "sent message 2 to 07a"
    out="$(send --stop 2>&1)"; assert_eq "stop: exit 0" "$?" "0"; assert_contains "says so" "$out" "closed the message channel"
    { read -r pid; read -r _; } < "$(D)/claude.pid"; wait_gone "$pid"
    if [ -e "/proc/$pid" ]; then fail "the run read end-of-input and ended"; else ok "the run read end-of-input and ended"; fi
    assert_eq "two lines reached the run" "$(wc -l < "$TEST_TMP/all.messages")" "2"
    assert_eq "the follow-up, verbatim" "$(sed -n 2p "$TEST_TMP/all.messages" | jq -r .message.content)" 'Fix finding 1: "quotes", $(no) `subst`'
    assert_eq "both recorded" "$(wc -l < "$(D)/sent.jsonl")" "2"
    if [ -e "$(D)/stopped" ]; then ok "stop recorded"; else fail "stop recorded"; fi
    out="$(send --text again 2>&1)"; assert_eq "after the run: refused" "$?" "2"; assert_contains "says why" "$out" "the run is not going"
}
test_send_refuses_bad_use() {
    setup_project
    out="$(send --text x 2>&1)"; assert_eq "no sandbox-Claude brief: exit 2" "$?" "2"; assert_contains "says why" "$out" "not a sandbox-Claude brief"
    out="$(send 2>&1)"; assert_eq "nothing to send: exit 2" "$?" "2"; assert_contains "says so" "$out" "exactly one of"
    out="$(send --text x --stop 2>&1)"; assert_eq "two at once: exit 2" "$?" "2"
    FAKE_READ_ALL=1 start >/dev/null 2>&1
    out="$(send --text '   ' 2>&1)"; assert_eq "empty: exit 2" "$?" "2"; assert_contains "says so" "$out" "empty"
    big="$(head -c 50000 /dev/zero | tr '\0' x)"
    out="$(send --text "$big" 2>&1)"; assert_eq "too long: exit 2" "$?" "2"; assert_contains "says so" "$out" "the message is too long"
    assert_eq "nothing recorded for it" "$(wc -l < "$(D)/sent.jsonl")" "1"
    assert_eq "the record is the owner's alone" "$(stat -c %a "$(D)/sent.jsonl")" "600"
    send --stop >/dev/null 2>&1
    out="$(send --text late 2>&1)"; assert_eq "channel closed: exit 2" "$?" "2"
    { read -r pid; read -r _; } < "$(D)/claude.pid"; wait_gone "$pid"
}
test_a_write_the_run_does_not_take_marks_the_channel_broken() {
    setup_project
    FAKE_SLEEP=30 start >/dev/null 2>&1; assert_eq "launch: exit 0" "$?" "0"
    # The fake run reads only its first line: wait for that, or a head still reading takes more.
    for _ in $(seq 100); do [ -s "$TEST_TMP/first.message" ] && break; sleep 0.1; done
    if [ -s "$TEST_TMP/first.message" ]; then ok "the fake read its first line"; else fail "the fake read its first line"; fi
    m="$(head -c 40000 /dev/zero | tr '\0' a)"
    CLAUDE_SEND_TIMEOUT=2 send --text "$m" >/dev/null 2>&1; assert_eq "first fits in the pipe" "$?" "0"
    # How many fit depends on the system: a pipe holds 64 KiB, and uutils cat enlarges it to 1 MiB.
    whole=2   # the launch message and the first
    for _ in $(seq 40); do out="$(CLAUDE_SEND_TIMEOUT=2 send --text "$m" 2>&1)"; rc=$?; [ "$rc" -eq 0 ] || break; whole=$((whole + 1)); done
    assert_eq "the run does not read: exit 2 in the end" "$rc" "2"
    assert_contains "says broken" "$out" "marked broken"
    if [ -e "$(D)/broken" ]; then ok "broken recorded"; else fail "broken recorded"; fi
    out="$(send --text small 2>&1)"; assert_eq "nothing more is sent" "$?" "2"; assert_contains "says why" "$out" "channel is broken"
    assert_eq "only what went whole is recorded" "$(wc -l < "$(D)/sent.jsonl")" "$whole"
    send --stop >/dev/null 2>&1
    { read -r pid; read -r _; } < "$(D)/claude.pid"; kill "$pid" 2>/dev/null; wait_gone "$pid"
    # The documented recovery: --stop, then resume. The new run has a new channel.
    printf '%s\n' '{"type":"system","subtype":"init","session_id":"99999999-2222-3333-4444-555555555555"}' > "$TEST_TMP/stream"
    FAKE_READ_ALL=1 start --resume >/dev/null 2>&1; assert_eq "resume after broken: exit 0" "$?" "0"
    if [ -e "$(D)/broken" ]; then fail "the new run's channel is not broken"; else ok "the new run's channel is not broken"; fi
    if [ -e "$(D)/broken.prev1" ]; then ok "the old mark kept with the old run"; else fail "the old mark kept with the old run"; fi
    send --text "after recovery" >/dev/null 2>&1; assert_eq "messages flow again" "$?" "0"
    send --stop >/dev/null 2>&1; { read -r pid; read -r _; } < "$(D)/claude.pid"; wait_gone "$pid"
}
test_a_huge_file_is_refused_before_the_fifo() {
    setup_project
    FAKE_READ_ALL=1 start >/dev/null 2>&1
    head -c 140000 /dev/zero | tr '\0' b > "$TEST_TMP/huge.txt"; printf 'see the notes\n' > "$TEST_TMP/small.txt"
    out="$(send --file "$TEST_TMP/huge.txt" 2>&1)"; assert_eq "huge: exit 2" "$?" "2"; assert_contains "says too long" "$out" "the message is too long"
    send --file "$TEST_TMP/small.txt" >/dev/null 2>&1; assert_eq "small file: exit 0" "$?" "0"
    send --stop >/dev/null 2>&1
    { read -r pid; read -r _; } < "$(D)/claude.pid"; wait_gone "$pid"
    assert_eq "the run got the launch line and the file, no empty line" "$(wc -l < "$TEST_TMP/all.messages")" "2"
    assert_eq "the file's text" "$(sed -n 2p "$TEST_TMP/all.messages" | jq -r .message.content)" "see the notes"
}
test_send_refuses_a_swapped_fifo_and_a_dead_holder() {
    setup_project
    FAKE_SLEEP=15 start >/dev/null 2>&1
    f="$TEST_TMP/exchange/07a/input"; mv "$f" "$f.real"; ln -s "$f.real" "$f"
    out="$(send --text x 2>&1)"; assert_eq "symlink: exit 2" "$?" "2"; assert_contains "says no FIFO" "$out" "no FIFO"
    rm "$f"; mv "$f.real" "$f"
    { read -r hp; read -r _; } < "$(D)/input.pid"; kill "$hp"; for _ in $(seq 30); do [ -e "/proc/$hp" ] || break; sleep 0.1; done
    out="$(send --text x 2>&1)"; assert_eq "holder gone: exit 2" "$?" "2"; assert_contains "says closed" "$out" "channel is closed"
    { read -r pid; read -r _; } < "$(D)/claude.pid"; kill "$pid" 2>/dev/null; wait_gone "$pid"
}
test_a_run_that_dies_before_its_launch_message_is_reported() {
    setup_project; echo 'not json' > "$TEST_TMP/stream"
    # Whether the fake has exited by the time of the send would be a race: hold the launcher where it
    # records the holder (input.pid, just before the send) until the run is gone, for at most 5 s (less than the fake's own 10 s read, so only an early exit ends in time).
    real_mv="$(command -v mv)"
    cat > "$TEST_TMP/bin/mv" <<'XEOF'
#!/usr/bin/env bash
case "${@: -1}" in */input.pid)
    read -r pid < "$(dirname "${@: -1}")/claude.pid"
    for _ in $(seq 100); do [ -e "/proc/$pid" ] || break; sleep 0.05; done; : > "$FAKE_DIR/mv.held" ;;
esac
exec "$REAL_MV" "$@"
XEOF
    chmod +x "$TEST_TMP/bin/mv"
    out="$(REAL_MV="$real_mv" FAKE_EXIT_EARLY=1 start 2>&1)"; assert_eq "exit 2" "$?" "2"
    if [ -e "$TEST_TMP/mv.held" ]; then ok "the launcher was held"; else fail "the launcher was held"; fi
    assert_contains "the message did not arrive" "$out" "the launch message did not reach the run"
    assert_contains "because the run is gone" "$out" "the run is not going"
    assert_contains "and why the run ended" "$out" "the run ended without its launch message"
}
test_a_launch_message_that_cannot_be_sent_ends_the_run() {
    setup_project; echo 'not json' > "$TEST_TMP/stream"
    out="$(CLAUDE_MESSAGE_MAX=10 start 2>&1)"; assert_eq "exit 2" "$?" "2"
    assert_contains "says why" "$out" "the message is too long"
    assert_contains "and that the run ended" "$out" "the run ended without its launch message"
    { read -r pid; read -r _; } < "$(D)/claude.pid"
    assert_eq "it has" "$([ -e "/proc/$pid" ] && ! grep -q ') Z' "/proc/$pid/stat" && echo alive || echo gone)" "gone"
}
# A real run id in the stream means there is a session to resume, though no sid was saved.
test_a_dead_run_with_a_session_id_and_no_sid_is_not_relaunched() {
    setup_project; start >/dev/null 2>&1
    { read -r pid; read -r _; } < "$(D)/claude.pid"; wait_gone "$pid"; rm -f "$(D)/sid"
    out="$(start 2>&1)"; assert_eq "refused" "$?" "2"; assert_contains "says why" "$out" "launched already"
}
test_resume_keeps_the_earlier_runs_messages() {
    setup_project
    FAKE_READ_ALL=1 start >/dev/null 2>&1; send --stop >/dev/null 2>&1
    { read -r pid; read -r _; } < "$(D)/claude.pid"; wait_gone "$pid"
    printf '%s\n' '{"type":"system","subtype":"init","session_id":"99999999-2222-3333-4444-555555555555"}' > "$TEST_TMP/stream"
    FAKE_READ_ALL=1 start --resume >/dev/null 2>&1; assert_eq "resume: exit 0" "$?" "0"
    assert_eq "earlier messages kept" "$(wc -l < "$(D)/sent.jsonl.prev1")" "1"
    assert_eq "new run, its own record" "$(wc -l < "$(D)/sent.jsonl")" "1"
    if [ -e "$(D)/stopped" ]; then fail "stopped cleared for the new run"; else ok "stopped cleared for the new run"; fi
    send --stop >/dev/null 2>&1; { read -r pid; read -r _; } < "$(D)/claude.pid"; wait_gone "$pid"
}
test_a_refused_launch_message_never_leaves_a_run_stuck() {
    setup_project
    out="$(CLAUDE_MESSAGE_MAX=10 FAKE_LATE_OPEN=3 CLAUDE_INIT_WAIT=15 start 2>&1)"; assert_eq "exit 2, never 0" "$?" "2"
    assert_contains "says the message did not arrive" "$out" "the launch message did not reach the run"
    assert_not_contains "never says the run goes on" "$out" "the run goes on"
    { read -r pid; read -r _; } < "$(D)/claude.pid"
    if [ -e "/proc/$pid" ]; then fail "the late-opening run reached end-of-input and ended"; kill "$pid"; else ok "the late-opening run reached end-of-input and ended"; fi
    assert_eq "it read nothing" "$(wc -c < "$TEST_TMP/all.messages")" "0"
}

test_the_brief_detail_level_is_checked() {
    setup_project; g -C "$HOME/repo" switch -q brief/07a; printf '# Brief\nDetail: light\n' > "$HOME/repo/docs/07a.md"
    g -C "$HOME/repo" commit -q -am light; g -C "$HOME/repo" switch -q main
    out="$(start --dry-run 2>&1)"; assert_eq "refused" "$?" "2"
    assert_contains "says why" "$out" "the brief is light but claude-sandbox/opus needs full"
    out="$(start --dry-run --force 2>&1)"; assert_eq "forced" "$?" "0"
    write_models "$(jq '.brief_detail = {"claude-sandbox/opus": "light"}' <<<"$MODELS")"
    out="$(start --dry-run 2>&1)"; assert_eq "a light implementer" "$?" "0"
    assert_not_contains "no warning" "$out" "chargehand: warning:"
    write_models "$MODELS"
    start --force >/dev/null 2>&1; assert_eq "launched" "$?" "0"
    { read -r pid; read -r _; } < "$(D)/claude.pid"; wait_gone "$pid"     # --resume refuses a live run
    out="$(start --resume 2>&1)"; assert_eq "resume checks again" "$?" "2"
    assert_contains "says why" "$out" "claude-sandbox/opus needs full"
}
run_tests
