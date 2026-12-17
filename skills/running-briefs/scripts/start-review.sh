#!/usr/bin/env bash
# Start a review session (OpenCode, sandboxed) for a branch that was implemented outside the
# sandbox, e.g. by a Claude subagent in the owner's repo. Pushes the branch to the agents'
# mirror; the prompt tells the reviewer to fetch it into the agent clone, which is also how a
# later `agent-sync.sh verify` finds the commit. The model is the role's first one whose
# subscription is under its "max_busy_sessions" (models_pick), unless --model names one.
# Usage: start-review.sh --project <name> --tag <tag> --branch <branch> --base <sha>
#        --role task_review|final_review (--brief <path> | --prompt <file>) [--extra <text>]
#        [--model provider/model] [--arm <name>] [--allow-paid] [--report <file>]
#        start-review.sh --refetch --project <name> --tag <tag> --branch <branch> [--arm <name>]
#        [--extra <text> | --prompt <file>] [--report <file>]
#        start-review.sh [--refetch] --role brief_review --project <name> --tag <tag> --brief <path>
#        [--extra <text>] [--prompt <file>] [--model provider/model] [--arm <name>]
# The reviewer fetches the branch tip into review/<tag>-<sha7> of the agent clone; that ref is
# printed on stderr ("verify and accept: ...") and written to review-ref.txt in the review folder:
# `agent-sync.sh fetch`, `verify agent/review/<tag>-<sha7>`, `accept review/<tag>-<sha7>`.
# --refetch: after the implementer fixed findings, push the branch and ask the existing review
# session only to fetch the new tip (review nothing); prints and records the new ref. With --extra
# or --prompt it sends the re-review instead: the fetch, the delta <old>..<new> since the tip last
# reviewed, then re-review.md (with --extra in its {EXTRA}) or your file, with the slots above and
# {OLD}, {NEW}.
# Without --prompt the shipped template (review.md next to SKILL.md) is used: it needs --brief, the
# brief's path, and puts --extra (what to judge in particular) in its {EXTRA} slot. A prompt file's
# {TAG}, {BRANCH}, {BASE}, {BRIEF}, {EXTRA}, {REF}, {ARM} ("-<arm>", for the arm's own
# worktree) and {REPORT} are filled in. {REPORT} is the
# implementer's report: every turn's, read from the brief <tag>'s state (sandbox-Claude: its stream;
# OpenCode: its sessions). --report <file> gives it instead (a Claude subagent's, which only you
# have). --allow-paid: the owner said a
# pay-per-use model may be picked. State goes to the brief folder "<tag>-review[-<arm>]" (sid,
# launch.txt), so watch.sh and brief-cost.sh work on it.
# --role brief_review reviews a brief before it is implemented: the brief committed on brief/<tag>
# (no --branch or --base), fetched into brief-review/<tag>-<sha7>, state in
# "<tag>-brief-review[-<arm>]". Models: models.json's "brief_review" role, else final_review's.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HARNESS_ROOT="$(cd "$here/../../.." && pwd)"
for lib in harness api models render report; do . "$HARNESS_ROOT/scripts/lib/$lib.sh"; done

project= tag= branch= base= role= prompt= model= arm= paid= brief= extra= extra_given= refetch= report=
while [ $# -gt 0 ]; do
    case "$1" in
        --project) project="$2"; shift 2 ;;
        --tag) tag="$2"; shift 2 ;;
        --branch) branch="$2"; shift 2 ;;
        --base) base="$2"; shift 2 ;;
        --role) role="$2"; shift 2 ;;
        --prompt) prompt="$2"; shift 2 ;;
        --brief) brief="$2"; shift 2 ;;
        --extra) extra="$2" extra_given=1; shift 2 ;;
        --model) model="$2"; shift 2 ;;
        --arm) arm="$2"; shift 2 ;;
        --report) report="$2"; shift 2 ;;
        --allow-paid) paid=--allow-paid; shift ;;
        --refetch) refetch=1; shift ;;
        -h|--help) sed -n '2,/^set /{/^set /!p}' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) die "unknown argument \"$1\"" ;;
    esac
done
kind=review refdir=review
if [ "$role" = brief_review ]; then
    [ -n "$project" ] && [ -n "$tag" ] && [ -n "$brief" ] || die "a brief review needs --project, --tag and --brief"
    [ -z "$branch$base$report" ] || die "a brief review takes no --branch, --base or --report: it reviews the brief on brief/$tag"
    branch="brief/$tag" kind=brief-review refdir=brief-review
elif [ -n "$refetch" ]; then
    [ -n "$project" ] && [ -n "$tag" ] && [ -n "$branch" ] || die "--refetch needs --project, --tag and --branch"
else
    [ -n "$project" ] && [ -n "$tag" ] && [ -n "$branch" ] && [ -n "$base" ] \
        || die "--project, --tag, --branch and --base are required"
fi
rereview=
if [ -n "$refetch" ]; then
    [ -z "$prompt" ] || [ -z "$extra" ] || die "--refetch takes --extra or --prompt, not both"
    [ -z "$prompt" ] || [ -f "$prompt" ] || die "no prompt file $prompt"
    [ -z "$extra_given" ] || [ -n "$extra" ] || die "--extra is empty: say what to check, or leave it out to only fetch"
    [ -z "$prompt$extra" ] || rereview=1
    [ -n "$rereview" ] || [ -z "$report" ] || die "--report goes into a re-review: give --extra or --prompt too"
else
if [ "$role" = brief_review ]; then
    [ -n "$prompt" ] || prompt="$here/../brief-review.md"
elif [ -z "$prompt" ]; then
    [ -n "$brief" ] || die "without --prompt the shipped review template is used, and it needs --brief <path of the brief>"
    prompt="$here/../review.md"
fi
case "$role" in task_review|final_review|brief_review) ;; *) die "--role must be task_review, final_review or brief_review" ;; esac
[ -f "$prompt" ] || die "no prompt file $prompt"
if [ -z "$model" ]; then
    eff="$(models_effective "$project")"
    model="$(models_pick "$(jq -c '.brief_review //= .final_review' <<<"$eff")" "$role" $paid)"
fi
fi
[ -z "$report" ] || [ -f "$report" ] || die "no report file $report"

repo="$(project_get "$project" owner_worktree)"
dir="$(brief_dir "$project" "$tag-$kind${arm:+-$arm}")"; mkdir -p "$dir"
# The tip being pushed names the ref the reviewer fetches it into, so verify and accept can name it.
sha="$(git -C "$repo" rev-parse --verify "refs/heads/$branch^{commit}")" || die "no branch $branch in $repo"
ref="$refdir/$tag-${sha:0:7}"
[ -z "$base" ] || [ "$(git -C "$repo" rev-parse -q --verify "$base^{commit}" || true)" != "$sha" ] \
    || die "nothing to review: $branch is at the base commit $base (--branch is a branch of $repo; see running-briefs, \"The final review\")"
[ "$kind" = review ] || [ "$(git -C "$repo" cat-file -t "$sha:$brief" 2>/dev/null)" = blob ] \
    || die "no brief $brief committed on $branch in $repo"
# verify_hint: a code review's ref is what gets verified and accepted; a brief review's is not.
verify_hint() { [ "$kind" != review ] || echo "chargehand: verify and accept: $ref" >&2; }
# load_report: sets body to the implementer's report and keeps it beside the messages.
load_report() {
    rm -f "$dir/implementer-report.md"; have_report= body=
    [ "$kind" = review ] || return 0
    if [ -n "$report" ]; then
        body="$(agent_text < "$report")"
    else
        body="$(implementer_report "$(brief_dir "$project" "$tag")")" \
            || echo "chargehand: warning: part of the implementer's report could not be read from the server" >&2
    fi
    max="${REPORT_MAX:-60000}"
    # The middle goes: the first turns hold the early rulings, the last ones the current state.
    [ "${#body}" -le "$max" ] || body="${body:0:max / 3}"$'\n(middle cut)\n'"${body: -$((max * 2 / 3))}"
    if [ -z "${body//[[:space:]]/}" ]; then
        echo "chargehand: warning: no implementer report for $tag (--report <file> gives one)" >&2
        body="No implementer report is available for this review."
    else
        printf '%s\n' "$body" > "$dir/implementer-report.md"; have_report=1
    fi
}
# fill: the slots of $text, and want: the verdict line it asks for. {REPORT} goes last, so nothing
# inside the report is taken for a placeholder.
fill() {
    case "$text" in
        *"Ready to merge"*) want="Ready to merge" ;;
        *"Ready to implement"*) want="Ready to implement" ;;
        *) want= ;;
    esac
    text="${text//\{TAG\}/"$tag"}"; text="${text//\{BRANCH\}/"$branch"}"; text="${text//\{BASE\}/"$base"}"
    text="${text//\{BRIEF\}/"$brief"}"; text="${text//\{REF\}/"$ref"}"
    text="${text//\{OLD\}/"$old"}"; text="${text//\{NEW\}/"${sha:0:7}"}"
    text="${text//\{ARM\}/"${arm:+-$arm}"}"
    text="${text//\{EXTRA\}/"$extra"}"
    if [[ "$text" == *'{REPORT}'* ]]; then text="${text//\{REPORT\}/"$body"}"
    elif [ -n "$have_report" ]; then
        echo "chargehand: warning: the prompt file has no {REPORT} slot, so the reviewer does not get the implementer's report" >&2
    fi
}
old= have_report= body= want=
# record_verdict: for watch.sh (exit 11), once the prompt has gone out.
record_verdict() { if [ -n "$want" ]; then echo "$want" > "$dir/verdict"; else rm -f "$dir/verdict"; fi; }
if [ -n "$refetch" ]; then
    [ -s "$dir/sid" ] || die "no review session for $tag in $dir (no sid): start the review first"
    # reviewed-ref.txt is the tip last put up for review; a plain --refetch moves only review-ref.txt.
    if [ ! -s "$dir/reviewed-ref.txt" ] && [ -s "$dir/review-ref.txt" ]; then
        cp "$dir/review-ref.txt" "$dir/reviewed-ref.txt"
        # A review started before reviewed-ref.txt: an earlier fetch may have moved review-ref.txt.
        assumed="$(<"$dir/reviewed-ref.txt")"
        echo "chargehand: warning: assuming the reviewer last reviewed ${assumed##*-} (review-ref.txt); if it was asked about another tip, write that ref to $dir/reviewed-ref.txt" >&2
    fi
    if [ -n "$rereview" ]; then
        [ ! -e "$dir/refetch.sending" ] \
            || die "a re-review was being sent when the last run stopped, so it may have arrived: compare the session's last prompt with $dir/refetch.txt; if it is there, write $(<"$dir/refetch.sending") to reviewed-ref.txt and review-ref.txt; either way delete $dir/refetch.sending, then run again"
        [ -s "$dir/reviewed-ref.txt" ] || die "no reviewed tip recorded in $dir (review-ref.txt): send your own prompt, or start the review again"
        old="$(<"$dir/reviewed-ref.txt")"; old="${old##*-}"
        [ "$old" != "${sha:0:7}" ] || die "nothing new since the reviewed tip $old: $branch has not moved"
    fi
    git -C "$repo" push -q agent-upstream "+$branch:refs/heads/$branch"
    if [ -n "$rereview" ]; then
        load_report
        setup=re-review-setup.md again=re-review.md
        [ "$kind" = review ] || { setup=brief-re-review-setup.md again=brief-re-review.md; }
        text="$(<"$here/../$setup")"$'\n\n'"$(<"${prompt:-$here/../$again}")"
    else
        text="$(<"$here/../refetch.md")"
    fi
    fill
    printf '%s\n' "$text" > "$dir/refetch.txt"
    jq -n --rawfile t "$dir/refetch.txt" '{text: $t}' > "$dir/refetch-request.json"
    sid="$(<"$dir/sid")"
    [ -z "$rereview" ] || printf '%s\n' "$ref" > "$dir/refetch.sending"
    rc=0; resp="$(oc_api POST "/api/session/$sid/prompt" "$dir/refetch-request.json")" || rc=$?
    # As in cross-review.sh: after these the prompt did not arrive; any other failure may have.
    case "$rc" in 22|7|2|75) rm -f "$dir/refetch.sending" ;; esac
    jq -e '.data.id' <<<"$resp" >/dev/null 2>&1 \
        || die "sending the fetch request to review session $sid failed${rereview:+ (if $dir/refetch.sending exists, it may have arrived: run again for how to check)}"
    record_verdict
    [ -z "$rereview" ] || printf '%s\n' "$ref" > "$dir/reviewed-ref.txt"
    printf '%s\n' "$ref" > "$dir/review-ref.txt"
    rm -f "$dir/refetch.sending"   # last: a crash before here must not let it be sent twice
    verify_hint
    echo "refetch $sid"
    exit 0
fi
# Refused before any side effect: a server that cannot see the clone must not cost the brief its
# review session id (cross-review.sh and --refetch need it) or push a branch nobody reviews.
oc_require_project_mounted "$project"
if [ -s "$dir/sid" ]; then
    n=1; while [ -e "$dir/sid.prev$n" ]; do n=$((n + 1)); done; mv "$dir/sid" "$dir/sid.prev$n"
fi
git -C "$repo" push -q agent-upstream "+$branch:refs/heads/$branch"
# In the project's agent clone (the server's own directory is the first project it mounted).
clone="$(project_get "$project" agent_clone)"
req="$(jq -n --arg t "${kind^} $tag${arm:+ ($arm)}" --arg p "${model%%/*}" --arg m "${model#*/}" --arg d "$clone" \
        --argjson perms "$(render_permissions "$here/../permissions.json")" \
        '{title: $t, agent: "build", model: {providerID: $p, id: $m}, location: {directory: $d}, permissions: $perms}')"
printf '%s\n' "$req" > "$dir/session-request.json"
load_report
text="$(<"$prompt")"
fill
printf '%s\n' "$text" > "$dir/launch.txt"
rm -f "$dir/refetch.sending"   # it belonged to an earlier session
sid="$(oc_launch "$dir")"
record_verdict
printf '%s\n' "$ref" > "$dir/review-ref.txt"; printf '%s\n' "$ref" > "$dir/reviewed-ref.txt"
verify_hint
echo "$model $sid"
