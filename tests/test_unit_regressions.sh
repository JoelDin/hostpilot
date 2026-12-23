#!/usr/bin/env bash
# shellcheck disable=SC2016,SC2119  # literal $ in remote commands; make_fixture takes optional args
# Unit regression tests for the review findings (no network: every host is on a
# loopback port where nothing listens, or a fake listener).
# shellcheck source=tests/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# hp_src CODE : run CODE in a bash that sourced hostpilot's libraries (HOSTPILOT_SOURCE_ONLY).
# Sets OUT and RC like hp.
hp_src() {
    OUT="$(NO_COLOR=1 HOSTPILOT_SOURCE_ONLY=1 t_timeout "$CMD_TIMEOUT" bash -c '
        source "$1" || exit 99
        shift
        eval "$1"' _ "$HOSTPILOT" "$1" </dev/null 2>&1)"
    RC=$?
}

# fake_backup DATA HOST ID : a small valid backup (gzip + sha256 + meta) named ID.
fake_backup() {
    local dir="$1/backups/$2" f
    mkdir -p "$dir"
    f="$dir/$3.tar.gz"
    printf '%s' "$3" | gzip >"$f"
    (cd "$dir" && t_sha256 "$3.tar.gz" >"$3.tar.gz.sha256")
    printf 'host=%s\nos=linux\ncreated=2026-12-20T19:48:29+0000\nmethod=tar\nverified=yes\n' "$2" >"$f.meta"
}

# ---------------------------------------------------------------- M1: run with several args
test_run_several_args_are_passed_literally() {
    require_core
    use_config "$(make_fixture)"
    hp --dry-run run -t charlie -- echo 'x; rm -rf /y' 'a|b'
    assert_rc 0
    assert_contains "$OUT" "echo 'x; rm -rf /y' 'a|b'" "each argument must be quoted for the remote shell"
    # Windows: one program and literal arguments through PowerShell's call operator
    hp --dry-run run -t win-delta -- Get-Item "it's here"
    assert_rc 0
    assert_contains "$OUT" "& 'Get-Item' 'it''s here'"
    # one argument is still a script (pipes etc. interpreted remotely)
    hp --dry-run run -t charlie -- 'uptime | cut -c1-5'
    assert_contains "$OUT" "on stdin: uptime | cut -c1-5"
}

# ---------------------------------------------------------------- M2: dry-run never changes files
test_hosts_add_remove_and_init_honour_dry_run() {
    require_core
    local d before
    d="$(make_fixture)"
    use_config "$d"
    before="$(cat "$d/hosts.conf")"
    hp hosts remove alpha --dry-run
    assert_rc 0
    assert_contains "$OUT" "[dry-run]"
    assert_not_contains "$OUT" "removed alpha"
    hp hosts add t9 192.0.2.9 linux --dry-run
    assert_rc 0
    assert_contains "$OUT" "[dry-run] would add"
    assert_eq "$before" "$(cat "$d/hosts.conf")" "hosts.conf must not change with --dry-run"
    local e
    e="$(new_tmp)/cfg"
    use_config "$e"
    hp init --dry-run
    assert_rc 0
    assert_contains "$OUT" "would create"
    assert_no_file "$e/hosts.conf"
    assert_no_file "$e/hostpilot.conf"
}

# ---------------------------------------------------------------- M3: PowerShell bootstrap
test_ps_bootstrap_does_not_use_error_variable() {
    require_core
    hp_src 'ps_bootstrap command'
    assert_rc 0
    assert_not_contains "$OUT" '$Error' "caught/silenced errors are in \$Error: it must not decide the result"
    assert_contains "$OUT" '$global:HpLastOk=$?' "the result must come from \$? of the last statement"
    assert_contains "$OUT" 'if($LASTEXITCODE){exit $LASTEXITCODE}'
    hp_src 'ps_bootstrap script -Mode check'
    assert_contains "$OUT" "-Mode 'check'"
    assert_not_contains "$OUT" 'HpLastOk=$?' "scripts decide their own exit code"
}

# ---------------------------------------------------------------- M4: init gives an empty inventory
test_init_creates_an_empty_inventory() {
    require_core
    local d
    d="$(new_tmp)/cfg"
    use_config "$d"
    hp init
    assert_rc 0
    assert_contains "$OUT" "hosts add"
    hp hosts list
    assert_rc 0
    assert_contains "$OUT" "No hosts"
    hp status
    assert_rc 2 "status with an empty inventory"
    assert_contains "$OUT" "No hosts yet: hostpilot hosts add NAME ADDRESS linux|windows"
    assert_contains "$(cat "$d/hosts.conf")" "# web01" "examples stay in the file, commented out"
}

# ---------------------------------------------------------------- M6: same-second backups
test_backup_order_is_numeric_and_locale_independent() {
    require_core
    local d loc
    d="$(make_fixture)"
    use_config "$d"
    for loc in C en_US.UTF-8 C.UTF-8; do
        rm -rf "$d/data/backups"
        fake_backup "$d/data" alpha alpha_20261220-194829
        fake_backup "$d/data" alpha alpha_20261220-194829_1
        fake_backup "$d/data" alpha alpha_20261220-194829_2
        fake_backup "$d/data" alpha alpha_20261220-194829_10
        fake_backup "$d/data" alpha alpha_20261219-235959_3
        OUT="$(LC_ALL=$loc LANG=$loc NO_COLOR=1 "$HOSTPILOT" backup list -t alpha 2>&1 </dev/null)"
        local ids
        ids="$(printf '%s\n' "$OUT" | awk '/^alpha_/ {print $1}' | tr '\n' ' ')"
        assert_eq "alpha_20261219-235959_3 alpha_20261220-194829 alpha_20261220-194829_1 alpha_20261220-194829_2 alpha_20261220-194829_10 " \
            "$ids" "backup list order ($loc)"
        OUT="$(LC_ALL=$loc NO_COLOR=1 "$HOSTPILOT" backup prune -t alpha --keep 2 --yes 2>&1 </dev/null)"
        assert_contains "$OUT" "removed old backup alpha_20261220-194829_1"
        assert_no_file "$d/data/backups/alpha/alpha_20261220-194829.tar.gz" "oldest of the second must go ($loc)"
        assert_file "$d/data/backups/alpha/alpha_20261220-194829_2.tar.gz" "newest two kept ($loc)"
        assert_file "$d/data/backups/alpha/alpha_20261220-194829_10.tar.gz" "newest two kept ($loc)"
        OUT="$(LC_ALL=$loc NO_COLOR=1 "$HOSTPILOT" backup verify alpha:latest 2>&1 </dev/null)"
        assert_contains "$OUT" "alpha_20261220-194829_10" "alpha:latest is the newest ($loc)"
    done
}

# ---------------------------------------------------------------- minor 1: temp dir leak
test_test_lib_removes_its_temp_dirs() {
    local d
    d="$(bash -c 'source "$1"; x="$(new_tmp)"; y="$(make_fixture)"; printf "%s\n" "$x"' _ "$TESTS_DIR/lib.sh")"
    [[ -n "$d" ]] || _fail "new_tmp printed nothing"
    assert_no_file "$d" "temp dir created inside \$(...) must be removed when the test file exits"
}

# ---------------------------------------------------------------- minor 2: names and tags
test_reserved_names_and_tags_with_spaces_are_rejected() {
    require_core
    local d
    d="$(make_fixture)"
    use_config "$d"
    local n
    for n in linux windows all ALL; do
        hp hosts add "$n" 192.0.2.3 linux
        assert_rc 2 "host name '$n' is reserved"
        assert_contains "$OUT" "reserved"
    done
    hp hosts add t1 192.0.2.4 linux --tags 'a b,c'
    assert_rc 2 "a tag with an inner space"
    assert_not_contains "$(cat "$d/hosts.conf")" "t1 "
    hp hosts add t2 192.0.2.5 linux --tags ' web , prod '
    assert_rc 0 "spaces around commas are fine"
    hp hosts list --json
    assert_json_true "$OUT" '[h["tags"] for h in d if h["name"]=="t2"] == ["web,prod"]'
    # the same checks apply to a hand-edited hosts.conf
    use_config "$(make_fixture 'linux | 192.0.2.1 | windows
ok1 | 192.0.2.2 | linux | | | a b')"
    hp hosts check
    assert_rc 2
    assert_contains "$OUT" "reserved"
    assert_contains "$OUT" "invalid tags"
}

# ---------------------------------------------------------------- minor 3: delete needs an id
test_backup_delete_needs_an_explicit_id() {
    require_core
    local d
    d="$(make_fixture)"
    use_config "$d"
    fake_backup "$d/data" alpha alpha_20261220-100000
    fake_backup "$d/data" alpha alpha_20261220-110000
    hp backup delete alpha --yes
    assert_rc 2 "a bare host name is not a backup id for delete"
    assert_contains "$OUT" "alpha:latest"
    assert_file "$d/data/backups/alpha/alpha_20261220-110000.tar.gz"
    hp backup delete alpha:latest --yes
    assert_rc 0
    assert_no_file "$d/data/backups/alpha/alpha_20261220-110000.tar.gz"
    assert_file "$d/data/backups/alpha/alpha_20261220-100000.tar.gz"
}

# ---------------------------------------------------------------- minor 4 + 5: ssh / tcp messages
test_ssh_255_gets_a_hint() {
    require_core
    local port
    port="$(fake_ssh_port)"
    [[ -n "$port" ]] || skip "could not start a local listener"
    use_config "$(make_fixture "notssh | 127.0.0.1 | linux | root | $port")"
    hp run -t notssh --yes -- true
    assert_rc 1
    assert_contains "$OUT" "ssh error 255"
    assert_contains "$OUT" "hint: debug with: ssh -v -p $port root@127.0.0.1"
}

test_unreachable_message_says_refused() {
    require_core
    [[ "$(t_os)" == windows ]] &&
        skip "Windows retries SYN on a closed loopback port, so the 1s probe may report a timeout instead"
    use_config "$(make_fixture)"
    hp run -t alpha --yes -- true
    assert_rc 3
    assert_contains "$OUT" "TCP port 1 on 127.0.0.1: connection refused"
    assert_not_contains "$OUT" "did not answer"
    hp status -t alpha
    assert_contains "$OUT" "offline"
}

# ---------------------------------------------------------------- minor 7: hosts check exit code
test_hosts_check_config_error_is_exit_2() {
    require_core
    use_config "$(make_fixture 'bad | 192.0.2.1 | solaris')"
    hp hosts check
    assert_rc 2 "inventory error"
    local d
    d="$(make_fixture)"
    printf 'PARALLEL=lots\n' >>"$d/hostpilot.conf"
    use_config "$d"
    hp hosts check
    assert_rc 2 "settings error"
}

# ---------------------------------------------------------------- minor 11: prune with nothing to do
test_prune_without_backups_does_not_ask() {
    require_core
    use_config "$(make_fixture)"
    hp backup prune --keep 2
    assert_rc 0 "nothing to prune: no confirmation needed (stdin is not a terminal)"
    assert_contains "$OUT" "No backups to prune"
}

# ---------------------------------------------------------------- minor 12: windows backup output
test_windows_backup_failure_has_no_empty_first_line() {
    require_core
    local d
    d="$(make_fixture)"
    use_config "$d"
    hp_src 'config_load && inventory_load "$HP_HOSTS_FILE" || exit 98
        remote_script() { echo "tar.exe not found" >&2; return 1; }
        remote_ps() { :; }
        hp_mktemp_dir RUN_DIR
        _ph_backup_create win-delta'
    assert_rc 1
    assert_eq "tar.exe not found" "$(head -n 1 <<<"$OUT")" "first line of the host section"
}

# ---------------------------------------------------------------- minor 13: stray options
test_version_and_help_reject_options() {
    require_core
    use_config "$(make_fixture)"
    hp version --json
    assert_rc 2
    hp help --json
    assert_rc 2
    hp version
    assert_rc 0
}

# ---------------------------------------------------------------- polish
test_live_progress_lines() {
    require_core
    use_config "$(make_fixture)"
    OUT="$(HOSTPILOT_PROGRESS=1 NO_COLOR=1 "$HOSTPILOT" --dry-run run -t all -- true 2>&1 </dev/null)"
    assert_match "$OUT" '\[1/4\] [a-z-]+ DRY-RUN \([0-9]+\.[0-9]s\)'
    assert_contains "$OUT" "[4/4]"
    # not a terminal and not forced: no progress lines
    hp --dry-run run -t all -- true
    assert_not_contains "$OUT" "[1/4]"
}

test_dry_run_summary_wording() {
    require_core
    use_config "$(make_fixture)"
    hp --dry-run reboot -t alpha,bravo
    assert_contains "$OUT" "Summary: 2 would run (dry run, nothing was executed)"
    assert_not_contains "$OUT" "2 ok"
}

test_summary_colors_only_nonzero_counts() {
    require_core
    hp_src 'hp_color_init 0; C_RED=R C_GREEN=G C_YELLOW=Y C_RESET=. C_BOLD=""
        RUN_OK=2 RUN_FAILED=0 RUN_UNREACH=1 DRY_RUN=0; runner_summary 1'
    assert_eq "G2 ok., 0 failed, Y1 unreachable." "$OUT"
}

test_tables_have_dynamic_widths() {
    require_core
    local long=a-really-long-host-name-for-the-table
    use_config "$(make_fixture "$long | 192.0.2.250 | linux
b | 192.0.2.1 | windows")"
    hp hosts list
    local hdr row
    hdr="$(grep '^NAME' <<<"$OUT")"
    row="$(grep '^b ' <<<"$OUT")"
    local i1 i2
    i1="${hdr%%ADDRESS*}"
    i2="${row%%192.0.2.1*}"
    assert_eq "${#i1}" "${#i2}" "ADDRESS column aligned"
    (( ${#i1} == ${#long} + 2 )) || _fail "NAME column should be as wide as the longest name (got ${#i1})"
    assert_contains "$OUT" "2 hosts: 1 linux, 1 windows"
    use_config "$(make_fixture 'solo | 192.0.2.1 | linux')"
    hp hosts list
    assert_contains "$OUT" "1 host: 1 linux, 0 windows"
}

test_history_table_and_raw() {
    require_core
    local d
    d="$(make_fixture)"
    use_config "$d"
    mkdir -p "$d/data/logs"
    printf '%s\n' \
        '2026-12-20T19:48:29+0100 user=ops action=run targets=alpha,bravo result=1ok/1failed/0unreachable rc=1 log=/x/1.log' \
        '2026-12-20T19:50:00+0100 user=ops action=reboot targets=a-very-long-list-of-targets,more,and,more,hosts result=interrupted rc=130 log=-' \
        >"$d/data/logs/audit.log"
    hp history
    assert_rc 0
    assert_match "$OUT" 'TIME +USER +ACTION +TARGETS +RESULT +RC'
    assert_match "$OUT" '2026-12-20 19:48:29 +ops +run +alpha,bravo +1 ok, 1 failed +1'
    assert_contains "$OUT" "interrupted"
    assert_contains "$OUT" "..." "long target lists are truncated"
    hp history --raw -n 1
    assert_contains "$OUT" "result=interrupted rc=130 log=-"
}

test_target_typo_hint() {
    require_core
    use_config "$(make_fixture)"
    hp status -t web
    assert_rc 2
    assert_contains "$OUT" "did you mean tag:web?"
    hp status -t delta
    assert_contains "$OUT" "did you mean win-delta?"
}

test_json_error_is_the_most_useful_line() {
    require_core
    hp_src 'hp_mktemp_dir RUN_DIR; h=x
        printf "%s\n" "" "Get-Item : Cannot find path C:\\nope" "At line:1 char:1" "+ Get-Item C:\\nope" "+ ~~~" "    + CategoryInfo : x" "Check the spelling of the name." >"$RUN_DIR/x.err"
        _runner_error_line x'
    assert_eq 'Get-Item : Cannot find path C:\nope' "$OUT"
}

# ---------------------------------------------------------------- TUI helpers (dialog stubbed)
# The dialog/whiptail call is replaced by a stub that records its arguments.
TUI_STUB='TUI_BIN=dialog; tput() { case $1 in lines) echo 40 ;; cols) echo 120 ;; esac; }
    _tui() { printf "%s\n" "$@" >>"$CALLS"; printf "%s" "${STUB_ANSWER:-}"; return "${STUB_RC:-0}"; }'

test_tui_lists_are_sized_to_content_and_radiolist_is_valid() {
    require_core
    local calls
    calls="$(new_tmp)/calls"
    hp_src "CALLS=$calls; $TUI_STUB"'
        HOST_NAMES=(a b c); declare -A HOST_ADDR=([a]=192.0.2.1 [b]=192.0.2.2 [c]=192.0.2.3) HOST_OS=([a]=linux [b]=linux [c]=windows)
        tui_pick_one T linux a'
    assert_rc 0
    local args
    args="$(tr '\n' ' ' <"$calls")"
    assert_contains "$args" "--radiolist"
    assert_not_contains "$args" "--separate-output" "dialog rejects --separate-output with --radiolist"
    assert_contains "$args" "--cancel-label Back"
    # 2 linux hosts -> a list of 2 rows in a 9-row box, not the whole screen
    assert_contains "$args" "Select the host: 9 "
    : >"$calls"
    hp_src "CALLS=$calls; $TUI_STUB"'
        tui_list --checklist T text a x off b y off'
    assert_contains "$(tr '\n' ' ' <"$calls")" "--separate-output --checklist"
}

test_tui_add_host_validators() {
    require_core
    hp_src 'HOST_NAMES=(web1); declare -A HOST_OS=([web1]=linux)
        for v in "bad name" linux web1 ok-1; do printf "[%s]\n" "$(_tui_v_name "$v")"; done
        printf "[%s]\n" "$(_tui_v_addr "a b")" "$(_tui_v_port 99999)" "$(_tui_v_port "")" "$(_tui_v_tags "a b")" "$(_tui_v_tags " a , b ")"'
    assert_match "$OUT" "'bad name' is not valid"
    assert_match "$OUT" "'linux' is reserved"
    assert_contains "$OUT" "a host named 'web1' already exists"
    assert_contains "$OUT" "[]" "valid values give no message"
    assert_match "$OUT" "'a b' is not a valid IP"
    assert_match "$OUT" "'99999' is not a port"
    assert_match "$OUT" "'a b' is not valid: comma separated"
}

test_tui_asks_windows_password_once() {
    require_core
    local calls bin
    calls="$(new_tmp)/calls"
    bin="$(new_tmp)"
    printf '#!/bin/sh\nexit 0\n' >"$bin/sshpass"
    chmod +x "$bin/sshpass"
    hp_src "PATH=$bin:\$PATH CALLS=$calls STUB_ANSWER=secret; $TUI_STUB"'
        HOST_NAMES=(l w); declare -A HOST_OS=([l]=linux [w]=windows)
        tui_maybe_ask_password l; echo "after linux: [${HP_WIN_PASSWORD}]"
        tui_maybe_ask_password l w; echo "after windows: [${HP_WIN_PASSWORD:+set}]"
        HP_WIN_PASSWORD=""; tui_maybe_ask_password w; echo "second time: [${HP_WIN_PASSWORD}]"'
    assert_contains "$OUT" "after linux: []" "no prompt for Linux-only selections"
    assert_contains "$OUT" "after windows: [set]"
    assert_contains "$OUT" "second time: []" "asked only once per session"
    assert_eq 1 "$(grep -c -- '--passwordbox' "$calls")" "one password box"
}

test_tui_tag_members_text() {
    require_core
    hp_src '_tui_members 50 ubuntu rocky; echo; _tui_members 50 solo; echo; _tui_members 20 aaaaaaaa bbbbbbbb cccccccc'
    assert_contains "$OUT" "2 hosts: ubuntu, rocky"
    assert_contains "$OUT" "1 host: solo"
    assert_contains "$OUT" "3 hosts: aaaaaaaa, bbbbbbb..."
}

# ---------------------------------------------------------------- review 2
test_new_backup_never_reuses_a_lower_counter() {
    require_core
    local d
    d="$(new_tmp)"
    hp_src "d=$d"'
        b=web_20261221-001840
        printf "%s\n" "$(_backup_new_path "$d" "$b")"
        : >"$d/$b.tar.gz"; printf "%s\n" "$(_backup_new_path "$d" "$b")"
        : >"$d/${b}_1.tar.gz"; : >"$d/${b}_2.tar.gz"; : >"$d/${b}_3.tar.gz"
        rm "$d/$b.tar.gz"          # retention removed the base
        printf "%s\n" "$(_backup_new_path "$d" "$b")"
        rm "$d/${b}_1.tar.gz" "$d/${b}_2.tar.gz"
        printf "%s\n" "$(_backup_new_path "$d" "$b")"
        : >"$d/${b}_9.tar.gz.part"  # a backup of this second still running
        printf "%s\n" "$(_backup_new_path "$d" "$b")"'
    assert_rc 0
    local -a got
    mapfile -t got <<<"$OUT"
    assert_eq "$d/web_20261221-001840.tar.gz" "${got[0]}" "first backup of a second"
    assert_eq "$d/web_20261221-001840_1.tar.gz" "${got[1]}" "second one"
    assert_eq "$d/web_20261221-001840_4.tar.gz" "${got[2]}" "base deleted: highest counter + 1, never the base again"
    assert_eq "$d/web_20261221-001840_4.tar.gz" "${got[3]}" "gaps below the highest counter are not reused"
    assert_eq "$d/web_20261221-001840_10.tar.gz" "${got[4]}" "a partial archive reserves its counter"
}

test_quiet_prints_only_problems_and_summary() {
    require_core
    use_config "$(make_fixture)"
    hp --dry-run reboot -t alpha,bravo -q
    assert_rc 0
    assert_eq "Summary: 2 would run (dry run, nothing was executed)" "$OUT" "all ok + --quiet: only the summary line"
    hp run -t alpha --yes -q -- true
    assert_rc 3
    assert_match "$OUT" "alpha \\(127\\.0\\.0\\.1, linux\\) [^ ]+ UNREACHABLE"
    assert_contains "$OUT" "Summary: 0 ok, 0 failed, 1 unreachable"
    assert_not_contains "$OUT" "Log:"
    hp --help
    assert_contains "$OUT" "only for hosts that failed"
}

test_prune_dry_run_does_not_say_done() {
    require_core
    local d
    d="$(make_fixture)"
    use_config "$d"
    fake_backup "$d/data" alpha alpha_20261220-100000
    fake_backup "$d/data" alpha alpha_20261220-110000
    hp backup prune --keep 1 --dry-run
    assert_rc 0
    assert_contains "$OUT" "would remove old backup alpha_20261220-100000"
    assert_contains "$OUT" "[dry-run] nothing was deleted"
    assert_not_contains "$OUT" "Prune done"
    assert_file "$d/data/backups/alpha/alpha_20261220-100000.tar.gz"
}

test_init_respects_data_dir() {
    require_core
    local d
    d="$(new_tmp)"
    use_config "$d/cfg"
    OUT="$(HOSTPILOT_DATA_DIR="$d/mydata" NO_COLOR=1 "$HOSTPILOT" init 2>&1 </dev/null)"
    [[ -d "$d/mydata" ]] || _fail "HOSTPILOT_DATA_DIR was not created" "$OUT"
    assert_no_file "$d/cfg/.xdg-data/hostpilot" "the default data dir must not be created"
    # DATA_DIR from an existing hostpilot.conf
    use_config "$d/cfg2"
    mkdir -p "$d/cfg2"
    printf 'DATA_DIR=%s\n' "$d/fromconf" >"$d/cfg2/hostpilot.conf"
    hp init
    [[ -d "$d/fromconf" ]] || _fail "DATA_DIR from hostpilot.conf was not created" "$OUT"
    assert_no_file "$d/cfg2/.xdg-data/hostpilot"
}

test_windows_ssh_hint_names_the_real_menu_entry() {
    require_core
    local label
    label="$(grep -o 'password "Set Windows password for this session"' "$REPO_DIR/lib/tui.sh")"
    [[ -n "$label" ]] || _fail "menu entry 'Set Windows password for this session' not found in lib/tui.sh"
    assert_contains "$(grep -n 'login refused. If this host uses a password' "$REPO_DIR/lib/runner.sh")" \
        "Help & settings > Set Windows password for this session"
    assert_contains "$(cat "$REPO_DIR/lib/tui.sh")" 'help "Help & settings"'
}

test_tui_host_pickers_align_long_addresses() {
    require_core
    local calls
    calls="$(new_tmp)/calls"
    hp_src "CALLS=$calls; $TUI_STUB"'
        HOST_NAMES=(a b); declare -A HOST_ADDR=([a]=nonexistent.invalid [b]=10.0.0.1) HOST_OS=([a]=linux [b]=linux)
        tui_pick_one T linux a'
    assert_rc 0
    assert_contains "$(cat "$calls")" "nonexistent.invalid  linux"
    assert_contains "$(cat "$calls")" "10.0.0.1             linux"
}

run_tests
