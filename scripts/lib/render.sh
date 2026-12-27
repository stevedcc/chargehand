# Rendering of generated files: session permissions, and the root-owned files setup installs.
# Source after harness.sh.

# render_permissions BASE_FILE: the base rules plus a shell deny for sudo and each forbidden tool.
render_permissions() {
    local tools dirs
    tools="$( { echo sudo; forbidden_tools; } | jq -R . | jq -sc .)"
    dirs="$(printf '%s\n' "${@:2}" | jq -R 'select(. != "")' | jq -sc .)"
    jq -c --argjson tools "$tools" --argjson dirs "$dirs" '. + [$tools[] | {action: "shell", resource: "\(.)*", effect: "deny"}]
        + [$dirs[] | {action: "external_directory", resource: "\(.)/**", effect: "allow"}]' "$1"
}

# render_rules TEMPLATE [RULES_FILE]: the implementer rules with the owner's forbidden tools, the
# installed rules path (default /usr/local/share/chargehand/rules.md) and its folder filled in.
render_rules() {
    local list="" t text rules="${2:-/usr/local/share/chargehand/rules.md}"
    while IFS= read -r t; do [ -n "$t" ] && list+=", \`$t\`"; done < <(forbidden_tools)
    text="$(<"$1")"
    text="${text//\{\{RULES_FILE\}\}/$rules}"
    text="${text//\{\{RULES_DIR\}\}/${rules%/*}}"
    printf '%s\n' "${text//\{\{FORBIDDEN_TOOLS\}\}/$list}"
}

# render_opencode_config EXISTING_FILE SHARE_DIR LOW_LEVEL_MODEL [SUPERPOWERS=yes|no]: the agent
# user's opencode.json. Keeps every existing key (plugins, providers ...), adds the rules to
# "instructions" once, defines the harness subagent with its prompt inlined (OpenCode v2's
# agents take the prompt as text in "system"), and adds the Superpowers plugin pinned to
# SUPERPOWERS_VERSION when no plugin entry names superpowers (the implementer rules use its
# skills). A string entry for the official repository (github.com/obra/superpowers or
# github:obra/superpowers, any URL form, pinned or not) is replaced by the current pin, so a new
# SUPERPOWERS_VERSION reaches the agent at the next setup; any other superpowers entry (a fork, or
# an object entry {"package": ..., "options": ...}) is kept and counts as present. "no" leaves
# plugins alone. A test-runner agent left by an older setup is removed.
#
# Pinned on purpose: OpenCode installs a git plugin once into its cache and never fetches it
# again, so an unpinned entry froze the agents on whatever was current at setup (6.4.2 while the
# orchestrator ran 7.0.2, issue #31). Renovate moves this tag (renovate.json).
# renovate: datasource=github-tags depName=obra/superpowers
SUPERPOWERS_VERSION="v7.1.0"
render_opencode_config() {
    local existing='{}' agents="$HARNESS_ROOT/implementer/agents"
    [ -f "$1" ] && existing="$(<"$1")"
    jq --arg share "$2" --arg m "$3" --arg sp "${4:-yes}" \
       --arg pin "superpowers@git+https://github.com/obra/superpowers.git#$SUPERPOWERS_VERSION" \
       --rawfile pa "$agents/pattern-applier.md" '
      def official: type == "string" and test("(^|[^A-Za-z0-9.-])github(\\.com)?[:/]obra/superpowers(\\.git)?(#.*)?$");
      (.instructions // []) as $i
      | .instructions = ($i - [$share + "/rules.md"] + [$share + "/rules.md"])
      | if $sp == "yes" then
          .plugins = ((.plugins // []) | map(if official then $pin else . end))
          | if (.plugins | map(tostring) | any(test("superpowers")) | not) then .plugins += [$pin] else . end
        else . end
      | .agents = ((.agents // {}) | del(.["test-runner"])) + {
          "pattern-applier": {
            description: "Applies an already-designed change (a reference commit) to further locations. Use only for tasks marked \"apply pattern\" whose reference commit exists and was reviewed.",
            mode: "subagent", model: $m, system: $pa } }' <<<"$existing"
}

# render_env PROJECT_FILE NAME: the root-owned /etc/chargehand/<name>.env the launcher sources.
# Lists are newline-separated; a leading ~ in toolchain and PATH entries means the agent's home.
render_env() {
    local f="$1" k
    for k in agent_clone mirror target_branch; do
        jq -e --arg k "$k" '.[$k] != null' "$f" >/dev/null || die "$f: missing key \"$k\""
    done
    q() { printf '%s=%q\n' "$1" "$2"; }
    q PROJECT "$2"
    q AGENT_CLONE "$(jq -r .agent_clone "$f")"
    q MIRROR "$(jq -r .mirror "$f")"
    q TARGET_BRANCH "$(jq -r .target_branch "$f")"
    q TEST_FILTER "$(jq -r '.test_filter // "."' "$f")"
    q VERIFY_BUILD "$(jq -r '.verify_build // ""' "$f")"
    q VERIFY_TESTS "$(jq -r '(.verify_tests // [])[]' "$f")"
    q VERIFY_TIMEOUT_MIN "$(jq -r '.verify_timeout_min // 60' "$f")"
    q E2E_COMMAND "$(jq -r '.e2e_command // ""' "$f")"
    q E2E_VERIFY_FIRST "$(jq -r '.e2e_verify_first // 21' "$f")"
    q E2E_INSTANCES "$(jq -r '.e2e_instances_per_run // 3' "$f")"
    q E2E_STOP "$(jq -r '.e2e_stop // ""' "$f")"
    q TOOLCHAIN_RO "$(jq -r '(.toolchain.ro // [])[]' "$f")"
    q TOOLCHAIN_RW "$(jq -r '(.toolchain.rw // [])[]' "$f")"
    q PATH_PREPEND "$(jq -r '(.path_prepend // [])[]' "$f")"
    q SANDBOX_ENV "$(jq -r '(.sandbox_env // {}) | to_entries[] | "\(.key)=\(.value)"' "$f")"
    q SELFTEST_EXTRA "$(jq -r '(.selftest_extra // [])[] | "\(.name)\t\(.cmd)"' "$f")"
    local exch; exch="$(exchange_dir "$f" "$2")" || exit 2
    q EXCHANGE "$exch"
    local parent min
    parent="$(private_tmp_parent)" && min="$(private_tmp_max_age_min)" || exit 2
    q PRIVATE_TMP_PARENT "$parent"
    q PRIVATE_TMP_MAX_AGE_MIN "$min"
    # The sandbox-Claude engine (config.json "claude_code"); a leading ~ is the agent's home.
    if claude_code_enabled; then
        q CLAUDE_ENABLED 1
        local key k var def v
        for key in 'bin:CLAUDE_BIN:~/.local/bin/claude' 'install_dir:CLAUDE_INSTALL_DIR:~/.local/share/claude' \
                   'config_dir:CLAUDE_STATE_DIR:~/.claude' 'config_file:CLAUDE_CONFIG_FILE:~/.claude.json'; do
            IFS=: read -r k var def <<<"$key"
            v="$(claude_code_get "$k" "$def")"
            # config_file may be "" (not bound); everything else must be a path.
            if [ -n "$v" ] || [ "$k" != config_file ]; then
                [[ "$v" == /* || "$v" == "~/"* ]] && [[ "$v" != *..* ]] \
                    || die "config.json: claude_code.$k must be an absolute path or start with ~/ (got \"$v\")"
            fi
            q "$var" "$v"
        done
    else
        q CLAUDE_ENABLED 0
    fi
}

# private_tmp_parent: config.json "private_tmp".parent, the folder that holds the sandboxes' private
# /tmp folders, chargehand-<agent> and chargehand-<agent>-verify (a leading ~ is the agent's home).
# Only the parent is configurable: old entries in those folders are deleted, so their own names are
# fixed and a slip here can never point the cleaning at anything else.
private_tmp_parent() {
    local v; v="$(jq -r '.private_tmp.parent // "/var/tmp"' "$HARNESS_CONFIG_DIR/config.json" 2>/dev/null)" || v=
    [ -f "$HARNESS_CONFIG_DIR/config.json" ] || v=/var/tmp
    [[ "$v" == /* || "$v" == "~" || "$v" == "~/"* ]] && [[ "$v" != *..* && "$v" != *[[:space:]]* ]] \
        || die "config.json: private_tmp.parent must be an absolute path or start with ~/, without spaces (got \"$v\")"
    # The sandbox compares paths with it as text.
    case "$v/" in *//*/* | */./*) die "config.json: private_tmp.parent must not have // or /./ in it (got \"$v\")" ;; esac
    v="${v%/}"; [ -n "$v" ] || die "config.json: private_tmp.parent cannot be /"
    printf '%s\n' "$v"
}
# private_tmp_max_age_min: config.json "private_tmp".max_age_days (default 2, fractions allowed) in
# minutes; 0 means nothing is deleted.
private_tmp_max_age_min() {
    [ -f "$HARNESS_CONFIG_DIR/config.json" ] || { echo 2880; return; }
    jq -er '(.private_tmp | if type == "object" and has("max_age_days") then .max_age_days else 2 end)
        | if type == "number" and . >= 0 and . <= 3650 then (. * 1440 | ceil) else error("bad") end' \
        "$HARNESS_CONFIG_DIR/config.json" 2>/dev/null \
        || die "config.json: private_tmp.max_age_days must be a number of days, 0 to 3650"
}
# render_tmpfiles PARENT AGENT: keeps systemd-tmpfiles (30 days in /var/tmp on most systems) out of
# the private /tmp folders, those of a version that kept them in /tmp too: it knows nothing about
# git work that exists nowhere else.
render_tmpfiles() {
    printf '# Managed by chargehand setup-agent-user.sh\n'
    printf 'x %s\n' "$1/chargehand-$2" "$1/chargehand-$2-verify" "/tmp/chargehand-$2" "/tmp/chargehand-$2-verify"
}

# env_drift NAME: one warning line when the root-owned settings setup installed for project NAME
# ($CHARGEHAND_ETC/NAME.env) are not what projects/NAME.json renders to now (a rename or an edit,
# setup not run again). Quiet when nothing is installed, or the project file cannot be rendered.
env_drift() {
    local env="${CHARGEHAND_ETC:-/etc/chargehand}/$1.env" now keys
    [ -e "$env" ] || return 0
    [ -r "$env" ] || { echo "warning: $1: cannot read the installed settings $env, so they are not checked"; return 0; }
    now="$( (render_env "$(project_file "$1")" "$1") 2>/dev/null)" || return 0
    # The keys of the lines only one side has.
    keys="$(diff <(printf '%s\n' "$now" | sort) <(sort "$env") | sed -n 's/^[<>] \([A-Z0-9_]\{1,\}\)=.*/\1/p' | sort -u | tr '\n' ' ')" || true
    [ -z "$keys" ] || echo "warning: $1: the installed settings differ from projects/$1.json (${keys% }): run setup-agent-user.sh --project $1 again"
}

# render_sudoers OWNER AGENT LAUNCHER PROJECT...: the owner may run only the launcher's fixed forms
# (the --claude form too when config.json has "claude_code").
render_sudoers() {
    local owner="$1" agent="$2" l="$3" p cmds; shift 3
    cmds="$l \"\""
    for p in "$@"; do cmds+=", $l --selftest --project $p, $l --verify --project $p *"; done
    cmds+=", $l --clean-tmp, $l --clean-tmp --dry-run"
    # The sandbox-Claude form, only when config.json has "claude_code". sudoers' "*" matches spaces
    # too, so the launcher itself refuses anything but its exact shape (tag, model, session id).
    if claude_code_enabled; then
        for p in "$@"; do cmds+=", $l --claude --project $p --tag *"; done
    fi
    printf '# Managed by chargehand setup-agent-user.sh\n'
    printf 'Defaults!%s env_keep += "OPENCODE_SERVER_PASSWORD"\n' "$l"
    printf '%s ALL=(%s) NOPASSWD: %s\n' "$owner" "$agent" "$cmds"
}

# CLONE_EXCLUDE_SH: run as `sh -c "$CLONE_EXCLUDE_SH" sh <clone>` (setup runs it as the agent user).
# Appends the patterns for the implementers' resume notes (.superpowers/state.md, wip-*.md) to the
# clone's .git/info/exclude once, so they stay out of git for every project and worktree without
# touching the project's .gitignore.
CLONE_EXCLUDE_SH='f="$1/.git/info/exclude"; mkdir -p "$1/.git/info"
for p in .superpowers/ "wip-*.md"; do grep -qxF -- "$p" "$f" 2>/dev/null || printf "%s\n" "$p" >> "$f"; done'

# strip_provider_secrets FILE: FILE's JSON on stdout without credentials. Dropped, at any depth
# except under "keybinds": every string whose key matches (case-insensitive) key, token, secret,
# password, auth, authorization, bearer, credential or cookie; every string value starting with
# "Bearer " or "Basic " whatever its key; every string under a "headers", "environment" or "env"
# object inside "mcp". The dropped paths (never the values) go to stderr. Setup uses it on the
# owner's opencode.json before the agent user gets a copy: the agent logs in to its providers itself.
strip_provider_secrets() {
    local filter='[. as $d | paths(type == "string") | . as $p | select($p[0] != "keybinds")
        | select((($p | last | type) == "string" and ($p | last | test("key|token|secret|password|auth|authorization|bearer|credential|cookie"; "i")))
                 or ($d | getpath($p) | test("^(Bearer|Basic) "))
                 or ($p[0] == "mcp" and ($p[1:-1] | any(. == "headers" or . == "environment" or . == "env"))))]'
    jq -r "$filter"' | .[] | map(tostring) | join(".")' "$1" | sed 's/^/  dropped from the copied opencode.json: /' >&2
    jq "delpaths($filter)" "$1"
}
