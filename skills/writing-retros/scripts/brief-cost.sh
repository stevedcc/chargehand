#!/usr/bin/env bash
# Cost of a brief: for metered plans (OpenCode Go) the share of the monthly allowance it used
# ("% of month", the figure that runs out), plus subscription dollars for comparing plans. Takes the brief's session tree (plus any session in the
# brief's worktree), groups it by provider and model, and prices each group with that
# subscription's "pricing" in models.json: metered (OpenCode's reported cost against the model's
# monthly limit), per token kind, or one blended rate.
# A sandbox-Claude brief is costed from its runs' result events instead (exit 3 when none has cost
# or usage).
# Usage: brief-cost.sh --project <name> --tag <tag>
# Prints a table and writes cost.json in the brief's state folder.
set -euo pipefail
HARNESS_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
. "$HARNESS_ROOT/scripts/lib/harness.sh"
. "$HARNESS_ROOT/scripts/lib/api.sh"
project= tag=
while [ $# -gt 0 ]; do
    case "$1" in
        --project) project="$2"; shift 2 ;;
        --tag) tag="$2"; shift 2 ;;
        -h|--help) sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) die "unknown argument \"$1\"" ;;
    esac
done
dir="$(brief_dir "$project" "$tag")"
# A sandbox-Claude brief: no server sessions; its runs' result events carry usage and the CLI's
# own API-equivalent cost (total_cost_usd), per model in modelUsage when present. A subscription
# is not billed that amount: it is shown as such, and total_usd stays null.
if [ "$(cat "$dir/engine" 2>/dev/null)" = claude-sandbox ]; then
    # Only the stream files that exist (a run that never started has none): cat with no files
    # would read stdin, and a missing one would end the script under pipefail before exit 3.
    # Oldest first: stream.jsonl.prev1, prev2 ... (by number), then stream.jsonl, the newest run.
    streams=()
    while IFS= read -r f; do [ -f "$f" ] && streams+=("$f"); done < <(ls -1v "$dir"/stream.jsonl.prev* 2>/dev/null)
    [ ! -f "$dir/stream.jsonl" ] || streams+=("$dir/stream.jsonl")
    model="$(cat "$dir/model.txt" 2>/dev/null || echo claude-sandbox/unknown)"
    # One entry per run (stream file), oldest first: an interactive run has one result per turn,
    # whose cost and modelUsage are the conversation's totals so far (a resumed run's include the
    # earlier runs': measured on Claude Code 2.1.346), while usage is that turn's own. So each run
    # gives its last result with usage summed over its turns, and the brief's totals are the newest
    # run's cost and modelUsage with usage summed over every run.
    for sf in "${streams[@]}"; do
        jq -cR 'fromjson? // empty | select(.type == "result")' "$sf" 2>/dev/null | jq -cs 'if length == 0 then empty else
            (last + {usage: (if any(.[]; .usage != null) then
                (map(.usage // {}) | {input_tokens: (map(.input_tokens // 0) | add), output_tokens: (map(.output_tokens // 0) | add),
                  cache_read_input_tokens: (map(.cache_read_input_tokens // 0) | add),
                  cache_creation_input_tokens: (map(.cache_creation_input_tokens // 0) | add)}) else null end)}) end'
    done \
    | jq -s --arg model "${model#claude-sandbox/}" '
        def sum(f): map(f) | add // 0;
        def r2: if . == null then null else (. * 100 | round) / 100 end;
        map(select(.total_cost_usd != null or .usage != null or .modelUsage != null)) as $r
        | ($r | if length == 0 then [] else [last + {usage: (if any(.[]; .usage != null) then
              (map(.usage // {}) | {input_tokens: (map(.input_tokens // 0) | add), output_tokens: (map(.output_tokens // 0) | add),
                cache_read_input_tokens: (map(.cache_read_input_tokens // 0) | add),
                cache_creation_input_tokens: (map(.cache_creation_input_tokens // 0) | add)}) else null end)}] end) as $c
        | ($c | map(if (.modelUsage // {}) != {} then
              (.modelUsage | to_entries[] | {model: .key, input: (.value.inputTokens // 0), output: (.value.outputTokens // 0),
                  cache_read: (.value.cacheReadInputTokens // 0), cache_write: (.value.cacheCreationInputTokens // 0), cost: .value.costUSD})
            else {model: $model, input: (.usage.input_tokens // 0), output: (.usage.output_tokens // 0),
                  cache_read: (.usage.cache_read_input_tokens // 0), cache_write: (.usage.cache_creation_input_tokens // 0), cost: .total_cost_usd} end)) as $u
        | {engine: "claude-sandbox", runs: ($r | length),
           lines: ($u | group_by(.model) | map({provider: "claude-sandbox", model: .[0].model, sessions: ($r | length),
                input: sum(.input), output: sum(.output), cache_read: sum(.cache_read), cache_write: sum(.cache_write),
                form: "subscription (API-equivalent shown)",
                api_equivalent_usd: (if any(.[]; .cost == null) then null else (sum(.cost) | r2) end), usd: null})),
           api_equivalent_usd: ($c | if length == 0 or any(.[]; .total_cost_usd == null) then null else (sum(.total_cost_usd) | r2) end),
           total_usd: null}' > "$dir/cost.json"
    if [ "$(jq .runs "$dir/cost.json")" -eq 0 ]; then
        echo "chargehand: brief $tag has no result event with cost or usage (${#streams[@]} stream file(s)): its cost cannot be measured" >&2
        exit 3
    fi
    jq -r '(.lines[] | "\(.provider)/\(.model)\t\(.sessions) runs\t"
              + "\(((.input + .output + .cache_read + .cache_write) / 1e4 | round) / 100) M tokens\t\(.form)\t"
              + (if .api_equivalent_usd == null then "-" else "$\(.api_equivalent_usd)" end)),
           "Total (API-equivalent, not billed on a subscription)\t\t\t\t" + (if .api_equivalent_usd == null then "-" else "$\(.api_equivalent_usd)" end)' "$dir/cost.json"
    exit 0
fi
[ -s "$dir/sid" ] || die "no session for brief $tag ($dir/sid)"
# A resumed brief (resume after a quota stop) keeps its earlier sessions in sid.prev*, a launch
# whose message failed in sid.failed-*; all count.
# The session list easily exceeds the 128 KB argument limit, so it goes to jq on stdin.
oc_sessions \
| jq --slurpfile m "$HARNESS_CONFIG_DIR/models.json" --argjson roots "$(cat "$dir/sid" "$dir"/sid.prev* "$dir"/sid.failed-* 2>/dev/null | jq -R . | jq -s .)" --arg wt "/.worktrees/$tag" '
    def sum(f): map(f) | add // 0;
    def r2: if . == null then null else (. * 100 | round) / 100 end;
    .data as $d
    | def kids($id): $d[] | select(.parentID == $id) | .id, kids(.id);
      ([$roots[] | ., kids(.)]) as $tree
    | [ $d[] | select(. as $s | ($tree | index($s.id)) != null or (($s.location.directory // "") | endswith($wt))) ]
    | map(.model //= {providerID: "unknown", id: "unknown"})
    | group_by([.model.providerID, .model.id])
    | map({provider: .[0].model.providerID, model: .[0].model.id, sessions: length,
           cost: sum(.cost // 0), input: sum(.tokens.input),
           output: sum(.tokens.output + (.tokens.reasoning // 0)),
           cache_read: sum(.tokens.cache.read // 0), cache_write: sum(.tokens.cache.write // 0)})
    | map(. as $g | ($m[0].subscriptions[$g.provider].pricing // null) as $p
          | . + ( if $p == null then {form: "no rate", usd: null}
                  elif $p.metered != null then
                      ($p.metered.model_limit_usd[$g.model] // null) as $lim
                      | if $lim == null then {form: "no limit for \($g.model)", usd: null}
                        else {form: "metered", pct_of_month: ($g.cost / $lim * 100), usd: ($g.cost / $lim * $p.metered.plan_usd)} end
                  elif ($p.per_mtok | type) == "number" then
                      {form: "blended", usd: (($g.input + $g.output + $g.cache_read + $g.cache_write) / 1e6 * $p.per_mtok)}
                  else
                      {form: "per kind", usd: (($g.input * ($p.per_mtok.input // 0) + $g.output * ($p.per_mtok.output // 0)
                          + $g.cache_read * ($p.per_mtok.cache_read // 0) + $g.cache_write * ($p.per_mtok.cache_write // 0)) / 1e6)}
                  end ))
    | map(.usd |= r2 | if .pct_of_month then .pct_of_month |= r2 else . end)
    | {lines: ., total_usd: (sum(.usd // 0) | r2),
       metered_pct_of_month: (map(select(.pct_of_month != null)) | group_by(.provider)
                               | map({key: .[0].provider, value: (sum(.pct_of_month) | r2)}) | from_entries)}' > "$dir/cost.json"
jq -r '(.lines[] | "\(.provider)/\(.model)\t\(.sessions) sessions\t"
          + "\(((.input + .output + .cache_read + .cache_write) / 1e4 | round) / 100) M tokens\t\(.form)\t"
          + (if .pct_of_month == null then "" else "\(.pct_of_month)% of month" end) + "\t"
          + (if .usd == null then "-" else "$\(.usd)" end)),
       (.metered_pct_of_month | to_entries[] | "\(.key) meter\t\t\t\t\(.value)% of month\t"),
       "Total\t\t\t\t\t$\(.total_usd)"' "$dir/cost.json" \
| awk -F'\t' '   # aligned columns without the column tool (not installed everywhere)
    { for (i = 1; i <= NF; i++) { c[NR, i] = $i; if (length($i) > w[i]) w[i] = length($i) }
      if (NF > nf) nf = NF; n = NR }
    END { for (r = 1; r <= n; r++) { line = ""
            for (i = 1; i <= nf; i++) { line = line c[r, i]; if (i < nf) line = line sprintf("%*s", w[i] - length(c[r, i]) + 2, "") }
            sub(/ +$/, "", line); print line } }'
