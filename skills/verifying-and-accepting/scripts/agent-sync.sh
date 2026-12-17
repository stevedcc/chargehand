#!/usr/bin/env bash
# The owner's side of the fork model. Run as yourself.
# Usage: agent-sync.sh --project <name> push | fetch | diff <ref> | verify [--wait] [--lane <name>] [ref] | accept [branch]
#   push           push the target branch to the read-only mirror the agents pull from
#   fetch          fetch the agent clone's branches into agent/* and show what's new
#   diff <ref>     what ref (e.g. agent/brief/<tag>) adds to the target: git diff <target>...<ref>,
#                  with terminal control characters stripped (the diff is agent-authored text)
#   verify [ref]   clean build and all suites for ref (default agent/<target>), as the agent user,
#                  inside the sandbox (never as you). Exit 0 passed; 10 the build or a suite failed or
#                  timed out; 3 another verify of the project is running; 4 the sandbox could not
#                  start; other: could not run (sudo refused, old launcher)
#                  The whole output is kept in the state folder (verify-logs/, the newest 20); a
#                  failure lists the failing tests by name ("failed_test_pattern" in the project).
#                  --wait: queue behind a running verify of the project instead of exit 3 (says
#                  so once, retries every CHARGEHAND_VERIFY_POLL_SEC, default 30), up to
#                  CHARGEHAND_VERIFY_WAIT_MAX_SEC (default 7200), then exit 75. Prints
#                  "chargehand: verify of <sha> started <time>" the moment the launcher really starts.
#                  --lane <name>: verify on the container lane <name> from lanes.json (ssh destination and
#                  repos_dir) instead of the local sandbox: pushes the commit to the lane, runs
#                  `.local/bin/chargehand-lane verify` (relative to the lane user's HOME) there over ssh. Same exit codes,
#                  plus 5: the lane's runner image does not match the commit's version pins (or they cannot be
#                  read); verify not run. The record says lane=<name>.
#   accept [br]    fast-forward the target branch to agent/<br> (default the target), push the mirror,
#                  delete your local brief/<tag> if it is now merged
# Never build, test or run agent-authored code as yourself before accept. Reading diffs is safe.
set -euo pipefail
HARNESS_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
. "$HARNESS_ROOT/scripts/lib/harness.sh"
usage() { sed -n '2,25p' "$0" | sed 's/^# \{0,1\}//'; }
[ "${1:-}" = --project ] && [ "$#" -ge 2 ] || { usage; exit 2; }
project="$2"; shift 2
cmd="${1:-}"; [ "$#" -gt 0 ] && shift
repo="$(project_get "$project" owner_worktree)"
target="$(project_get "$project" target_branch)"
clone="$(project_get "$project" agent_clone)"
verified="$HARNESS_STATE_DIR/$project/verified"        # by the name verify was given
verified_sha="$HARNESS_STATE_DIR/$project/verified-sha"  # by commit
cd "$repo"
case "$cmd" in
push)
    git push agent-upstream "$target" ;;
fetch)
    # upload-pack runs no hooks and ignores the clone's config; the safe.directory override is
    # scoped to this one process. Never add the agent's clone to your global safe.directory.
    # Two fetches into one repo (integrate.sh in the background plus yours) collide on the ref
    # locks about half the time, so they queue on one lock, held for the fetch only.
    mkdir -p "$HARNESS_STATE_DIR/$project"
    refs() { git for-each-ref --format='%(refname:short) %(objectname)' refs/remotes/agent; }
    mkdir -p "$HARNESS_STATE_DIR/$project"; snapshot="$(mktemp "$HARNESS_STATE_DIR/$project/refs.XXXXXX")"
    ( flock -w 120 9 || die "timed out waiting for another fetch of $project"
      refs > "$snapshot"   # inside the lock: another fetch's moves are not this one's
      git fetch --no-tags --upload-pack="git -c safe.directory=$clone upload-pack" agent "+refs/heads/*:refs/remotes/agent/*"
    ) 9>"$HARNESS_STATE_DIR/$project/repo.lock"
    # Each branch this fetch moved, with what it adds to the target.
    { while read -r ref _; do
          new="$(git log --oneline "$target..$ref" 2>/dev/null || true)"
          if [ -n "$new" ]; then printf '\nNew on %s:\n%s\n' "$ref" "$new"
          else printf '\nMoved, nothing beyond %s: %s\n' "$target" "$ref"; fi
      done < <(grep -vxF -f "$snapshot" <(refs) || true); } | agent_text
    rm -f "$snapshot" ;;
diff)
    [ -n "${1:-}" ] || die "usage: agent-sync.sh --project $project diff <ref>"
    git --no-pager diff --no-color --no-ext-diff "$target...$1" | agent_text ;;
verify)
    wait=0; lane=""
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --wait) wait=1; shift ;;
            --lane) [ "$#" -ge 2 ] || die "--lane needs a lane name"; lane="$2"; shift 2 ;;
            *) break ;;
        esac
    done
    if [ -n "$lane" ]; then
        lane_ssh="$(lane_remote_get "$lane" ssh)" || exit 2
        lane_repos="$(lane_remote_get "$lane" repos_dir)" || exit 2
    fi
    ref="${1:-agent/$target}"
    sha="$(git rev-parse --verify "$ref^{commit}")"
    # The launcher prints "Verifying ..." only once it holds the project's verify lock, so that line
    # is the real start: announce it, so a queued verify that never starts is visible as such.
    announce_start() {
        local line started=0
        while IFS= read -r line; do
            if [ "$started" = 0 ] && [[ "$line" == Verifying\ * ]]; then
                echo "chargehand: verify of ${sha:0:7} started $(date +%H:%M)"; started=1
            fi
            printf '%s\n' "$line"
        done
    }
    # The whole output is kept (the newest 20 logs); what follows the launcher's marker line is
    # only kept, not shown.
    logdir="$HARNESS_STATE_DIR/$project/verify-logs"; mkdir -p "$logdir"
    log="$logdir/${sha:0:12}-$(date +%Y%m%dT%H%M%S)-$$.log"; : > "$log"
    { ls -1t "$logdir"/*.log | tail -n +21 | xargs -r -d '\n' rm -f; } || true
    keep_log() {
        # The marker counts only with the key the launcher announced first (the first such line).
        LC_ALL=C awk -v f="$log" '{ print >> f }
            key == "" && /^chargehand: log key [0-9a-f]+$/ { key = $4; next }
            key != "" && $0 == "=== chargehand: full output " key " ===" { hide = 1 }
            !hide { print; fflush() }'
    }
    poll="${CHARGEHAND_VERIFY_POLL_SEC:-30}"; deadline=$(( $(date +%s) + ${CHARGEHAND_VERIFY_WAIT_MAX_SEC:-7200} )); told=0
    if [ -n "$lane" ]; then
        valid_name "$project" || die "bad project name \"$project\""
        # BatchMode: an unattended push must fail, not wait on a host-key or password prompt.
        # ServerAlive*: a lane that sleeps or loses power mid-push or mid-verify drops the connection
        # after about 2 min instead of leaving the requester waiting for hours. The push's
        # stderr (remote: lines, banners) is lane-authored text.
        push_rc=0
        git -c core.sshCommand='ssh -o BatchMode=yes -o ServerAliveInterval=30 -o ServerAliveCountMax=4' push -q -- "$lane_ssh:$lane_repos/$project.git" "$sha:refs/verify/$sha" 2>&1 \
            | agent_text >&2 || push_rc="${PIPESTATUS[0]}"
        [ "$push_rc" = 0 ] || die "could not push $sha to lane $lane (ssh access, or $lane_repos/$project.git missing on the lane)"
    fi
    while true; do
        rc=0
        if [ -n "$lane" ]; then
            # Config values are passed as separate arguments, never through a shell string. The lane's
            # sshd runs the remote command through the lane user's shell; sha and project are validated.
            ssh -o BatchMode=yes -o ServerAliveInterval=30 -o ServerAliveCountMax=4 -- "$lane_ssh" .local/bin/chargehand-lane verify --project "$project" "$sha" 2>&1 \
                | agent_text | keep_log | announce_start || rc="${PIPESTATUS[0]}"   # runner output is agent-authored text
        else
        sudo -n -u "$(config_get agent_user opencode)" "$(config_get launcher /usr/local/bin/chargehand-sandbox)" \
            --verify --project "$project" "$sha" 2>&1 | agent_text | keep_log | announce_start || rc="${PIPESTATUS[0]}"   # test output is agent-authored text
        fi
        [ "$rc" = 3 ] && [ "$wait" = 1 ] || break
        if [ "$(date +%s)" -ge "$deadline" ]; then
            echo "chargehand: gave up waiting for the other verify of $project (CHARGEHAND_VERIFY_WAIT_MAX_SEC); verify not run" >&2; exit 75
        fi
        [ "$told" = 1 ] || { echo "chargehand: another verify of $project is running; waiting $(date +%H:%M)" >&2; told=1; }
        sleep "$poll"
    done
    # A sandbox launcher older than these scripts sends only what its filter keeps.
    if [ -z "$lane" ] && { [ "$rc" = 0 ] || [ "$rc" = 10 ]; } && ! grep -aqE '^chargehand: log key [0-9a-f]+$' "$log"; then
        echo "chargehand: the log holds only the filtered output: re-run setup-agent-user.sh to update the launcher"
    fi
    # Named from the whole log, so an output filter can never hide them. A project whose tests
    # print another form sets "failed_test_pattern" (an ERE matching the line).
    if [ "$rc" = 10 ]; then
        pattern="$(project_get "$project" failed_test_pattern '^[[:space:]]*Failed [^[:space:]]+ \[|^not ok |^FAILED |^--- FAIL: |^[[:space:]]+FAIL  ')"
        failing="$(grep -aE -- "$pattern" "$log" | sed 's/^[[:space:]]*//' | awk '!seen[$0]++' || true)"
        if [ -n "$failing" ]; then
            count="$(wc -l <<<"$failing")"
            echo "Failing tests (as the suites printed them):"
            [ "$count" -le 50 ] || echo "  ($((count - 50)) earlier ones are in the log)"
            tail -n 50 <<<"$failing" | sed 's/^/  /'
        fi
    fi
    [ ! -s "$log" ] || echo "chargehand: full output: $log"
    case "$rc" in
        0) ;;
        10) echo "chargehand: verify FAILED: the build or a suite failed or timed out (see above)" >&2; exit 10 ;;
        3)  if [ -n "$lane" ]; then echo "chargehand: verify not run: another verify is running on lane $lane" >&2
            else echo "chargehand: verify not run: another verify of $project is running" >&2; fi
            exit 3 ;;
        4)  if [ -n "$lane" ]; then echo "chargehand: verify not run: the lane's container runtime is unavailable" >&2
            else echo "chargehand: verify not run: the sandbox could not start (Podman socket missing?)" >&2; fi
            exit 4 ;;
        5)  if [ -n "$lane" ]; then
                echo "chargehand: verify not run: the lane's runner image does not match the commit's pins, or they cannot be read (see above)" >&2; exit 5
            fi ;&   # without --lane, a 5 is the launcher's: on to the message below
        *)  if [ -n "$lane" ]; then
                echo "chargehand: verify not run: could not reach or run the lane controller on $lane (ssh exit $rc)" >&2; exit "$rc"
            fi
            echo "chargehand: verify not run: could not run the verification (launcher exit $rc: sudo refused, an out-of-date launcher or sudoers, or the sandbox/checkout failed; see above)" >&2; exit "$rc" ;;
    esac
    # Only a passing run is recorded: accept takes exactly this commit and nothing a later fetch brought.
    mkdir -p "$verified" "$verified_sha"
    if [ -n "$lane" ]; then record_text="$sha lane=$lane"; else record_text="$sha"; fi
    printf '%s\n' "$record_text" > "$verified/$(record_name "$ref")"
    printf '%s\n' "$record_text" > "$verified_sha/$sha" ;;
accept)
    [ "$(git branch --show-current)" = "$target" ] || die "run accept with $target checked out in $repo"
    [ -z "$(git status --porcelain --untracked-files=no)" ] || die "$repo has uncommitted changes: set them aside (patch), accept, then re-apply"
    src="agent/${1:-$target}"
    record="$verified/$(record_name "$src")"
    now="$(git rev-parse --verify -q "$src^{commit}" || true)"
    # This exact commit, verified under any name.
    [ -z "$now" ] || [ ! -s "$verified_sha/$now" ] || record="$verified_sha/$now"
    [ -s "$record" ] || die "$src is not verified: run verify $src first (only a passing verify counts)"
    sha="$(<"$record")"; sha="${sha%% *}"
    [ "$now" = "$sha" ] || die "$src moved since verify ($sha verified, now $now): read the new commits, then verify again"
    git merge-base --is-ancestor "$target" "$sha" \
        || die "$src is not a fast-forward of $target: ask the agent to merge origin/$target into it, then fetch and verify again"
    # It is a fast-forward, so a failure now has another cause (untracked file in the way, index.lock ...): show git's text.
    merge_out="$(git merge --ff-only -q "$sha" 2>&1)" || die "merging $src into $target failed (it is a fast-forward; the cause is in $repo): $(agent_text <<<"$merge_out")"
    rm -f "$verified/$(record_name "$src")" "$verified_sha/$sha"
    git push -q agent-upstream "$target"
    # The owner's own brief/<tag> (a review/<tag>-<sha7> ref comes from it) is merged now: delete it.
    own="${src#agent/}"; own="$(sed -E 's|^review/(.+)-[0-9a-f]{7}$|brief/\1|' <<<"$own")"
    case "$own" in brief/*)
        if git rev-parse -q --verify "refs/heads/$own" >/dev/null && git merge-base --is-ancestor "$own" "$target"; then
            if git branch -q -d "$own" 2>/dev/null; then echo "deleted local branch $own (merged into $target)"
            else echo "kept local branch $own (merged into $target, but checked out in a worktree: remove that worktree, then delete it)"; fi
        fi ;;
    esac ;;
*)
    usage; exit 2 ;;
esac
