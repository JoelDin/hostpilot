#!/usr/bin/env bash
# shellcheck disable=SC2016,SC2119  # python expressions in single quotes; make_fixture takes optional args
# Unit tests: the --json contract of every command (hostpilot >= 1.2; the MCP server depends
# on it), dry-run JSON, --quiet, progress lines on stderr, and the audit actor. No network:
# hosts are reachable through a fake TCP listener and answered by a fake ssh (see lib.sh).
# shellcheck source=tests/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# Keys every per-host element must have, with their types.
ELEM_OK='all(isinstance(h, dict) and isinstance(h["host"], str) and isinstance(h["address"], str) and h["os"] in ("linux", "windows") and isinstance(h["ok"], bool) and h["status"] in ("ok", "failed", "unreachable", "would_run") and isinstance(h["rc"], int) and isinstance(h["duration_ms"], int) and h["duration_ms"] >= 0 and (h["data"] is None or isinstance(h["data"], (dict, list))) and isinstance(h["output"], str) and isinstance(h["error"], str) for h in d)'
# ok is true exactly for ok / would_run, error is empty exactly then.
ELEM_CONSISTENT='all(h["ok"] == (h["status"] in ("ok", "would_run")) and (h["error"] == "") == h["ok"] for h in d)'

# json_hosts ARGS... : hostpilot ARGS --json with stdout/stderr apart; checks that stdout is
# ONE JSON array of well-formed host elements. Returns 1 when it is not.
json_hosts() {
    hp_split --json "$@"
    assert_json "$OUT" "hostpilot $* --json: stdout must be pure JSON" || return 1
    assert_json_true "$OUT" 'isinstance(d, list) and len(d) > 0' "hostpilot $* --json: a non-empty array"
    assert_json_true "$OUT" "$ELEM_OK" "hostpilot $* --json: element keys/types"
    assert_json_true "$OUT" "$ELEM_CONSISTENT" "hostpilot $* --json: ok/status/error consistent"
}

# status_of HOST : status of HOST in the last JSON output
status_of() { json_eval "$OUT" "[h['status'] for h in d if h['host'] == '$1'][0]"; }

# ---------------------------------------------------------------- per-host contract

test_contract_ok_with_data() {
    require_core
    use_fake_ssh
    use_config "$(make_fake_fleet)"
    json_hosts monitor cpu -t jhost,wjson || return 0
    assert_rc 0
    assert_json_true "$OUT" 'all(h["status"] == "ok" and h["rc"] == 0 and h["data"] == {"answer": 42, "text": "a \"quoted\" word"} for h in d)' \
        "remote JSON must be parsed into data"
    assert_json_true "$OUT" 'all(h["output"] == "" and h["error"] == "" for h in d)' "output is empty when data is present"
}

test_contract_text_output() {
    require_core
    use_fake_ssh
    use_config "$(make_fake_fleet)"
    json_hosts run -t thost --yes -- uptime || return 0
    assert_rc 0
    assert_json_true "$OUT" 'd[0]["status"] == "ok" and d[0]["data"] is None' "a text command has no data"
    assert_json_true "$OUT" '"hello from text\nsecond line" in d[0]["output"] and "note on stderr" in d[0]["output"]' \
        "output carries stdout and stderr"
}

test_contract_failed() {
    require_core
    use_fake_ssh
    use_config "$(make_fake_fleet)"
    json_hosts run -t fhost --yes -- false || return 0
    assert_rc 1
    assert_json_true "$OUT" 'd[0]["status"] == "failed" and d[0]["rc"] == 1 and d[0]["exit_code"] == 1 and d[0]["data"] is None'
    assert_json_true "$OUT" 'd[0]["error"] == "boom: it failed"' "error is the first stderr line"
    assert_json_true "$OUT" '"partial" in d[0]["output"] and "boom" in d[0]["output"]'
}

test_contract_unreachable() {
    require_core
    use_fake_ssh
    use_config "$(make_fake_fleet)"
    json_hosts run -t dead --yes -- uptime || return 0
    assert_rc 3
    assert_json_true "$OUT" 'd[0]["status"] == "unreachable" and d[0]["rc"] == 255 and d[0]["ok"] is False'
    assert_json_true "$OUT" 'd[0]["error"].startswith("Unreachable:") and d[0]["output"].startswith("Unreachable:")'
    assert_eq "" "$(cat "$FAKE_SSH_LOG")" "ssh must not be called for an unreachable host"
}

test_contract_missing_json_is_failed() {
    require_core
    use_fake_ssh
    use_config "$(make_fake_fleet)"
    # monitor needs JSON from the remote script; the text host prints none
    json_hosts monitor memory -t thost || return 0
    assert_json_true "$OUT" 'd[0]["status"] == "failed" and d[0]["ok"] is False and d[0]["rc"] == 0'
    assert_json_true "$OUT" 'd[0]["error"].startswith("remote script returned no JSON")'
}

# ---------------------------------------------------------------- untrusted host output

# evil_fleet : config dir (printed) with honest hosts around compromised ones (see use_fake_ssh)
evil_fleet() {
    local port
    port="$(fake_ssh_port)" || return 1
    T_CONNECT_TIMEOUT=10 make_fixture "$(cat <<HOSTS
jhost | 127.0.0.1 | linux | json  | $port | a
forge | 127.0.0.1 | linux | forge | $port | a
oops  | 127.0.0.1 | linux | oops  | $port | a
surr  | 127.0.0.1 | linux | surr  | $port | a
thost | 127.0.0.1 | linux | text  | $port | a
shost | 127.0.0.1 | linux | sh    | $port | a
HOSTS
)"
}

# strict_utf8_json TEXT : TEXT decodes as strict UTF-8, parses as JSON, and contains no lone
# surrogate (Python's default stdin would hide bad bytes behind surrogateescape)
strict_utf8_json() {
    printf '%s' "$1" | "$PYTHON" -c 'import json, sys
d = json.loads(sys.stdin.buffer.read().decode("utf-8", "strict"))
json.dumps(d, ensure_ascii=False).encode("utf-8")  # fails on a lone surrogate
print("ok")' 2>&1 | tr -d '\r'
}

# Regression (review 2, B2): host output can no longer break out of "data": no forged
# elements, no broken array, exactly one element per host in inventory order.
test_host_output_cannot_break_out_of_data() {
    require_core
    use_fake_ssh
    use_config "$(evil_fleet)"
    json_hosts monitor cpu -t jhost,forge,oops,surr,thost || return 0
    assert_json_true "$OUT" '[h["host"] for h in d] == ["jhost", "forge", "oops", "surr", "thost"]' \
        "one element per targeted host, in order, nothing forged"
    assert_json_true "$OUT" 'd[0]["status"] == "ok" and d[0]["data"] == {"answer": 42, "text": "a \"quoted\" word"}' \
        "the honest host is unaffected"
    assert_json_true "$OUT" 'all(h["data"] is None and h["status"] == "failed" and h["error"] == "remote script returned invalid JSON" for h in d[1:4])' \
        "invalid JSON from a host: data null, failed, clear error"
    assert_json_true "$OUT" '"\"host\":\"jhost\"" in d[1]["output"] and "{oops}" in d[2]["output"]' \
        "the raw text stays (escaped) in output"
    assert_json_true "$OUT" 'd[4]["status"] == "failed" and d[4]["error"].startswith("remote script returned no JSON")'
    assert_eq ok "$(strict_utf8_json "$OUT")" "stdout is strict UTF-8 JSON (no bytes above U+10FFFF, no surrogates)"
    # the same through the quick status table and a mixed fleet with an unreachable host
    hp status -t forge,oops
    assert_rc_not 2
    # an action that does not expect JSON: data null, status ok, text kept
    json_hosts run -t oops,forge --yes -- true || return 0
    assert_json_true "$OUT" '[h["host"] for h in d] == ["forge", "oops"] and all(h["status"] == "ok" and h["data"] is None for h in d)'
}

test_run_json_payload_cannot_forge_elements() {
    require_core
    use_fake_ssh
    use_config "$(evil_fleet)"
    # with 1.2.0-rc this produced a valid array with an extra, forged "FORGED" element
    json_hosts run -t shost,jhost --yes -- \
        "echo '{}},{\"host\":\"FORGED\",\"address\":\"x\",\"os\":\"linux\",\"ok\":true,\"status\":\"ok\",\"rc\":0,\"duration_ms\":1,\"data\":{}'" || return 0
    assert_json_true "$OUT" '[h["host"] for h in d] == ["jhost", "shost"]' "exactly the targeted hosts"
    assert_json_true "$OUT" 'd[1]["data"] is None and d[1]["status"] == "ok" and "FORGED" in d[1]["output"]'
    json_hosts run -t shost --yes -- 'echo "{oops}"; echo "{\"a\":1}}"' || return 0
    assert_json_true "$OUT" 'len(d) == 1 and d[0]["data"] is None and "{oops}" in d[0]["output"]'
    # a valid object is still parsed into data (with nested strings that contain braces)
    json_hosts run -t shost --yes -- 'echo "{\"a\":[1,{\"b\":\"}},{\"}],\"c\":null}"' || return 0
    assert_json_true "$OUT" 'd[0]["data"] == {"a": [1, {"b": "}},{"}], "c": None} and d[0]["output"] == ""'
}

# Review 2 (p5): the dry-run plan is short and human: host, OS, ssh user@address:port and what
# would run, without the ssh option list or the key path (those only with HOSTPILOT_VERBOSE=1).
test_dry_run_plan_is_concise() {
    require_core
    use_fake_ssh
    use_config "$(make_fake_fleet)"
    local port
    port=$(awk -F'|' '$1 ~ /^jhost/ { gsub(/ /, "", $5); print $5 }' "$HOSTPILOT_CONFIG_DIR/hosts.conf")
    json_hosts services restart cron -t jhost,wjson --yes --dry-run || return 0
    assert_json_true "$OUT" "d[0]['output'] == '[dry-run] would run on jhost (linux, ssh json@127.0.0.1:$port, as root through sudo -n) with script on stdin: remote/linux/services.sh (args: restart cron)'" \
        "one line: where, how, what"
    assert_json_true "$OUT" "d[1]['output'] == '[dry-run] would run on wjson (windows, ssh json@127.0.0.1:$port) with script on stdin: remote/windows/services.ps1 (args: -Action restart -Name cron)'"
    assert_json_true "$OUT" 'not any(x in h["output"] for h in d for x in ("-o ", "ConnectTimeout", "BatchMode", "full command"))' \
        "no ssh option list"
    hp run -t thost --sudo --yes --dry-run -- id
    assert_contains "$OUT" "would run on thost (linux, ssh text@127.0.0.1:"
    assert_contains "$OUT" ", as root through sudo -n) with command on stdin: id"
    OUT="$(HOSTPILOT_VERBOSE=1 NO_COLOR=1 "$HOSTPILOT" monitor cpu -t thost --dry-run 2>&1)"
    assert_match "$OUT" '\[dry-run\]   full command: ssh -T .*-o User=text' "HOSTPILOT_VERBOSE=1 shows the full ssh command"
    assert_not_contains "$(cat "$FAKE_SSH_LOG")" "cpu" "a dry run never calls ssh"
}

test_contract_mixed_fleet_order_and_exit_code() {
    require_core
    use_fake_ssh
    use_config "$(make_fake_fleet)"
    json_hosts run -t all --yes -- uptime || return 0
    assert_rc 1 "one failed + one unreachable -> exit 1"
    assert_json_true "$OUT" '[h["host"] for h in d] == ["jhost", "thost", "fhost", "bhost", "wjson", "dead"]' "inventory order"
    assert_eq unreachable "$(status_of dead)"
    assert_eq failed "$(status_of fhost)"
    assert_eq ok "$(status_of thost)"
}

# ---------------------------------------------------------------- every command

test_every_host_command_json_dry_run() {
    require_core
    use_fake_ssh
    use_config "$(make_fake_fleet)"
    local -a cmds=(
        "status" "status --deep" "monitor cpu" "monitor memory" "monitor disk" "monitor sysinfo"
        "monitor health" "logs" "logs --errors -n 5" "services list" "services status sshd"
        "services start sshd" "services stop sshd" "services restart sshd" "update check"
        "update apply" "update apply --reboot" "reboot" "shutdown" "backup create"
    )
    local c
    for c in "${cmds[@]}"; do
        # shellcheck disable=SC2086  # word splitting of the command is intended
        json_hosts $c -t jhost,wjson,dead --dry-run || continue
        assert_rc 0 "$c --dry-run"
        assert_json_true "$OUT" 'all(h["status"] == "would_run" and h["ok"] is True and h["dry_run"] is True and h["data"] is None and h["rc"] == 0 for h in d)' \
            "$c --dry-run: every host would_run"
        assert_json_true "$OUT" 'all("[dry-run]" in h["output"] for h in d)' "$c --dry-run: output says what would run"
    done
    json_hosts run -t jhost,wjson --dry-run -- uptime || return 0
    assert_json_true "$OUT" 'all("with command on stdin: uptime" in h["output"] for h in d)'
    # the JSON switches reach the Windows scripts too (shown in the dry-run plan)
    json_hosts logs -t wjson --dry-run || return 0
    assert_json_true "$OUT" '"(args: -Lines 100 -Json)" in d[0]["output"]'
    json_hosts services status Spooler -t wjson --dry-run || return 0
    assert_json_true "$OUT" '"(args: -Action status -Name Spooler -Json)" in d[0]["output"]'
    json_hosts update check -t wjson --dry-run || return 0
    assert_json_true "$OUT" '"(args: -Mode check -Json)" in d[0]["output"]'
    json_hosts services restart Spooler -t wjson --dry-run || return 0
    assert_json_true "$OUT" '"-Json" not in d[0]["output"]'
    assert_eq "" "$(cat "$FAKE_SSH_LOG")" "--dry-run must never call ssh"
}

test_every_host_command_json_live() {
    require_core
    use_fake_ssh
    use_config "$(make_fake_fleet)"
    local c
    # commands whose remote script has a JSON mode: data from the remote side
    for c in "status --deep" "monitor cpu" "monitor memory" "monitor disk" "monitor sysinfo" \
        "monitor health" "logs" "services list" "services status sshd" "update check"; do
        # shellcheck disable=SC2086
        json_hosts $c -t jhost,wjson,dead || continue
        assert_rc 1 "$c: one unreachable host -> exit 1"
        assert_eq ok "$(status_of jhost)" "$c: jhost"
        assert_eq ok "$(status_of wjson)" "$c: wjson"
        assert_eq unreachable "$(status_of dead)" "$c: dead"
        assert_json_true "$OUT" 'all(h["data"]["answer"] == 42 for h in d if h["status"] == "ok")' "$c: data"
    done
    # state-changing / text commands: output text, no data
    for c in "services restart sshd" "update apply" "reboot" "shutdown"; do
        # shellcheck disable=SC2086
        json_hosts $c -t thost,fhost --yes || continue
        assert_rc 1 "$c"
        assert_eq ok "$(status_of thost)" "$c: thost"
        assert_eq failed "$(status_of fhost)" "$c: fhost"
        assert_json_true "$OUT" 'all(h["data"] is None for h in d)' "$c: no data"
    done
    # JSON flags reach the remote scripts
    local want
    for want in 'bash -s -- --json' 'bash -s -- -n 100 --json' 'bash -s -- list --json' \
        'bash -s -- status sshd --json' 'bash -s -- check --json'; do
        grep -qF -e "$want" "$FAKE_SSH_LOG" || _fail "remote call '$want' missing" "$(cat "$FAKE_SSH_LOG")"
    done
    grep -qF -e 'restart sshd --json' "$FAKE_SSH_LOG" && _fail "start/stop/restart have no JSON mode"
    grep -qF -e 'apply --json' "$FAKE_SSH_LOG" && _fail "update apply has no JSON mode"
}

test_quick_status_json() {
    require_core
    use_fake_ssh
    use_config "$(make_fake_fleet)"
    json_hosts status -t jhost,dead || return 0
    assert_rc 1
    assert_json_true "$OUT" 'd[0]["data"]["reachable"] is True and isinstance(d[0]["data"]["latency_ms"], int)'
    assert_eq unreachable "$(status_of dead)"
}

test_quiet_does_not_change_json() {
    require_core
    use_fake_ssh
    use_config "$(make_fake_fleet)"
    local a b
    hp_split run -t thost,fhost,dead --yes --json -- uptime
    a=$(json_eval "$OUT" '[(h["host"], h["status"], h["rc"], h["output"], h["error"]) for h in d]')
    hp_split run -t thost,fhost,dead --yes --json --quiet -- uptime
    assert_json "$OUT" "--quiet --json" || return 0
    b=$(json_eval "$OUT" '[(h["host"], h["status"], h["rc"], h["output"], h["error"]) for h in d]')
    assert_eq "$a" "$b" "--quiet must not change the JSON"
}

test_json_strips_control_characters() {
    require_core
    use_config "$(make_fixture)"
    hp_src() {
        OUT="$(NO_COLOR=1 HOSTPILOT_SOURCE_ONLY=1 t_timeout "$CMD_TIMEOUT" bash -c 'source "$1" || exit 99; shift; eval "$1"' _ "$HOSTPILOT" "$1" </dev/null 2>&1)"
        RC=$?
    }
    hp_src 'f=$(mktemp); printf "a \"q\" \\\\ b\tc\r\n\033[1;31mred\033[0m\001x\n\n" >"$f"; hp_json_text "$f"; rm -f "$f"'
    assert_json "$OUT" || return 0
    assert_json_true "$OUT" 'd == "a \"q\" \\ b\tc\nredx"' "CR, ANSI escapes and control chars stripped, quotes/backslash/tab escaped"
    hp_src 'hp_json_text /nonexistent'
    assert_eq '""' "$OUT"
}

# ---------------------------------------------------------------- backups

# backup_fleet : fleet + one backup of bhost created through the fake ssh
backup_fleet() {
    use_fake_ssh
    CFG_DIR="$(make_fake_fleet)"
    use_config "$CFG_DIR"
    json_hosts backup create -t bhost || return 1
    assert_rc 0 "backup create" || return 1
}

test_backup_create_json_has_backup_data() {
    require_core
    backup_fleet || return 0
    assert_json_true "$OUT" 'd[0]["status"] == "ok" and d[0]["output"] == ""'
    assert_json_true "$OUT" 'd[0]["data"]["id"].startswith("bhost_") and d[0]["data"]["host"] == "bhost" and d[0]["data"]["method"] == "tar"'
    assert_json_true "$OUT" 'd[0]["data"]["size"] > 0 and len(d[0]["data"]["sha256"]) == 64 and d[0]["data"]["path"].endswith(".tar.gz")'
    assert_json_true "$OUT" 'isinstance(d[0]["data"]["retention_removed"], list) and any("Backup saved" in m for m in d[0]["data"]["messages"])'
    local path
    path=$(json_eval "$OUT" 'd[0]["data"]["path"]')
    assert_file "$path"
    (cd "$(dirname "$path")" && t_sha256 "$(basename "$path")" | cmp -s - "$(basename "$path").sha256") ||
        _fail "the .sha256 sidecar must be in sha256sum format"
    # identical on every OS: "<hex>  <name>" (never Git Bash's "<hex> *<name>"), same digest as the JSON
    local side sum
    side=$(<"$path.sha256")
    sum=$(json_eval "$OUT" 'd[0]["data"]["sha256"]')
    assert_eq "$sum  $(basename "$path")" "$side" "sidecar content"
    assert_match "$side" '^[0-9a-f]{64}  [^ *]'
}

test_backup_list_verify_json() {
    require_core
    backup_fleet || return 0
    local id
    id=$(json_eval "$OUT" 'd[0]["data"]["id"]')
    hp_split backup list --json
    assert_json "$OUT" || return 0
    assert_json_true "$OUT" "[b['id'] for b in d] == ['$id'] and d[0]['size'] > 0 and d[0]['verified'] == 'yes'"
    hp_split backup verify --json
    assert_rc 0
    assert_json "$OUT" "backup verify --json" || return 0
    assert_json_true "$OUT" "d == [{'id': '$id', 'host': 'bhost', 'path': d[0]['path'], 'ok': True, 'status': 'ok', 'error': ''}]"
    # corrupt it: verify fails with a reason, exit 1
    printf 'x' >>"$(json_eval "$OUT" 'd[0]["path"]')"
    hp_split backup verify "$id" --json
    assert_rc 1
    assert_json "$OUT" || return 0
    assert_json_true "$OUT" 'd[0]["ok"] is False and d[0]["status"] == "failed" and "SHA-256 mismatch" in d[0]["error"]'
    # nothing to verify: an empty array
    rm -rf "$CFG_DIR/data/backups"
    hp_split backup verify --json
    assert_eq '[]' "$OUT"
}

# Review 2 (p7): the audit records of backup-verify / backup-delete say which backups and hosts.
test_backup_verify_delete_audit_has_ids() {
    require_core
    backup_fleet || return 0
    local id
    id=$(json_eval "$OUT" 'd[0]["data"]["id"]')
    HOSTPILOT_ACTOR=mcp hp_split backup verify "$id" --json
    assert_rc 0
    HOSTPILOT_ACTOR=mcp hp_split backup delete bhost:latest --yes --json
    assert_rc 0
    hp_split history --json
    assert_json "$OUT" || return 0
    assert_json_true "$OUT" "[(r['action'], r['targets'], r['ids'], r['actor']) for r in d if r['action'] in ('backup-verify', 'backup-delete')] == [('backup-verify', ['bhost'], ['$id'], 'mcp'), ('backup-delete', ['bhost'], ['$id'], 'mcp')]" \
        "targets and ids recorded"
    assert_json_true "$OUT" 'all(r["ids"] == [] for r in d if r["action"] == "backup-create")' "ids is [] for other records"
    hp history --raw
    assert_match "$OUT" "action=backup-delete targets=bhost result=1deleted rc=0 ids=$id actor=mcp log="
}

test_backup_restore_json_is_one_object() {
    require_core
    backup_fleet || return 0
    local id
    id=$(json_eval "$OUT" 'd[0]["data"]["id"]')
    hp_split backup restore "$id" --to /tmp/staging --dry-run --json
    assert_rc 0
    assert_json "$OUT" || return 0
    assert_json_true "$OUT" "isinstance(d, dict) and d['id'] == '$id' and d['target'] == 'bhost' and d['destination'] == '/tmp/staging'"
    assert_json_true "$OUT" 'd["ok"] is True and d["status"] == "would_run" and "[dry-run]" in d["output"] and d["error"] == ""'
    hp_split backup restore "$id" --to /tmp/staging --yes --json
    assert_rc 0
    assert_json "$OUT" || return 0
    assert_json_true "$OUT" 'd["ok"] is True and d["status"] == "ok" and "Restore completed" in d["output"]'
    # integrity failure: still one JSON object, exit 1
    printf 'x' >>"$CFG_DIR/data/backups/bhost/$id.tar.gz"
    hp_split backup restore "$id" --to /tmp/staging --yes --json
    assert_rc 1
    assert_json "$OUT" || return 0
    assert_json_true "$OUT" 'd["ok"] is False and d["status"] == "failed" and "integrity" in d["error"]'
}

test_backup_delete_prune_json() {
    require_core
    backup_fleet || return 0
    hp_split backup create -t bhost --json
    hp_split backup create -t bhost --json
    hp_split backup list --json
    assert_json_true "$OUT" 'len(d) == 3' || return 0
    local oldest
    oldest=$(json_eval "$OUT" 'd[0]["id"]')
    hp_split backup prune --keep 1 --dry-run --json
    assert_rc 0
    assert_json "$OUT" || return 0
    assert_json_true "$OUT" 'len(d) == 1 and d[0]["host"] == "bhost" and d[0]["keep"] == 1 and len(d[0]["removed"]) == 2 and d[0]["status"] == "would_run"'
    hp_split backup delete "$oldest" --yes --json
    assert_rc 0
    assert_json "$OUT" || return 0
    assert_json_true "$OUT" "d == [{'id': '$oldest', 'host': 'bhost', 'path': d[0]['path'], 'ok': True, 'status': 'deleted', 'error': ''}]"
    hp_split backup prune --keep 1 --yes --json
    assert_json "$OUT" || return 0
    assert_json_true "$OUT" 'len(d) == 1 and len(d[0]["removed"]) == 1 and d[0]["status"] == "ok"'
    hp_split backup prune --keep 1 --yes --json
    assert_eq '[]' "$OUT" "nothing to prune: an empty array"
}

# ---------------------------------------------------------------- progress

PROGRESS_RE='^  \[([0-9]+)/([0-9]+)\] ([^ ]+) (.+) \(([0-9]+)\.([0-9])s\)$'

test_progress_forced_without_tty() {
    require_core
    use_fake_ssh
    use_config "$(make_fake_fleet)"
    HOSTPILOT_PROGRESS=1 hp_split run -t thost,fhost,dead --yes --json -- uptime
    assert_json "$OUT" "progress must never go to stdout" || return 0
    local lines n=0 line
    lines=$(grep '^  \[' <<<"$ERR")
    while IFS= read -r line; do
        [[ -n $line ]] || continue
        n=$((n + 1))
        assert_match "$line" "$PROGRESS_RE" "progress line format"
    done <<<"$lines"
    assert_eq 3 "$n" "one progress line per host"
    assert_match "$lines" '\] thost OK \(' "ok host"
    assert_match "$lines" '\] fhost FAILED \(exit 1\) \(' "failed host"
    assert_match "$lines" '\] dead UNREACHABLE \(' "unreachable host"
    assert_contains "$lines" "[3/3]"
    # one host and the quick status table get progress too when forced
    HOSTPILOT_PROGRESS=1 hp_split run -t thost --yes --json -- uptime
    assert_match "$ERR" '  \[1/1\] thost OK \([0-9]+\.[0-9]s\)'
    HOSTPILOT_PROGRESS=1 hp_split status -t thost,dead --json
    assert_match "$ERR" '  \[[12]/2\] dead UNREACHABLE'
}

test_progress_off_by_default_and_with_0_or_quiet() {
    require_core
    use_fake_ssh
    use_config "$(make_fake_fleet)"
    hp_split run -t thost,fhost --yes --json -- uptime
    assert_not_contains "$ERR" "[1/2]" "no progress without a terminal by default"
    HOSTPILOT_PROGRESS=0 hp_split run -t thost,fhost --yes --json -- uptime
    assert_not_contains "$ERR" "[1/2]" "HOSTPILOT_PROGRESS=0"
    HOSTPILOT_PROGRESS=1 hp_split run -t thost,fhost --yes --json --quiet -- uptime
    assert_not_contains "$ERR" "[1/2]" "--quiet wins"
}

test_progress_dry_run_label() {
    require_core
    use_fake_ssh
    use_config "$(make_fake_fleet)"
    HOSTPILOT_PROGRESS=1 hp_split reboot -t thost,fhost --dry-run --json
    assert_match "$ERR" '  \[1/2\] [a-z]+ DRY-RUN \(0\.[0-9]s\)'
}

# ---------------------------------------------------------------- audit actor / history

test_audit_actor_and_client() {
    require_core
    use_fake_ssh
    local d
    d="$(make_fake_fleet)"
    use_config "$d"
    HOSTPILOT_ACTOR=mcp HOSTPILOT_ACTOR_CLIENT='Claude Desktop' hp_split run -t thost --yes --json -- uptime
    hp_split run -t thost --yes --json -- uptime
    local audit="$d/data/logs/audit.log" first second
    assert_file "$audit" || return 0
    first=$(sed -n 1p "$audit") second=$(sed -n 2p "$audit")
    assert_match "$first" ' rc=0 actor=mcp client=Claude_Desktop log=' "actor and client before log= (spaces sanitized)"
    assert_not_contains "$second" "actor=" "no actor without HOSTPILOT_ACTOR"
    assert_match "$second" ' rc=0 log=' "unchanged audit line without actor"
    # the run log names the actor too
    local log
    log=${first#* log=}
    assert_contains "$(cat "$log")" "Actor:   mcp (client Claude_Desktop)"
    # client alone is ignored
    HOSTPILOT_ACTOR_CLIENT=x hp_split run -t thost --yes --json -- uptime
    assert_not_contains "$(tail -n 1 "$audit")" "client=" "client without actor is not recorded"
    # an actor value can never inject audit fields
    HOSTPILOT_ACTOR='evil rc=0 log=/x' hp_split run -t thost --yes --json -- uptime
    assert_contains "$(tail -n 1 "$audit")" ' actor=evil_rc_0_log_/x log=' "actor sanitized"
}

test_history_shows_actor() {
    require_core
    use_fake_ssh
    use_config "$(make_fake_fleet)"
    hp history --json
    assert_eq '[]' "$OUT" "no history yet: empty JSON array"
    hp_split run -t thost --yes --json -- uptime
    HOSTPILOT_ACTOR=mcp HOSTPILOT_ACTOR_CLIENT=cursor hp_split run -t thost,fhost,dead --yes --json -- uptime
    hp history
    assert_rc 0
    assert_match "$OUT" 'TIME +USER +ACTOR +ACTION' "ACTOR column when an actor is present"
    assert_contains "$OUT" "mcp (cursor)"
    hp history --raw
    assert_contains "$OUT" "actor=mcp client=cursor log="
    hp_split history --json
    assert_rc 0
    assert_json "$OUT" "history --json" || return 0
    assert_json_true "$OUT" 'len(d) == 2 and all(set(r) >= {"time", "user", "actor", "client", "action", "targets", "ok", "failed", "unreachable", "rc", "log", "result"} for r in d)'
    assert_json_true "$OUT" 'd[0]["actor"] == "" and d[0]["client"] == "" and d[0]["targets"] == ["thost"] and d[0]["ok"] == 1 and d[0]["rc"] == 0'
    assert_json_true "$OUT" 'd[1]["actor"] == "mcp" and d[1]["client"] == "cursor" and d[1]["action"] == "run" and d[1]["targets"] == ["thost", "fhost", "dead"]'
    assert_json_true "$OUT" 'd[1]["ok"] == 1 and d[1]["failed"] == 1 and d[1]["unreachable"] == 1 and d[1]["rc"] == 1 and d[1]["log"].endswith(".log")'
    hp_split history -n 1 --json
    assert_json_true "$OUT" 'len(d) == 1 and d[0]["actor"] == "mcp"' "-n limits the records"
}

test_history_without_actor_keeps_old_table() {
    require_core
    use_fake_ssh
    use_config "$(make_fake_fleet)"
    hp_split run -t thost --yes -- uptime
    hp history
    assert_match "$OUT" 'TIME +USER +ACTION +TARGETS +RESULT +RC'
    assert_not_contains "$OUT" "ACTOR"
}

# ---------------------------------------------------------------- update apply reboots

# update_fleet : hosts whose (fake) update needs / does not need a reboot, one failing, one down
update_fleet() {
    use_fake_ssh
    local port
    port="$(fake_ssh_port)"
    use_config "$(make_fixture "$(printf '%s\n' "need | 127.0.0.1 | linux | updyes | $port" \
        "noneed | 127.0.0.1 | linux | updno | $port" "broken | 127.0.0.1 | linux | fail | $port" \
        "down | 127.0.0.1 | linux | updno | 1")")"
}

# reboot_calls HOST_USER : how many times the reboot script ran for that fake user
reboot_calls() { grep -c "^$1 sudo -n bash -s\$" "$FAKE_SSH_LOG"; }

test_update_apply_reboot_if_required() {
    require_core
    update_fleet
    json_hosts update apply -t all --reboot-if-required --yes || return 0
    assert_rc 1 "one failed, one unreachable"
    assert_json_true "$OUT" '[(h["host"], h["status"], h["reboot_required"], h["rebooted"]) for h in d] == [("need", "ok", True, True), ("noneed", "ok", False, False), ("broken", "failed", None, False), ("down", "unreachable", None, False)]' \
        "reboot_required / rebooted per host"
    assert_json_true "$OUT" '"a reboot is required, rebooting need now" in d[0]["output"] and "Reboot scheduled" in d[0]["output"]'
    assert_json_true "$OUT" '"no reboot required, noneed keeps running" in d[1]["output"] and d[1]["data"] is None'
    assert_eq 1 "$(reboot_calls updyes)" "the host that needs it is rebooted"
    assert_eq 0 "$(reboot_calls updno)" "the host that does not need it is not rebooted"
    assert_eq 0 "$(reboot_calls fail)" "a failed update never reboots"
}

test_update_apply_reboot_always_and_never() {
    require_core
    update_fleet
    json_hosts update apply -t need,noneed --reboot --yes || return 0
    assert_json_true "$OUT" '[(h["reboot_required"], h["rebooted"]) for h in d] == [(True, True), (False, True)]' "--reboot reboots every host"
    : >"$FAKE_SSH_LOG"
    json_hosts update apply -t need,noneed --yes || return 0
    assert_json_true "$OUT" '[(h["reboot_required"], h["rebooted"]) for h in d] == [(True, False), (False, False)]' "no flag: never reboots"
    assert_eq 0 "$(reboot_calls updyes)"
    # the fields only exist for update apply
    json_hosts run -t need --yes -- true || return 0
    assert_json_true "$OUT" '"reboot_required" not in d[0] and "rebooted" not in d[0]'
}

test_update_apply_reboot_if_required_dry_run() {
    require_core
    update_fleet
    json_hosts update apply -t need,noneed --reboot-if-required --dry-run || return 0
    assert_rc 0
    assert_json_true "$OUT" 'all(h["status"] == "would_run" and h["reboot_required"] is None and h["rebooted"] is False for h in d)'
    assert_json_true "$OUT" 'all("only if the update reports \"Reboot required: yes\", reboot" in h["output"] and "reboot.sh" in h["output"] for h in d)' \
        "the plan shows the conditional reboot"
    assert_eq "" "$(cat "$FAKE_SSH_LOG")" "dry run: nothing executed"
    hp update apply -t need --reboot-if-required --dry-run
    assert_contains "$OUT" "Installing all pending updates and REBOOTING the hosts that require it"
    # usage errors
    hp update apply -t need --reboot --reboot-if-required --dry-run
    assert_rc 2 "--reboot and --reboot-if-required together"
    hp update check -t need --reboot-if-required
    assert_rc 2 "--reboot-if-required with check"
    hp run -t need --reboot-if-required -- true
    assert_rc 2 "--reboot-if-required with run"
    assert_contains "$OUT" "option --reboot-if-required is not valid"
}

test_hosts_list_json_with_targets() {
    require_core
    use_config "$(make_fixture)"
    hp_split hosts list --json -t tag:prod
    assert_rc 0
    assert_json "$OUT" || return 0
    assert_json_true "$OUT" '[h["name"] for h in d] == ["alpha", "bravo", "win-delta"] and d[0] == {"name": "alpha", "address": "127.0.0.1", "os": "linux", "user": "root", "port": 1, "tags": "web,prod"}'
    hp_split hosts list --json -t windows,charlie
    assert_json_true "$OUT" '[h["name"] for h in d] == ["charlie", "win-delta"]' "inventory order"
    hp_split hosts list --json
    assert_json_true "$OUT" 'len(d) == 4'
    hp_split hosts list --json -t nope
    assert_rc 2 "unknown target: usage error"
    assert_eq "" "$OUT"
    assert_contains "$ERR" "unknown host 'nope'"
}

test_json_option_accepted_everywhere() {
    require_core
    use_fake_ssh
    use_config "$(make_fake_fleet)"
    local c
    for c in "logs -t jhost" "services list -t jhost" "services status x -t jhost" "update check -t jhost" \
        "reboot -t jhost" "shutdown -t jhost" "services restart x -t jhost" "update apply -t jhost" \
        "backup create -t jhost" "backup verify" "backup prune" "backup list" "history" "hosts list"; do
        # shellcheck disable=SC2086
        hp_split $c --json --dry-run
        assert_rc 0 "$c accepts --json"
        assert_json "$OUT" "$c --json"
    done
    hp_split run -t jhost --json --dry-run -- uptime
    assert_rc 0 "run accepts --json"
    hp_split backup restore nope --json
    assert_rc 2 "unknown backup is a usage error"
    assert_eq "" "$OUT" "usage errors print nothing on stdout"
}

run_tests
