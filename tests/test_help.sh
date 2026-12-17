. "$(dirname "$0")/lib.sh"
# --help prints each script's whole header comment and nothing after it.
test_help_is_the_header() {
    local f last out
    for f in "$HARNESS_ROOT"/skills/*/scripts/*.sh; do
        grep -qE -- '-h\|--help|^usage\(\)' "$f" || continue
        # These two print their usage lines only, by design.
        case "$f" in */start-server.sh|*/update-opencode.sh) continue ;; esac
        last="$(awk 'NR > 1 { if (!/^#/) exit; l = $0 } END { print l }' "$f" | sed 's/^# \{0,1\}//')"
        case "$f" in
            */integrate.sh|*/agent-sync.sh|*/records-dir.sh|*/setup-lane.sh) out="$(bash "$f" 2>&1)" ;;
            *) out="$(bash "$f" --help 2>&1)" ;;
        esac
        assert_eq "${f##*/}: ends with the last comment line" "$(tail -n1 <<<"$out")" "$last"
    done
}
run_tests
