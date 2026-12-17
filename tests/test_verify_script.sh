. "$(dirname "$0")/lib.sh"
# The VERIFY script of sandbox.sh, run as it is (it needs no sandbox of its own).
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
g() { git -c init.defaultBranch=main "$@"; }
verify_script() { sed -n "/^read -r -d '' VERIFY <<'EOF'/,/^EOF\$/p" "$HARNESS_ROOT/skills/setting-up-agent-sandbox/scripts/sandbox.sh" | sed '1d;$d'; }
clone_with_work() { g init -q "$TEST_TMP/src"; g -C "$TEST_TMP/src" commit -q --allow-empty -m base; SHA="$(g -C "$TEST_TMP/src" rev-parse HEAD)"; }
run_verify() {   # run_verify TESTS [E2E]
    SRC="$TEST_TMP/src" SHA="$SHA" VERIFY_DIR="$TEST_TMP/out" UPSTREAM="${UPSTREAM:-}" VERIFY_BUILD="${BUILD:-}" VERIFY_TESTS="$1" \
        E2E_COMMAND="${2:-}" E2E_STOP= E2E_VERIFY_FIRST=1 E2E_INSTANCES=1 TEST_FILTER='Passed!|Failed!' VERIFY_TIMEOUT_MIN="${MIN:-1}" \
        bash -c "$(verify_script)" 2>&1
}
test_a_timed_out_suite_says_so() {
    clone_with_work
    out="$(MIN=0.02 run_verify 'sleep 30')"; assert_eq "failed" "$?" "10"
    assert_contains "the message survives the filter" "$out" "TIMED OUT after 0.02 min: sleep 30"
    rm -rf "$TEST_TMP/out"; out="$(MIN=0.02 run_verify '' 'sleep 30')"; assert_eq "E2E too" "$?" "10"
    assert_contains "said" "$out" "TIMED OUT after 0.02 min: sleep 30"
}
test_a_commit_only_the_mirror_has_is_verified() {
    clone_with_work; g clone -q "$TEST_TMP/src" "$TEST_TMP/owner"
    g -C "$TEST_TMP/owner" commit -q --allow-empty -m "owner side"; SHA="$(g -C "$TEST_TMP/owner" rev-parse HEAD)"
    g clone -q --bare "$TEST_TMP/owner" "$TEST_TMP/mirror.git"
    out="$(UPSTREAM="$TEST_TMP/mirror.git" run_verify 'echo "Passed! all"')"; assert_eq "passes" "$?" "0"
    assert_contains "that commit" "$out" "owner side"
}

MARK='=== chargehand: full output [0-9a-f]* ==='
test_the_full_output_follows_the_filtered_one() {
    clone_with_work
    out="$(BUILD='echo building' run_verify 'echo "noise line"; echo "Passed! 3"' 'echo "e2e noise"; echo "Passed! e2e"')"; assert_eq "passes" "$?" "0"
    shown="$(sed "/^$MARK\$/,\$d" <<<"$out")"; full="$(sed -n "/^$MARK\$/,\$p" <<<"$out")"
    assert_not_contains "noise filtered above" "$shown" "noise"
    assert_contains "summary shown" "$shown" "Passed! 3"
    assert_contains "suite noise kept below" "$full" "noise line"
    assert_contains "E2E too" "$full" "e2e noise"
}
test_the_full_output_follows_a_failure_and_a_timeout() {
    clone_with_work
    out="$(run_verify 'echo "  Failed A.B [1 s]"; echo detail; exit 1')"; assert_eq "failed" "$?" "10"
    assert_contains "kept" "$(sed -n "/^$MARK\$/,\$p" <<<"$out")" "detail"
    rm -rf "$TEST_TMP/out"; out="$(MIN=0.02 run_verify 'echo before; sleep 30')"
    assert_contains "what a hung suite printed is kept" "$(sed -n "/^$MARK\$/,\$p" <<<"$out")" "before"
}

test_the_marker_carries_a_key_announced_first() {
    clone_with_work
    out="$(run_verify 'echo "Passed! 1"')"
    key="$(sed -n '1s/^chargehand: log key \([0-9a-f]\{16,\}\)$/\1/p' <<<"$out")"
    if [ -n "$key" ]; then ok "announced on the first line"; else fail "announced on the first line: $(head -1 <<<"$out")"; fi
    assert_contains "in the marker" "$out" "=== chargehand: full output $key ==="
}
# The suites are the agent's code: they get neither the unfiltered stream nor the list of suites.
test_a_suite_cannot_write_past_the_filter_or_eat_the_suite_list() {
    clone_with_work
    out="$(run_verify $'{ echo sneaked >&7; } 2>/dev/null; cat <&3 2>/dev/null; echo "Passed! one"\necho "Passed! two"')"
    shown="$(sed "/^$MARK\$/,\$d" <<<"$out")"
    assert_not_contains "nothing past the filter" "$shown" "sneaked"
    assert_contains "the second suite ran" "$shown" "Passed! two"
}
test_a_suite_that_removes_the_kept_output_changes_no_verdict() {
    clone_with_work
    out="$(TMPDIR="$TEST_TMP" run_verify 'rm -f "$TMPDIR"/verify-full.*; echo "Passed! 1"')"; assert_eq "still a pass" "$?" "0"; assert_contains "and it was removed" "$out" "the full output is gone"
}
run_tests
