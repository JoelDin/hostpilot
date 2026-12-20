#!/usr/bin/env bash
# shellcheck disable=SC2016,SC2119  # literal $ in remote commands; make_fixture takes optional args
# Integration tests (docker lab): run, logs, services, update, power (dry-run only), audit log.
# shellcheck source=tests/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

test_run_simple_command() {
    require_lab
    hp run -t ubuntu,rocky --yes -- hostname
    assert_rc 0
    assert_contains "$OUT" "lab-ubuntu"
    assert_contains "$OUT" "lab-rocky"
    assert_match "$OUT" '2 ok'
}

test_run_quoting() {
    require_lab
    # Single argument: quotes, remote variable expansion and a pipe.
    hp run -t ubuntu --yes -- 'echo "a  b" $HOME | tr a-z A-Z'
    assert_rc 0
    assert_contains "$OUT" "A  B /ROOT"
    hp run -t ubuntu --yes -- "echo 'single quoted' && echo \"it's\""
    assert_rc 0
    assert_contains "$OUT" "single quoted"
    assert_contains "$OUT" "it's"
    # Several words after --.
    hp run -t rocky --yes -- echo one two three
    assert_rc 0
    assert_contains "$OUT" "one two three"
    # Characters that must not be interpreted locally.
    hp run -t ubuntu --yes -- 'x=42; echo "value=$x;" ; echo "back\\slash"'
    assert_rc 0
    assert_contains "$OUT" "value=42;"
    assert_contains "$OUT" 'back\slash'
}

test_run_requires_confirmation() {
    require_lab
    local marker="/tmp/hostpilot-noconfirm-$$"
    hp run -t ubuntu -- touch "$marker"
    assert_rc_not 0 "run without --yes on a non-TTY must refuse"
    if lab_exec ubuntu test -e "$marker"; then
        _fail "command ran without confirmation"
        lab_exec ubuntu rm -f "$marker"
    fi
}

test_run_propagates_remote_failure() {
    require_lab
    hp run -t ubuntu --yes -- 'echo before; exit 7'
    assert_rc 1 "remote failure -> exit 1"
    assert_contains "$OUT" "before"
    assert_contains "$OUT" "7" "remote exit code should be reported"
    assert_contains_i "$OUT" "fail"
    hp run -t ubuntu,rocky --yes -- 'test "$(hostname)" = lab-ubuntu'
    assert_rc 1 "one host failing -> exit 1"
    assert_match "$OUT" '1 ok, 1 failed'
}

test_run_with_unreachable_hosts() {
    require_lab
    local start=$SECONDS
    hp run -t ubuntu,ghost-linux,ghost-win --yes -- echo reached
    assert_rc 1 "not everything ok -> exit 1"
    assert_contains "$OUT" "reached"
    assert_contains_i "$OUT" "unreachable"
    assert_match "$OUT" '1 ok'
    assert_match "$OUT" '2 unreachable'
    (( SECONDS - start < 30 )) || _fail "unreachable hosts slowed the run to $((SECONDS - start))s"
    hp run -t tag:ghost --yes -- echo never
    assert_rc 3 "no host reachable -> exit 3"
}

test_run_as_non_root() {
    require_lab
    hp run -t ubuntu-deploy --yes -- id -un
    assert_rc 0
    assert_contains "$OUT" "deploy"
    hp run -t ubuntu-deploy --yes -- sudo -n id -u
    assert_rc 0
    assert_contains "$OUT" "0"
}

test_run_dry_run_executes_nothing() {
    require_lab
    local marker="/tmp/hostpilot-dryrun-$$"
    hp run -t ubuntu,rocky --dry-run -- touch "$marker"
    assert_rc 0
    assert_contains "$OUT" "ubuntu"
    if lab_exec ubuntu test -e "$marker" || lab_exec rocky test -e "$marker"; then
        _fail "--dry-run executed the command"
    fi
    # Sanity check: without --dry-run the same command does run.
    hp run -t ubuntu --yes -- touch "$marker"
    lab_exec ubuntu test -e "$marker" || _fail "command did not run without --dry-run"
    lab_exec ubuntu rm -f "$marker"
}

test_power_dry_run_only() {
    require_lab
    # Never actually reboot/shutdown the lab: only check the plan.
    hp reboot -t ubuntu,rocky --dry-run
    assert_rc 0
    assert_contains "$OUT" "ubuntu"
    assert_contains "$OUT" "rocky"
    hp shutdown -t tag:lab --dry-run
    assert_rc 0
    hp reboot -t ubuntu
    assert_rc_not 0 "reboot without --yes must refuse on a non-TTY"
    sleep 3
    [[ "$(docker container inspect -f '{{.State.Running}}' hostpilot-lab-ubuntu)" == "true" ]] \
        || _fail "lab container went down"
    [[ "$(docker container inspect -f '{{.State.StartedAt}}' hostpilot-lab-ubuntu)" == "$LAB_STARTED" ]] \
        || _fail "lab container was restarted"
}

test_logs() {
    require_lab
    hp logs -t ubuntu,rocky -n 3
    assert_rc 0
    assert_contains "$OUT" "lab log line last"
    assert_not_contains "$OUT" "lab log line one" "-n 3 should limit the output"
    hp logs -t ubuntu --errors
    assert_rc 0
    assert_contains "$OUT" "sample failure"
    assert_not_contains "$OUT" "lab log line one" "--errors should filter out normal lines"
}

test_services_list() {
    require_lab
    hp services list -t ubuntu,rocky
    assert_contains "$OUT" "ubuntu"
    assert_not_contains "$OUT" "syntax error"
    assert_not_contains "$OUT" "unbound variable"
    if [[ "$RC" != 0 ]]; then
        # The lab containers run without systemd: "unsupported" (remote exit 3)
        # is the only acceptable failure.
        assert_match "${OUT,,}" 'unsupported|not supported|systemd|\(3\)' \
            "services list failed without a clear 'unsupported' reason"
    fi
    hp services status -t ubuntu
    assert_rc 2 "services status without NAME is a usage error"
    hp services restart sshd -t ubuntu
    assert_rc_not 0 "services restart without --yes must refuse on a non-TTY"
}

test_update_check() {
    require_lab
    hp update check -t ubuntu,rocky
    if [[ "$RC" != 0 ]] && [[ "${OUT,,}" == *"could not resolve"* || "${OUT,,}" == *"temporary failure"* || "${OUT,,}" == *"cannot download"* ]]; then
        skip "no internet access from the lab containers"
    fi
    assert_rc 0 "update check"
    assert_match "${OUT,,}" 'apt' "ubuntu should use apt"
    assert_match "${OUT,,}" 'dnf|yum' "rocky should use dnf"
    hp update apply -t ubuntu,rocky --dry-run
    assert_rc 0
}

test_audit_log_written() {
    require_lab
    local data
    data="$(new_tmp)"
    export HOSTPILOT_DATA_DIR="$data"
    hp run -t ubuntu,ghost-linux --yes -- echo audit-me
    assert_file "$data/logs/audit.log" || return 0
    local line
    line="$(tail -n 1 "$data/logs/audit.log")"
    assert_match "$line" '^[0-9]{4}-[0-9]{2}-[0-9]{2}T' "ISO8601 timestamp"
    assert_contains "$line" "action=run"
    assert_contains "$line" "user="
    assert_contains "$line" "ubuntu"
    assert_contains "$line" "log="
    local logf
    logf="$(sed -n 's/.* log=\([^ ]*\).*/\1/p' <<<"$line")"
    assert_file "$logf" "per-run log referenced by audit.log" || return 0
    assert_contains "$(cat "$logf")" "audit-me" "run log should contain the host output"
    assert_contains "$(cat "$logf")" "ghost-linux"
    hp history
    assert_rc 0
    assert_contains "$OUT" "run"
}

test_run_several_args_are_not_resplit() {
    require_lab
    # review M1: a '|' inside a quoted argument must stay text, not become a pipe
    hp run -t ubuntu --yes -- printf '%s|\n' "a b" c
    assert_rc 0
    assert_contains "$OUT" "a b|"
    assert_contains "$OUT" "c|"
    assert_not_contains "$OUT" "command not found"
    local marker="/tmp/hostpilot-m1-$$"
    hp run -t ubuntu --yes -- echo "x; touch $marker"
    assert_rc 0
    assert_contains "$OUT" "x; touch $marker"
    if lab_exec ubuntu test -e "$marker"; then
        _fail "shell syntax inside an argument was executed"
        lab_exec ubuntu rm -f "$marker"
    fi
    # sudo on a non-root user, several args
    hp run -t ubuntu-deploy --sudo --yes -- id -u
    assert_rc 0
    assert_contains "$OUT" "as root through sudo -n"
    assert_match "$OUT" '(^|[[:space:]])0($|[[:space:]])'
}

test_interrupted_run_is_audited() {
    require_lab
    local data
    data="$(new_tmp)"
    export HOSTPILOT_DATA_DIR="$data"
    # SIGINT (like Ctrl-C) while the hosts run
    NO_COLOR=1 timeout --preserve-status -s INT 3 "$HOSTPILOT" run -t ubuntu,rocky --yes -- sleep 20 </dev/null >/dev/null 2>&1
    RC=$?
    assert_rc 130 "interrupted run exit code"
    assert_file "$data/logs/audit.log" || return 0
    local line
    line="$(tail -n 1 "$data/logs/audit.log")"
    assert_contains "$line" "action=run"
    assert_contains "$line" "result=interrupted rc=130"
    local logf
    logf="$(sed -n 's/.* log=\([^ ]*\).*/\1/p' <<<"$line")"
    assert_contains "$(cat "$logf")" "exit=130" "run log footer"
    hp history
    assert_contains "$OUT" "interrupted"
    lab_exec ubuntu pkill -f 'sleep 20' 2>/dev/null
    lab_exec rocky pkill -f 'sleep 20' 2>/dev/null
    return 0
}

LAB_STARTED="$(docker container inspect -f '{{.State.StartedAt}}' hostpilot-lab-ubuntu 2>/dev/null)"
run_tests
