#!/usr/bin/env bash
# shellcheck disable=SC2016  # PowerShell code in single quotes
# Integration tests: the Windows PowerShell bootstrap, run by a real PowerShell (a local
# pwsh, or pwsh in the mcr.microsoft.com/powershell docker image that 'make lint-ps' uses).
# The lab has no Windows host, so this checks the exit-code rules of ad-hoc commands.
# shellcheck source=tests/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

PWSH_IMAGE="${PWSH_IMAGE:-mcr.microsoft.com/powershell:latest}"

# PowerShell to use: a local pwsh (GitHub's ubuntu-latest runners have one), else the
# docker image. HOSTPILOT_REQUIRE_PWSH=1 (set in CI) turns "not available" into a failure.
PWSH_MODE=''
require_pwsh() {
    require_lab
    if command -v pwsh >/dev/null 2>&1; then
        PWSH_MODE=local
    elif docker image inspect "$PWSH_IMAGE" >/dev/null 2>&1; then
        PWSH_MODE=docker
    elif [[ "${HOSTPILOT_REQUIRE_PWSH:-0}" == 1 ]]; then
        _fail "no pwsh and no $PWSH_IMAGE image, but HOSTPILOT_REQUIRE_PWSH=1"
        exit 1
    else
        skip "no local pwsh and docker image $PWSH_IMAGE not present (install pwsh or docker pull it)"
    fi
}

# ps_cmd COMMAND : run COMMAND through the 'command' bootstrap; sets OUT and RC.
ps_cmd() {
    local enc
    enc="$(HOSTPILOT_SOURCE_ONLY=1 bash -c 'source "$1" && ps_encode "$(ps_bootstrap command)"' _ "$HOSTPILOT")"
    if [[ "$PWSH_MODE" == local ]]; then
        OUT="$(printf '%s\n' "$1" | pwsh -NoProfile -NonInteractive -OutputFormat Text -EncodedCommand "$enc" 2>&1)"
    else
        OUT="$(printf '%s\n' "$1" | docker run --rm -i "$PWSH_IMAGE" pwsh -NoProfile -NonInteractive \
            -OutputFormat Text -EncodedCommand "$enc" 2>&1)"
    fi
    RC=$?
}

test_handled_and_silenced_errors_are_success() {
    require_pwsh
    # review M3: these used to report FAILED (exit 1)
    ps_cmd 'try { Get-Item /nope -ErrorAction Stop } catch { "handled" }'
    assert_rc 0 "caught error"
    assert_contains "$OUT" "handled"
    ps_cmd 'Get-Item /nope -ErrorAction SilentlyContinue; "ok"'
    assert_rc 0 "silenced error"
    assert_contains "$OUT" "ok"
}

test_real_failures_still_fail() {
    require_pwsh
    ps_cmd 'Get-Item /nope'
    assert_rc 1 "failing last statement"
    ps_cmd 'throw "boom"'
    assert_rc 1 "uncaught exception"
    assert_contains "$OUT" "boom"
    ps_cmd 'exit 5'
    assert_rc 5 "explicit exit code"
    ps_cmd 'bash -c "exit 3"'
    assert_rc 3 "native exit code"
    ps_cmd '"plain"'
    assert_rc 0
    assert_contains "$OUT" "plain"
}

run_tests
