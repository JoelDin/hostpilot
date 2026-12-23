#!/usr/bin/env bash
# Smoke test of the MCP server with the official MCP Inspector CLI (needs Node 22+ and npx).
#
#   mcp/tests/smoke_inspector.sh            # server from this checkout (uv run), fake hostpilot CLI
#   mcp/tests/smoke_inspector.sh --lab      # real CLI against the docker lab (tests/lab/lab.sh up)
#   SMOKE_SERVER_CMD="docker run -i --rm IMAGE" mcp/tests/smoke_inspector.sh --no-call
#
# Checks: tools/list (read-only by default), resources/list, prompts/list and one tools/call.
set -euo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
INSPECTOR=${INSPECTOR:-@modelcontextprotocol/inspector@2.20.0}
MODE=fake
CALL=1
for arg in "$@"; do
    case $arg in
        --lab) MODE=lab ;;
        --no-call) CALL=0 ;;
        -h | --help) sed -n '2,9p' "$0"; exit 0 ;;
        *) echo "unknown option: $arg" >&2; exit 2 ;;
    esac
done

read -r -a SERVER <<<"${SMOKE_SERVER_CMD:-uv run --project $ROOT --quiet hostpilot-mcp}"
ENV_ARGS=(-e HOSTPILOT_MCP_LOG_LEVEL=WARNING)
if [[ $MODE == lab ]]; then
    ENV_ARGS+=(-e "HOSTPILOT_CONFIG_DIR=$ROOT/tests/lab/config")
    EXPECT_HOST=ubuntu
else
    ENV_ARGS+=(-e "HOSTPILOT_BIN=$ROOT/mcp/tests/fake_hostpilot.py")
    EXPECT_HOST=web01
fi

fail=0
inspect() {
    npx -y "$INSPECTOR" --cli "${ENV_ARGS[@]}" "${SERVER[@]}" "$@" 2>/dev/null
}
check() {  # check NAME NEEDLE OUTPUT [MUST_NOT_CONTAIN]
    if [[ $3 == *"$2"* && ( -z ${4:-} || $3 != *"$4"* ) ]]; then
        echo "ok   $1"
    else
        echo "FAIL $1"
        printf '%s\n' "$3" | head -c 2000 >&2
        echo >&2
        fail=1
    fi
}

out=$(inspect --method tools/list) || true
check "tools/list has read-only tools" '"list_hosts"' "$out" '"reboot_hosts"'
check "tools/list has annotations" '"readOnlyHint": true' "$out"
out=$(inspect --method resources/list) || true
check "resources/list" 'hostpilot://inventory' "$out"
out=$(inspect --method prompts/list) || true
check "prompts/list" 'fleet_health_report' "$out"
if ((CALL)); then
    out=$(inspect --method tools/call --tool-name list_hosts) || true
    check "tools/call list_hosts" "$EXPECT_HOST" "$out"
    out=$(inspect --method tools/call --tool-name check_status --tool-arg "targets=$EXPECT_HOST") || true
    check "tools/call check_status" 'untrusted data' "$out"
fi
exit "$fail"
