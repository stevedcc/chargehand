. "$(dirname "$0")/lib.sh"
# The launcher's --claude form and its Claude self-test lines. bwrap is faked on PATH (it records
# its arguments, then runs the command after "--" with the --setenv values, no isolation), and so
# is claude (it records its arguments and stdin and prints an init event). Claude Code's paths are
# set in config.json to folders under $TEST_TMP: the launcher would otherwise create and chmod the
# running user's real ~/.claude. The self-test cases use the real bwrap, as test_sandbox.sh does.
SCRIPT="$HARNESS_ROOT/skills/setting-up-agent-sandbox/scripts/sandbox.sh"
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
podman_ok() { [ -S "/run/user/$(id -u)/podman/podman.sock" ]; }
REAL_HOME="$(getent passwd "$(id -un)" | cut -d: -f6)"
NAME="harness-claude-$$"

fake_bwrap() {
    mkdir -p "$TEST_TMP/fakebin"
    cat > "$TEST_TMP/fakebin/bwrap" <<'XEOF'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$FAKE_DIR/bwrap.args"
# Record only: the command after "--" is never run (a serve-mode run would start a real, unconfined
# opencode server on the runner's own config).
[ -z "${FAKE_BWRAP_NOEXEC:-}" ] || exit 0
while [ $# -gt 0 ]; do
    case "$1" in
        --) shift; break ;;
        --setenv) export "$2=$3"; shift 3 ;;
        --chdir) cd "$2"; shift 2 ;;
        --ro-bind|--bind|--symlink) shift 3 ;;
        --proc|--dev|--tmpfs|--dir) shift 2 ;;
        *) shift ;;
    esac
done
exec "$@"
XEOF
    chmod +x "$TEST_TMP/fakebin/bwrap"
}
# claude_install [LOGGED_IN]: a fake Claude Code under $TEST_TMP, installed like the native installer
# (a versions folder, a bin symlink), with its state folder and config file.
claude_install() {
    mkdir -p "$TEST_TMP/cinst/versions" "$TEST_TMP/cbin" "$TEST_TMP/cstate"
    cat > "$TEST_TMP/cinst/versions/9.9.9" <<XEOF
#!/usr/bin/env bash
case "\$1" in
    --version) echo "9.9.9 (Claude Code)"; exit 0 ;;
    auth) printf '{\n  "loggedIn": ${1:-true}\n}\n'; [ "${1:-true}" = true ]; exit ;;
esac
printf '%s\n' "\$@" > "\$FAKE_DIR/claude.args"
cat > "\$FAKE_DIR/claude.stdin"
pwd > "\$FAKE_DIR/claude.pwd"
env > "\$FAKE_DIR/claude.env"
echo '{"type":"system","subtype":"init","session_id":"11111111-2222-3333-4444-555555555555"}'
XEOF
    chmod +x "$TEST_TMP/cinst/versions/9.9.9"
    ln -s "$TEST_TMP/cinst/versions/9.9.9" "$TEST_TMP/cbin/claude"
    echo '{}' > "$TEST_TMP/cstate.json"
}
claude_config() {
    write_config "{\"agent_user\": \"x\", \"claude_code\": {\"bin\": \"$TEST_TMP/cbin/claude\", \"install_dir\": \"$TEST_TMP/cinst\",
      \"config_dir\": \"$TEST_TMP/cstate\", \"config_file\": \"$TEST_TMP/cstate.json\"}}"
}
# A clone whose origin (the mirror) has main and brief/<tag>, an exchange folder with the launch
# files, and the project's env file. $1: extra project JSON.
claude_project() {
    git init -q -b main "$TEST_TMP/src"; git -C "$TEST_TMP/src" commit -q --allow-empty -m base
    git -C "$TEST_TMP/src" switch -q -c brief/07a; git -C "$TEST_TMP/src" commit -q --allow-empty -m "brief 07a"
    git clone -q --bare "$TEST_TMP/src" "$TEST_TMP/mirror.git"
    git clone -q -b main "$TEST_TMP/mirror.git" "$TEST_TMP/clone"
    mkdir -p "$TEST_TMP/x/07a" "$TEST_TMP/etc"
    echo 'the rules' > "$TEST_TMP/x/07a/system.md"; mkfifo -m 0644 "$TEST_TMP/x/07a/input"
    write_project "$NAME" "{\"agent_clone\": \"$TEST_TMP/clone\", \"mirror\": \"$TEST_TMP/mirror.git\", \"target_branch\": \"main\",
      \"exchange\": \"$TEST_TMP/x\"${1:+, $1}}"
    ( . "$HARNESS_ROOT/scripts/lib/harness.sh"; . "$HARNESS_ROOT/scripts/lib/render.sh"
      render_env "$HARNESS_CONFIG_DIR/projects/$NAME.json" "$NAME" ) > "$TEST_TMP/etc/$NAME.env"
    chmod 644 "$TEST_TMP/etc/$NAME.env"
}
launch() { FAKE_DIR="$TEST_TMP" PATH="$TEST_TMP/fakebin:$PATH" CHARGEHAND_ETC="$TEST_TMP/etc" bash "$SCRIPT" "$@"; }
# feed [LINE]: a writer that puts one message line into the FIFO and closes it (end of input), as
# the owner's holder and claude-send.sh do; bounded, so a launch that never opens the FIFO leaves
# nothing behind.
FEED_LINE='{"type":"user","message":{"role":"user","content":"the prompt; $(touch /tmp/pwned) `x`"}}'
feed() { ( timeout 20 bash -c 'printf "%s\n" "$1" > "$2"' _ "${1:-$FEED_LINE}" "$TEST_TMP/x/07a/input" ) & }
# rmdir: only when this run left the folder empty (a real run's locks keep it).
after_each() { rm -f "$REAL_HOME/.local/state/chargehand-claude/$NAME".*.lock; rmdir "$REAL_HOME/.local/state/chargehand-claude" 2>/dev/null || true; }
# args_have A B C: the recorded bwrap arguments hold A, B, C on consecutive lines.
args_have() {
    local sep=$'\x1f'
    grep -qF -- "$sep$(IFS="$sep"; echo "$*")$sep" <<<"$sep$(paste -sd "$sep" "$TEST_TMP/bwrap.args")$sep"
}

test_claude_run_arguments_binds_and_worktree() {
    podman_ok || { echo "  skip  no podman socket"; return; }
    fake_bwrap; claude_install; claude_config; claude_project
    feed; out="$(launch --claude --project "$NAME" --tag 07a --model opus 2>&1)"
    assert_eq "exit 0" "$?" "0"
    assert_contains "stream on stdout" "$out" '"subtype":"init"'
    assert_eq "claude's arguments" "$(tr '\n' ' ' < "$TEST_TMP/claude.args")" \
        "-p --verbose --input-format stream-json --output-format stream-json --dangerously-skip-permissions --strict-mcp-config --mcp-config {\"mcpServers\":{}} --model opus --append-system-prompt-file $TEST_TMP/x/07a/system.md "
    assert_eq "message line from the FIFO on stdin, verbatim" "$(cat "$TEST_TMP/claude.stdin")" "$FEED_LINE"
    assert_eq "runs in the brief's worktree" "$(cat "$TEST_TMP/claude.pwd")" "$TEST_TMP/clone/.worktrees/07a"
    assert_eq "worktree on brief/07a" "$(git -C "$TEST_TMP/clone/.worktrees/07a" branch --show-current)" "brief/07a"
    assert_eq "from origin/brief/07a" "$(git -C "$TEST_TMP/clone/.worktrees/07a" log -1 --format=%s)" "brief 07a"
    if args_have --ro-bind "$TEST_TMP/cinst" "$TEST_TMP/cinst"; then ok "install read-only"; else fail "install read-only"; fi
    if args_have --ro-bind "$TEST_TMP/cbin/claude" "$TEST_TMP/cbin/claude"; then ok "binary read-only"; else fail "binary read-only"; fi
    if args_have --bind "$TEST_TMP/cstate" "$TEST_TMP/cstate"; then ok "state read-write"; else fail "state read-write"; fi
    if args_have --bind "$TEST_TMP/cstate.json" "$TEST_TMP/cstate.json"; then ok "config file read-write"; else fail "config file read-write"; fi
    if args_have --ro-bind "$TEST_TMP/x/07a" "$TEST_TMP/x/07a"; then ok "exchange folder read-only"; else fail "exchange folder read-only"; fi
    if args_have --setenv DISABLE_AUTOUPDATER 1; then ok "no auto-update"; else fail "no auto-update"; fi
    if args_have --setenv CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC 1; then ok "no non-essential traffic"; else fail "no non-essential traffic"; fi
    assert_not_contains "no other home bound" "$(grep -x -- "$REAL_HOME/.claude" "$TEST_TMP/bwrap.args")" ".claude"
    assert_eq "the prompt text is never an argument" "$(grep -c 'the prompt' "$TEST_TMP/bwrap.args")" "0"
}
test_claude_resume_continues_the_session_in_the_existing_worktree() {
    podman_ok || { echo "  skip  no podman socket"; return; }
    fake_bwrap; claude_install; claude_config; claude_project
    out="$(launch --claude --project "$NAME" --tag 07a --model sonnet --resume 11111111-2222-3333-4444-555555555555 2>&1)"
    assert_eq "no worktree yet: exit 2" "$?" "2"; assert_contains "says so" "$out" "no worktree"
    feed; launch --claude --project "$NAME" --tag 07a --model opus >/dev/null 2>&1
    feed; launch --claude --project "$NAME" --tag 07a --model sonnet --resume 11111111-2222-3333-4444-555555555555 >/dev/null 2>&1
    assert_eq "exit 0" "$?" "0"
    assert_contains "resume passed" "$(tr '\n' ' ' < "$TEST_TMP/claude.args")" "--model sonnet --append-system-prompt-file $TEST_TMP/x/07a/system.md --resume 11111111-2222-3333-4444-555555555555"
}
test_claude_form_is_exact() {
    claude_install; claude_config; claude_project
    for bad in "--claude --project $NAME --tag 07a" "--claude --project $NAME --tag 07a --model opus extra" \
               "--claude --project $NAME --tag ../x --model opus" "--claude --project $NAME --tag 07a --model op;us" \
               "--claude --project $NAME --tag 07a --model opus --resume not-a-uuid" \
               "--claude --project $NAME --tag 07a --model opus --session 11111111-2222-3333-4444-555555555555" \
               "--claude --tag 07a --project $NAME --model opus"; do
        # shellcheck disable=SC2086
        out="$(launch $bad 2>&1)"; assert_eq "refused: $bad" "$?" "2"
    done
    assert_contains "usage" "$out" "Usage:"
}
test_claude_needs_the_engine_enabled_and_the_launch_files() {
    podman_ok || { echo "  skip  no podman socket"; return; }
    fake_bwrap; claude_install; write_config '{"agent_user": "x"}'; claude_project
    out="$(launch --claude --project "$NAME" --tag 07a --model opus 2>&1)"
    assert_eq "not enabled: exit 2" "$?" "2"; assert_contains "says so" "$out" "not enabled"
    claude_config; claude_project 2>/dev/null; rm "$TEST_TMP/x/07a/system.md"
    out="$(launch --claude --project "$NAME" --tag 07a --model opus 2>&1)"
    assert_eq "no system.md: exit 2" "$?" "2"; assert_contains "names it" "$out" "system.md"
    echo 'the rules' > "$TEST_TMP/x/07a/system.md"; rm -f "$TEST_TMP/x/07a/input"
    out="$(launch --claude --project "$NAME" --tag 07a --model opus 2>&1)"
    assert_eq "no FIFO: exit 2" "$?" "2"; assert_contains "names it" "$out" "no FIFO $TEST_TMP/x/07a/input"
    echo 'not a fifo' > "$TEST_TMP/x/07a/input"
    out="$(launch --claude --project "$NAME" --tag 07a --model opus 2>&1)"; assert_eq "a plain file: exit 2" "$?" "2"
    rm "$TEST_TMP/x/07a/input"; mkfifo "$TEST_TMP/elsewhere"; ln -s "$TEST_TMP/elsewhere" "$TEST_TMP/x/07a/input"
    out="$(launch --claude --project "$NAME" --tag 07a --model opus 2>&1)"; assert_eq "a symlink to a FIFO: exit 2" "$?" "2"
    rm "$TEST_TMP/x/07a/input"; mkfifo -m 0666 "$TEST_TMP/x/07a/input"; chmod 0666 "$TEST_TMP/x/07a/input"
    out="$(launch --claude --project "$NAME" --tag 07a --model opus 2>&1)"; assert_eq "writable by others: exit 2" "$?" "2"
    assert_contains "says so" "$out" "writable by group or others"
}
test_serve_never_gets_claudes_files() {
    fake_bwrap; claude_install; claude_config; claude_project
    OPENCODE_SERVER_PASSWORD=x FAKE_BWRAP_NOEXEC=1 FAKE_DIR="$TEST_TMP" PATH="$TEST_TMP/fakebin:$PATH" CHARGEHAND_ETC="$TEST_TMP/etc" \
        CHARGEHAND_LEGACY_TMP="$TEST_TMP/legacy" timeout 10 bash "$SCRIPT" </dev/null >/dev/null 2>&1
    if [ ! -f "$TEST_TMP/bwrap.args" ]; then echo "  skip  serve did not reach bwrap here (no podman socket)"; return; fi
    assert_eq "no Claude state, install or exchange in the OpenCode server's sandbox" \
        "$(grep -cE "^$TEST_TMP/(cstate|cinst|cbin|x)" "$TEST_TMP/bwrap.args")" "0"
    assert_eq "no Claude environment either" "$(grep -c DISABLE_AUTOUPDATER "$TEST_TMP/bwrap.args")" "0"
}
test_selftest_claude_lines() {
    command -v bwrap >/dev/null || { echo "  skip  bubblewrap not installed"; return; }
    podman_ok || { echo "  skip  no podman socket"; return; }
    claude_install; claude_config; claude_project
    mkdir -p "$TEST_TMP/share"; echo rules > "$TEST_TMP/share/rules.md"
    out="$(CHARGEHAND_ETC="$TEST_TMP/etc" CHARGEHAND_SHARE="$TEST_TMP/share" bash "$SCRIPT" --selftest --project "$NAME" 2>&1)"
    assert_contains "section" "$out" "Claude Code:"
    assert_contains "binary" "$out" "ok    claude binary"
    assert_contains "logged in" "$out" "ok    claude logged in"
    rm "$TEST_TMP/cinst/versions/9.9.9" "$TEST_TMP/cbin/claude"; claude_install false
    out="$(CHARGEHAND_ETC="$TEST_TMP/etc" CHARGEHAND_SHARE="$TEST_TMP/share" bash "$SCRIPT" --selftest --project "$NAME" 2>&1)"
    assert_contains "logged out is a FAIL" "$out" "FAIL  claude logged in"
    write_config '{"agent_user": "x"}'; claude_project 2>/dev/null
    out="$(CHARGEHAND_ETC="$TEST_TMP/etc" CHARGEHAND_SHARE="$TEST_TMP/share" bash "$SCRIPT" --selftest --project "$NAME" 2>&1)"
    assert_not_contains "no Claude lines when not enabled" "$out" "claude"
}
# Without this a "serve" test would exec a real opencode server (the fake bwrap must stop first).
test_the_serve_test_never_reaches_a_real_server() {
    assert_contains "the fake bwrap can stop early" "$(cat "$0")" '[ -z "${FAKE_BWRAP_NOEXEC:-}" ] || exit 0'
    # A serve run is the launcher with a server password and no mode argument.
    local served; served="$(grep -E '^ *OPENCODE_SERVER_PASSWORD=' "$0")"
    assert_eq "there is a serve test" "$([ -n "$served" ] && echo yes)" "yes"
    assert_eq "and every one stops it early" "$(grep -vc 'FAKE_BWRAP_NOEXEC=1' <<<"$served")" "0"
}
run_tests
