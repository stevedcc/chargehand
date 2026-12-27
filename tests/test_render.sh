. "$(dirname "$0")/lib.sh"
. "$HARNESS_ROOT/scripts/lib/harness.sh"
. "$HARNESS_ROOT/scripts/lib/render.sh"

test_rules_with_and_without_tools() {
    write_config '{"forbidden_tools": ["kubectl", "tswap"]}'
    out="$(render_rules "$HARNESS_ROOT/implementer/rules.md")"
    assert_contains "listed" "$out" '`sudo`, `kubectl`, `tswap`;'
    assert_not_contains "placeholder gone" "$out" "{{FORBIDDEN_TOOLS}}"
    write_config '{}'
    assert_contains "sudo alone" "$(render_rules "$HARNESS_ROOT/implementer/rules.md")" '`sudo`;'
}
test_rules_name_no_test_runner() {
    assert_eq "no test-runner anywhere in the rules or agents" "$(grep -rn 'test-runner' "$HARNESS_ROOT/implementer" | wc -l)" "0"
    assert_contains "launch message and rules disagree: stop" "$(cat "$HARNESS_ROOT/implementer/rules.md")" \
        "Where this file and your launch message disagree, stop and report; neither overrides the other."
}
test_permissions_deny_every_way_to_move_a_commit_or_branch() {
    # Pattern semantics are unverified against a real OpenCode server: this checks the list only.
    perms="$HARNESS_ROOT/skills/running-briefs/permissions.json"
    for p in 'git commit --amend*' 'git commit* --amend*' 'git reset*' \
             'git branch -f*' 'git branch --force*' 'git update-ref*' 'git checkout -B*' 'git switch -C*' \
             'git clean*' 'git stash drop*' 'git stash clear*'; do
        assert_eq "denied: $p" "$(jq -r --arg r "$p" '[.[] | select(.action == "shell" and .effect == "deny" and .resource == $r)] | length' "$perms")" "1"
    done
    assert_eq "no narrower reset rule left beside git reset*" "$(jq -r '[.[] | select(.resource | startswith("git reset "))] | length' "$perms")" "0"
    assert_contains "rules point to git restore --staged" "$(cat "$HARNESS_ROOT/implementer/rules.md")" 'git restore --staged <file>' 
}
test_volume_flags_glued_to_their_path_are_denied() {
    # Unverified against a real server's matcher: the list is checked, not the matching.
    perms="$HARNESS_ROOT/skills/running-briefs/permissions.json"
    for t in docker podman; do for f in '-v/' '-v.'; do
        assert_eq "denied: $t run --rm *$f*" "$(jq -r --arg r "$t run --rm *$f*" '[.[] | select(.action == "shell" and .effect == "deny" and .resource == $r)] | length' "$perms")" "1"
    done; done
}
test_git_remote_is_denied_only_in_its_mutating_forms() {
    perms="$HARNESS_ROOT/skills/running-briefs/permissions.json"
    assert_eq "no blanket git remote deny" "$(jq -r '[.[] | select(.resource == "git remote*")] | length' "$perms")" "0"
    for f in add set-url remove rm rename prune set-head set-branches; do
        assert_eq "denied: git remote $f" "$(jq -r --arg r "git remote $f*" '[.[] | select(.action == "shell" and .effect == "deny" and .resource == $r)] | length' "$perms")" "1"
    done
}
test_rules_describe_the_orchestrators_verification_as_the_sandbox_does() {
    out="$(tr '\n' ' ' < "$HARNESS_ROOT/implementer/rules.md" | sed 's/  */ /g')"
    assert_contains "clean checkout in the sandbox" "$out" "a clean checkout built and tested in the sandbox as a different user, plus reading the diff"
    assert_not_contains "no orchestrator running tests" "$out" "runs tests, probes the live stack"
}
test_rules_say_never_move_a_commit_once() {
    out="$(tr '\n' ' ' < "$HARNESS_ROOT/implementer/rules.md" | sed 's/  */ /g')"   # wrapped lines
    assert_contains "one rule" "$out" "never amend, reset, squash, rebase or otherwise move a commit or branch once made; fixes are new commits"
    assert_not_contains "no exception" "$out" "you didn't just make"
}
test_rules_path_is_filled_in_for_subagents() {
    write_config '{}'
    out="$(render_rules "$HARNESS_ROOT/implementer/rules.md" /usr/local/share/chargehand/rules.md)"
    assert_contains "path given to subagents" "$(tr '\n' ' ' <<<"$out" | sed 's/  */ /g')" "gets the path of this rules file, \`/usr/local/share/chargehand/rules.md\`"
    assert_not_contains "placeholder gone" "$out" "{{RULES_FILE}}"
    assert_contains "default path" "$(render_rules "$HARNESS_ROOT/implementer/rules.md")" "\`/usr/local/share/chargehand/rules.md\`"
}
test_launch_rules_live_in_rules_md_and_the_messages_only_point_at_them() {
    rules="$(tr '\n' ' ' < "$HARNESS_ROOT/implementer/rules.md" | sed 's/  */ /g')"
    assert_contains "no re-grading" "$rules" "Never downgrade, re-grade or \"accept as limitation\""
    assert_contains "no way to record it away" "$rules" "or stop and report it with evidence; the orchestrator decides"
    assert_not_contains "no 'record why not'" "$rules" "record why not"
    assert_contains "verbatim claims" "$rules" "quote totals verbatim"
    assert_contains "no report files" "$rules" "never as files in the repository"
    for f in launch resume; do
        m="$(cat "$HARNESS_ROOT/skills/running-briefs/$f.md")"
        assert_contains "$f points at the rules" "$m" "harness rules in your instructions"
        assert_not_contains "$f carries no re-grading rule" "$m" "re-grade"
        assert_not_contains "$f carries no amend rule" "$m" "amend"
    done
}
test_rules_name_no_project() {
    out="$(grep -niE 'newblog|crawford|blog-framework|dotnet|tswap|kubectl|helm|mimo|kimi|glm|deepseek' "$HARNESS_ROOT/implementer/rules.md" "$HARNESS_ROOT/implementer/agents/"*.md)"
    assert_eq "no project, tool or model names" "$out" ""
}
test_opencode_config_keeps_existing_keys() {
    echo '{"plugins": ["superpowers@git+https://example/sp.git"], "instructions": ["/x.md"]}' > "$TEST_TMP/oc.json"
    out="$(render_opencode_config "$TEST_TMP/oc.json" /usr/local/share/chargehand go/mimo-v2.6-flash)"
    assert_eq "plugins kept" "$(jq -c .plugins <<<"$out")" '["superpowers@git+https://example/sp.git"]'
    assert_eq "rules added once" "$(jq -c .instructions <<<"$out")" '["/x.md","/usr/local/share/chargehand/rules.md"]'
    again="$(echo "$out" > "$TEST_TMP/oc2.json"; render_opencode_config "$TEST_TMP/oc2.json" /usr/local/share/chargehand go/mimo-v2.6-flash)"
    assert_eq "idempotent" "$(jq -c .instructions <<<"$again")" '["/x.md","/usr/local/share/chargehand/rules.md"]'
    assert_eq "no test-runner subagent" "$(jq -c '.agents | has("test-runner")' <<<"$out")" "false"
    assert_eq "pattern-applier pinned" "$(jq -r '.agents["pattern-applier"].model' <<<"$out")" "go/mimo-v2.6-flash"
    assert_contains "prompt inlined" "$(jq -r '.agents["pattern-applier"].system' <<<"$out")" "You apply a known pattern"
}
test_opencode_config_drops_an_old_test_runner() {
    echo '{"agents": {"test-runner": {"model": "x"}, "mine": {"model": "y"}}}' > "$TEST_TMP/oc.json"
    out="$(render_opencode_config "$TEST_TMP/oc.json" /s go/m-1)"
    assert_eq "old test-runner removed, own agent kept" "$(jq -c '.agents | keys' <<<"$out")" '["mine","pattern-applier"]'
}
test_owner_config_is_copied_without_secrets() {
    cat > "$TEST_TMP/owner.json" <<'J'
{"apiKey": "top-secret-0", "keybinds": {"x": "y"}, "theme": "dark",
 "provider": {"openai": {"options": {"apiKey": "sk-live-1", "baseURL": "https://api.example", "timeout": 5},
                         "models": {"m": {"limit": {"output": 4096}}}},
              "other": {"options": {"headers": {"x-api-key": "k-2", "Accept": "json"}, "accessToken": "t-3", "clientSecret": "s-4", "password": "p-5"}}}}
J
    out="$(strip_provider_secrets "$TEST_TMP/owner.json" 2>"$TEST_TMP/dropped")"
    assert_eq "secrets gone, the rest kept" "$(jq -c . <<<"$out")" \
        '{"keybinds":{"x":"y"},"theme":"dark","provider":{"openai":{"options":{"baseURL":"https://api.example","timeout":5},"models":{"m":{"limit":{"output":4096}}}},"other":{"options":{"headers":{"Accept":"json"}}}}}'
    dropped="$(cat "$TEST_TMP/dropped")"
    assert_contains "top-level apiKey named" "$dropped" "apiKey"
    assert_contains "nested path named" "$dropped" "provider.openai.options.apiKey"
    assert_contains "header key named" "$dropped" "provider.other.options.headers.x-api-key"
    assert_contains "password named" "$dropped" "provider.other.options.password"
    for v in sk-live-1 k-2 t-3 s-4 p-5 top-secret-0; do assert_not_contains "value $v never printed" "$dropped" "$v"; done
}
test_owner_config_mcp_credentials_are_dropped_everywhere() {
    cat > "$TEST_TMP/owner.json" <<'J'
{"keybinds": {"auth_token": "ctrl+t"}, "theme": "dark", "note": "Bearer abc-77",
 "mcp": {"remote": {"type": "remote", "url": "https://mcp.example/sse", "headers": {"Authorization": "Bearer mcp-secret-1", "X-Team": "blue"}},
         "local": {"type": "local", "command": ["srv"], "environment": {"GITHUB_PAT": "ghp-env-2", "LOG": "debug"}}},
 "tools": {"x": {"Cookie": "sid=cook-3", "basic": "Basic dXNlcjpwdw==", "name": "keep"}}}
J
    out="$(strip_provider_secrets "$TEST_TMP/owner.json" 2>"$TEST_TMP/dropped")"
    assert_eq "credentials gone, the rest kept" "$(jq -c . <<<"$out")" \
        '{"keybinds":{"auth_token":"ctrl+t"},"theme":"dark","mcp":{"remote":{"type":"remote","url":"https://mcp.example/sse","headers":{}},"local":{"type":"local","command":["srv"],"environment":{}}},"tools":{"x":{"name":"keep"}}}'
    dropped="$(cat "$TEST_TMP/dropped")"
    assert_contains "MCP Authorization header named" "$dropped" "mcp.remote.headers.Authorization"
    assert_contains "MCP env named" "$dropped" "mcp.local.environment.GITHUB_PAT"
    assert_contains "bearer value under a harmless key named" "$dropped" "note"
    for v in mcp-secret-1 blue ghp-env-2 debug cook-3 dXNlcjpwdw abc-77; do assert_not_contains "value $v never printed" "$dropped" "$v"; done
}
test_owner_config_without_secrets_prints_nothing() {
    echo '{"provider": {"x": {"options": {"baseURL": "u"}}}}' > "$TEST_TMP/owner.json"
    assert_eq "nothing dropped" "$(strip_provider_secrets "$TEST_TMP/owner.json" 2>&1 >/dev/null)" ""
}
test_opencode_config_from_nothing() {
    out="$(render_opencode_config /nonexistent /s go/m-1)"
    assert_eq "fresh" "$(jq -c .instructions <<<"$out")" '["/s/rules.md"]'
}
test_env_round_trips_through_bash() {
    write_project demo '{"agent_clone": "/srv/agents/demo", "mirror": "/srv/agents/upstream/demo.git",
      "target_branch": "main", "test_filter": "Passed!|Failed!|^\\s+Failed \\S+ \\[|Error Message",
      "verify_tests": ["dotnet test a --no-build", "dotnet test b --no-build"],
      "e2e_command": "dev/run-e2e.sh --instances {N} --first-instance {K}", "e2e_stop": "./stop.sh --instance {I}",
      "toolchain": {"ro": ["/opt/sdk", "~/.cache/pw"], "rw": ["~/.nuget"]},
      "sandbox_env": {"SDK_ROOT": "/opt/sdk"}, "selftest_extra": [{"name": "sdk", "cmd": "sdk --version | grep -q ^10"}]}'
    render_env "$HARNESS_CONFIG_DIR/projects/demo.json" demo > "$TEST_TMP/demo.env"
    ( . "$TEST_TMP/demo.env"
      assert_eq "filter survives quoting" "$TEST_FILTER" 'Passed!|Failed!|^\s+Failed \S+ \[|Error Message'
      assert_eq "tests one per line" "$(wc -l <<<"$VERIFY_TESTS")" "2"
      assert_eq "defaults" "$E2E_VERIFY_FIRST/$E2E_INSTANCES" "21/3"
      assert_eq "toolchain ~ kept for the agent's home" "$TOOLCHAIN_RO" $'/opt/sdk\n~/.cache/pw'
      assert_eq "selftest line" "$SELFTEST_EXTRA" $'sdk\tsdk --version | grep -q ^10'
      [ "$FAILS" -eq 0 ] ) || FAILS=$((FAILS + 1))
}
test_env_requires_core_keys() {
    write_project demo '{"agent_clone": "/x"}'
    out="$( (render_env "$HARNESS_CONFIG_DIR/projects/demo.json" demo) 2>&1 )"
    assert_eq "exit 2" "$?" "2"; assert_contains "names key" "$out" '"mirror"'
}
test_sudoers() {
    out="$(render_sudoers alice opencode /usr/local/bin/chargehand-sandbox demo other)"
    assert_contains "env kept" "$out" 'Defaults!/usr/local/bin/chargehand-sandbox env_keep += "OPENCODE_SERVER_PASSWORD"'
    assert_contains "serve" "$out" 'alice ALL=(opencode) NOPASSWD: /usr/local/bin/chargehand-sandbox ""'
    assert_contains "selftest per project" "$out" '/usr/local/bin/chargehand-sandbox --selftest --project other'
    assert_contains "verify per project" "$out" '/usr/local/bin/chargehand-sandbox --verify --project demo *'
    assert_contains "clean-tmp, in its two fixed forms only" "$out" '/usr/local/bin/chargehand-sandbox --clean-tmp, /usr/local/bin/chargehand-sandbox --clean-tmp --dry-run'
    assert_not_contains "never with a wildcard" "$out" '--clean-tmp *'
}
test_opencode_config_adds_superpowers() {
    local pinned="superpowers@git+https://github.com/obra/superpowers.git#$SUPERPOWERS_VERSION"
    out="$(render_opencode_config /nonexistent /s go/m-1)"
    assert_eq "added when missing, pinned" "$(jq -c .plugins <<<"$out")" "[\"$pinned\"]"
    echo '{"plugins": ["other-plugin"]}' > "$TEST_TMP/oc.json"
    out="$(render_opencode_config "$TEST_TMP/oc.json" /s go/m-1)"
    assert_eq "appended to others, pinned" "$(jq -c .plugins <<<"$out")" "[\"other-plugin\",\"$pinned\"]"
    echo '{"plugins": ["superpowers@git+https://example/fork.git"]}' > "$TEST_TMP/oc.json"
    out="$(render_opencode_config "$TEST_TMP/oc.json" /s go/m-1)"
    assert_eq "an existing superpowers entry is kept, not doubled" "$(jq -c .plugins <<<"$out")" '["superpowers@git+https://example/fork.git"]'
    out="$(render_opencode_config /nonexistent /s go/m-1 no)"
    assert_eq "opt-out" "$(jq -c '.plugins // []' <<<"$out")" '[]'
}
test_opencode_config_object_plugin_entries() {
    local pinned="superpowers@git+https://github.com/obra/superpowers.git#$SUPERPOWERS_VERSION"
    echo '{"plugins": [{"package": "@acme/opencode-plugin", "options": {"x": 1}}]}' > "$TEST_TMP/oc.json"
    out="$(render_opencode_config "$TEST_TMP/oc.json" /s go/m-1)"
    assert_eq "an object entry is kept and the pin added" "$(jq -c .plugins <<<"$out")" "[{\"package\":\"@acme/opencode-plugin\",\"options\":{\"x\":1}},\"$pinned\"]"
    echo '{"plugins": [{"package": "superpowers@git+https://github.com/obra/superpowers.git", "options": {}}]}' > "$TEST_TMP/oc.json"
    out="$(render_opencode_config "$TEST_TMP/oc.json" /s go/m-1)"
    assert_eq "an object entry naming superpowers counts as present (left alone)" "$(jq -c .plugins <<<"$out")" '[{"package":"superpowers@git+https://github.com/obra/superpowers.git","options":{}}]'
}
test_opencode_config_other_official_forms() {
    local pinned="superpowers@git+https://github.com/obra/superpowers.git#$SUPERPOWERS_VERSION"
    for form in "github:obra/superpowers" "git+ssh://git@github.com/obra/superpowers.git#v6.4.2" "git+https://github.com/obra/superpowers.git"; do
        printf '{"plugins": ["%s"]}' "$form" > "$TEST_TMP/oc.json"
        out="$(render_opencode_config "$TEST_TMP/oc.json" /s go/m-1)"
        assert_eq "official form '$form' moves to the pin" "$(jq -c .plugins <<<"$out")" "[\"$pinned\"]"
    done
}
test_opencode_config_lookalike_hosts_are_not_official() {
    for form in "superpowers@git+https://notgithub.com/obra/superpowers.git" "mygithub:obra/superpowers"; do
        printf '{"plugins": ["%s"]}' "$form" > "$TEST_TMP/oc.json"
        out="$(render_opencode_config "$TEST_TMP/oc.json" /s go/m-1)"
        assert_eq "look-alike '$form' is kept, not repinned" "$(jq -c .plugins <<<"$out")" "[\"$form\"]"
    done
}
test_renovate_regex_tracks_the_pin() {
    local rx
    rx="$(jq -r '.customManagers[0].matchStrings[0]' "$HARNESS_ROOT/renovate.json")"
    assert_eq "renovate captures the pin" \
        "$(jq -rn --arg rx "$rx" --rawfile s "$HARNESS_ROOT/scripts/lib/render.sh" '$s | capture($rx) | "\(.datasource) \(.depName) \(.currentValue)"')" \
        "github-tags obra/superpowers $SUPERPOWERS_VERSION"
    assert_eq "renovate scans render.sh" "$(jq -r '.customManagers[0].managerFilePatterns[0]' "$HARNESS_ROOT/renovate.json")" '/^scripts/lib/render\.sh$/'
}
test_opencode_config_pins_official_superpowers() {
    local pinned="superpowers@git+https://github.com/obra/superpowers.git#$SUPERPOWERS_VERSION"
    assert_eq "the pin is a release tag" "$(grep -cEx 'v[0-9]+\.[0-9]+\.[0-9]+' <<<"$SUPERPOWERS_VERSION")" 1
    echo '{"plugins": ["other-plugin", "superpowers@git+https://github.com/obra/superpowers.git"]}' > "$TEST_TMP/oc.json"
    out="$(render_opencode_config "$TEST_TMP/oc.json" /s go/m-1)"
    assert_eq "an unpinned official entry is replaced in place" "$(jq -c .plugins <<<"$out")" "[\"other-plugin\",\"$pinned\"]"
    echo '{"plugins": ["superpowers@git+https://github.com/obra/superpowers.git#v6.4.2"]}' > "$TEST_TMP/oc.json"
    out="$(render_opencode_config "$TEST_TMP/oc.json" /s go/m-1)"
    assert_eq "an older pinned official entry moves to the current pin" "$(jq -c .plugins <<<"$out")" "[\"$pinned\"]"
    echo '{"plugins": ["superpowers@git+https://github.com/obra/superpowers#v6.4.2"]}' > "$TEST_TMP/oc.json"
    out="$(render_opencode_config "$TEST_TMP/oc.json" /s go/m-1)"
    assert_eq "also without .git" "$(jq -c .plugins <<<"$out")" "[\"$pinned\"]"
    again="$(echo "$out" > "$TEST_TMP/oc2.json"; render_opencode_config "$TEST_TMP/oc2.json" /s go/m-1)"
    assert_eq "idempotent" "$(jq -c .plugins <<<"$again")" "[\"$pinned\"]"
    echo '{"plugins": ["superpowers@git+https://github.com/obra/superpowers.git"]}' > "$TEST_TMP/oc.json"
    out="$(render_opencode_config "$TEST_TMP/oc.json" /s go/m-1 no)"
    assert_eq "opt-out leaves an existing entry alone" "$(jq -c .plugins <<<"$out")" '["superpowers@git+https://github.com/obra/superpowers.git"]'
}
# The sandbox-Claude form: exactly one line per project, and only when config.json enables it.
test_sudoers_claude_form() {
    write_config '{}'
    out="$(render_sudoers alice opencode /usr/local/bin/chargehand-sandbox demo other)"
    assert_not_contains "absent when not enabled" "$out" "--claude"
    write_config '{"claude_code": {}}'
    out="$(render_sudoers alice opencode /usr/local/bin/chargehand-sandbox demo other)"
    assert_eq "the whole rule" "$(tail -1 <<<"$out")" 'alice ALL=(opencode) NOPASSWD: /usr/local/bin/chargehand-sandbox "", /usr/local/bin/chargehand-sandbox --selftest --project demo, /usr/local/bin/chargehand-sandbox --verify --project demo *, /usr/local/bin/chargehand-sandbox --selftest --project other, /usr/local/bin/chargehand-sandbox --verify --project other *, /usr/local/bin/chargehand-sandbox --clean-tmp, /usr/local/bin/chargehand-sandbox --clean-tmp --dry-run, /usr/local/bin/chargehand-sandbox --claude --project demo --tag *, /usr/local/bin/chargehand-sandbox --claude --project other --tag *'
    assert_eq "env kept only as before" "$(grep -c env_keep <<<"$out")" "1"
}
test_env_claude_settings_and_exchange() {
    write_project demo '{"agent_clone": "/srv/a/demo", "mirror": "/srv/a/up/demo.git", "target_branch": "main"}'
    write_config '{}'
    out="$(render_env "$HARNESS_CONFIG_DIR/projects/demo.json" demo)"
    assert_contains "exchange beside the mirror" "$out" "EXCHANGE=/srv/a/up/exchange/demo"
    assert_contains "off by default" "$out" "CLAUDE_ENABLED=0"
    assert_not_contains "no paths when off" "$out" "CLAUDE_BIN"
    write_config '{"claude_code": {"bin": "/opt/claude/bin/claude"}}'
    out="$(render_env "$HARNESS_CONFIG_DIR/projects/demo.json" demo)"
    assert_contains "on" "$out" "CLAUDE_ENABLED=1"
    assert_contains "configured bin" "$out" "CLAUDE_BIN=/opt/claude/bin/claude"
    assert_contains "default install" "$out" 'CLAUDE_INSTALL_DIR=\~/.local/share/claude'
    assert_contains "default state" "$out" 'CLAUDE_STATE_DIR=\~/.claude'
    assert_contains "default config file" "$out" 'CLAUDE_CONFIG_FILE=\~/.claude.json'
    ( eval "$out"; [ "$CLAUDE_STATE_DIR" = "~/.claude" ] ) && ok "sources back to ~/.claude" || fail "sources back to ~/.claude"
    write_config '{"claude_code": {"config_dir": "relative/dir"}}'
    out="$( (render_env "$HARNESS_CONFIG_DIR/projects/demo.json" demo) 2>&1 )"
    assert_contains "relative path refused" "$out" "claude_code.config_dir must be an absolute path"
    write_project demo '{"agent_clone": "/srv/a/demo", "mirror": "/srv/a/up/demo.git", "target_branch": "main", "exchange": "/srv/x"}'
    write_config '{}'
    assert_contains "exchange key wins" "$(render_env "$HARNESS_CONFIG_DIR/projects/demo.json" demo)" "EXCHANGE=/srv/x"
    write_project demo '{"agent_clone": "/srv/a/demo", "mirror": "/srv/a/up/demo.git", "target_branch": "main", "exchange": "exchange/demo"}'
    out="$( (render_env "$HARNESS_CONFIG_DIR/projects/demo.json" demo) 2>&1 )"; assert_eq "relative exchange: exit 2" "$?" "2"
    assert_contains "relative exchange refused" "$out" '"exchange" must be an absolute path'
    assert_not_contains "no EXCHANGE line rendered" "$out" "EXCHANGE="
}
test_sandbox_claude_rules_render() {
    write_config '{"forbidden_tools": ["tswap"]}'
    out="$(render_rules "$HARNESS_ROOT/implementer/sandbox-claude-rules.md" /usr/local/share/chargehand/rules.md)"
    assert_contains "rules path" "$out" '`/usr/local/share/chargehand/rules.md`'
    assert_contains "its own installed path" "$out" '/usr/local/share/chargehand/sandbox-claude-rules.md'
    assert_not_contains "no placeholder left" "$out" "{{"
}
test_both_rules_files_carry_the_launch_lessons() {
    for f in rules.md claude-subagent-rules.md; do
        r="$(tr '\n' ' ' < "$HARNESS_ROOT/implementer/$f" | sed 's/  */ /g')"
        assert_contains "$f: red run first" "$r" "add a stub with the old behaviour first, so that the test can fail"
        assert_contains "$f: break-it-once is no red run" "$r" "Break-it-once is not a substitute"
        assert_contains "$f: stash" "$r" "Never \`git stash\` to set work aside"
        assert_contains "$f: partial staging commits from the index" "$r" "Never \`git commit -- <paths>\` when what you staged differs from the file"
        assert_contains "$f: precedence over AGENTS.md" "$r" "even where AGENTS.md asks for a path list"
        assert_contains "$f: line endings" "$r" "git diff --stat --ignore-cr-at-eol"
        assert_contains "$f: hung tool" "$r" "waits for input"
    done
    assert_contains "an explicit path list otherwise" "$(cat "$HARNESS_ROOT/implementer/claude-subagent-rules.md")" 'git commit -F <msg> -- <paths>'
}
run_tests
