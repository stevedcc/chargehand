#!/usr/bin/env bash
# Print the model allocation a brief would get, and any problem with it.
# Usage: models.sh --project <name> [--role role=provider/model]... [--allow-paid]
# Exit 0 when usable, 3 when not (the problems are listed).
set -euo pipefail
HARNESS_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
. "$HARNESS_ROOT/scripts/lib/harness.sh"
. "$HARNESS_ROOT/scripts/lib/models.sh"
. "$HARNESS_ROOT/scripts/lib/render.sh"
project=; roles=(); paid=
while [ $# -gt 0 ]; do
    case "$1" in
        --project) project="$2"; shift 2 ;;
        --role) roles+=("$2"); shift 2 ;;
        --allow-paid) paid=--allow-paid; shift ;;
        -h|--help) sed -n '2,4p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) die "unknown argument \"$1\"" ;;
    esac
done
[ -n "$project" ] || die "--project is required"
eff="$(models_effective "$project" "${roles[@]}")"
models_render "$eff" $paid
env_drift "$project" >&2
# The brief writer needs this before writing: write at the level of the model that needs the most.
detail="$(jq -r '.implementer // [] | .[]' <<<"$eff" | while IFS= read -r m; do printf '`%s` %s\n' "$m" "$(models_detail "$m")"; done)"
[ -z "$detail" ] || echo "Brief detail: ${detail//$'\n'/; }"
if jq -e '(.implementer // [])[0] // "" | startswith("claude-sandbox/")' <<<"$eff" >/dev/null; then
    echo "Engine: the implementer is Claude Code in the sandbox ($(jq -r '.implementer[0]' <<<"$eff")): launch with start-sandbox-claude-brief.sh, not start-brief.sh"
fi
problems="$(models_check "$eff" "$(bash "$HARNESS_ROOT/skills/configuring-chargehand/scripts/check-config.sh" --families)")"
if [ -n "$problems" ]; then
    echo; echo "Problems:"; sed 's/^/  /' <<<"$problems"; exit 3
fi
