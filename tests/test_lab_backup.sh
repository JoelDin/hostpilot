#!/usr/bin/env bash
# shellcheck disable=SC2016,SC2119  # literal $ in remote commands; make_fixture takes optional args
# Integration tests (docker lab): backup create/list/verify/restore/delete/prune.
# Uses a private DATA_DIR per test (HOSTPILOT_DATA_DIR) so runs never interfere.
# The lab config backs up /etc/hostpilot-lab and /srv/app with LVM_SNAPSHOT=no.
# shellcheck source=tests/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# fresh_data : new empty data dir for this test; prints nothing, sets DATA.
fresh_data() {
    DATA="$(new_tmp)"
    export HOSTPILOT_DATA_DIR="$DATA"
}

# archives HOST : newest-first list of archives for HOST.
archives() {
    find "$DATA/backups/$1" -maxdepth 1 -name "$1_*.tar.gz" 2>/dev/null | sort -r
}

# meta_of ARCHIVE : path of the .meta sidecar (x.meta or x.tar.gz.meta), empty if none.
meta_of() {
    local f
    for f in "${1%.tar.gz}.meta" "$1.meta"; do
        [[ -f "$f" ]] && { printf '%s\n' "$f"; return 0; }
    done
}

# bid ARCHIVE : backup id as shown by `backup list` (file name without .tar.gz).
bid() { basename "$1" .tar.gz; }

# make_backup HOST : creates a backup and prints the archive path.
make_backup() {
    hp backup create -t "$1" --yes
    archives "$1" | head -n 1
}

test_backup_create_layout() {
    require_lab
    fresh_data
    hp backup create -t ubuntu --yes
    assert_rc 0 "backup create"
    local a
    a="$(archives ubuntu | head -n 1)"
    [[ -n "$a" ]] || { _fail "no archive under $DATA/backups/ubuntu" "$OUT"; return 0; }
    assert_match "$(basename "$a")" '^ubuntu_[0-9]{8}-[0-9]{6}\.tar\.gz$' "archive name"
    assert_file "$a.sha256"
    [[ -n "$(meta_of "$a")" ]] || _fail ".meta sidecar missing for $a"
    gzip -t "$a" || _fail "archive is not valid gzip"
    (cd "$(dirname "$a")" && sha256sum -c --status "$(basename "$a").sha256") \
        || _fail "sha256 sidecar does not match (or is not 'sha256sum -c' compatible)"
    local listing
    listing="$(tar -tzf "$a")"
    assert_contains "$listing" "etc/hostpilot-lab/marker.txt"
    assert_contains "$listing" "srv/app/index.html"
    assert_contains "$listing" "srv/app/data/file with spaces.txt"
    local meta
    meta="$(cat "$(meta_of "$a")" 2>/dev/null)"
    assert_contains "$meta" "host=ubuntu"
    assert_contains "$meta" "method=tar"
    assert_contains "$meta" "os=linux"
}

test_backup_rocky_and_unreachable() {
    require_lab
    fresh_data
    hp backup create -t rocky,ghost-linux --yes
    assert_rc 1 "one unreachable host -> exit 1"
    assert_contains_i "$OUT" "unreachable"
    [[ -n "$(archives rocky)" ]] || _fail "rocky backup missing" "$OUT"
    [[ -z "$(archives ghost-linux)" ]] || _fail "archive created for an unreachable host"
    # No partial / empty leftovers.
    if find "$DATA/backups" -type f -size 0 | grep -q .; then
        _fail "empty files left in the backup store" "$(find "$DATA/backups" -type f -size 0)"
    fi
}

test_backup_non_root_uses_sudo() {
    require_lab
    fresh_data
    hp backup create -t ubuntu-deploy --yes
    assert_rc 0 "backup as deploy (sudo -n)"
    local a
    a="$(archives ubuntu-deploy | head -n 1)"
    [[ -n "$a" ]] || { _fail "no archive for ubuntu-deploy" "$OUT"; return 0; }
    assert_contains "$(tar -tzf "$a")" "srv/app/data/secret.key" "root-only file missing: backup did not run as root"
}

test_backup_list_and_verify() {
    require_lab
    fresh_data
    local a
    a="$(make_backup ubuntu)"
    [[ -n "$a" ]] || { _fail "backup create failed" "$OUT"; return 0; }
    hp backup list
    assert_rc 0
    assert_contains "$OUT" "ubuntu"
    assert_contains "$OUT" "tar"
    hp backup verify "$(bid "$a")"
    assert_rc 0 "verify of an intact archive"
    # Corrupt the archive: verify must fail.
    printf 'garbage' >> "$a"
    hp backup verify "$(bid "$a")"
    assert_rc_not 0 "verify must detect a corrupted archive"
}

test_backup_restore_to_staging_dir() {
    require_lab
    fresh_data
    local a stage="/tmp/hostpilot-restore-$$"
    a="$(make_backup ubuntu)"
    [[ -n "$a" ]] || { _fail "backup create failed" "$OUT"; return 0; }
    hp backup restore "$(bid "$a")" --to "$stage"
    assert_rc_not 0 "restore without --yes must refuse on a non-TTY"
    hp backup restore "$(bid "$a")" --to "$stage" --yes
    assert_rc 0 "restore --to staging dir"
    assert_eq "lab-marker" "$(lab_exec ubuntu cat "$stage/etc/hostpilot-lab/marker.txt" 2>&1)" "restored file content"
    assert_eq "file with spaces" "$(lab_exec ubuntu cat "$stage/srv/app/data/file with spaces.txt" 2>&1)"
    lab_exec ubuntu rm -rf "$stage"
}

test_backup_restore_to_other_host() {
    require_lab
    fresh_data
    local a stage="/tmp/hostpilot-restore-x-$$"
    a="$(make_backup ubuntu)"
    [[ -n "$a" ]] || { _fail "backup create failed" "$OUT"; return 0; }
    hp backup restore "$(bid "$a")" --target rocky --to "$stage" --yes
    assert_rc 0 "restore an ubuntu backup onto rocky (same OS)"
    assert_eq "lab-marker" "$(lab_exec rocky cat "$stage/etc/hostpilot-lab/marker.txt" 2>&1)"
    lab_exec rocky rm -rf "$stage"
    hp backup restore "$(bid "$a")" --target ghost-win --to 'C:/x' --yes
    assert_rc_not 0 "restoring a linux backup onto a windows host must be rejected"
}

test_backup_restore_reports_failure() {
    require_lab
    fresh_data
    local a
    a="$(make_backup ubuntu)"
    [[ -n "$a" ]] || { _fail "backup create failed" "$OUT"; return 0; }
    # A destination that is an existing regular file cannot be extracted into.
    lab_exec ubuntu sh -c 'echo x > /tmp/hostpilot-not-a-dir'
    hp backup restore "$(bid "$a")" --to /tmp/hostpilot-not-a-dir --yes
    assert_rc_not 0 "restore into a file path must report failure"
    lab_exec ubuntu rm -f /tmp/hostpilot-not-a-dir
}

test_backup_delete() {
    require_lab
    fresh_data
    local a
    a="$(make_backup rocky)"
    [[ -n "$a" ]] || { _fail "backup create failed" "$OUT"; return 0; }
    hp backup delete "$(bid "$a")"
    assert_rc_not 0 "delete without --yes must refuse on a non-TTY"
    assert_file "$a"
    hp backup delete "$(bid "$a")" --yes
    assert_rc 0
    assert_no_file "$a"
    assert_no_file "$a.sha256"
    assert_no_file "${a%.tar.gz}.meta"
    assert_no_file "$a.meta"
    hp backup delete rocky_19990101-000000 --yes
    assert_rc_not 0 "deleting a non-existent backup must fail"
}

test_backup_retention_and_prune() {
    require_lab
    fresh_data
    # Lab config: BACKUP_RETENTION=3. Create 4 (archive names have 1 s resolution).
    local i
    for i in 1 2 3 4; do
        hp backup create -t ubuntu --yes
        assert_rc 0 "backup #$i"
        sleep 1.1
    done
    assert_eq 3 "$(archives ubuntu | wc -l)" "retention should keep only the 3 newest"
    # Explicit prune with a lower retention.
    hp backup prune -t ubuntu --keep 1 --yes
    assert_rc 0 "backup prune"
    assert_eq 1 "$(archives ubuntu | wc -l)" "prune with retention 1"
    # Orphan sidecars must not be left behind.
    local n
    n="$(find "$DATA/backups/ubuntu" -name '*.sha256' | wc -l)"
    assert_eq 1 "$n" "sha256 sidecars after prune"
}

test_backup_same_second_order() {
    require_lab
    fresh_data
    # review M6: backups taken within the same second must keep their order, so that
    # retention removes the OLDEST ones and HOST:latest is the newest.
    local i
    for i in 1 2 3 4; do
        HOSTPILOT_BACKUP_RETENTION=0 hp backup create -t ubuntu --yes
        assert_rc 0 "backup #$i"
    done
    local -a ids
    mapfile -t ids < <(NO_COLOR=1 "$HOSTPILOT" backup list -t ubuntu 2>/dev/null | awk '/^ubuntu_/ {print $1}')
    assert_eq 4 "${#ids[@]}" "4 backups listed"
    [[ "${ids[*]}" =~ _[0-9]{8}-[0-9]{6}_[0-9]+ ]] || skip "the 4 backups did not share a second (slow machine)"
    local newest="${ids[3]}"
    hp backup verify ubuntu:latest
    assert_contains "$OUT" "$newest" "ubuntu:latest is the last one listed"
    for loc in C en_US.UTF-8; do
        OUT="$(LC_ALL=$loc NO_COLOR=1 "$HOSTPILOT" backup list -t ubuntu 2>/dev/null | awk '/^ubuntu_/ {print $1}' | tr '\n' ' ')"
        assert_eq "${ids[*]} " "$OUT" "list order does not depend on the locale ($loc)"
    done
    hp backup prune -t ubuntu --keep 1 --yes
    assert_rc 0
    assert_eq "$newest" "$(bid "$(archives ubuntu)")" "prune keeps the newest"
}

test_interrupted_backup_leaves_no_part_file() {
    require_lab
    fresh_data
    # review 2: Ctrl-C during a (large) backup must not leave a partial .part archive
    HOSTPILOT_LINUX_BACKUP_PATHS=/usr NO_COLOR=1 timeout --preserve-status -s INT 2 \
        "$HOSTPILOT" backup create -t ubuntu --yes </dev/null >/dev/null 2>&1
    RC=$?
    assert_rc 130 "interrupted backup"
    local left
    left="$(find "$DATA/backups" -name '*.part' 2>/dev/null)"
    [[ -z "$left" ]] || _fail "partial archive left behind: $left"
    [[ -z "$(find "$DATA/backups" -name '*.tar.gz' 2>/dev/null)" ]] || _fail "an interrupted backup was saved"
    assert_contains "$(tail -n 1 "$DATA/logs/audit.log")" "result=interrupted"
}

test_retention_keeps_the_backup_just_made() {
    require_lab
    fresh_data
    # review 2: with retention 1, fast backups of one host used to reuse the base name
    # (counter 0) after retention deleted it, and then deleted the new backup at once.
    local i out
    for i in 1 2 3 4; do
        out="$(HOSTPILOT_BACKUP_RETENTION=1 NO_COLOR=1 "$HOSTPILOT" backup create -t ubuntu --yes </dev/null 2>&1)"
        local saved
        saved="$(sed -n 's/^Backup saved: \([^ ]*\) .*/\1/p' <<<"$out")"
        [[ -n "$saved" ]] || { _fail "backup #$i not saved" "$out"; continue; }
        assert_file "$saved" "backup #$i must survive its own retention run"
        assert_eq "$(bid "$saved")" "$(bid "$(archives ubuntu)")" "backup #$i is the only one kept"
    done
}

test_backup_dry_run() {
    require_lab
    fresh_data
    hp backup create -t ubuntu,rocky --dry-run
    assert_rc 0
    assert_contains "$OUT" "ubuntu"
    [[ -z "$(find "$DATA" -name '*.tar.gz' 2>/dev/null)" ]] || _fail "--dry-run created an archive"
}

run_tests
