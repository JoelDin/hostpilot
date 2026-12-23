#!/usr/bin/env bash
# shellcheck disable=SC2016  # code passed to hp_src is expanded by the sourced shell
# Unit tests: the portability layer (macOS / Windows Git Bash as the admin machine) and a
# static check that no GNU-only tool or option creeps back into the core. No network.
# shellcheck source=tests/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# hp_src CODE : run CODE in a bash that sourced hostpilot (HOSTPILOT_SOURCE_ONLY=1).
hp_src() {
    OUT="$(NO_COLOR=1 HOSTPILOT_SOURCE_ONLY=1 t_timeout "$CMD_TIMEOUT" bash -c '
        source "$1" || exit 99
        shift
        eval "$1"' _ "$HOSTPILOT" "$1" </dev/null 2>&1)"
    RC=$?
}

test_timeout_wrapper_both_paths() {
    require_core
    local mode
    # '' = the tool found on this system; x = force the pure bash watchdog
    for mode in auto bash; do
        local force=:
        [[ $mode == bash ]] && force="_HP_TIMEOUT_BIN=''"
        hp_src "$force; hp_timeout 1 sleep 5; echo rc=\$?"
        assert_eq "rc=124" "$OUT" "$mode: timeout gives 124"
        hp_src "$force; hp_timeout 5 bash -c 'exit 7'; echo rc=\$?"
        assert_eq "rc=7" "$OUT" "$mode: exit code passes through"
        # the watchdog must not keep a command substitution waiting
        hp_src "$force; s=\$SECONDS; x=\$(hp_timeout 20 echo hi 2>&1); echo \"\$x \$((SECONDS - s))\""
        assert_eq "hi 0" "$OUT" "$mode: returns as soon as the command ends"
    done
}

test_tcp_check_without_timeout_tool() {
    require_core
    local port d
    port="$(fake_ssh_port)"
    d="$(make_fixture "$(printf 'up | 127.0.0.1 | linux | root | %s\ndown | 127.0.0.1 | linux | root | 1\n' "$port")")"
    use_config "$d"
    hp_src "_HP_TIMEOUT_BIN=''; config_load; inventory_load \"\$HP_HOSTS_FILE\"; tcp_check up; echo up=\$?; tcp_check down; echo down=\$? \$TCP_WHY"
    assert_contains "$OUT" "up=0"
    assert_match "$OUT" "down=1 (refused|timeout)"
}

test_sha256_size_mode_helpers() {
    require_core
    local d f
    d="$(new_tmp)"
    f="$d/file.bin"
    printf 'hostpilot portability\n' >"$f"
    chmod 640 "$f"
    hp_src "hp_sha256 '$f'"
    assert_eq "$(cd "$d" && t_sha256 file.bin | cut -d' ' -f1)" "$OUT" "hp_sha256"
    hp_src "hp_file_size '$f'"
    assert_eq 22 "$OUT" "hp_file_size"
    if [[ "$(t_os)" != windows ]]; then
        hp_src "hp_file_mode '$f'"
        assert_eq 640 "$OUT" "hp_file_mode"
        # the ls -ld fallback gives the same answer
        hp_src "stat() { return 1; }; hp_file_mode '$f'"
        assert_eq 640 "$OUT" "hp_file_mode without stat"
    fi
    hp_src "stat() { return 1; }; hp_file_size '$f'"
    assert_eq 22 "$OUT" "hp_file_size without stat"
    hp_src "head -c 3000 '$HOSTPILOT' | hp_base64 | wc -l | tr -d ' '"
    assert_eq 0 "$OUT" "hp_base64 prints one line without a newline"
}

test_now_ms_is_milliseconds() {
    require_core
    hp_src 'a=$(hp_now_ms); sleep 0.2; b=$(hp_now_ms); echo $((b - a))'
    assert_match "$OUT" '^[0-9]+$'
    ((OUT >= 150 && OUT < 5000)) || _fail "hp_now_ms difference after 0.2s: $OUT"
}

test_realpath_and_symlinked_entrypoint() {
    require_core
    [[ "$(t_os)" == windows ]] && skip "symlinks are copies on Git Bash by default"
    local d
    d="$(new_tmp)"
    mkdir -p "$d/bin" "$d/other"
    ln -s "$HOSTPILOT" "$d/other/hp1"
    ln -s ../other/hp1 "$d/bin/hostpilot"
    use_config "$(make_fixture)"
    OUT="$("$d/bin/hostpilot" version 2>&1)"
    assert_match "$OUT" '^hostpilot [0-9]+\.[0-9]+\.[0-9]+$' "a relative symlink chain to the entrypoint works"
    hp_src "hp_realpath '$d/bin/hostpilot'"
    assert_eq "$(cd -P "$(dirname "$HOSTPILOT")" && pwd)/$(basename "$HOSTPILOT")" "$OUT"
}

test_old_bash_reexec() {
    require_core
    local old='' b
    for b in /bin/bash /usr/bin/bash; do
        [[ -x $b ]] || continue
        if ! "$b" -c '((BASH_VERSINFO[0] > 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] >= 4)))' 2>/dev/null; then
            old=$b
            break
        fi
    done
    [[ -n $old ]] || skip "no bash older than 4.4 on this system (macOS /bin/bash 3.2 exercises this)"
    use_config "$(make_fixture)"
    OUT="$("$old" "$HOSTPILOT" version 2>&1)"
    if command -v bash >/dev/null 2>&1 && bash -c '((BASH_VERSINFO[0] >= 5 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] >= 4)))'; then
        assert_match "$OUT" '^hostpilot [0-9.]+$' "an old bash re-executes hostpilot with a newer one"
    else
        assert_contains "$OUT" "brew install bash"
    fi
    OUT="$(HOSTPILOT_REEXEC=1 "$old" "$HOSTPILOT" version 2>&1)"
    assert_contains "$OUT" "needs bash >= 4.4" "no endless re-exec loop"
}

test_secrets_permission_check() {
    require_core
    [[ "$(t_os)" == windows ]] && skip "file modes are emulated on Git Bash: the check is skipped there by design"
    local d
    d="$(make_fixture)"
    use_config "$d"
    printf 'WINDOWS_PASSWORD=x\n' >"$d/secrets"
    chmod 644 "$d/secrets"
    hp status -t win-delta
    assert_rc 2 "world-readable secrets file is refused"
    assert_contains "$OUT" "chmod 600"
    chmod 600 "$d/secrets"
    hp status -t win-delta
    assert_rc_not 2
}

# Static check: the core must not use GNU-only tools/options directly (they break macOS).
# Allowed: inside the portability helpers in lib/common.sh.
test_no_gnu_only_tools_in_core() {
    local hits
    hits="$(cd "$REPO_DIR" && grep -nE \
        'readlink -f|stat -c|sha256sum (--|-c|"\$)|base64 -w|date \+%s%N|sed -i|-printf|find .* -regex|(^|[^a-z])tac([^a-z]|$)|sort -V|numfmt|grep -P' \
        hostpilot lib/*.sh | grep -vE '^lib/common\.sh:[0-9]+:.*(hp_sha256|hp_file_size|hp_file_mode|out=\$\(sha256sum|s=\$\(stat -c|m=\$\(stat -c)' |
        grep -vE ':[0-9]+:[[:space:]]*#')"
    assert_eq "" "$hits" "GNU-only tools in hostpilot/lib (use the hp_* helpers in lib/common.sh)"
    hits="$(cd "$REPO_DIR" && grep -nE '(^|[;&|(][[:space:]]*|\$\()[[:space:]]*timeout ' hostpilot lib/*.sh | grep -vE ':[0-9]+:[[:space:]]*#|_HP_TIMEOUT_BIN|hp_have timeout')"
    assert_eq "" "$hits" "call hp_timeout, not timeout(1)"
}

run_tests
