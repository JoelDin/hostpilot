#!/usr/bin/env bash
# shellcheck disable=SC2016,SC2119  # literal $ in remote commands; make_fixture takes optional args
# Integration tests (docker lab): status and monitoring.
# shellcheck source=tests/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

test_status_reachable_hosts() {
    require_lab
    hp status -t ubuntu,rocky
    assert_rc 0
    assert_contains "$OUT" "ubuntu"
    assert_contains "$OUT" "rocky"
    assert_contains_i "$OUT" "online"
    assert_not_contains "$OUT" "unreachable"
    assert_match "$OUT" '2 online' "summary should count 2 online hosts"
}

test_status_unreachable_only_exit_3() {
    require_lab
    hp status -t ghost-linux,ghost-win
    assert_rc 3
    assert_match "${OUT,,}" 'unreachable|offline'
}

test_status_mixed_reports_everything() {
    require_lab
    local start=$SECONDS
    hp status
    assert_rc_not 3 "some hosts are reachable"
    assert_rc_not 2
    local h
    for h in ubuntu rocky ubuntu-deploy ghost-linux ghost-win; do assert_contains "$OUT" "$h"; done
    assert_contains_i "$OUT" "online"
    assert_match "${OUT,,}" 'unreachable|offline'
    (( SECONDS - start < 30 )) || _fail "status took $((SECONDS - start))s"
}

test_status_json() {
    require_lab
    hp_split status --json
    assert_json "$OUT" || return 0
    assert_json_true "$OUT" 'len(d) == 5'
    assert_json_true "$OUT" '{h["host"]: h["ok"] for h in d} == {"ubuntu": True, "rocky": True, "ubuntu-deploy": True, "ghost-linux": False, "ghost-win": False}'
}

test_status_deep() {
    require_lab
    hp status -t ubuntu,rocky --deep
    assert_rc 0
    assert_contains_i "$OUT" "cpu"
    hp_split status -t tag:lab --deep --json
    assert_rc 0
    assert_json "$OUT" || return 0
    assert_json_true "$OUT" 'len(d) == 2 and all(h["ok"] and isinstance(h.get("data"), dict) and h["data"] for h in d)' \
        "status --deep --json should carry health data"
}

# monitor_json TYPE : runs monitor TYPE --json on both lab hosts and checks the envelope.
monitor_json() {
    hp_split monitor "$1" -t ubuntu,rocky --json
    assert_rc 0 "monitor $1 --json"
    assert_json "$OUT" "monitor $1 --json" || return 1
    assert_json_true "$OUT" 'isinstance(d, list) and len(d) == 2'
    assert_json_true "$OUT" 'all(h["ok"] is True and h["os"] == "linux" and h["address"] == "127.0.0.1" for h in d)'
    assert_json_true "$OUT" 'sorted(h["host"] for h in d) == ["rocky", "ubuntu"]'
}

test_monitor_human_output() {
    require_lab
    local t
    for t in cpu memory disk sysinfo health; do
        hp monitor "$t" -t ubuntu,rocky
        assert_rc 0 "monitor $t"
        assert_contains "$OUT" "ubuntu" "monitor $t"
        assert_contains "$OUT" "rocky" "monitor $t"
        assert_match "$OUT" '[A-Za-z][A-Za-z ()%_/-]*: +[^ ]' "monitor $t should print 'Key: value' lines"
        assert_not_contains "$OUT" "command not found" "monitor $t"
        assert_not_contains "$OUT" "syntax error" "monitor $t"
    done
    hp monitor sysinfo -t ubuntu,rocky
    assert_contains "$OUT" "lab-ubuntu"
    assert_contains "$OUT" "lab-rocky"
    assert_contains "$OUT" "Rocky Linux"
    assert_contains "$OUT" "Ubuntu"
}

test_monitor_cpu_json() {
    require_lab
    monitor_json cpu || return 0
    assert_json_true "$OUT" 'all(isinstance(h["data"]["usage_percent"], (int, float)) and 0 <= h["data"]["usage_percent"] <= 100 for h in d)'
    assert_json_true "$OUT" 'all(isinstance(h["data"]["cores"], int) and h["data"]["cores"] >= 1 for h in d)'
    assert_json_true "$OUT" 'all(isinstance(h["data"]["load_1"], (int, float)) for h in d)'
}

test_monitor_memory_json() {
    require_lab
    monitor_json memory || return 0
    assert_json_true "$OUT" 'all(h["data"]["total_mb"] > 0 and 0 <= h["data"]["used_percent"] <= 100 for h in d)'
    assert_json_true "$OUT" 'all(h["data"]["available_mb"] <= h["data"]["total_mb"] for h in d)'
}

test_monitor_disk_json() {
    require_lab
    monitor_json disk || return 0
    # data is a list of filesystems, or an object holding that list.
    assert_json_true "$OUT" 'all(isinstance(h["data"], list) or any(isinstance(v, list) for v in h["data"].values()) for h in d)'
    # Pseudo filesystems are skipped; "/" is always kept (it is overlay in a container).
    assert_json_true "$OUT" 'all(not any(fs.get("fs") in ("tmpfs","overlay","squashfs","devtmpfs") and fs.get("mount") != "/" for fs in (h["data"] if isinstance(h["data"], list) else [x for v in h["data"].values() if isinstance(v, list) for x in v])) for h in d)' \
        "tmpfs/overlay/squashfs/devtmpfs must be skipped"
    assert_json_true "$OUT" 'all(any(fs.get("mount") == "/" and fs["size_gb"] > 0 and 0 <= fs["used_percent"] <= 100 for fs in (h["data"] if isinstance(h["data"], list) else h["data"]["filesystems"])) for h in d)' \
        "the root filesystem must be reported"
}

test_monitor_sysinfo_json() {
    require_lab
    monitor_json sysinfo || return 0
    assert_json_true "$OUT" '{h["host"]: h["data"]["hostname"] for h in d} == {"ubuntu": "lab-ubuntu", "rocky": "lab-rocky"}'
    assert_json_true "$OUT" 'all(isinstance(h["data"]["uptime_seconds"], (int, float)) for h in d)'
    assert_json_true "$OUT" 'any("Rocky" in h["data"]["os"] for h in d)'
}

test_monitor_health_json() {
    require_lab
    monitor_json health || return 0
    assert_json_true "$OUT" 'all(isinstance(h["data"], dict) and len(h["data"]) >= 3 for h in d)'
}

test_monitor_as_non_root_user() {
    require_lab
    local t
    for t in cpu memory disk sysinfo health; do
        hp monitor "$t" -t ubuntu-deploy
        assert_rc 0 "monitor $t as deploy"
    done
}

test_monitor_unreachable_does_not_fail_others() {
    require_lab
    hp monitor memory -t ubuntu,ghost-linux,ghost-win
    assert_rc 1 "one ok + unreachable hosts -> exit 1"
    assert_contains_i "$OUT" "unreachable"
    assert_match "$OUT" '1 ok' "summary should count ubuntu as ok"
    hp_split monitor memory -t ubuntu,ghost-linux,ghost-win --json
    assert_json "$OUT" || return 0
    assert_json_true "$OUT" '{h["host"]: h["ok"] for h in d} == {"ubuntu": True, "ghost-linux": False, "ghost-win": False}'
}

run_tests
