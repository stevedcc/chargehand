# Model allocation: models.json (subscriptions and roles), optional per-project "roles", and
# per-brief role=provider/model overrides. Source after harness.sh.
ROLES=(implementer task_review final_review low_level)

# How much of the "how" a brief must decide, per implementer model: models.json's "brief_detail"
# ({"provider/model": level}), an ordered scale light < medium < full; no entry reads as full.
# Only light and full are defined so far (medium: issue #42).
models_detail() {
    jq -r --arg m "$1" '.brief_detail[$m] // "full"' "$HARNESS_CONFIG_DIR/models.json"
}
_detail_rank() { case "$1" in light) echo 1 ;; medium) echo 2 ;; full) echo 3 ;; *) return 1 ;; esac; }

# brief_detail_check MODEL REPO TAG TARGET BRIEF [FORCE]: the brief's "Detail: light|full" header
# line (before its first "## ") against what MODEL needs. A brief lighter than that dies unless
# FORCE is 1; a heavier one, or one with no line (read as full), is only warned about. The brief is
# read from brief/TAG, else from TARGET. An empty MODEL (no implementer named) checks nothing.
brief_detail_check() {
    local model="$1" repo="$2" tag="$3" target="$4" brief="$5" force="${6:-0}" text line level need have want
    text="$(git -C "$repo" cat-file blob "refs/heads/brief/$tag:$brief" 2>/dev/null \
        || git -C "$repo" cat-file blob "refs/heads/$target:$brief")" || die "cannot read the brief $brief"
    line="$(awk '{ sub(/\r$/, "") } /^## / { exit } /^Detail:/ { print; exit }' <<<"$text")"
    if [ -z "$line" ]; then
        level=full
        echo "chargehand: warning: the brief has no \"Detail:\" line: treated as full" >&2
    else
        level="${line#Detail:}"; level="${level//[[:space:]]/}"
        _detail_rank "$level" >/dev/null || die "the brief says \"$line\": write \"Detail: light\" or \"Detail: full\""
    fi
    if [ -z "$model" ]; then
        [ "$level" = full ] || echo "chargehand: warning: $level brief, not checked against an implementer: pass --model" >&2
        return 0
    fi
    need="$(models_detail "$model")"
    want="$(_detail_rank "$need")" || die "models.json brief_detail $model: \"$need\" is not light or full"
    have="$(_detail_rank "$level")"
    if [ "$have" -lt "$want" ]; then
        [ "$force" = 1 ] || die "the brief is $level but $model needs $need: add the detail, pick another implementer, or --force"
        echo "chargehand: warning: the brief is $level but $model needs $need: launching anyway (--force)" >&2
    elif [ "$have" -gt "$want" ] && [ -n "$line" ]; then
        echo "chargehand: warning: the brief is $level, more detail than $model needs ($need)" >&2
    fi
}

models_effective() {
    local project="$1"; shift
    local models="$HARNESS_CONFIG_DIR/models.json" pfile overrides='{}' o
    [ -f "$models" ] || die "missing config file $models"
    pfile="$(project_file "$project")" || exit 2
    [ -f "$pfile" ] || die "missing config file $pfile"
    for o in "$@"; do
        [[ "$o" =~ ^([a-z_]+)=([^/=]+/[^/=]+)$ ]] || die "bad role override \"$o\" (want role=provider/model)"
        overrides="$(jq -c --arg r "${BASH_REMATCH[1]}" --arg m "${BASH_REMATCH[2]}" '.[$r] = [$m]' <<<"$overrides")"
    done
    jq -c --argjson o "$overrides" --slurpfile p "$pfile" '.roles * ($p[0].roles // {}) * $o' "$models"
}

# The sandbox-Claude engine: "claude-sandbox/<model>" in a project's implementer role means Claude
# Code run headless as the agent user (start-sandbox-claude-brief.sh), <model> being what its
# --model takes (opus, sonnet, a full model name). It is no OpenCode subscription, its family is
# "claude", and it may only implement: reviews stay with OpenCode models.
CLAUDE_ENGINE=claude-sandbox

# jq definitions shared by check and render: provider, family, and "still running today".
_MODELS_JQ_DEFS='
  def prov: split("/")[0];
  def fam: . as $m | if ($m | prov) == "claude-sandbox" then "claude"
    else (($fams[$m] // ($m | split("/")[1])) | ascii_downcase | split("-")[0]) end;
  def live($s; $today): [ .[] | select(($s[prov].ends // "9999-12-31") >= $today) ];
'

# models_check EFFECTIVE [FAMILIES]: problems, one per line; no output means usable. Every live
# reviewer model is compared with every live implementer model, fallbacks included, so a fallback
# switch cannot put a model's own family on its review. FAMILIES maps
# provider/model to the server's model family; without it the id's first word stands in.
models_check() {
    local eff="$1" fams="${2:-}" today="${HARNESS_TODAY:-$(date +%F)}" roles
    [ -n "$fams" ] || fams='{}'
    roles="$(printf '%s\n' "${ROLES[@]}" | jq -R . | jq -sc .)"
    jq -r --argjson e "$eff" --arg today "$today" --argjson roles "$roles" --argjson fams "$fams" "$_MODELS_JQ_DEFS"'
      .subscriptions as $s
      | ( $roles[] as $r | select(($e[$r] // []) | length == 0) | "role \($r): no model" ),
        ( $e | to_entries[] | .key as $r | .value[] as $m
          | select($s[$m | prov] == null and ($m | prov) != "claude-sandbox")
          | "role \($r): \($m): provider \($m | prov) is not one of your subscriptions" ),
        ( $e | to_entries[] | .key as $r | select($r != "implementer") | .value[] as $m
          | select(($m | prov) == "claude-sandbox")
          | "role \($r): \($m): the claude-sandbox engine only implements; this role needs an OpenCode model" ),
        ( $e.implementer // [] | select(any(.[]; prov == "claude-sandbox") and any(.[]; prov != "claude-sandbox"))
          | "role implementer: \(join(", ")) mixes the claude-sandbox engine with OpenCode models; neither engine can fall back to the other, so name one engine'"'"'s models only" ),
        ( $e.implementer // [] | .[] as $m | select(($m | prov) == "claude-sandbox")
          | select(($m | split("/")[1:] | join("/")) | test("^[A-Za-z0-9][A-Za-z0-9._-]*(\\[1m\\])?$") | not)
          | "role implementer: \($m): not a model name Claude Code'"'"'s --model takes (letters, digits, . _ -, optional [1m])" ),
        ( $e | to_entries[] | .key as $r | (.value[0] // empty) as $m
          | ($s[$m | prov].ends // empty) as $end | select($end < $today)
          | "role \($r): subscription \($m | prov) ended on \($end); put another model first" ),
        ( ["task_review", "final_review"][] as $r
          | ($e[$r] // [] | live($s; $today))[] as $m
          | ($e.implementer // [] | live($s; $today) | to_entries[]) as $i
          | select(($m | fam) == ($i.value | fam))
          | if $i.key == 0 then "role \($r): \($m) is the same model family as the implementer"
            else "role \($r): \($m) shares a family with implementer fallback \($i.value)" end ),
        ( .brief_detail // {} | to_entries[] | select(.value != "light" and .value != "medium" and .value != "full")
          | "brief_detail \(.key): \"\(.value)\" is not light or full" )
    ' "$HARNESS_CONFIG_DIR/models.json"
}

# models_render EFFECTIVE [--allow-paid]: the model block of a launch message. A model of a
# subscription with "pay_per_use": true is marked: not to be used until the orchestrator says so
# (or, with --allow-paid, allowed by the owner for this brief).
models_render() {
    local eff="$1" allow=false today="${HARNESS_TODAY:-$(date +%F)}"
    [ "${2:-}" != --allow-paid ] || allow=true
    jq -r --argjson e "$eff" --arg today "$today" --argjson fams '{}' --argjson allow "$allow" "$_MODELS_JQ_DEFS"'
      .subscriptions as $s
      | def mark: "`\(.)`" + (if $s[prov].pay_per_use == true
            then (if $allow then " (pay-per-use, allowed by the owner for this brief)"
                  else " (pay-per-use: only after the orchestrator says so in a prompt)" end) else "" end);
        def line($label; $r): ($e[$r] | live($s; $today)) as $l
          | "- \($label): \($l[0] | mark)"
            + (if ($l | length) > 1 then "; fallback: " + ([$l[1:][] | mark] | join(", ")) else "" end);
        "Models for this brief. Use exactly these; switch to a fallback only on a quota, rate-limit or authentication error, and record the switch and the error in your completion report:",
        line("this session and its implementer subagents"; "implementer"),
        line("per-task reviews and re-reviews"; "task_review"),
        line("final whole-branch review"; "final_review"),
        "- If you switch to a fallback, the reviewer must still be from a different family than the model that wrote the code; if none is left, stop and report. On a quota error with no flat-rate fallback left, stop and report.",
        "- pattern-applier: pinned in its agent definition; do not override it.",
        "Allowed providers: " + ([$s | to_entries[] | select((.value.ends // "9999-12-31") >= $today) | "`\(.key)/`"] | join(", ")) + ". Never any other provider."
    ' "$HARNESS_CONFIG_DIR/models.json"
}

# models_busy PROVIDER: how many of PROVIDER's sessions are busy (oc_busy_session_ids's rules).
# Sessions whose activity cannot be read are not counted, and that alone never fails it (a capacity
# hint; the callers run under set -euo pipefail). A config error that dies is still fatal, on
# purpose. Needs api.sh.
models_busy() {
    { oc_busy_session_ids "$1" || true; } | awk 'END { print NR }'
}

# models_pick EFFECTIVE ROLE [--allow-paid]: the role's first live model whose provider is under its
# "max_busy_sessions" (a subscription with a short usage window, e.g. Z.ai's 5 hours, can't take
# two heavy sessions at once). All capped: the first model anyway, with a warning. A pay-per-use
# model ("pay_per_use": true) is never picked unless --allow-paid (the owner's explicit yes).
# Needs api.sh.
models_pick() {
    local eff="$1" role="$2" allow=false today="${HARNESS_TODAY:-$(date +%F)}" m p max busy first=
    [ "${3:-}" != --allow-paid ] || allow=true
    while read -r m; do
        [ -n "$m" ] || continue
        [ -n "$first" ] || first="$m"
        p="${m%%/*}"
        max="$(jq -r --arg p "$p" '.subscriptions[$p].max_busy_sessions // empty' "$HARNESS_CONFIG_DIR/models.json")"
        if [ -n "$max" ]; then
            busy="$(models_busy "$p")"
            if [ "$busy" -ge "$max" ]; then
                echo "chargehand: skipping $m for $role: $p: $busy busy session(s), limit $max" >&2
                continue
            fi
        fi
        echo "$m"; return 0
    done < <(jq -r --argjson e "$eff" --arg r "$role" --arg today "$today" --argjson allow "$allow" "$_MODELS_JQ_DEFS"'
        .subscriptions as $s | ($e[$r] // []) | live($s; $today)[]
        | select($allow or ($s[. | prov].pay_per_use != true))' "$HARNESS_CONFIG_DIR/models.json")
    [ -n "$first" ] || die "no live flat-rate model for $role (a pay-per-use model needs --allow-paid, with the owner's yes)"
    echo "chargehand: every model for $role is at its busy limit; using $first anyway" >&2
    echo "$first"
}

# models_claude_pick EFFECTIVE: the implementer role's first live claude-sandbox model (the whole
# "claude-sandbox/<model>"); dies when the role names none.
models_claude_pick() {
    local m today="${HARNESS_TODAY:-$(date +%F)}"
    m="$(jq -r --argjson e "$1" --arg today "$today" --argjson fams '{}' "$_MODELS_JQ_DEFS"'
        .subscriptions as $s | ($e.implementer // []) | live($s; $today)
        | map(select(prov == "claude-sandbox")) | first // empty' "$HARNESS_CONFIG_DIR/models.json")"
    [ -n "$m" ] || die "the implementer role names no claude-sandbox/<model> (models.json or the project's roles; per brief: --role implementer=claude-sandbox/<model>)"
    printf '%s\n' "$m"
}

# models_render_claude EFFECTIVE MODEL: the model block of a sandbox-Claude launch prompt. MODEL is
# the claude-sandbox/<model> the launcher pins; the review roles are named so the implementer
# knows who reviews it, never so it starts them.
models_render_claude() {
    local today="${HARNESS_TODAY:-$(date +%F)}"
    jq -r --argjson e "$1" --arg m "$2" --arg today "$today" --argjson fams '{}' "$_MODELS_JQ_DEFS"'
      .subscriptions as $s
      | def first_live($r): ($e[$r] // [] | live($s; $today) | first // "none") | "`\(.)`";
        "Models for this brief:",
        "- this session and its Task subagents: Claude Code, `\($m)` (the launcher pins it; never pass another model to a subagent).",
        "- per-task and final reviews: not yours. The orchestrator has them done by OpenCode models of another family (task reviews \(first_live("task_review")), final review \(first_live("final_review"))) after you report.",
        "- On a quota, rate-limit or authentication error, stop and report: the orchestrator resumes the session."
    ' "$HARNESS_CONFIG_DIR/models.json"
}
