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
run_tests
