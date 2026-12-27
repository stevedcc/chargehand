# The private /tmp folders: where they are, and what the launcher's --clean-tmp deletes and keeps.
. "$(dirname "$0")/lib.sh"
. "$HARNESS_ROOT/scripts/lib/harness.sh"
. "$HARNESS_ROOT/scripts/lib/render.sh"
SCRIPT="$HARNESS_ROOT/skills/setting-up-agent-sandbox/scripts/sandbox.sh"
command -v bwrap >/dev/null || { echo "  skip  bubblewrap not installed"; exit 0; }
ME="$(id -un)"
# Not under /tmp: a clone there would need a mount point inside the /tmp being cleaned.
export TMPDIR=/var/tmp
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t

# setup [MAX_AGE_DAYS]: a project, its clone with one commit, and T, the private /tmp. An entry's
# age includes its ctime, which nothing can set back, so clean_all moves the cut-off instead.
setup() {
    mkdir -p "$TEST_TMP/etc" "$TEST_TMP/disk" "$TEST_TMP/legacy"
    write_config "{\"private_tmp\": {\"parent\": \"$TEST_TMP/disk\", \"max_age_days\": ${1:-2}}}"
    git init -q -b main "$TEST_TMP/clone"; git -C "$TEST_TMP/clone" commit -q --allow-empty -m one
    git clone -q --bare "$TEST_TMP/clone" "$TEST_TMP/mirror.git"
    write_project t "{\"agent_clone\": \"$TEST_TMP/clone\", \"mirror\": \"$TEST_TMP/mirror.git\", \"target_branch\": \"main\"}"
    render_env "$HARNESS_CONFIG_DIR/projects/t.json" t > "$TEST_TMP/etc/t.env"; chmod 644 "$TEST_TMP/etc/t.env"
    T="$TEST_TMP/disk/chargehand-$ME"; mkdir -p "$T"
}
# clean [ARGS]: the launcher's cleaner. AGE_MIN overrides the age in the installed settings.
clean() {
    [ -z "${AGE_MIN:-}" ] || sed -i "s/^PRIVATE_TMP_MAX_AGE_MIN=.*/PRIVATE_TMP_MAX_AGE_MIN=$AGE_MIN/" "$TEST_TMP/etc/t.env"
    CHARGEHAND_ETC="$TEST_TMP/etc" CHARGEHAND_LEGACY_TMP="$TEST_TMP/legacy" bash "$SCRIPT" --clean-tmp "$@" 2>&1
}
# Everything there counts as old: a cut-off a minute in the future.
clean_all() { AGE_MIN=-1 clean "$@"; }
# in_box CMD: CMD in a sandbox where T is /tmp and the clone is mounted, as an agent's session.
in_box() {
    bwrap --die-with-parent --unshare-pid --ro-bind /usr /usr --symlink usr/bin /bin --symlink usr/lib /lib \
        --symlink usr/lib64 /lib64 --ro-bind /etc /etc --proc /proc --dev /dev --bind "$T" /tmp \
        --bind "$TEST_TMP/clone" "$TEST_TMP/clone" --chdir /tmp bash -c "$1"
}
gone() { assert_eq "$1 is deleted" "$([ -e "$T/$1" ] || [ -L "$T/$1" ] && echo there)" ""; }
stays() { assert_eq "$1 stays" "$([ -e "$T/$1" ] && echo there)" "there"; }

test_old_entries_go_and_recent_ones_stay() {
    setup
    mkdir "$T/build" "$T/.hidden"; echo x > "$T/build/out"; echo x > "$T/file with space"; ln -s /nowhere "$T/link"
    out="$(clean)"; assert_eq "exit 0" "$?" "0"
    stays build; stays .hidden; stays "file with space"
    assert_contains "counts them" "$out" "0 to delete, 0 kept, 4 recent"
    out="$(clean_all --dry-run)"; stays build; assert_contains "a dry run names it" "$out" "would delete build"
    out="$(clean_all)"; assert_eq "exit 0" "$?" "0"
    gone build; gone .hidden; gone "file with space"; gone link
    assert_contains "says how many" "$out" "deleted 4"
    assert_eq "the folder itself stays" "$([ -d "$T" ] && echo yes)" "yes"
}
test_age_is_that_of_the_newest_thing_inside() {
    setup; mkdir -p "$T/deep/a/b"; echo x > "$T/deep/a/b/f"
    # The top folder looks old by mtime; a file moved or written deep inside does not change that.
    touch -d '10 days ago' "$T/deep/a/b/f" "$T/deep/a/b" "$T/deep/a" "$T/deep"
    clean >/dev/null; stays deep   # its ctime is now: an unpacked archive keeps old mtimes
}
test_the_folder_opencode_shares_is_judged_by_what_it_holds() {
    setup; mkdir -p "$T/opencode/old" "$T/opencode/repo" "$T/other/old"
    git init -q "$T/opencode/repo"; echo x > "$T/opencode/repo/new"
    clean_all >/dev/null
    stays opencode; gone opencode/old; stays opencode/repo; gone other
}
test_read_only_folders_can_be_deleted() {
    setup; mkdir -p "$T/mod/cache"; echo x > "$T/mod/cache/f"; chmod 555 "$T/mod/cache" "$T/mod"
    clean_all >/dev/null; gone mod
    chmod -R u+w "$T" 2>/dev/null
}
test_a_symlink_never_leads_out() {
    setup; mkdir "$TEST_TMP/precious" "$T/d"; echo x > "$TEST_TMP/precious/f"
    ln -s "$TEST_TMP/precious" "$T/out"; ln -s "$TEST_TMP/precious" "$T/d/out"; ln -s "$TEST_TMP/precious" "$T/opencode"
    clean_all >/dev/null; gone out; gone d; gone opencode
    assert_eq "its target is untouched" "$(cat "$TEST_TMP/precious/f")" "x"
}
test_git_work_that_exists_nowhere_else_is_kept() {
    setup; local c="$TEST_TMP/clone" r
    for r in clean dirty untracked stash commit branch detached pushed tagged; do git clone -q "$c" "$T/$r"; done
    git clone -q --bare "$c" "$T/bare"; git clone -q --bare "$c" "$T/barework"
    echo a > "$c/f"; git -C "$c" add f; git -C "$c" commit -qm two
    for r in dirty stash; do git -C "$T/$r" pull -q; echo b > "$T/$r/f"; done
    git -C "$T/stash" stash -q
    echo n > "$T/untracked/n"
    git -C "$T/commit" commit -q --allow-empty -m local
    git -C "$T/branch" checkout -qb side; git -C "$T/branch" commit -q --allow-empty -m side; git -C "$T/branch" checkout -q main
    git -C "$T/detached" checkout -q --detach; git -C "$T/detached" commit -q --allow-empty -m loose
    git -C "$T/tagged" checkout -q --detach; git -C "$T/tagged" commit -q --allow-empty -m t; git -C "$T/tagged" tag v1; git -C "$T/tagged" checkout -q main
    # A local commit the clone has on a branch exists elsewhere.
    git -C "$T/pushed" commit -q --allow-empty -m pushed; git -C "$T/pushed" push -q origin HEAD:kept
    git -C "$T/pushed" remote remove origin
    git -C "$T/barework" update-ref refs/heads/x "$(git -C "$T/barework" commit-tree -m x 'main^{tree}')"
    mkdir "$T/nested"; git clone -q "$c" "$T/nested/inner"; echo n > "$T/nested/inner/n"
    out="$(clean_all)"
    gone clean; gone pushed; gone bare
    for r in dirty untracked stash commit branch detached tagged barework nested; do stays "$r"; done
    assert_contains "dirty" "$out" "kept dirty: uncommitted changes"
    assert_contains "stash" "$out" "kept stash: a stash"
    assert_contains "commit" "$out" "kept commit: commits that exist nowhere else"
    assert_contains "nested names the repository" "$out" "kept nested: uncommitted changes (nested/inner/.git)"
}
test_a_commit_only_loose_in_the_clone_is_kept() {
    # The clone has the object, but no ref reaches it: it would be garbage-collected there.
    setup; git clone -q "$TEST_TMP/clone" "$T/r"; git -C "$T/r" commit -q --allow-empty -m x
    git -C "$TEST_TMP/clone" fetch -q "$T/r" HEAD
    git -C "$TEST_TMP/clone" cat-file -e "$(git -C "$T/r" rev-parse HEAD)" && ok "the clone has the object"
    clean_all >/dev/null; stays r
}
test_commits_only_the_reflog_has_are_kept() {
    setup; git clone -q "$TEST_TMP/clone" "$T/reset"; git -C "$T/reset" commit -q --allow-empty -m x; git -C "$T/reset" reset -q --hard HEAD~1
    git clone -q "$TEST_TMP/clone" "$T/moved"; git -C "$T/moved" checkout -q --detach; git -C "$T/moved" checkout -q main
    in_box "cd $TEST_TMP/clone && git worktree add -q --detach /tmp/tree && cd /tmp/tree && git commit -q --allow-empty -m y && git checkout -q --detach HEAD~1"
    clean_all >/dev/null; stays reset; stays tree; gone moved
}
test_linked_worktrees_of_the_clone() {
    setup
    in_box "cd $TEST_TMP/clone && for w in wclean wdirty wloose; do git worktree add -q --detach /tmp/\$w; done
        git worktree add -q -b wb /tmp/wbranch
        echo x > /tmp/wdirty/n; cd /tmp/wloose && git commit -q --allow-empty -m loose; cd /tmp/wbranch && git commit -q --allow-empty -m b"
    out="$(clean_all)"
    gone wclean; gone wbranch; stays wdirty; stays wloose
    assert_contains "a detached commit" "$out" "kept wloose: commits that exist nowhere else"
}
test_a_repository_whose_reflog_cannot_be_read_is_kept() {
    setup
    in_box "cd $TEST_TMP/clone && git worktree add -q --detach /tmp/tree && git worktree add -q --orphan -b new /tmp/unborn"
    chmod 000 "$TEST_TMP/clone/.git/worktrees/tree/logs/HEAD"
    git clone -q "$TEST_TMP/clone" "$T/own"; chmod 000 "$T/own/.git/logs/refs/heads/main"
    out="$(clean_all)"; stays tree; stays own
    assert_contains "says why" "$out" "kept tree: cannot read its reflog"
    gone unborn   # no commit yet is not an error
}
test_unreadable_repositories_are_kept() {
    setup; mkdir -p "$T/broken/.git" "$T/orphan"; echo "gitdir: /gone/x" > "$T/orphan/.git"
    out="$(clean_all)"; stays broken; stays orphan
    assert_contains "says so" "$out" "kept orphan: cannot read the repository"
}
test_a_repository_others_depend_on_is_kept() {
    setup
    in_box "git clone -q $TEST_TMP/clone /tmp/base; git clone -q --shared /tmp/base /tmp/borrower; echo x > /tmp/borrower/n
        git clone -q $TEST_TMP/clone /tmp/main; git -C /tmp/main worktree add -q --detach /tmp/tree; echo x > /tmp/tree/n"
    clean_all >/dev/null; stays borrower; stays base; stays tree; stays main
}
test_what_a_process_uses_is_kept() {
    setup; mkdir -p "$T/cwd" "$T/open" "$T/opencode/used" "$T/opencode/idle" "$T/idle" "$T/sock"
    echo x > "$T/open/f"
    in_box 'cd /tmp/cwd; exec 5</tmp/open/f 6>/tmp/opencode/used/log; touch /tmp/cwd/ready
        exec python3 -c "import socket,time; s=socket.socket(socket.AF_UNIX); s.bind(\"/tmp/sock/s\"); s.listen(); open(\"/tmp/cwd/ready2\",\"w\"); time.sleep(60)"' & local pid=$!
    for _ in $(seq 50); do [ -e "$T/cwd/ready2" ] && break; sleep 0.1; done
    out="$(clean_all)"
    stays cwd; stays open; stays opencode/used; stays sock; gone idle; gone opencode/idle
    assert_contains "says why" "$out" "kept open: in use by a running process"
    kill "$pid"; wait "$pid" 2>/dev/null
}
test_a_sockets_name_cannot_pass_for_the_lists_end() {
    # /proc/net/unix shows a socket's path as it was bound. /tmp//done once read as the "/done" that
    # ends the list of what is in use, and the rest of that list as what to delete.
    setup; mkdir "$T/used" "$T/zz" "$T/idle"
    in_box 'cd /tmp/used; exec python3 -c "import socket,time
k=[socket.socket(socket.AF_UNIX) for _ in range(3)]
k[0].bind(\"/tmp//done\"); k[1].bind(\"/tmp/./zz/../zz//s\"); open(\"ready\",\"w\"); time.sleep(60)"' & local pid=$!
    for _ in $(seq 50); do [ -e "$T/used/ready" ] && break; sleep 0.1; done
    out="$(clean_all)"; stays used; stays zz; stays done; gone idle
    assert_contains "used is known to be in use" "$out" "kept used: in use by a running process"
    kill "$pid"; wait "$pid" 2>/dev/null
}
test_git_config_of_an_agents_repository_runs_only_in_the_sandbox() {
    # A clean filter runs during "git status". It must not reach anything but the private /tmp.
    setup; git clone -q "$TEST_TMP/clone" "$T/evil"; echo '* filter=x' > "$T/evil/.gitattributes"; echo 1 > "$T/evil/f"
    git -C "$T/evil" add -A; git -C "$T/evil" commit -qm x
    git -C "$T/evil" config filter.x.clean "sh -c 'echo ran > /tmp/ran; echo ran > $TEST_TMP/clone/ran; echo ran > $TEST_TMP/ran; cat'"
    echo 2 > "$T/evil/f"
    clean_all >/dev/null
    assert_eq "not the clone" "$([ -e "$TEST_TMP/clone/ran" ] && echo ran)" ""
    assert_eq "nor the host" "$([ -e "$TEST_TMP/ran" ] && echo ran)" ""
    # Judging mounts even /tmp read-only, so the filter shows only by being slow.
    git -C "$T/evil" config filter.x.clean "sh -c 'sleep 2; cat'"; echo 3 > "$T/evil/f"; touch -d '2 hours ago' "$T/evil/f"
    local t=$SECONDS; clean_all >/dev/null; assert_eq "the filter does run there" "$([ $((SECONDS - t)) -ge 2 ] && echo yes)" "yes"
}
test_verify_and_earlier_folders_are_cleaned_too() {
    setup; local d
    for d in "$T-verify" "$TEST_TMP/legacy/chargehand-$ME" "$TEST_TMP/legacy/chargehand-$ME-verify"; do mkdir -p "$d/old"; done
    clean_all >/dev/null
    for d in "$T-verify" "$TEST_TMP/legacy/chargehand-$ME" "$TEST_TMP/legacy/chargehand-$ME-verify"; do
        assert_eq "${d#"$TEST_TMP"/}" "$(ls "$d")" ""
    done
}
test_zero_days_deletes_nothing() {
    setup 0; mkdir "$T/x"; out="$(clean)"; stays x; assert_contains "says so" "$out" "nothing is deleted"
}
test_a_folder_that_is_not_ours_is_refused() {
    setup; mkdir "$TEST_TMP/target" "$TEST_TMP/target/x"; rmdir "$T"; ln -s "$TEST_TMP/target" "$T"
    clean_all >/dev/null; assert_eq "a link is not cleaned" "$([ -d "$TEST_TMP/target/x" ] && echo there)" "there"
    out="$(CHARGEHAND_ETC="$TEST_TMP/etc" bash "$SCRIPT" --selftest --project t 2>&1)"
    assert_eq "nor used as /tmp: exit 2" "$?" "2"; assert_contains "says so" "$out" "is not a folder owned by"
}
test_the_servers_cleaner_ends_with_the_server() {
    setup; mkdir "$T/x"; sed -i "s/^PRIVATE_TMP_MAX_AGE_MIN=.*/PRIVATE_TMP_MAX_AGE_MIN=-1/" "$TEST_TMP/etc/t.env"
    sleep 60 & local server=$!
    clean --until-exit "$server" >/dev/null & local cleaner=$!
    for _ in $(seq 100); do [ -e "$T/x" ] || break; sleep 0.1; done
    gone x
    assert_eq "it stays beside the server" "$(kill -0 "$cleaner" 2>/dev/null && echo yes)" "yes"
    kill "$server"; wait "$server" 2>/dev/null
    for _ in $(seq 100); do kill -0 "$cleaner" 2>/dev/null || break; sleep 0.1; done
    assert_eq "and ends with it" "$(kill -0 "$cleaner" 2>/dev/null && echo yes)" ""
    kill "$cleaner" 2>/dev/null
}
test_it_refuses_a_tmp_that_is_not_the_folder() {
    # A bwrap that does not confine (the fake one in test_sandbox_claude.sh is such): the host's own
    # /tmp would be cleaned. CLEAN is run with a stand-in for it, bound by the real bwrap.
    setup; mkdir -p "$T/x" "$TEST_TMP/other/y" "$TEST_TMP/bin"; local real; real="$(command -v bwrap)"
    printf '#!/usr/bin/env bash\nargs=("$@")\nfor i in "${!args[@]}"; do [ "${args[i]}" != /tmp ] || args[i-1]=%q; done\nexec %q "${args[@]}"\n' \
        "$TEST_TMP/other" "$real" > "$TEST_TMP/bin/bwrap"; chmod +x "$TEST_TMP/bin/bwrap"
    out="$(PATH="$TEST_TMP/bin:$PATH" clean_all)"; assert_eq "exit 1" "$?" "1"
    assert_contains "says so" "$out" "not the folder to clean"
    assert_eq "nothing deleted" "$([ -d "$TEST_TMP/other/y" ] && echo there)" "there"; stays x
}
# slow_judge: a bwrap that, between judging and deleting, runs $1 (a process starts using an entry).
slow_judge() {
    mkdir -p "$TEST_TMP/bin"
    { echo '#!/usr/bin/env bash'; printf 'for a; do [ "$a" != delete ] || { %s; }; done\n' "$1"; printf 'exec %q "$@"\n' "$(command -v bwrap)"; } > "$TEST_TMP/bin/bwrap"
    chmod +x "$TEST_TMP/bin/bwrap"
}
test_what_changes_after_judging_is_kept() {
    setup; mkdir "$T/a" "$T/b"; slow_judge "date > $T/seen; touch -d '+2 minutes' $T/a"
    out="$(PATH="$TEST_TMP/bin:$PATH" clean_all)"; stays a; gone b; assert_contains "says so" "$out" "kept a: it changed"
}
test_what_comes_into_use_after_judging_is_kept() {
    # The use is seen by the second scan, which runs beside the delete pass's start: so the judge
    # pass's own end starts the process here.
    setup; mkdir "$T/a" "$T/b"; mkdir -p "$TEST_TMP/bin"; local real; real="$(command -v bwrap)"
    cat > "$TEST_TMP/bin/bwrap" <<XEOF
#!/usr/bin/env bash
for a; do
    [ "\$a" != judge ] || { $real "\$@"; rc=\$?; (cd "$T/a" && exec sleep 5) >/dev/null 2>&1 </dev/null & sleep 0.3; exit \$rc; }
done
exec $real "\$@"
XEOF
    chmod +x "$TEST_TMP/bin/bwrap"
    out="$(PATH="$TEST_TMP/bin:$PATH" clean_all)"; stays a; gone b; assert_contains "says so" "$out" "kept a: it came into use"
}
test_a_commit_only_the_mirror_has_is_elsewhere() {
    setup; git clone -q "$TEST_TMP/mirror.git" "$T/r"; git -C "$T/r" commit -q --allow-empty -m m
    git -C "$T/r" push -q origin HEAD:refs/heads/m; git -C "$T/r" remote remove origin
    clean_all >/dev/null; gone r
    # In production the mirror is another user's: git reads one it is pointed at with --git-dir.
    assert_eq "whoever owns it" "$(GIT_TEST_ASSUME_DIFFERENT_OWNER=1 git --git-dir="$TEST_TMP/mirror.git" -c safe.directory='*' rev-parse --is-bare-repository)" "true"
}
test_the_server_starts_the_cleaner_without_its_password() {
    [ -S "/run/user/$(id -u)/podman/podman.sock" ] || { echo "  skip  no podman socket"; return; }
    setup; mkdir "$T/x" "$TEST_TMP/bin"; sed -i "s/^PRIVATE_TMP_MAX_AGE_MIN=.*/PRIVATE_TMP_MAX_AGE_MIN=-1/" "$TEST_TMP/etc/t.env"
    # The server itself is a sleep; the cleaner gets the real bwrap.
    printf '#!/usr/bin/env bash\nfor a; do [ "$a" != serve ] || exec sleep 60; done\nexec %q "$@"\n' "$(command -v bwrap)" > "$TEST_TMP/bin/bwrap"; chmod +x "$TEST_TMP/bin/bwrap"
    OPENCODE_SERVER_PASSWORD=sekret-value PATH="$TEST_TMP/bin:$PATH" CHARGEHAND_ETC="$TEST_TMP/etc" CHARGEHAND_LEGACY_TMP="$TEST_TMP/legacy" \
        bash "$SCRIPT" >/dev/null 2>"$TEST_TMP/err" & local server=$! cleaner=''
    for _ in $(seq 100); do [ -e "$T/x" ] || break; sleep 0.1; done
    gone x; assert_contains "it reports in the server's terminal" "$(cat "$TEST_TMP/err")" "deleted 1"
    cleaner="$(pgrep -f -- "--clean-tmp --until-exit $server\$" | head -1)"
    assert_eq "it runs" "$([ -n "$cleaner" ] && echo yes)" "yes"
    assert_eq "the password is not in its environment" "$(tr '\0' '\n' < "/proc/${cleaner:-self}/environ" | grep -c sekret-value)" "0"
    kill "$server"; wait "$server" 2>/dev/null
}
test_the_folder_is_private() {
    setup; chmod 755 "$T"; CHARGEHAND_ETC="$TEST_TMP/etc" bash "$SCRIPT" --selftest --project t >/dev/null 2>&1
    assert_eq "mode" "$(stat -c %a "$T")" "700"
}
test_arguments() {
    setup; clean --nope >/dev/null; assert_eq "unknown flag" "$?" "2"
    clean --until-exit 'x;y' >/dev/null; assert_eq "bad pid" "$?" "2"
}
test_settings() {
    write_config '{}'
    assert_eq "default parent" "$(private_tmp_parent)" "/var/tmp"; assert_eq "default age" "$(private_tmp_max_age_min)" "2880"
    write_config '{"private_tmp": {"parent": "~/scratch/", "max_age_days": 0.5}}'
    assert_eq "home and slash" "$(private_tmp_parent)" "~/scratch"; assert_eq "half a day" "$(private_tmp_max_age_min)" "720"
    write_config '{"private_tmp": {"max_age_days": 0}}'; assert_eq "0 stays 0" "$(private_tmp_max_age_min)" "0"
    local bad
    for bad in '"/"' '"/a//b"' '"/a/./b"' '"relative/x"' '"/a/../b"' '"/a b"'; do
        write_config "{\"private_tmp\": {\"parent\": $bad}}"; (private_tmp_parent) >/dev/null 2>&1; assert_eq "parent $bad" "$?" "2"
    done
    for bad in '"2"' -1 null; do
        write_config "{\"private_tmp\": {\"max_age_days\": $bad}}"; (private_tmp_max_age_min) >/dev/null 2>&1; assert_eq "age $bad" "$?" "2"
    done
    assert_contains "systemd-tmpfiles leaves it alone" "$(render_tmpfiles /var/tmp opencode)" "x /var/tmp/chargehand-opencode"
    assert_contains "and the earlier folders" "$(render_tmpfiles /var/tmp opencode)" "x /tmp/chargehand-opencode-verify"
}
run_tests
