#!/usr/bin/env bash
# hostpilot test runner (plain bash, no external framework).
#
#   tests/run.sh             unit tests (+ integration tests if HOSTPILOT_LAB=1)
#   tests/run.sh unit        unit tests only (no docker, no network)
#   tests/run.sh lab         integration tests against the docker lab
#                            (start it first: tests/lab/lab.sh up)
#   tests/run.sh FILE...     run specific test files
#
# Env: TEST_ONLY=substring  run only test functions whose name contains it
#      HP_TRACE=1           print every hostpilot invocation and its exit code
set -uo pipefail

TESTS_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
mode="${1:-all}"
declare -a files=()

case "$mode" in
    unit) files=("$TESTS_DIR"/test_unit_*.sh) ;;
    lab)  export HOSTPILOT_LAB=1
          files=("$TESTS_DIR"/test_lab_*.sh) ;;
    all)  files=("$TESTS_DIR"/test_*.sh) ;;
    -h|--help) sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *)    files=("$@") ;;
esac

if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
    R=$'\e[31m' G=$'\e[32m' Y=$'\e[33m' B=$'\e[1m' N=$'\e[0m'
else
    R='' G='' Y='' B='' N=''
fi

RESULTS_FILE="$(mktemp)"
export RESULTS_FILE
trap 'rm -f "$RESULTS_FILE"' EXIT

start=$SECONDS
for f in "${files[@]}"; do
    [[ -f "$f" ]] || { printf '%sno such test file: %s%s\n' "$R" "$f" "$N"; exit 2; }
    bash "$f"
    rc=$?
    # A test file that crashed before reporting counts as a failure.
    if [[ $rc -ne 0 ]] && ! grep -q "FAILED $(basename "$f")::" "$RESULTS_FILE"; then
        printf 'FAILED %s::<file crashed rc=%s>\nCOUNTS 0 1 0\n' "$(basename "$f")" "$rc" >> "$RESULTS_FILE"
    fi
done

read -r pass fail skipped < <(awk '/^COUNTS/ {p+=$2; f+=$3; s+=$4} END {print p+0, f+0, s+0}' "$RESULTS_FILE")
printf '\n%s%d passed%s, ' "$G" "$pass" "$N"
if [[ $fail -gt 0 ]]; then printf '%s%s%d failed%s, ' "$B" "$R" "$fail" "$N"; else printf '0 failed, '; fi
printf '%s%d skipped%s  (%ds)\n' "$Y" "$skipped" "$N" "$((SECONDS - start))"
if [[ $fail -gt 0 ]]; then
    grep '^FAILED' "$RESULTS_FILE" | sed "s/^FAILED /  ${R}x${N} /"
    exit 1
fi
exit 0
