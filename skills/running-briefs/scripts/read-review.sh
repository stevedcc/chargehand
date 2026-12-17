#!/usr/bin/env bash
# Print a review session's report: the text of its whole reply since the last prompt (a report split
# by tool calls stays whole), with terminal control characters stripped (it is agent-authored text).
# Usage: read-review.sh --project <name> <tag>   (the review's folder name, e.g. 07a-review-glm)
# Exit 0 printed; 1 no reply yet, or the messages could not be read; 2 usage, or no session for the
# tag; 3 printed, but the session is still working on it; 4 printed, but the turn did not succeed;
# 5 printed, but the reply is longer than the messages fetched, so its beginning is missing.
set -euo pipefail
HARNESS_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
. "$HARNESS_ROOT/scripts/lib/harness.sh"
. "$HARNESS_ROOT/scripts/lib/api.sh"

project= tag=
while [ $# -gt 0 ]; do
    case "$1" in
        --project) [ $# -ge 2 ] || die "--project needs a name"; project="$2"; shift 2 ;;
        -h|--help) sed -n '2,/^set /{/^set /!p}' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        -*) die "unknown argument \"$1\"" ;;
        *) [ -z "$tag" ] || die "one tag at a time"; tag="$1"; shift ;;
    esac
done
[ -n "$project" ] && [ -n "$tag" ] || die "--project and a brief tag are required"
dir="$(brief_dir "$project" "$tag")"
[ -s "$dir/sid" ] || die "no session for brief $tag ($dir/sid)"
msgs="$(oc_api GET "/api/session/$(<"$dir/sid")/message?limit=1000")" \
    || { echo "chargehand: could not read the messages of $tag" >&2; exit 1; }
text="$(oc_reply_text <<<"$msgs")"
[ -n "${text//[[:space:]]/}" ] || { echo "chargehand: $tag has no reply yet" >&2; exit 1; }
printf '%s\n' "$text" | agent_text
# A finished turn leaves an idle message after its reply. (A prompt older than the messages fetched
# changes nothing: all of them are then newer than it.)
outcome="$(oc_newest_first <<<"$msgs" | jq -r '.data | (map(.type) | index("user")) as $u | .[0:$u]
    | map(select(.type == "idle")) | first | if . then .outcome // "succeeded" else "" end')"
case "$outcome" in
    succeeded) ;;
    "") echo "chargehand: $tag is still working: that is the reply so far" >&2; exit 3 ;;
    *) echo "chargehand: $tag's turn ended \"$outcome\": not a finished report" | agent_text >&2; exit 4 ;;
esac
if ! jq -e '.data | any(.type == "user")' <<<"$msgs" >/dev/null; then
    echo "chargehand: $tag's reply is longer than the messages fetched: its beginning is not shown" >&2; exit 5
fi
