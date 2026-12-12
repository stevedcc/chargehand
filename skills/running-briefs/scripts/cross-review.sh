#!/usr/bin/env bash
# Two reviewers (different model families) reviewed the same tip: have each cross-examine the
# other's report in its own, existing review session (its context is cached, so this is cheap).
# Usage: cross-review.sh --project <name> --a <review> --b <review> [--tip <sha or ref>]
#        cross-review.sh --project <name> --a <review> --b <review> --collect
#        cross-review.sh --project <name> --a <review> --b <review> --second [--tip <sha or ref>]
# <review> is a review's state folder, or its name under the project's briefs (e.g. 07a-review,
# 07a-review-kimi), as start-review.sh writes it (sid, review-ref.txt).
# Send (default): reads each reviewer's report (its newest reply since its last prompt; the session
# must be idle), refuses an empty report or one holding "<tool_call>" (a model that wrote its tool
# calls as text never finished), fills the template cross-review.md ({TIP}, {REPORT}) with the
# OTHER reviewer's report and prompts each session. Saves cross.txt, cross-request.json and
# cross.sent (the prompt's message id) in each folder. --tip defaults to review-ref.txt.
# --collect: after watch.sh reports both idle, saves each reply as cross.md (cross2.md after
# --second) and prints, per reviewer, its "Withdrawn" and "Remaining disagreements" lists.
# --second: the one optional follow-up, only while disagreements remain: each reviewer gets the
# other's cross.md and answers only the disputes about its own findings (template cross-second.md).
# Never more than this one extra exchange.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HARNESS_ROOT="$(cd "$here/../../.." && pwd)"
for lib in harness api; do . "$HARNESS_ROOT/scripts/lib/$lib.sh"; done

project= a= b= tip= mode=send
while [ $# -gt 0 ]; do
    case "$1" in
        --project) project="$2"; shift 2 ;;
        --a) a="$2"; shift 2 ;;
        --b) b="$2"; shift 2 ;;
        --tip) tip="$2"; shift 2 ;;
        --collect) mode=collect; shift ;;
        --second) mode=second; shift ;;
        -h|--help) sed -n '2,18p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) die "unknown argument \"$1\"" ;;
    esac
done
[ -n "$project" ] && [ -n "$a" ] && [ -n "$b" ] || die "--project, --a and --b are required"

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

if [ -z "$tip" ]; then
    ra="$(cat "$da/review-ref.txt" 2>/dev/null || true)"; rb="$(cat "$db/review-ref.txt" 2>/dev/null || true)"
    [ -z "$ra" ] || [ -z "$rb" ] || [ "${ra##*-}" = "${rb##*-}" ] \
        || die "the reviewers reviewed different tips ($ra, $rb): cross-examine only reviews of one tip"
    tip="${ra:-$rb}"; [ -n "$tip" ] || tip="the tip you reviewed"
fi

# reply X: the newest reply of reviewer X since its last prompt, checked; dies with the reason.
reply() {
    local msgs text
    msgs="$(oc_api GET "/api/session/${sid[$1]}/message")" || die "could not read the messages of ${name[$1]} (session ${sid[$1]})"
    oc_newest_first <<<"$msgs" | jq -e '.data | (map(.type) | index("user")) as $u | .[0:$u] | any(.type == "idle")' >/dev/null \
        || die "${name[$1]} (session ${sid[$1]}) is not idle since its last prompt: wait for watch.sh to report it"
    text="$(oc_final_text <<<"$msgs")"
    [ -n "${text//[[:space:]]/}" ] || die "${name[$1]} (session ${sid[$1]}): its newest reply has no text, so there is no report to use"
    if grep -qF '<tool_call>' <<<"$text"; then
        die "${name[$1]} (session ${sid[$1]}): its newest reply holds tool calls written as text (<tool_call>), so it never finished; prompt it to continue with real tool calls"
    fi
    printf '%s\n' "$text"
}

# send X STAGE TEMPLATE REPORT: fill the template with REPORT and prompt reviewer X's session.
send() {
    local d="${dir[$1]}" text id
    text="$(<"$3")"; text="${text//\{TIP\}/"$tip"}"; text="${text//\{REPORT\}/"$4"}"
    printf '%s\n' "$text" > "$d/$2.txt"
    jq -n --rawfile t "$d/$2.txt" '{text: $t}' > "$d/$2-request.json"
    id="$(oc_api POST "/api/session/${sid[$1]}/prompt" "$d/$2-request.json" | jq -r '.data.id // empty')" || id=
    [ -n "$id" ] || die "sending the $2 prompt to ${name[$1]} (session ${sid[$1]}) failed"
    printf '%s\n' "$id" > "$d/$2.sent"
    echo "sent ${name[$1]} ${sid[$1]} $id"
}

# section HEADING < reply: the non-empty lines under a "## HEADING" (or "**HEADING**") line.
section() {
    awk -v h="$1" '
        /^[ \t]*#+[ \t]/ || /^[ \t]*\*\*[^*]+\*\*:?[ \t]*$/ {
            t = $0; gsub(/[#*:]/, "", t); gsub(/^[ \t]+|[ \t]+$/, "", t)
            on = (tolower(t) == tolower(h)); if (on) found = 1; next }
        on && NF { print }
        END { exit !found }'
}

watch_hint() { echo "chargehand: watch both (run_in_background): watch.sh --project $project ${name[A]} ${name[B]}; then: cross-review.sh --project $project --a $a --b $b --collect" >&2; }

case "$mode" in
send)
    for x in A B; do [ ! -e "${dir[$x]}/cross.sent" ] || die "the cross-examination was already sent to ${name[$x]} (${dir[$x]}/cross.sent): --collect, then --second if needed"; done
    rep_a="$(reply A)"; rep_b="$(reply B)"
    send A cross "$here/../cross-review.md" "$rep_b"
    send B cross "$here/../cross-review.md" "$rep_a"
    watch_hint ;;
second)
    for x in A B; do
        [ ! -e "${dir[$x]}/cross2.sent" ] || die "the follow-up was already sent to ${name[$x]}: there is never more than one extra exchange; take the remaining disagreements to the owner"
        [ -s "${dir[$x]}/cross.md" ] || die "no cross.md for ${name[$x]}: run --collect first"
    done
    disputes=
    for x in A B; do
        l="$(section "Remaining disagreements" < "${dir[$x]}/cross.md" | grep -viE '^[[:space:]*-]*none\.?[[:space:]]*$' || true)"
        [ -z "$l" ] || disputes=1
    done
    if [ -z "$disputes" ]; then echo "no remaining disagreements in either cross.md: nothing to follow up"; exit 0; fi
    send A cross2 "$here/../cross-second.md" "$(<"${dir[B]}/cross.md")"
    send B cross2 "$here/../cross-second.md" "$(<"${dir[A]}/cross.md")"
    watch_hint ;;
collect)
    if [ -e "$da/cross2.sent" ] && [ -e "$db/cross2.sent" ]; then stage=cross2
    elif [ -e "$da/cross.sent" ] && [ -e "$db/cross.sent" ]; then stage=cross
    else die "nothing to collect: the cross-examination was not sent to both (no cross.sent in both folders)"; fi
    rep_a="$(reply A)"; rep_b="$(reply B)"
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
