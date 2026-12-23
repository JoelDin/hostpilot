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
    # auto = the tool found on this system; bash = force the pure bash watchdog
    for mode in auto bash; do
        local force=:
        [[ $mode == bash ]] && force="_HP_TIMEOUT_BIN=''"
        hp_src "$force; hp_timeout 1 sleep 5; echo rc=\$?"
        assert_eq "rc=124" "$OUT" "$mode: timeout gives 124"
        hp_src "$force; hp_timeout 5 bash -c 'exit 7'; echo rc=\$?"
        assert_eq "rc=7" "$OUT" "$mode: exit code passes through"
        hp_src "$force; { hp_timeout 5 bash -c 'kill -TERM \$\$'; echo rc=\$? >&3; } 3>&1 2>/dev/null"
        assert_eq "rc=143" "$OUT" "$mode: a command killed by TERM (not by the timeout) is 143"
        # the watchdog must not keep a command substitution waiting (ms, not SECONDS: a
        # SECONDS difference flips to 1 whenever the call straddles a second boundary)
        hp_src "$force; a=\$(hp_now_ms); x=\$(hp_timeout 20 echo hi 2>&1); echo \"\$x \$((\$(hp_now_ms) - a))\""
        assert_match "$OUT" '^hi [0-9]+$' "$mode: output passes through"
        ((${OUT#hi } < 5000)) || _fail "$mode: returns as soon as the command ends (took ${OUT#hi } ms)"
    done
}

# Regression: the old watchdog checked "kill -0 watchdog" right after the command died; the
# watchdog subshell could still be alive at that moment (slow process exit on MSYS), so it
# was cancelled and the timeout came back as 143. Hammer the pure bash path, with a command
# that dies instantly on TERM and one that ignores the race window, many times.
test_timeout_watchdog_always_reports_124() {
    require_core
    hp_src "_HP_TIMEOUT_BIN=''
        bad=0
        for i in 1 2 3 4 5 6 7 8 9 10 11 12; do
            hp_timeout 0.2 sleep 5; r=\$?; ((r == 124)) || { echo \"sleep run \$i: rc=\$r\"; bad=1; }
            hp_timeout 0.2 bash -c 'trap \"exit 0\" TERM; while :; do sleep 0.05; done'; r=\$?
            ((r == 124)) || { echo \"trap run \$i: rc=\$r\"; bad=1; }
        done
        hp_timeout 3 true; r=\$?; ((r == 0)) || { echo \"true: rc=\$r\"; bad=1; }
        echo bad=\$bad"
    assert_eq "bad=0" "$OUT" "every timeout must be 124, a normal exit 0"
    # Deterministic reproduction of the MSYS race: a kill that lingers 0.3s after signalling
    # keeps the watchdog alive while the caller already sees the command dead (the old code
    # returned 143 here every time).
    hp_src "_HP_TIMEOUT_BIN=''
        kill() { builtin kill \"\$@\"; local r=\$?; sleep 0.3; return \$r; }
        bad=0
        for i in 1 2 3; do hp_timeout 0.2 sleep 5; r=\$?; ((r == 124)) || { echo \"run \$i: rc=\$r\"; bad=1; }; done
        echo bad=\$bad"
    assert_eq "bad=0" "$OUT" "a slow watchdog exit must not turn the timeout into 143"
    # tests/lib.sh's own fallback (used by hp/hp_split on systems without timeout) too
    local r bad=0 i saved=$_T_TIMEOUT_BIN
    _T_TIMEOUT_BIN=''
    for i in 1 2 3 4 5 6; do
        t_timeout 0.2 sleep 5
        r=$?
        ((r == 124)) || { bad=1; _fail "t_timeout run $i: rc=$r"; }
    done
    t_timeout 5 bash -c 'exit 3'
    assert_eq 3 "$?" "t_timeout passes the exit code through"
    _T_TIMEOUT_BIN=$saved
    assert_eq 0 "$bad"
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

# The strict JSON validator that guards the per-host "data" field (review 2, B2). It must
# behave the same with gawk, mawk, BSD awk (macOS) and busybox: plain POSIX awk only.
test_json_validator() {
    require_core
    local d
    d="$(new_tmp)"
    cat >"$d/cases" <<'CASES'
valid	{}
valid	{"a":1}
valid	 { "a" : [1, 2.5e-3, -0, 1E+2, true, false, null, {"b":"x\"y\\z\/\u00e9\ud83d\ude00\b\f\n\r\t"}] } 
valid	{"k":"ñ 日本 }},{ \" ]"}
invalid	{oops}
invalid	{}},{"host":"rocky","ok":true}
invalid	{}, "zz":1},{"host":"FORGED"}
invalid	{"a":1}}
invalid	{"a":1
invalid	{"a":01}
invalid	{"a":1.}
invalid	{"a":.5}
invalid	{"a":+1}
invalid	{"a":"x}
invalid	{"a":"\x"}
invalid	{"a":"\u12"}
invalid	{"k":"\udfff"}
invalid	{"k":"\ud800x"}
invalid	{"k":"\ud800\u0041"}
invalid	{"a":1,}
invalid	{,}
invalid	{"a" 1}
invalid	{a:1}
invalid	{'a':1}
invalid	{"a":tru}
invalid	{"a":NaN}
invalid	{"a":1} x
invalid	x {"a":1}
invalid	[1]
invalid	{"a":[1,]}
invalid	{"a":[1 2]}
invalid	{"a":{"b":1}
CASES
    {
        printf 'invalid\t{"k":"a\001b"}\n'
        printf 'valid\t{"deep":%s1%s}\n' "$(printf '[%.0s' {1..150})" "$(printf ']%.0s' {1..150})"
        printf 'invalid\t{"deep":%s1%s}\n' "$(printf '[%.0s' {1..300})" "$(printf ']%.0s' {1..300})"
        # Review 3 (B1): plain runs longer than the 512-char scan window (long log lines)
        printf 'valid\t{"msg":"%s"}\n' "$(printf 'x%.0s' {1..513})"
        printf 'valid\t{"msg":"%s\\n%s","n":1}\n' "$(printf 'a%.0s' {1..2000})" "$(printf 'b%.0s' {1..1100})"
        printf 'invalid\t{"msg":"%s}\n' "$(printf 'x%.0s' {1..1500})"
    } >>"$d/cases"
    hp_src "while IFS=\$'\\t' read -r want line; do
            if out=\$(LC_ALL=C awk \"\$HP_JSON_VALIDATE_AWK\" <<<\"\$line\"); then got=valid; else got=invalid; fi
            [[ \$got == valid && \$out != \"\$line\" ]] && got='valid-but-altered'
            [[ \$got == \"\$want\" ]] || echo \"want \$want got \$got: \${line:0:80}\"
        done <'$d/cases'; echo finished"
    assert_eq finished "$OUT" "validator verdicts"
    # a large valid object (journal-sized) is accepted, quickly
    # written as bytes: print() on Windows would add CRLF line endings (review 3, B4)
    "$PYTHON" -c 'import json, sys; sys.stdout.buffer.write((json.dumps({"entries": [{"message": "line %d \"q\" \\ é }{" % i} for i in range(20000)]}, ensure_ascii=False) + "\n").encode())' >"$d/big"
    hp_src "LC_ALL=C awk \"\$HP_JSON_VALIDATE_AWK\" <'$d/big' | cmp -s - '$d/big' && echo same"
    assert_eq same "$OUT" "a 1.5 MB object passes unchanged"
}

# Review 2 (m7): on Git Bash a refused probe is retried once (spurious refusals of a listening
# loopback port under concurrent probes); elsewhere a refusal is final at once.
test_tcp_check_retries_a_refusal_on_git_bash() {
    require_core
    local d
    d="$(new_tmp)"
    use_config "$(make_fixture "$(printf 'up | 127.0.0.1 | linux | root | 2222\n')")"
    # a fake "bash" for the probe: refused the first time, connected the second time
    cat >"$d/flaky" <<FLAKY
#!/usr/bin/env bash
if [[ -e "$d/count" ]]; then exit 0; fi
: >"$d/count"
echo "connect: Connection refused" >&2
exit 1
FLAKY
    chmod +x "$d/flaky"
    hp_src "config_load; inventory_load \"\$HP_HOSTS_FILE\"; BASH='$d/flaky'
        hp_is_msys() { return 0; }; tcp_check up; echo msys=\$?
        rm -f '$d/count'; hp_is_msys() { return 1; }; tcp_check up; echo other=\$? \$TCP_WHY"
    assert_eq $'msys=0\nother=1 refused' "$OUT"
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
    assert_match "$OUT" '^[0-9a-f]{64}$' "hp_sha256 prints only the hex digest"
    local want=$OUT
    # Git Bash: "<hex> *file" (binary marker); escaped names: "\<hex>  file"; upper case
    hp_src "sha256sum() { printf '%s *%s\n' '$want' \"\$2\"; }; hp_sha256 '$f'"
    assert_eq "$want" "$OUT" "the Git Bash '*' binary marker is stripped"
    hp_src "sha256sum() { printf '\\\\%s  %s\n' '$want' \"\$2\"; }; hp_sha256 '$f'"
    assert_eq "$want" "$OUT" "a leading backslash is stripped"
    hp_src "sha256sum() { printf '%s  %s\n' '${want^^}' \"\$2\"; }; hp_sha256 '$f'"
    assert_eq "$want" "$OUT" "the digest is lower case"
    hp_src "sha256sum() { echo 'sha256sum: garbage'; }; hp_sha256 '$f'; echo rc=\$?"
    assert_eq "rc=1" "$OUT" "garbage is an error, not a digest"
    # the macOS and openssl paths give the same digest
    if command -v shasum >/dev/null 2>&1; then
        hp_src "hp_have() { [[ \$1 != sha256sum ]] && command -v \"\$1\" >/dev/null; }; hp_sha256 '$f'"
        assert_eq "$want" "$OUT" "shasum path"
    fi
    if command -v openssl >/dev/null 2>&1; then
        hp_src "hp_have() { [[ \$1 == openssl ]] && command -v openssl >/dev/null; }; hp_sha256 '$f'"
        assert_eq "$want" "$OUT" "openssl path"
    fi
    hp_src "hp_file_size '$f'"
    assert_eq 22 "$OUT" "hp_file_size"
    if [[ "$_T_OS" != windows ]]; then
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
    local d
    d="$(new_tmp)"
    mkdir -p "$d/bin" "$d/other"
    { t_symlink "$HOSTPILOT" "$d/other/hp1" && t_symlink ../other/hp1 "$d/bin/hostpilot"; } ||
        skip "cannot create a real symlink here (Git Bash makes copies without developer mode)"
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
    [[ "$_T_OS" == windows ]] && skip "file modes are emulated on Git Bash: the check is skipped there by design"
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
