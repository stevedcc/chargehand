#!/usr/bin/env bash
# Two reviewers (different model families) reviewed the same tip: have each cross-examine the
# other's report in its own, existing review session (its context is cached, so this is cheap).
# Usage: cross-review.sh --project <name> --a <review> --b <review> [--tip <sha or ref>]
#        cross-review.sh --project <name> --a <review> --b <review> --collect [--prompt <id>]...
#        cross-review.sh --project <name> --a <review> --b <review> --second [--tip <sha or ref>]
# <review> is a review's state folder, or its name under the project's briefs (e.g. 07a-review,
# 07a-review-kimi), as start-review.sh writes it (sid, review-ref.txt).
# Send (default): reads each reviewer's report (all its text since its last prompt, so a report that
# a tool call split stays whole; the session must be idle), refuses an empty report or one holding
# a tool call written as text (a model that wrote its calls as text never finished; a report that
# only quotes "<tool_call>" is fine), fills the template cross-review.md ({TIP}, {REPORT}) with the
# OTHER reviewer's report and prompts each session. Saves report.md, cross.txt,
# cross-request.json and cross.sent (the prompt's user-message id) in each folder. A rerun skips a
# reviewer whose cross.sent message is on the server (so a partial send is finished by running
# it again) and uses that reviewer's saved report.md. --tip defaults to review-ref.txt.
# --collect: after watch.sh reports both idle, takes each reviewer's reply to the prompt in
# cross.sent (its text after that user message and before any later one),
# saves it as cross.md (cross2.md after --second) and prints, per reviewer, its "Withdrawn" and
# "Remaining disagreements" lists.
# --second: the one optional follow-up, only while disagreements remain: each reviewer gets the
# other's cross.md and answers only the disputes about its own findings (template cross-second.md).
# Never more than this one extra exchange.
# With --collect, a reply holding a tool call written as text is refused and kept as cross.refused.md
# (cross2.refused.md). Prompt that session to continue, then --collect --prompt <id of that
# "continue" message>: that reviewer's reply is taken from there (give it once per such reviewer).
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HARNESS_ROOT="$(cd "$here/../../.." && pwd)"
for lib in harness api; do . "$HARNESS_ROOT/scripts/lib/$lib.sh"; done

project= a= b= tip= mode=send prompts=()
while [ $# -gt 0 ]; do
    case "$1" in
        --project) project="$2"; shift 2 ;;
        --a) a="$2"; shift 2 ;;
        --b) b="$2"; shift 2 ;;
        --tip) tip="$2"; shift 2 ;;
        --collect) mode=collect; shift ;;
        --second) mode=second; shift ;;
        --prompt) prompts+=("$2"); shift 2 ;;
        -h|--help) sed -n '2,/^set /{/^set /!p}' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) die "unknown argument \"$1\"" ;;
    esac
done
[ -n "$project" ] && [ -n "$a" ] && [ -n "$b" ] || die "--project, --a and --b are required"
[ "${#prompts[@]}" -eq 0 ] || [ "$mode" = collect ] || die "--prompt goes with --collect"

# review_dir NAME-OR-DIR: the review's state folder; it must hold a sid.
review_dir() {
    local d
    if [[ "$1" == */* ]]; then d="$1"; else d="$(brief_dir "$project" "$1")" || exit 2; fi
    [ -s "$d/sid" ] || die "no review session in $d (no sid): start-review.sh writes it"
    printf '%s\n' "$d"
}
da="$(review_dir "$a")"; db="$(review_dir "$b")"
sa="$(<"$da/sid")"; sb="$(<"$db/sid")"
[ "$sa" != "$sb" ] || die "--a and --b name the same session ($sa)"
declare -A dir=([A]="$da" [B]="$db") sid=([A]="$sa" [B]="$sb") name=([A]="$(basename "$da")" [B]="$(basename "$db")")

# same_tip A B: whether two tips (review/<tag>-<sha7>, a sha of any length) name one commit.
same_tip() {
    local a="${1##*-}" b="${2##*-}"
    [ "$a" = "$b" ] && return 0
    [[ "$a" =~ ^[0-9a-f]{7,40}$ && "$b" =~ ^[0-9a-f]{7,40}$ ]] && { [[ "$a" == "$b"* ]] || [[ "$b" == "$a"* ]]; }
}
if [ -z "$tip" ]; then
    ra="$(cat "$da/review-ref.txt" 2>/dev/null || true)"; rb="$(cat "$db/review-ref.txt" 2>/dev/null || true)"
    [ -z "$ra" ] || [ -z "$rb" ] || same_tip "$ra" "$rb" \
        || die "the reviewers reviewed different tips ($ra, $rb): cross-examine only reviews of one tip"
    tip="${ra:-$rb}"; [ -n "$tip" ] || tip="the tip you reviewed"
fi

# messages X: reviewer X's message list.
messages() { oc_api GET "/api/session/${sid[$1]}/message" || die "could not read the messages of ${name[$1]} (session ${sid[$1]})"; }

# delivered X STAGE: X has STAGE.sent and the user message it names is on the server.
delivered() {
    local id; id="$(cat "${dir[$1]}/$2.sent" 2>/dev/null || true)"
    if [ -z "$id" ] && [ -e "${dir[$1]}/$2.sending" ]; then
        die "${name[$1]}: a $2 prompt was being sent when the last run stopped ($2.sending, no $2.sent), so it may have arrived: compare the session's last prompt with ${dir[$1]}/$2.txt; if it is there, write that user message's id to $2.sent, otherwise delete $2.sending, then run again"
    fi
    [ -n "$id" ] || return 1
    # A failed read must not count as "not delivered": that would send the prompt a second time.
    local m; m="$(messages "$1")" || exit 2
    jq -e --arg id "$id" 'any(.data[]?; .type == "user" and .id == $id)' <<<"$m" >/dev/null
}

# reply X [ANCHOR]: reviewer X's reply, checked; dies with the reason. Without ANCHOR the reply to
# its last prompt; with ANCHOR (a user-message id) the reply to that prompt: the messages after it
# and before the next user message. With STAGE, a refused text is kept as STAGE.refused.md.
reply() {
    local msgs text
    msgs="$(messages "$1")" || exit 2
    if [ -n "${2:-}" ]; then
        jq -e --arg id "$2" 'any(.data[]?; .type == "user" and .id == $id)' <<<"$msgs" >/dev/null \
            || die "${name[$1]} (session ${sid[$1]}): the prompt $2 (from its .sent file) is not in its message list"
        # Keep only the anchor and what follows it up to the next prompt: then "since the last prompt" is "since the anchor".
        msgs="$(oc_newest_first <<<"$msgs" | jq -c --arg id "$2" '.data |= (
            (map(.type == "user" and .id == $id) | index(true)) as $a | .[0:$a + 1]
            | (map(.type) | indices("user")) as $u | if ($u | length) > 1 then .[$u[-2] + 1:] else . end)')"
    fi
    oc_newest_first <<<"$msgs" | jq -e '.data | (map(.type) | index("user")) as $u | .[0:$u] | any(.type == "idle")' >/dev/null \
        || die "${name[$1]} (session ${sid[$1]}) has not finished its reply to ${2:-its last prompt}: wait for watch.sh to report it"
    text="$(oc_reply_text <<<"$msgs")"
    [ -n "${text//[[:space:]]/}" ] || die "${name[$1]} (session ${sid[$1]}): its reply since its last prompt has no text, so there is no report to use"
    if oc_has_tool_calls_as_text <<<"$text"; then
        [ -z "${3:-}" ] || printf '%s\n' "$text" > "${dir[$1]}/$3.refused.md"
        die "${name[$1]} (session ${sid[$1]}): its reply holds tool calls written as text (<tool_call>), so it never finished; prompt it to continue with real tool calls${3:+, then --collect --prompt <id of that message> (the refused text is in ${dir[$1]}/$3.refused.md)}"
    fi
    printf '%s\n' "$text"
}

# send X STAGE TEMPLATE REPORT: fill the template with REPORT and prompt reviewer X's session.
send() {
    local d="${dir[$1]}" text id
    text="$(<"$3")"; text="${text//\{TIP\}/"$tip"}"; text="${text//\{REPORT\}/"$4"}"
    printf '%s\n' "$text" > "$d/$2.txt"
    jq -n --rawfile t "$d/$2.txt" '{text: $t}' > "$d/$2-request.json"
    # Written before the POST: if the server takes the prompt but its answer is lost, a rerun finds
    # this marker without $2.sent and stops, instead of sending the prompt twice.
    : > "$d/$2.sending"
    local resp rc=0
    resp="$(oc_api POST "/api/session/${sid[$1]}/prompt" "$d/$2-request.json")" || rc=$?
    # 22: the server answered with an error; 7: nothing listened; 2: a config problem before any
    # request (or curl failed to start); 75: the API lock was not had in time (wrapper form). In each the prompt did not arrive, so the marker goes.
    # Any other failure (a timeout, a cut connection) keeps it.
    case "$rc" in 22|7|2|75) rm -f "$d/$2.sending" ;; esac
    id="$(jq -r '.data.id // empty' <<<"$resp" 2>/dev/null || true)"
    [ -n "$id" ] || die "sending the $2 prompt to ${name[$1]} (session ${sid[$1]}) failed"
    printf '%s\n' "$id" > "$d/$2.sent"; rm -f "$d/$2.sending"
    rm -f "$d/verdict"   # the reply to this prompt ends in lists, not in a verdict line
    echo "sent ${name[$1]} ${sid[$1]} $id"
}

# section HEADING < reply: the non-empty lines under a "## HEADING" (or "**HEADING**") line, up to
# the next "#" heading or the other section's bold heading. Other bold lines (a "**Note**") and
# fenced code blocks stay inside the section; a heading inside a fence does not end it.
section() {
    awk -v h="$1" '
        function norm(x) { gsub(/[#*:]/, "", x); gsub(/^[ \t]+|[ \t]+$/, "", x); return tolower(x) }
        /^[ \t]*(```|~~~)/ { fence = !fence; if (on) print; next }
        !fence && (/^[ \t]*#+[ \t]/ || (/^[ \t]*\*\*[^*]+\*\*:?[ \t]*$/ && (norm($0) == "withdrawn" || norm($0) == "remaining disagreements"))) {
            on = (norm($0) == tolower(h)); if (on) found = 1; next }
        on && NF { print }
        END { exit !found }'
}

# Each tip gets its own exchange: files from a cross-examination of an earlier tip (cross.tip) are
# moved to round-<that tip>/, so a new round after --refetch starts clean.
rotate_rounds() {
for x in A B; do
    d="${dir[$x]}"; old="$(cat "$d/cross.tip" 2>/dev/null || true)"
    # Compared by the sha suffix, as the tips of the two reviews are (review/<tag>-<sha7> and a bare
    # sha are the same tip); only that suffix is sanitised into the folder name.
    if [ -n "$old" ] && ! same_tip "$old" "$tip"; then
        sfx="${old##*-}"; sfx="${sfx//[^A-Za-z0-9._-]/_}"; r="$d/round-$sfx"; mkdir -p "$r"
        for f in report.md cross.txt cross-request.json cross.sent cross.sending cross.md cross.refused.md cross2.refused.md cross2.txt cross2-request.json cross2.sent cross2.sending cross2.md cross.tip; do
            if [ -e "$d/$f" ]; then mv "$d/$f" "$r/$f"; fi
        done
        echo "chargehand: ${name[$x]}: the exchange about $old moved to $r" >&2
    fi
done
}

watch_hint() { echo "chargehand: watch both (run_in_background): watch.sh --project $project ${name[A]} ${name[B]}; then: cross-review.sh --project $project --a $a --b $b --collect" >&2; }

case "$mode" in
send)
    rotate_rounds
    # A reviewer that already has its prompt (a rerun after a partial send) is skipped, and its
    # report comes from report.md: its session has moved on to answering.
    declare -A done_=() report=()
    for x in A B; do
        if delivered "$x" cross; then
            done_[$x]=1
            [ -s "${dir[$x]}/report.md" ] || die "${name[$x]} already has its prompt but no report.md is saved"
            report[$x]="$(<"${dir[$x]}/report.md")"
        else
            report[$x]="$(reply "$x")" || exit 2
        fi
    done
    [ -z "${done_[A]:-}" ] || [ -z "${done_[B]:-}" ] \
        || die "the cross-examination was already sent to both (cross.sent): --collect, then --second if needed"
    for x in A B; do
        [ -n "${done_[$x]:-}" ] || printf '%s\n' "${report[$x]}" > "${dir[$x]}/report.md"
        printf '%s\n' "$tip" > "${dir[$x]}/cross.tip"
    done
    for x in A B; do
        o=B; [ "$x" = A ] || o=A
        if [ -n "${done_[$x]:-}" ]; then rm -f "${dir[$x]}/verdict"   # recorded by hand (a lost answer): as after send()
            echo "already sent ${name[$x]} ${sid[$x]} $(<"${dir[$x]}/cross.sent")"
        else send "$x" cross "$here/../cross-review.md" "${report[$o]}"; fi
    done
    watch_hint ;;
second)
    declare -A done_=()
    for x in A B; do
        [ -s "${dir[$x]}/cross.md" ] || die "no cross.md for ${name[$x]}: run --collect first"
        ! delivered "$x" cross2 || done_[$x]=1
    done
    [ -z "${done_[A]:-}" ] || [ -z "${done_[B]:-}" ] \
        || die "the follow-up was already sent to both: there is never more than one extra exchange; take the remaining disagreements to the owner"
    disputes=
    for x in A B; do
        l="$(section "Remaining disagreements" < "${dir[$x]}/cross.md")" \
            || die "${name[$x]}'s cross.md has no \"Remaining disagreements\" section: read ${dir[$x]}/cross.md and ask it for the section, or take its disputes to the owner"
        l="$(grep -viE '^[[:space:]*-]*none\.?[[:space:]]*$' <<<"$l" || true)"
        [ -z "$l" ] || disputes=1
    done
    if [ -z "$disputes" ]; then echo "no remaining disagreements in either cross.md: nothing to follow up"; exit 0; fi
    for x in A B; do
        o=B; [ "$x" = A ] || o=A
        if [ -n "${done_[$x]:-}" ]; then rm -f "${dir[$x]}/verdict"   # recorded by hand (a lost answer): as after send()
            echo "already sent ${name[$x]} ${sid[$x]} $(<"${dir[$x]}/cross2.sent")"
        else send "$x" cross2 "$here/../cross-second.md" "$(<"${dir[$o]}/cross.md")"; fi
    done
    watch_hint ;;
collect)
    # A follow-up that reached one reviewer only: collecting now would reprint the first round.
    # A kept .sending marker counts as a follow-up that may have gone out: stop as --second would.
    n2=0; for d in "$da" "$db"; do [ ! -e "$d/cross2.sent" ] && [ ! -e "$d/cross2.sending" ] || n2=$((n2 + 1)); done
    for d in "$da" "$db"; do
        [ ! -e "$d/cross2.sending" ] || [ -e "$d/cross2.sent" ] \
            || die "$(basename "$d"): a follow-up prompt was being sent when the last run stopped (cross2.sending, no cross2.sent): run --second again, which says how to check it, then --collect"
    done
    [ "$n2" -ne 1 ] || die "the follow-up (--second) reached one reviewer only: run --second again to finish sending it, then --collect"
    if [ -e "$da/cross2.sent" ] && [ -e "$db/cross2.sent" ]; then stage=cross2
    elif [ -e "$da/cross.sent" ] && [ -e "$db/cross.sent" ]; then stage=cross
    else die "nothing to collect: the cross-examination was not sent to both (no cross.sent in both folders)"; fi
    # --prompt <id> replaces the anchor of the reviewer whose session holds that message.
    declare -A anchor=([A]="$(<"$da/$stage.sent")" [B]="$(<"$db/$stage.sent")")
    for id in "${prompts[@]}"; do
        found=
        for x in A B; do
            msgs="$(messages "$x")" || exit 2
            jq -e --arg id "$id" 'any(.data[]?; .type == "user" and .id == $id)' <<<"$msgs" >/dev/null || continue
            jq -e --arg id "$id" --arg sent "$(<"${dir[$x]}/$stage.sent")" 'def at($i): (first(.data[]? | select(.id == $i) | .time.created) // 0) | tonumber? // 0;
                at($id) >= at($sent)' <<<"$msgs" >/dev/null \
                || die "${name[$x]}: the prompt $id is older than the one this exchange sent ($stage.sent)"
            anchor[$x]="$id" found=1
        done
        [ -n "$found" ] || die "neither reviewer's session has a prompt $id"
    done
    rep_a="$(reply A "${anchor[A]}" "$stage")"; rep_b="$(reply B "${anchor[B]}" "$stage")"
    printf '%s\n' "$rep_a" > "$da/$stage.md"; printf '%s\n' "$rep_b" > "$db/$stage.md"
    for x in A B; do
        echo "== ${name[$x]} (${dir[$x]}/$stage.md)"
        for h in "Withdrawn" "Remaining disagreements"; do
            echo "$h:"
            if out="$(section "$h" < "${dir[$x]}/$stage.md")"; then
                printf '%s\n' "${out:-(empty)}" | sed 's/^/  /'
            else
                echo "  (no \"$h\" section: read the file)"
            fi
        done
    done | agent_text ;;
esac
