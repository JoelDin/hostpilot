#!/usr/bin/env bash
# shellcheck shell=bash
# shellcheck disable=SC2016  # messages intentionally show literal text
# Tiny assertion library for hostpilot's test suite (no bats needed).
#
# A test file sources this, defines functions named test_*, and ends with
# `run_tests`. Each test runs in its own subshell; assertions are "soft"
# (a failure is recorded and the test continues), `skip` aborts the test.

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$TESTS_DIR/.." && pwd)"
HOSTPILOT="${HOSTPILOT_BIN:-$REPO_DIR/hostpilot}"
LAB_DIR="$TESTS_DIR/lab"
LAB_CONFIG_DIR="$LAB_DIR/config"
CMD_TIMEOUT="${HOSTPILOT_TEST_TIMEOUT:-300}"

if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
    C_RED=$'\e[31m' C_GREEN=$'\e[32m' C_YELLOW=$'\e[33m' C_DIM=$'\e[2m' C_RESET=$'\e[0m'
else
    C_RED='' C_GREEN='' C_YELLOW='' C_DIM='' C_RESET=''
fi

# Outputs of the last `hp` call.
OUT=''
# shellcheck disable=SC2034  # set by hp_split for callers
ERR=''
RC=0
_T_FAILED=0

_fail() {
    _T_FAILED=1
    printf '    %sassertion failed:%s %s\n' "$C_RED" "$C_RESET" "$1"
    if [[ -n "${2:-}" ]]; then
        printf '%s' "$2" | head -c 4000 | sed "s/^/      ${C_DIM}|${C_RESET} /"
        printf '\n'
    fi
}

# hp ARGS... : run hostpilot as a black box. stdin is /dev/null (never a TTY),
# colors disabled. Sets OUT (stdout+stderr) and RC.
hp() {
    OUT="$(NO_COLOR=1 timeout "$CMD_TIMEOUT" "$HOSTPILOT" "$@" </dev/null 2>&1)"
    RC=$?
    if [[ -n "${HP_TRACE:-}" ]]; then
        printf '    %s$ hostpilot %s -> rc=%s%s\n' "$C_DIM" "$*" "$RC" "$C_RESET"
    fi
    return 0
}

# hp_split ARGS... : like hp but keeps stdout (OUT) and stderr (ERR) apart.
hp_split() {
    local errf
    errf="$(mktemp)"
    OUT="$(NO_COLOR=1 timeout "$CMD_TIMEOUT" "$HOSTPILOT" "$@" </dev/null 2>"$errf")"
    RC=$?
    # shellcheck disable=SC2034  # read by tests that need stderr
    ERR="$(cat "$errf")"
    rm -f "$errf"
    return 0
}

assert_eq() {      # expected actual [message]
    [[ "$1" == "$2" ]] || _fail "${3:-values differ}: expected '$1', got '$2'"
}

assert_ne() {      # unexpected actual [message]
    [[ "$1" != "$2" ]] || _fail "${3:-values equal}: did not expect '$2'"
}

assert_contains() {     # haystack needle [message]
    [[ "$1" == *"$2"* ]] || _fail "${3:-output does not contain '$2'}" "$1"
}

assert_contains_i() {   # case-insensitive
    [[ "${1,,}" == *"${2,,}"* ]] || _fail "${3:-output does not contain '$2' (case-insensitive)}" "$1"
}

assert_not_contains() { # haystack needle [message]
    [[ "$1" != *"$2"* ]] || _fail "${3:-output unexpectedly contains '$2'}" "$1"
}

assert_match() {        # haystack ERE [message]
    [[ "$1" =~ $2 ]] || _fail "${3:-output does not match /$2/}" "$1"
}

assert_rc() {           # expected [message] -- compares with $RC of the last hp call
    [[ "$RC" == "$1" ]] || _fail "${2:-exit code}: expected $1, got $RC" "$OUT"
}

assert_rc_not() {       # unexpected [message]
    [[ "$RC" != "$1" ]] || _fail "${2:-exit code}: did not expect $1" "$OUT"
}

assert_file() {         # path [message]
    [[ -f "$1" ]] || _fail "${2:-file missing: $1}"
}

assert_no_file() {
    [[ ! -e "$1" ]] || _fail "${2:-file should not exist: $1}"
}

assert_mode() {         # path octal-mode
    local m
    m="$(stat -c '%a' "$1" 2>/dev/null)"
    [[ "$m" == "$2" ]] || _fail "mode of $1: expected $2, got ${m:-<missing>}"
}

assert_json() {         # text [message] -- valid JSON
    if ! printf '%s' "$1" | python3 -m json.tool >/dev/null 2>&1; then
        _fail "${2:-invalid JSON}" "$1"
        return 1
    fi
}

# json_eval JSON PYTHON-EXPR : evaluates EXPR with `d` bound to the parsed JSON, prints result.
json_eval() {
    printf '%s' "$1" | python3 -c 'import json,sys
d=json.load(sys.stdin)
r=eval(sys.argv[1])
print(json.dumps(r) if isinstance(r,(dict,list,bool)) or r is None else r)' "$2" 2>&1
}

# assert_json_true JSON PYTHON-EXPR [message]
assert_json_true() {
    local r
    r="$(json_eval "$1" "$2")"
    [[ "$r" == "true" ]] || _fail "${3:-JSON check failed: $2} (got: ${r:0:300})" "$1"
}

skip() {
    printf '    %sskipped:%s %s\n' "$C_YELLOW" "$C_RESET" "$*"
    exit 200
}

# --- fixtures ---------------------------------------------------------------

# new_tmp : a temp dir removed when the test file exits.
# Every temp dir lives under ONE parent created here, in the test file's main shell, so
# dirs created inside $(...) or a test's subshell are removed too.
_TEST_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/hostpilot-test.XXXXXX")"
trap '_cleanup_bg; _cleanup_tmp' EXIT
new_tmp() {
    mktemp -d "$_TEST_ROOT/t.XXXXXX"
}
_cleanup_tmp() { [[ -n "${_TEST_ROOT:-}" && -d "$_TEST_ROOT" ]] && rm -rf "$_TEST_ROOT"; return 0; }

# use_config DIR : point hostpilot at DIR and isolate it from the user's real
# config/data (XDG dirs are redirected into DIR too).
use_config() {
    export HOSTPILOT_CONFIG_DIR="$1"
    export XDG_CONFIG_HOME="$1/.xdg-config"
    export XDG_DATA_HOME="$1/.xdg-data"
}

# make_fixture [HOSTS_CONF_CONTENT] : creates a config dir with a safe
# hostpilot.conf (DATA_DIR inside the temp dir) and hosts.conf; prints the dir.
# Default inventory: loopback addresses on port 1, so every host is "unreachable"
# instantly and no real machine is ever contacted.
make_fixture() {
    local d
    d="$(new_tmp)"
    cat > "$d/hostpilot.conf" <<CONF
DEFAULT_LINUX_USER=root
DEFAULT_WINDOWS_USER=Administrator
DEFAULT_PORT=1
SSH_CONNECT_TIMEOUT=1
STRICT_HOST_KEYS=accept-new
PARALLEL=4
DATA_DIR=$d/data
BACKUP_RETENTION=3
LVM_SNAPSHOT=no
CONF
    if [[ $# -gt 0 ]]; then
        printf '%s\n' "$1" > "$d/hosts.conf"
    else
        cat > "$d/hosts.conf" <<'HOSTS'
# test inventory
alpha     | 127.0.0.1   | linux   | root          | 1 | web,prod
bravo     | 127.0.0.11  | linux   |               | 1 | db,prod
charlie   | 127.0.0.111 | linux   | admin         | 1 | web
win-delta | 127.0.0.2   | windows | Administrator | 1 | ad,prod
HOSTS
    fi
    chmod 600 "$d/hostpilot.conf" "$d/hosts.conf"
    printf '%s\n' "$d"
}

# fake_ssh_port : start a TCP listener on 127.0.0.1 that accepts and closes
# connections immediately (passes the reachability probe, fails SSH fast).
# Prints the port. The listener's pid is recorded under the test root (this
# usually runs inside $(...)), and it is killed when the test file exits.
fake_ssh_port() {
    local dir pid i
    dir="$(new_tmp)"
    python3 - "$dir/port" <<'PY' >/dev/null 2>&1 &
import socket, sys
s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0)); s.listen(16)
open(sys.argv[1] + ".tmp", "w").write(str(s.getsockname()[1]))
import os; os.rename(sys.argv[1] + ".tmp", sys.argv[1])
while True:
    c, _ = s.accept(); c.close()
PY
    pid=$!
    printf '%s\n' "$pid" >"$_TEST_ROOT/bg.$pid.pid"
    for ((i = 0; i < 50; i++)); do
        [[ -s "$dir/port" ]] && break
        sleep 0.1
    done
    cat "$dir/port"
}
_cleanup_bg() {
    local f
    for f in "${_TEST_ROOT:-/nonexistent}"/bg.*.pid; do
        [[ -f "$f" ]] && kill "$(cat "$f")" 2>/dev/null
    done
    return 0
}

# require_core : skip when the hostpilot entrypoint does not exist yet.
require_core() {
    [[ -x "$HOSTPILOT" ]] || skip "hostpilot executable not found at $HOSTPILOT"
}

# require_lab : skip unless HOSTPILOT_LAB=1 and the lab config exists; then
# point hostpilot at the lab config.
require_lab() {
    require_core
    [[ "${HOSTPILOT_LAB:-0}" == "1" ]] || skip "integration test (set HOSTPILOT_LAB=1 or use: tests/run.sh lab)"
    [[ -f "$LAB_CONFIG_DIR/hostpilot.conf" ]] || skip "lab not configured (run tests/lab/lab.sh up)"
    export HOSTPILOT_CONFIG_DIR="$LAB_CONFIG_DIR"
}

# lab_exec CONTAINER CMD... : run a command directly in a lab container
# (independent verification that does not go through hostpilot).
lab_exec() {
    local c="hostpilot-lab-$1"
    shift
    docker exec "$c" "$@"
}

# --- runner -----------------------------------------------------------------

run_tests() {
    local file fn rc pass=0 fail=0 skipped=0 only="${TEST_ONLY:-}"
    local -a fns
    file="$(basename "${BASH_SOURCE[1]}")"
    mapfile -t fns < <(declare -F | awk '{print $3}' | grep '^test_' )
    printf '%s%s%s\n' "$C_DIM" "$file" "$C_RESET"
    for fn in "${fns[@]}"; do
        if [[ -n "$only" && "$fn" != *"$only"* ]]; then
            continue
        fi
        ( _T_FAILED=0; "$fn"; exit "$_T_FAILED" )
        rc=$?
        case "$rc" in
            0)   pass=$((pass + 1)); printf '  %sPASS%s %s\n' "$C_GREEN" "$C_RESET" "$fn" ;;
            200) skipped=$((skipped + 1)); printf '  %sSKIP%s %s\n' "$C_YELLOW" "$C_RESET" "$fn" ;;
            *)   fail=$((fail + 1)); printf '  %sFAIL%s %s\n' "$C_RED" "$C_RESET" "$fn"
                 [[ -n "${RESULTS_FILE:-}" ]] && printf 'FAILED %s::%s\n' "$file" "$fn" >> "$RESULTS_FILE" ;;
        esac
    done
    if [[ -n "${RESULTS_FILE:-}" ]]; then
        printf 'COUNTS %d %d %d\n' "$pass" "$fail" "$skipped" >> "$RESULTS_FILE"
    fi
    [[ $fail -eq 0 ]]
}
