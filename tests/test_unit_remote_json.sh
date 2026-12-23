#!/usr/bin/env bash
# shellcheck disable=SC2016  # python expressions and fake tools in single quotes
# Unit tests: the JSON modes of the Linux remote scripts (logs, services, update) with fake
# system tools, so no real journal/systemd/package manager is needed. The remote scripts
# only ever run on Linux hosts, so these tests run on Linux only.
# shellcheck source=tests/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

REMOTE="$REPO_DIR/remote/linux"

require_linux() {
    [[ "$(t_os)" == linux ]] || skip "remote/linux scripts run on Linux hosts only"
}

# fake_tool NAME SCRIPT : an executable NAME in a temp bin dir put first on PATH.
fake_tool() {
    [[ -n "${FAKE_BIN:-}" ]] || { FAKE_BIN="$(new_tmp)"; export PATH="$FAKE_BIN:$PATH"; }
    printf '#!/usr/bin/env bash\n%s\n' "$2" >"$FAKE_BIN/$1"
    chmod +x "$FAKE_BIN/$1"
}

# remote_fns FILE NAME... : print the definitions of shell functions NAME... from FILE.
remote_fns() {
    local file=$1 n
    shift
    for n in "$@"; do
        awk -v n="$n" '$0 ~ "^" n "\\(\\) \\{" { p = 1 } p { print } p && /^}/ { p = 0 }' "$file"
    done
}

test_logs_file_lines_to_json() {
    require_linux
    local code out
    code="$(remote_fns "$REMOTE/logs.sh" json_escape_lines json_entries_from_lines)"
    out="$(printf '%s\n' \
        'Dec 23 10:00:01 web01 sshd[123]: Accepted publickey for "root" from 10.0.0.1' \
        '2026-12-23T10:00:02.123456+01:00 web01 kernel: error: disk \sda failed' \
        $'Jan  1 00:00:03 web01 app: warning:\ttab and \001control' \
        'garbage line without a timestamp' \
        $'\xff\xfe invalid utf-8 bytes' |
        bash -c "$code"'
json_escape_lines | json_entries_from_lines 0')"
    assert_json "[$out]" "entries must be valid JSON" || return 0
    out="[$out]"
    assert_json_true "$out" 'len(d) == 5 and all(set(e) == {"time", "level", "unit", "message"} for e in d)'
    assert_json_true "$out" 'd[0] == {"time": "Dec 23 10:00:01", "level": "info", "unit": "sshd", "message": "Accepted publickey for \"root\" from 10.0.0.1"}'
    assert_json_true "$out" 'd[1]["time"] == "2026-12-23T10:00:02.123456+01:00" and d[1]["unit"] == "kernel" and d[1]["level"] == "error" and d[1]["message"] == "error: disk \\sda failed"'
    assert_json_true "$out" 'd[2]["level"] == "warning" and d[2]["message"] == "warning: tab and control"'
    assert_json_true "$out" 'd[3] == {"time": "", "level": "info", "unit": "", "message": "garbage line without a timestamp"}' "raw fallback"
    assert_json_true "$out" 'd[4]["message"].strip() == "invalid utf-8 bytes"'
}

test_logs_journal_json() {
    require_linux
    [[ -d /run/systemd/system || -d /var/log/journal || -d /run/log/journal ]] ||
        skip "logs.sh only uses journalctl when a journal directory exists"
    fake_tool journalctl 'printf "%s\n" \
 "{\"__REALTIME_TIMESTAMP\":\"1766484000123456\",\"PRIORITY\":\"3\",\"_SYSTEMD_UNIT\":\"nginx.service\",\"MESSAGE\":\"bind() failed: \\\"80\\\" in use\"}" \
 "{\"__REALTIME_TIMESTAMP\":\"951782400000000\",\"PRIORITY\":\"6\",\"SYSLOG_IDENTIFIER\":\"cron\",\"MESSAGE\":\"tab\\there \\\\ backslash\"}" \
 "{\"__REALTIME_TIMESTAMP\":\"1766484001000000\",\"_COMM\":\"weird\",\"MESSAGE\":[104,105]}"'
    local out
    out="$(bash "$REMOTE/logs.sh" --json -n 3 2>&1)"
    assert_json "$out" "logs.sh --json (journal)" || return 0
    assert_json_true "$out" 'd["source"] == "systemd journal" and d["levels"] == "priority" and d["errors_only"] is False and len(d["entries"]) == 3'
    assert_json_true "$out" 'd["entries"][0] == {"time": "2025-12-23T10:00:00Z", "level": "error", "unit": "nginx.service", "message": "bind() failed: \"80\" in use"}'
    assert_json_true "$out" 'd["entries"][1]["time"] == "2000-02-29T00:00:00Z" and d["entries"][1]["unit"] == "cron" and d["entries"][1]["message"] == "tab\there \\ backslash" and d["entries"][1]["level"] == "info"'
    assert_json_true "$out" 'd["entries"][2]["unit"] == "weird" and d["entries"][2]["message"] == "(binary message)"'
    out="$(bash "$REMOTE/logs.sh" --json --errors 2>&1)"
    assert_json_true "$out" 'd["errors_only"] is True'
    # text mode is unchanged
    fake_tool journalctl 'echo "2026-12-23T10:00:00+0000 host unit[1]: text mode"'
    out="$(bash "$REMOTE/logs.sh" -n 1 2>&1)"
    assert_contains "$out" "Source: systemd journal (last 1 entries)"
    assert_contains "$out" "text mode"
}

test_services_systemd_json() {
    require_linux
    [[ -d /run/systemd/system ]] || skip "services.sh only uses systemctl when systemd is running"
    fake_tool systemctl 'case "$*" in
  *list-units*--state=running*) printf "%s\n" "ssh.service loaded active running OpenBSD Secure Shell server" "cron.service loaded active running Regular \"background\" program" ;;
  *list-units*--state=failed*) printf "%s\n" "bad.service loaded failed failed A \\ broken unit" ;;
  *"show -p LoadState"*) echo loaded ;;
  *is-active*) echo active ;;
  *is-enabled*) echo enabled ;;
  *"show -p Description"*) echo "OpenBSD Secure Shell server" ;;
  *"show -p SubState"*) echo running ;;
esac'
    local out
    out="$(bash "$REMOTE/services.sh" list --json 2>&1)"
    assert_json "$out" "services.sh list --json" || return 0
    assert_json_true "$out" 'd["manager"] == "systemd" and d["running"] == 2 and d["failed"] == 1'
    assert_json_true "$out" 'd["services"][0] == {"name": "bad.service", "state": "failed", "description": "A \\ broken unit"}'
    assert_json_true "$out" '[s["name"] for s in d["services"]] == ["bad.service", "ssh.service", "cron.service"] and d["services"][2]["description"] == "Regular \"background\" program"'
    out="$(bash "$REMOTE/services.sh" status ssh --json 2>&1)"
    assert_json "$out" "services.sh status --json" || return 0
    assert_json_true "$out" 'd == {"name": "ssh.service", "active": "active", "enabled": "enabled", "description": "OpenBSD Secure Shell server", "sub_state": "running", "manager": "systemd"}'
    # --json position does not matter; text mode unchanged
    out="$(bash "$REMOTE/services.sh" --json status ssh 2>&1)"
    assert_json "$out"
    out="$(bash "$REMOTE/services.sh" list 2>&1)"
    assert_contains "$out" "RUNNING SERVICES"
}

test_update_check_json_apt() {
    require_linux
    # apt-get is the first manager update.sh looks for: a fake one wins on any distro
    fake_tool apt-get 'case "$*" in
  *" -s "*|*-s\ *) printf "%s\n" "Reading package lists..." \
      "Inst openssl [3.0.2-0ubuntu1.1] (3.0.2-0ubuntu1.2 Ubuntu:22.04/jammy-security [amd64])" \
      "Inst tzdata [2024a-0ubuntu1] (2024b-0ubuntu1 Ubuntu:22.04/jammy-updates [all])" \
      "Inst newpkg (1.0-1 Ubuntu:22.04/jammy [amd64])" ;;
  *) exit 0 ;;
esac'
    local out
    out="$(bash "$REMOTE/update.sh" check --json 2>/dev/null)"
    assert_json "$out" "update.sh check --json" || return 0
    assert_json_true "$out" 'd["manager"] == "apt" and d["pending"] == 3 and d["security"] == 1 and d["security_known"] is True and isinstance(d["reboot_required"], bool)'
    assert_json_true "$out" 'd["packages"][0] == {"name": "openssl", "current": "3.0.2-0ubuntu1.1", "available": "3.0.2-0ubuntu1.2", "security": True}'
    assert_json_true "$out" 'd["packages"][2] == {"name": "newpkg", "current": "", "available": "1.0-1", "security": False}'
    assert_json_true "$out" 'isinstance(d["warnings"], list) and isinstance(d["held_back"], int) and isinstance(d["reboot_reason"], str)'
    out="$(bash "$REMOTE/update.sh" apply --json 2>&1)"
    assert_contains "$out" "only supported with 'check'"
}

run_tests
