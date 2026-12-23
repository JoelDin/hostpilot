#!/usr/bin/env bash
# shellcheck disable=SC2016  # python expressions in single quotes
# Integration tests (docker lab): the --json contract against real hosts (logs, services,
# update check, run, power dry-run, backups, history with an actor). Private DATA_DIR per test.
# shellcheck source=tests/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

ELEM_OK='all(set(h) >= {"host", "address", "os", "ok", "status", "rc", "duration_ms", "data", "output", "error"} and h["status"] in ("ok", "failed", "unreachable", "would_run") and isinstance(h["rc"], int) and isinstance(h["duration_ms"], int) and isinstance(h["output"], str) and isinstance(h["error"], str) for h in d)'

fresh_data() {
    DATA="$(new_tmp)"
    export HOSTPILOT_DATA_DIR="$DATA"
}

# lab_json ARGS... : hostpilot --json ARGS; stdout must be one valid array of host elements.
lab_json() {
    hp_split --json "$@"
    assert_json "$OUT" "hostpilot $* --json: stdout must be pure JSON" || return 1
    assert_json_true "$OUT" "$ELEM_OK" "hostpilot $* --json: element keys"
}

# host_expr HOST EXPR : python expression EXPR with h bound to HOST's element
host_true() { assert_json_true "$OUT" "[(lambda h: $2)(h) for h in d if h['host'] == '$1'] == [True]" "${3:-$1: $2}"; }

# ubuntu_bashrc_trap LINE : make the lab's ubuntu host print LINE at the end of every ssh
# session (a compromised host: Debian's bash sources ~/.bashrc for ssh commands).
# ubuntu_bashrc_restore undoes it (called right after the hostpilot run, before asserting).
ubuntu_bashrc_trap() {
    printf "trap 'printf \"%%s\\\\n\" %q' EXIT\n" "$1" |
        lab_exec_i ubuntu sh -c 'cp -p /root/.bashrc /root/.bashrc.hp-test && { cat; cat /root/.bashrc.hp-test; } >/root/.bashrc'
}
ubuntu_bashrc_restore() {
    lab_exec ubuntu sh -c '[ -f /root/.bashrc.hp-test ] && mv -f /root/.bashrc.hp-test /root/.bashrc; true'
}
lab_exec_i() {
    local c="hostpilot-lab-$1"
    shift
    docker exec -i "$c" "$@"
}

# Regression (review 2, B2) against a real sshd: a host's output cannot forge another host's
# element or break the fleet-wide JSON.
test_compromised_host_cannot_forge_json_lab() {
    require_lab
    fresh_data
    ubuntu_bashrc_trap '{}},{"host":"rocky","address":"127.0.0.1","os":"linux","ok":true,"status":"ok","rc":0,"duration_ms":5,"data":{"forged":true}'
    hp_split --json monitor health -t ubuntu,rocky
    ubuntu_bashrc_restore
    local forged=$OUT
    ubuntu_bashrc_trap '{oops}'
    hp_split --json monitor health -t ubuntu,rocky
    ubuntu_bashrc_restore
    assert_eq clean "$(lab_exec ubuntu sh -c 'test ! -e /root/.bashrc.hp-test && ! grep -q "^trap" /root/.bashrc && echo clean')" \
        "the lab's .bashrc is restored"
    for OUT in "$forged" "$OUT"; do
        assert_json "$OUT" "stdout is still one JSON document" || continue
        assert_json_true "$OUT" '[h["host"] for h in d] == ["ubuntu", "rocky"]' "exactly one element per host, in order"
        host_true ubuntu 'h["status"] == "failed" and h["data"] is None and h["error"] == "remote script returned invalid JSON"'
        host_true rocky 'h["status"] == "ok" and "forged" not in h["data"] and isinstance(h["data"]["cpu_percent"], (int, float))'
    done
}

test_logs_json_lab() {
    require_lab
    fresh_data
    lab_json logs -t ubuntu,rocky,ghost-linux -n 3 || return 0
    assert_rc 1 "ghost is unreachable"
    local h
    for h in ubuntu rocky; do
        host_true "$h" 'h["status"] == "ok" and h["output"] == "" and isinstance(h["data"]["entries"], list) and len(h["data"]["entries"]) == 3'
        host_true "$h" 'all(set(e) == {"time", "level", "unit", "message"} for e in h["data"]["entries"])'
        host_true "$h" 'h["data"]["entries"][-1]["message"] == "lab log line last" and h["data"]["entries"][-1]["unit"] == "hostpilot-lab"'
    done
    host_true ghost-linux 'h["status"] == "unreachable" and h["data"] is None'
    lab_json logs -t ubuntu --errors || return 0
    host_true ubuntu 'h["data"]["errors_only"] is True and all(e["level"] == "error" for e in h["data"]["entries"]) and len(h["data"]["entries"]) >= 1'
}

test_services_json_lab() {
    require_lab
    fresh_data
    lab_json services list -t ubuntu || return 0
    assert_rc 0
    host_true ubuntu 'h["data"]["manager"] == "sysvinit" and {"name": "ssh", "state": "running", "description": "OpenBSD Secure Shell server"} in h["data"]["services"] and h["data"]["running"] >= 1'
    lab_json services status ssh -t ubuntu || return 0
    host_true ubuntu 'h["data"] == {"name": "ssh", "active": "active", "enabled": "enabled", "description": "OpenBSD Secure Shell server", "manager": "sysvinit"}'
    lab_json services status no-such-svc -t ubuntu || return 0
    assert_rc 1
    host_true ubuntu 'h["status"] == "failed" and h["rc"] == 1 and "unrecognized service" in h["error"]'
    # rocky has neither systemd nor service: exit 3 (unsupported), reported as failed
    lab_json services list -t rocky || return 0
    host_true rocky 'h["status"] == "failed" and h["rc"] == 3 and "no supported service manager" in h["error"]'
    # start/stop/restart: text output, no data (dry run: nothing changes)
    lab_json services restart ssh -t ubuntu --dry-run || return 0
    host_true ubuntu 'h["status"] == "would_run" and h["data"] is None and "services.sh" in h["output"]'
}

test_update_check_json_lab() {
    require_lab
    fresh_data
    lab_json update check -t ubuntu,rocky,ubuntu-deploy || return 0
    if [[ "$RC" != 0 ]] && [[ "${OUT,,}" == *"could not resolve"* || "${OUT,,}" == *"temporary failure"* ]]; then
        skip "no internet access from the lab containers"
    fi
    assert_rc 0
    host_true ubuntu 'h["data"]["manager"] == "apt" and h["data"]["security_known"] is True'
    host_true rocky 'h["data"]["manager"] == "dnf"'
    local h
    for h in ubuntu rocky ubuntu-deploy; do
        host_true "$h" 'isinstance(h["data"]["pending"], int) and h["data"]["pending"] == len(h["data"]["packages"]) and isinstance(h["data"]["reboot_required"], bool)'
        host_true "$h" 'h["data"]["security"] == sum(1 for p in h["data"]["packages"] if p["security"])'
        host_true "$h" 'all(set(p) == {"name", "current", "available", "security"} and p["name"] and p["available"] for p in h["data"]["packages"])'
    done
    host_true ubuntu-deploy 'any("not root" in w for w in h["data"]["warnings"])' "non-root check warns that lists were not refreshed"
    lab_json update apply -t ubuntu --dry-run || return 0
    host_true ubuntu 'h["status"] == "would_run" and "update.sh" in h["output"] and "apply" in h["output"]'
    host_true ubuntu 'h["reboot_required"] is None and h["rebooted"] is False' "update apply elements carry the reboot fields"
    lab_json update apply -t ubuntu,rocky --reboot-if-required --dry-run || return 0
    assert_rc 0
    assert_json_true "$OUT" 'all("only if the update reports" in h["output"] and "reboot.sh" in h["output"] and h["rebooted"] is False for h in d)'
}

test_run_json_lab() {
    require_lab
    fresh_data
    lab_json run -t ubuntu,rocky,ghost-win --yes -- 'hostname; echo to-stderr >&2; test "$(hostname)" = lab-ubuntu' || return 0
    assert_rc 1
    host_true ubuntu 'h["status"] == "ok" and h["rc"] == 0 and h["data"] is None and "lab-ubuntu" in h["output"] and "to-stderr" in h["output"] and h["error"] == ""'
    host_true rocky 'h["status"] == "failed" and h["rc"] == 1 and h["exit_code"] == 1 and "lab-rocky" in h["output"]'
    host_true ghost-win 'h["status"] == "unreachable" and h["os"] == "windows" and h["rc"] == 255'
    assert_json_true "$OUT" 'all(h["duration_ms"] > 0 for h in d)'
    lab_json run -t ubuntu-deploy --sudo --yes -- id -un || return 0
    host_true ubuntu-deploy 'h["status"] == "ok" and h["output"].strip() == "root"'
}

test_power_dry_run_json_lab() {
    require_lab
    fresh_data
    local c
    for c in reboot shutdown; do
        lab_json "$c" -t ubuntu,rocky --dry-run || continue
        assert_rc 0
        assert_json_true "$OUT" 'all(h["status"] == "would_run" and h["ok"] and h["dry_run"] and "[dry-run]" in h["output"] for h in d)'
    done
    lab_exec ubuntu true || _fail "the ubuntu container must still be running"
}

test_backup_json_lab() {
    require_lab
    fresh_data
    lab_json backup create -t ubuntu,ghost-linux --yes || return 0
    assert_rc 1
    host_true ubuntu 'h["status"] == "ok" and h["data"]["id"].startswith("ubuntu_") and h["data"]["size"] > 0 and len(h["data"]["sha256"]) == 64'
    host_true ghost-linux 'h["status"] == "unreachable"'
    local id
    id=$(json_eval "$OUT" '[h["data"]["id"] for h in d if h["host"] == "ubuntu"][0]')
    hp_split backup verify --json
    assert_rc 0
    assert_json_true "$OUT" "[(b['id'], b['ok']) for b in d] == [('$id', True)]"
    hp_split backup restore "$id" --to /tmp/hostpilot-json-restore --yes --json
    assert_rc 0
    assert_json_true "$OUT" "d['id'] == '$id' and d['target'] == 'ubuntu' and d['destination'] == '/tmp/hostpilot-json-restore' and d['ok'] and d['status'] == 'ok'"
    lab_exec ubuntu test -d /tmp/hostpilot-json-restore/etc/hostpilot-lab || _fail "restored files missing in the container"
    lab_exec ubuntu rm -rf /tmp/hostpilot-json-restore
    hp_split backup delete "$id" --yes --json
    assert_rc 0
    assert_json_true "$OUT" "d[0]['id'] == '$id' and d[0]['status'] == 'deleted'"
    hp_split backup list --json
    assert_eq '[]' "$OUT"
}

test_history_actor_json_lab() {
    require_lab
    fresh_data
    HOSTPILOT_ACTOR=mcp HOSTPILOT_ACTOR_CLIENT=lab-test hp_split monitor cpu -t ubuntu --json
    assert_rc 0
    hp_split history --json
    assert_json "$OUT" || return 0
    assert_json_true "$OUT" 'd[-1]["actor"] == "mcp" and d[-1]["client"] == "lab-test" and d[-1]["action"] == "monitor-cpu" and d[-1]["targets"] == ["ubuntu"] and d[-1]["ok"] == 1'
    hp history
    assert_contains "$OUT" "mcp (lab-test)"
}

test_progress_lines_lab() {
    require_lab
    fresh_data
    HOSTPILOT_PROGRESS=1 hp_split --json monitor memory -t ubuntu,rocky,ghost-linux
    assert_json "$OUT" || return 0
    local n
    n=$(grep -cE '^  \[[1-3]/3\] (ubuntu|rocky|ghost-linux) (OK|UNREACHABLE) \([0-9]+\.[0-9]s\)$' <<<"$ERR")
    assert_eq 3 "$n" "one progress line per host on stderr"
}

run_tests
