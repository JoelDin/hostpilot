#!/usr/bin/env bash
# shellcheck disable=SC2016,SC2119  # literal $ in remote commands; make_fixture takes optional args
# Unit tests: help, version, usage errors, init, config safety. No network.
# shellcheck source=tests/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

SUBCOMMANDS=(init hosts status monitor logs services update reboot shutdown run backup history)

test_version() {
    require_core
    use_config "$(make_fixture)"
    hp version
    assert_rc 0
    assert_match "$OUT" '[0-9]+\.[0-9]+\.[0-9]+' "version output should contain a semantic version"
}

test_global_help() {
    require_core
    use_config "$(make_fixture)"
    local form
    for form in --help -h help; do
        hp "$form"
        assert_rc 0 "hostpilot $form"
        assert_contains_i "$OUT" "usage"
        local c
        for c in status monitor run backup; do
            assert_contains "$OUT" "$c" "global help should list '$c'"
        done
    done
}

test_every_subcommand_has_help() {
    require_core
    use_config "$(make_fixture)"
    local c
    for c in "${SUBCOMMANDS[@]}"; do
        hp "$c" --help
        assert_rc 0 "hostpilot $c --help"
        assert_contains_i "$OUT" "usage" "hostpilot $c --help should print usage"
        assert_contains "$OUT" "$c" "hostpilot $c --help should mention '$c'"
    done
    # `help CMD` form
    hp help backup
    assert_rc 0 "hostpilot help backup"
    assert_contains "$OUT" "restore"
}

test_help_has_examples() {
    require_core
    use_config "$(make_fixture)"
    hp run --help
    assert_contains_i "$OUT" "example" "run --help should show examples"
    assert_contains "$OUT" "--" "run --help should document the '--' separator"
}

test_unknown_command_is_usage_error() {
    require_core
    use_config "$(make_fixture)"
    hp frobnicate
    assert_rc 2
    hp status --no-such-flag
    assert_rc 2 "unknown option"
    hp monitor bogus
    assert_rc 2 "unknown monitor type"
    hp monitor
    assert_rc 2 "monitor without type"
    hp services -t alpha
    assert_rc 2 "services without action"
    hp update -t alpha
    assert_rc 2 "update without mode"
    hp run -t alpha
    assert_rc 2 "run without a command"
    hp status -t
    assert_rc 2 "-t without value"
}

test_missing_config_suggests_init() {
    require_core
    local d
    d="$(new_tmp)"
    use_config "$d"
    hp status
    assert_rc_not 0
    assert_contains "$OUT" "init" "should tell the user to run 'hostpilot init'"
}

test_init_creates_config_with_safe_permissions() {
    require_core
    local d
    d="$(new_tmp)/cfg"
    use_config "$d"
    hp init
    assert_rc 0
    assert_file "$d/hostpilot.conf"
    assert_file "$d/hosts.conf"
    assert_mode "$d/hostpilot.conf" 600
    assert_mode "$d/hosts.conf" 600
    # The generated example inventory must validate.
    hp hosts check
    assert_rc 0 "hosts check on the example inventory"
}

test_init_never_overwrites() {
    require_core
    local d
    d="$(new_tmp)/cfg"
    use_config "$d"
    hp init
    printf 'mine | 10.9.9.9 | linux\n' > "$d/hosts.conf"
    echo "PARALLEL=3" > "$d/hostpilot.conf"
    hp init
    assert_eq "mine | 10.9.9.9 | linux" "$(cat "$d/hosts.conf")" "init overwrote hosts.conf"
    assert_eq "PARALLEL=3" "$(cat "$d/hostpilot.conf")" "init overwrote hostpilot.conf"
}

test_config_is_parsed_not_sourced() {
    require_core
    local d
    d="$(make_fixture)"
    use_config "$d"
    cat >> "$d/hostpilot.conf" <<CONF
SSH_KEY=\$(touch $d/pwned-subst)
touch $d/pwned-line
PARALLEL=\`touch $d/pwned-backtick\`
CONF
    hp hosts list
    assert_no_file "$d/pwned-subst" "hostpilot.conf content was executed (\$(...))"
    assert_no_file "$d/pwned-line" "hostpilot.conf content was executed (bare command)"
    assert_no_file "$d/pwned-backtick" "hostpilot.conf content was executed (backticks)"
}

test_hosts_conf_is_not_executed() {
    require_core
    local d
    d="$(make_fixture)"
    use_config "$d"
    printf 'evil$(touch %s/pwned) | 127.0.0.1 | linux\n' "$d" >> "$d/hosts.conf"
    hp hosts list
    hp run -t all --dry-run -- true
    assert_no_file "$d/pwned" "hosts.conf content was executed"
}

test_no_color_when_not_a_tty() {
    require_core
    use_config "$(make_fixture)"
    hp status
    assert_not_contains "$OUT" $'\e[' "ANSI escapes in non-TTY output"
    hp hosts list
    assert_not_contains "$OUT" $'\e[' "ANSI escapes in non-TTY output"
}

test_works_through_symlink() {
    require_core
    use_config "$(make_fixture)"
    local d
    d="$(new_tmp)"
    t_symlink "$HOSTPILOT" "$d/hp-link" ||
        skip "cannot create a real symlink here (Git Bash makes copies without developer mode)"
    OUT="$(NO_COLOR=1 "$d/hp-link" version 2>&1)"
    RC=$?
    assert_rc 0 "running through a symlink"
    OUT="$(cd "$d" && NO_COLOR=1 ./hp-link hosts list 2>&1)"
    RC=$?
    assert_rc 0 "symlink, different working directory"
    assert_contains "$OUT" "alpha"
}

test_secrets_file_must_be_private() {
    require_core
    # Same skip as config_load_secrets: NTFS has no Unix modes, Git Bash only emulates them.
    [[ "$_T_OS" == windows ]] && skip "file modes are emulated on Git Bash: the secrets mode check is skipped there by design"
    local d port
    d="$(make_fixture)"
    use_config "$d"
    port="$(fake_ssh_port)"
    printf 'winbox | 127.0.0.1 | windows | Administrator | %s |\n' "$port" > "$d/hosts.conf"
    printf 'WINDOWS_PASSWORD=not-a-real-password\n' > "$d/secrets"
    chmod 644 "$d/secrets"
    unset HOSTPILOT_WINDOWS_PASSWORD
    hp monitor cpu -t winbox
    assert_rc_not 0
    assert_contains "$OUT" "secrets" "should name the secrets file"
    assert_match "$OUT" '600|permission|Permission' "should explain the permission problem"
    assert_not_contains "$OUT" "not-a-real-password" "password leaked to output"
    # The password must never end up in logs either.
    if [[ -d "$d/data" ]]; then
        if grep -rq "not-a-real-password" "$d/data"; then
            _fail "password written under DATA_DIR"
        fi
    fi
}

test_password_never_logged() {
    require_core
    local d port
    d="$(make_fixture)"
    use_config "$d"
    port="$(fake_ssh_port)"
    printf 'winbox | 127.0.0.1 | windows | Administrator | %s |\n' "$port" > "$d/hosts.conf"
    printf 'WINDOWS_PASSWORD=sup3r-s3cret-value\n' > "$d/secrets"
    chmod 600 "$d/secrets"
    hp run -t winbox --yes -- Get-Date
    assert_not_contains "$OUT" "sup3r-s3cret-value" "password in output"
    if [[ -d "$d/data" ]] && grep -rq "sup3r-s3cret-value" "$d/data"; then
        _fail "password written under DATA_DIR"
    fi
}

run_tests
