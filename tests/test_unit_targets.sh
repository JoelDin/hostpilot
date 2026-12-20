#!/usr/bin/env bash
# shellcheck disable=SC2016,SC2119  # literal $ in remote commands; make_fixture takes optional args
# Unit tests: target expressions, dry-run, confirmation, exit codes. No network
# (fixture hosts live on loopback port 1: connection refused instantly).
# shellcheck source=tests/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

ALL=(alpha bravo charlie win-delta)

# expect_selected EXPR HOST... : dry-run with EXPR selects exactly HOST...
expect_selected() {
    local expr=$1 h
    shift
    hp run -t "$expr" --dry-run -- uptime
    assert_rc 0 "run -t '$expr' --dry-run"
    for h in "${ALL[@]}"; do
        if [[ " $* " == *" $h "* ]]; then
            assert_contains "$OUT" "$h" "-t '$expr' should select $h"
        else
            assert_not_contains "$OUT" "$h" "-t '$expr' should NOT select $h"
        fi
    done
}

test_target_all()      { require_core; use_config "$(make_fixture)"; expect_selected all alpha bravo charlie win-delta; }
test_target_linux()    { require_core; use_config "$(make_fixture)"; expect_selected linux alpha bravo charlie; }
test_target_windows()  { require_core; use_config "$(make_fixture)"; expect_selected windows win-delta; }
test_target_name()     { require_core; use_config "$(make_fixture)"; expect_selected bravo bravo; }
test_target_tag()      { require_core; use_config "$(make_fixture)"; expect_selected tag:web alpha charlie; }
test_target_combo()    { require_core; use_config "$(make_fixture)"; expect_selected alpha,win-delta alpha win-delta; }
test_target_tag_combo() { require_core; use_config "$(make_fixture)"; expect_selected tag:db,charlie bravo charlie; }
test_target_tag_prod() { require_core; use_config "$(make_fixture)"; expect_selected tag:prod alpha bravo win-delta; }

test_target_address_is_exact() {
    require_core
    use_config "$(make_fixture)"
    # 127.0.0.1 is a prefix of 127.0.0.11 and 127.0.0.111: must match only alpha.
    expect_selected 127.0.0.1 alpha
    expect_selected 127.0.0.11 bravo
}

test_target_name_is_exact() {
    require_core
    use_config "$(make_fixture 'web1 | 127.0.0.1 | linux | root | 1
web10 | 127.0.0.2 | linux | root | 1')"
    hp run -t web1 --dry-run -- uptime
    assert_rc 0
    assert_contains "$OUT" "web1"
    assert_not_contains "$OUT" "web10" "name lookup must not be a substring match"
}

test_duplicates_in_expression_run_once() {
    require_core
    use_config "$(make_fixture)"
    hp run -t alpha,tag:web,alpha --dry-run -- uptime
    assert_rc 0
    local n
    n="$(grep -c 'alpha' <<<"$OUT")"
    local m
    m="$(grep -c 'charlie' <<<"$OUT")"
    assert_eq "$n" "$m" "alpha should appear as often as charlie (selected once each)"
}

test_unknown_target_is_usage_error() {
    require_core
    use_config "$(make_fixture)"
    hp run -t nosuchhost --dry-run -- uptime
    assert_rc 2 "unknown host name"
    assert_contains "$OUT" "nosuchhost"
    hp run -t alpha,nosuchhost --dry-run -- uptime
    assert_rc 2 "unknown host inside a combo"
    hp status -t nosuchhost
    assert_rc 2 "status with unknown host"
    hp run -t tag:nosuchtag --dry-run -- uptime
    assert_rc_not 0 "a tag matching nothing must not succeed silently"
}

test_destructive_requires_targets() {
    require_core
    use_config "$(make_fixture)"
    local c
    for c in reboot shutdown; do
        hp "$c"
        assert_rc 2 "$c without -t"
    done
    hp update apply
    assert_rc 2 "update apply without -t"
    hp run -- uptime
    assert_rc 2 "run without -t"
}

test_destructive_refuses_without_yes_when_not_tty() {
    require_core
    use_config "$(make_fixture)"
    local start=$SECONDS
    hp reboot -t alpha
    assert_rc_not 0 "reboot without --yes on a non-TTY must refuse"
    assert_contains "$OUT" "--yes" "refusal should mention --yes"
    hp shutdown -t all
    assert_rc_not 0 "shutdown without --yes on a non-TTY must refuse"
    hp update apply -t linux
    assert_rc_not 0 "update apply without --yes on a non-TTY must refuse"
    (( SECONDS - start < 20 )) || _fail "refusals took too long (should not wait for input)"
}

test_dry_run_shows_plan_and_executes_nothing() {
    require_core
    local d
    d="$(make_fixture)"
    use_config "$d"
    hp reboot -t alpha,win-delta --dry-run
    assert_rc 0 "reboot --dry-run"
    assert_contains "$OUT" "alpha"
    assert_contains "$OUT" "win-delta"
    assert_contains_i "$OUT" "dry"
    hp shutdown -t linux --dry-run
    assert_rc 0 "shutdown --dry-run needs no --yes"
    hp update apply -t all --dry-run
    assert_rc 0 "update apply --dry-run"
    # Global flag placed before the subcommand.
    hp -n reboot -t bravo
    assert_rc 0 "-n before the subcommand"
    assert_contains "$OUT" "bravo"
    hp --dry-run run -t charlie -- echo hi
    assert_rc 0 "--dry-run before the subcommand"
    assert_contains "$OUT" "charlie"
}

test_status_none_reachable_exit_3() {
    require_core
    use_config "$(make_fixture)"
    local start=$SECONDS
    hp status
    assert_rc 3 "no host reachable"
    assert_match "${OUT,,}" 'unreachable|offline'
    local h
    for h in "${ALL[@]}"; do assert_contains "$OUT" "$h"; done
    (( SECONDS - start < 15 )) || _fail "status of 4 refused hosts took $((SECONDS - start))s"
}

test_status_json_is_valid() {
    require_core
    use_config "$(make_fixture)"
    hp_split status --json
    assert_rc 3
    assert_json "$OUT" "status --json stdout must be pure JSON" || return 0
    assert_json_true "$OUT" 'isinstance(d, list) and len(d) == 4'
    assert_json_true "$OUT" 'all(h["ok"] is False for h in d)'
    assert_json_true "$OUT" 'sorted(h["host"] for h in d) == ["alpha","bravo","charlie","win-delta"]'
    assert_json_true "$OUT" '[h["os"] for h in d if h["host"]=="win-delta"] == ["windows"]'
    assert_json_true "$OUT" '[h["address"] for h in d if h["host"]=="bravo"] == ["127.0.0.11"]'
}

test_monitor_json_unreachable_is_valid() {
    require_core
    use_config "$(make_fixture)"
    hp_split monitor cpu -t alpha,win-delta --json
    assert_rc 3
    assert_json "$OUT" "monitor --json must be valid even when hosts are down" || return 0
    assert_json_true "$OUT" 'len(d) == 2 and all(h["ok"] is False for h in d)'
}

test_parallel_flag_accepted() {
    require_core
    use_config "$(make_fixture)"
    hp status -j 2
    assert_rc 3
    hp status --parallel 1
    assert_rc 3
    hp status -j 0
    assert_rc 2 "parallel 0 is invalid"
    hp status -j abc
    assert_rc 2 "non-numeric parallel is invalid"
}

test_config_dir_flag() {
    require_core
    local d other
    d="$(make_fixture)"
    other="$(make_fixture 'zulu | 127.0.0.1 | linux | root | 1')"
    use_config "$d"
    hp -c "$other" hosts list
    assert_rc 0
    assert_contains "$OUT" "zulu" "-c DIR should override HOSTPILOT_CONFIG_DIR"
    assert_not_contains "$OUT" "alpha"
}

run_tests
