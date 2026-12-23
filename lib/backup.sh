# shellcheck shell=bash disable=SC2034  # globals are shared between the lib/*.sh files
# hostpilot - backups: create / list / verify / restore / delete / prune.
#
# Store: $DATA_DIR/backups/<host>/<host>_<YYYYmmdd-HHMMSS>.tar.gz
#        + .tar.gz.sha256 (sha256sum format: "<hex>  <file>") + .tar.gz.meta (KEY=VALUE)
# A backup is referenced by its id (<host>_<YYYYmmdd-HHMMSS>), by a path, or as
# <host>:latest / <host> for the newest backup of that host.

BK_PATHS_OVERRIDE=''   # --paths for backup create
BK_KEEP_OVERRIDE=''    # --keep for prune

backup_root() { printf '%s/backups' "${CFG[DATA_DIR]}"; }

# Print "HOSTDIR TIMESTAMP N PATH" sort keys for archive paths read from stdin.
# <host>_<YYYYmmdd-HHMMSS>[_N].tar.gz: N is 0 for the first backup of that second, 1, 2...
# for the next ones. Files with other names sort first (timestamp 0).
_backup_sort_keys() {
    local f b ts n dir
    while IFS= read -r f; do
        [[ -n $f ]] || continue
        b=${f##*/} dir=${f%/*} dir=${dir##*/}
        ts=0 n=0
        if [[ $b =~ _([0-9]{8})-([0-9]{6})(_([0-9]+))?\.tar\.gz$ ]]; then
            ts=${BASH_REMATCH[1]}${BASH_REMATCH[2]}
            n=${BASH_REMATCH[4]:-0}
        fi
        printf '%s\t%s\t%s\t%s\n' "$dir" "$ts" "$n" "$f"
    done
}

# All backup archives, sorted oldest -> newest per host, optionally only for some hosts.
# The order is numeric on (timestamp, same-second counter) and does not depend on the
# locale, so retention, prune and HOST:latest act on the same files interactively and in cron.
# backup_files [HOST...]
backup_files() {
    local root d
    root=$(backup_root)
    [[ -d $root ]] || return 0
    if (($#)); then
        for d in "$@"; do
            [[ -d $root/$d ]] || continue
            find "$root/$d" -maxdepth 1 -type f -name '*.tar.gz' 2>/dev/null
        done
    else
        find "$root" -mindepth 2 -maxdepth 2 -type f -name '*.tar.gz' 2>/dev/null
    fi | _backup_sort_keys | LC_ALL=C sort -t $'\t' -k1,1 -k2,2n -k3,3n | cut -f4-
}

backup_id() { local b=${1##*/}; printf '%s' "${b%.tar.gz}"; }

# meta_get FILE.tar.gz KEY
backup_meta_get() {
    local meta="$1.meta" line
    [[ -f $meta ]] || return 1
    while IFS= read -r line; do
        if [[ $line == "$2="* ]]; then
            printf '%s' "${line#*=}"
            return 0
        fi
    done <"$meta"
    return 1
}

# backup_meta_set FILE.tar.gz KEY VALUE
backup_meta_set() {
    local meta="$1.meta" tmp
    tmp=$(mktemp "$meta.XXXXXX") || return 1
    if [[ -f $meta ]]; then
        grep -v "^$2=" "$meta" >"$tmp"
    fi
    printf '%s=%s\n' "$2" "$3" >>"$tmp"
    chmod 600 "$tmp"
    mv -f "$tmp" "$meta"
}

# Host a backup belongs to (meta, else the directory name).
backup_host() {
    local h
    h=$(backup_meta_get "$1" host) && [[ -n $h ]] && { printf '%s' "$h"; return 0; }
    h=${1%/*}
    printf '%s' "${h##*/}"
}

# Resolve a backup reference to a path (stdout). rc 1 if not found.
# backup_resolve REF [STRICT 0|1]  -- STRICT=1: a bare host name is not accepted (HOST:latest is)
backup_resolve() {
    local ref=$1 strict=${2:-0} root f host
    root=$(backup_root)
    if [[ -f $ref && $ref == *.tar.gz ]]; then
        hp_realpath "$ref"
        return 0
    fi
    ref=${ref%.tar.gz}
    if [[ $ref =~ ^([A-Za-z0-9][A-Za-z0-9._-]*)_([0-9]{8}-[0-9]{6})(_[0-9]+)?$ ]]; then
        host=${BASH_REMATCH[1]}
        f="$root/$host/$ref.tar.gz"
        [[ -f $f ]] && { printf '%s' "$f"; return 0; }
    fi
    host=${ref%:latest}
    if ((strict)) && [[ $ref != *:latest ]] && [[ -d $root/$host ]]; then
        err "'$1' is a host, not a backup: give a backup id (see 'hostpilot backup list -t $host') or '$host:latest'"
        return 1
    fi
    if hp_valid_name "$host" && [[ -d $root/$host ]]; then
        f=$(backup_files "$host" | tail -n1)
        [[ -n $f ]] && { printf '%s' "$f"; return 0; }
    fi
    err "backup '$1' not found (see 'hostpilot backup list')"
    return 1
}

# Integrity check: sha256 sidecar + gzip -t. Prints a reason on failure.
backup_check_file() {
    local f=$1 base
    base=${f##*/}
    if [[ ! -f $f.sha256 ]]; then
        printf 'missing checksum file %s.sha256\n' "$base"
        return 1
    fi
    local want='' got
    read -r want _ <"$f.sha256" 2>/dev/null
    want=${want#\\}
    if ! got=$(hp_sha256 "$f"); then
        printf 'cannot compute SHA-256 (no sha256sum, shasum or openssl found)\n'
        return 1
    fi
    if [[ ${want,,} != "$got" ]]; then
        printf 'SHA-256 mismatch (file corrupted or modified)\n'
        return 1
    fi
    if ! gzip -t -- "$f" 2>/dev/null; then
        printf 'gzip integrity test failed\n'
        return 1
    fi
    return 0
}

_backup_write_sidecars() {
    local f=$1 h=$2 method=$3 paths=$4 base size sum
    base=${f##*/}
    sum=$(hp_sha256 "$f") && [[ -n $sum ]] || return 1
    printf '%s  %s\n' "$sum" "$base" >"$f.sha256" || return 1
    size=$(hp_file_size "$f")
    {
        printf 'host=%s\n' "$h"
        printf 'address=%s\n' "${HOST_ADDR[$h]}"
        printf 'os=%s\n' "${HOST_OS[$h]}"
        printf 'paths=%s\n' "$paths"
        printf 'created=%s\n' "$(hp_iso_now)"
        printf 'size=%s\n' "$size"
        printf 'method=%s\n' "$method"
        printf 'sha256=%s\n' "$sum"
        printf 'verified=yes\n'
        printf 'verified_at=%s\n' "$(hp_iso_now)"
        printf 'tool_version=hostpilot %s\n' "$HP_VERSION"
    } >"$f.meta"
    chmod 600 "$f" "$f.sha256" "$f.meta"
}

_backup_remove() {
    rm -f -- "$1" "$1.sha256" "$1.meta"
}

# Keep the newest KEEP backups of HOST; print what was removed.
_backup_retention() {
    local h=$1 keep=$2 f n
    ((keep > 0)) || return 0
    local -a files
    mapfile -t files < <(backup_files "$h")
    n=${#files[@]}
    ((n > keep)) || return 0
    for f in "${files[@]:0:n-keep}"; do
        if [[ $DRY_RUN -eq 1 ]]; then
            printf '[dry-run] would remove old backup %s\n' "$(backup_id "$f")"
        else
            _backup_remove "$f"
            printf 'Retention (keep %d): removed old backup %s\n' "$keep" "$(backup_id "$f")"
        fi
    done
}

# ------------------------------------------------------------------ create

# Path for a new archive of the backup named BASE (<host>_<YYYYmmdd-HHMMSS>) in DIR.
# The first backup of a second gets BASE, the next ones BASE_N with N = highest counter of
# that second + 1 (the base counts as 0, even when retention already removed it), so a new
# backup always sorts after every existing one and retention never removes it.
# _backup_new_path DIR BASE
_backup_new_path() {
    local dir=$1 base=$2 f b n max=-1
    for f in "$dir/$base".tar.gz* "$dir/${base}"_*.tar.gz*; do
        [[ -e $f ]] || continue
        b=${f##*/}
        b=${b%%.tar.gz*}
        if [[ $b == "$base" ]]; then
            n=0
        elif [[ ${b#"${base}"_} =~ ^[0-9]+$ ]]; then
            n=$((10#${b#"${base}"_}))
        else
            continue
        fi
        ((n > max)) && max=$n
    done
    if ((max < 0)); then
        printf '%s/%s.tar.gz' "$dir" "$base"
    else
        printf '%s/%s_%d.tar.gz' "$dir" "$base" $((max + 1))
    fi
}

_ph_backup_create() {
    local h=$1 dir base file part errf rc method='' paths line
    dir="$(backup_root)/$h"
    base="${h}_$(hp_ts)"
    if [[ ${HOST_OS[$h]} == windows ]]; then
        paths=${BK_PATHS_OVERRIDE:-${CFG[WINDOWS_BACKUP_PATHS]}}
    else
        paths=${BK_PATHS_OVERRIDE:-${CFG[LINUX_BACKUP_PATHS]}}
    fi
    if [[ $DRY_RUN -eq 1 ]]; then
        if [[ ${HOST_OS[$h]} == windows ]]; then
            remote_script "$h" backup 1 -Paths "$paths"
        else
            local -a p
            read -r -a p <<<"$paths"
            remote_script "$h" backup 1 --lvm "${CFG[LVM_SNAPSHOT]}" --snap-size "${CFG[LVM_SNAPSHOT_SIZE]}" -- "${p[@]}"
        fi
        printf '[dry-run] would save to %s/%s.tar.gz\n' "$dir" "$base"
        return 0
    fi
    mkdir -p "$dir" || { printf 'cannot create %s\n' "$dir"; return 1; }
    chmod 700 "$(backup_root)" "$dir" 2>/dev/null
    file=$(_backup_new_path "$dir" "$base")
    part="$file.part"
    # an interrupted run (Ctrl-C) removes the partial archive
    runner_cleanup_on_interrupt "$part"
    : >"$part"
    errf="$RUN_DIR/$h.backup-stderr"

    if [[ ${HOST_OS[$h]} == windows ]]; then
        local out archive=''
        out=$(remote_script "$h" backup 1 -Paths "$paths" 2>"$errf")
        rc=$?
        while IFS= read -r line; do
            line=${line%$'\r'}
            if [[ $line == HOSTPILOT_ARCHIVE=* ]]; then
                archive=${line#HOSTPILOT_ARCHIVE=}
            else
                printf '%s\n' "$line"
            fi
        done < <([[ -n $out ]] && printf '%s\n' "$out")
        tr -d '\r' <"$errf"
        if [[ -z $archive ]]; then
            printf 'Backup FAILED: the remote script did not report an archive (exit %d).\n' "$rc"
            ((rc == 0)) && rc=1
            return "$rc"
        fi
        if ((rc == 0)); then
            remote_copy_from "$h" "${archive//\\//}" "$part"
            rc=$?
            ((rc != 0)) && printf 'Download of %s failed (scp exit %d).\n' "$archive" "$rc"
        fi
        # always remove the remote temporary archive
        remote_ps "$h" "Remove-Item -LiteralPath '$(_ps_sq "$archive")' -Force -ErrorAction SilentlyContinue" >/dev/null 2>&1 ||
            printf 'warning: could not delete remote temp file %s\n' "$archive"
        method=tar
    else
        local -a p
        read -r -a p <<<"$paths"
        remote_script "$h" backup 1 --lvm "${CFG[LVM_SNAPSHOT]}" --snap-size "${CFG[LVM_SNAPSHOT_SIZE]}" -- "${p[@]}" >"$part" 2>"$errf"
        rc=$?
        while IFS= read -r line; do
            if [[ $line == HOSTPILOT_METHOD=* ]]; then
                method=${line#HOSTPILOT_METHOD=}
            else
                printf '%s\n' "$line"
            fi
        done <"$errf"
    fi
    if ((rc != 0)); then
        rm -f -- "$part"
        printf 'Backup FAILED (exit %d). Nothing was saved.\n' "$rc"
        return "$rc"
    fi
    if [[ ! -s $part ]] || ! gzip -t -- "$part" 2>/dev/null; then
        rm -f -- "$part"
        printf 'Backup FAILED: the received archive is empty or corrupted.\n'
        return 1
    fi
    mv -f -- "$part" "$file" || return 1
    _backup_write_sidecars "$file" "$h" "${method:-tar}" "$paths" || { printf 'cannot write checksum/meta files\n'; return 1; }
    printf 'Backup saved: %s (%s, method %s, sha256 verified)\n' "$file" \
        "$(hp_human_size "$(hp_file_size "$file")")" "${method:-tar}"
    local ret
    ret=$(_backup_retention "$h" "${CFG[BACKUP_RETENTION]}")
    [[ -n $ret ]] && printf '%s\n' "$ret"
    [[ $HP_JSON -eq 1 ]] && _backup_create_json "$h" "$file" "${method:-tar}" "$paths" "$ret"
    return 0
}

# Last line of a backup create job in JSON mode (becomes the host's "data"):
#   {"id":..,"host":..,"path":..,"size":N,"sha256":..,"method":..,"paths":..,
#    "retention_removed":[ids],"messages":[the text lines printed before]}
# _backup_create_json HOST FILE METHOD PATHS RETENTION_OUTPUT
_backup_create_json() {
    local h=$1 f=$2 method=$3 paths=$4 ret=$5 line removed='' messages=''
    while IFS= read -r line; do
        [[ -n $line ]] && removed+="${removed:+,}$(hp_json_str "${line##* }")"
    done < <([[ -n $ret ]] && printf '%s\n' "$ret")
    if [[ -n $RUN_DIR && -f $RUN_DIR/$h.out ]]; then
        while IFS= read -r line; do
            line=${line%$'\r'}
            [[ -n $line ]] && messages+="${messages:+,}$(hp_json_str "$line")"
        done <"$RUN_DIR/$h.out"
    fi
    printf '{"id":%s,"host":%s,"path":%s,"size":%s,"sha256":%s,"method":%s,"paths":%s,"retention_removed":[%s],"messages":[%s]}\n' \
        "$(hp_json_str "$(backup_id "$f")")" "$(hp_json_str "$h")" "$(hp_json_str "$f")" "$(hp_file_size "$f")" \
        "$(hp_json_str "$(backup_meta_get "$f" sha256)")" "$(hp_json_str "$method")" "$(hp_json_str "$paths")" \
        "$removed" "$messages"
}

# For the audit log: the hosts (unique, in order) and the ids of backup FILE...
_backup_hosts_csv() {
    local f h out=','
    for f in "$@"; do
        h=$(backup_host "$f")
        [[ -n $h && $out != *",$h,"* ]] && out+="$h,"
    done
    out=${out#,}
    printf '%s' "${out%,}"
}
_backup_ids_csv() {
    local f out=''
    for f in "$@"; do out+="${out:+,}$(backup_id "$f")"; done
    printf '%s' "$out"
}

# backup_create HOST...
backup_create() {
    engine_run backup-create "Backup" 0 _ph_backup_create "$@"
}

# ------------------------------------------------------------------ list

# backup_list [HOST...]   (human table, or JSON array with HP_JSON=1)
backup_list() {
    local f h created size method verified n=0 first=1
    local -a files
    mapfile -t files < <(backup_files "$@")
    if [[ $HP_JSON -eq 1 ]]; then
        printf '['
        for f in "${files[@]}"; do
            ((first)) || printf ','
            first=0
            printf '{"id":%s,"host":%s,"path":%s,"os":%s,"created":%s,"size":%s,"method":%s,"verified":%s}' \
                "$(hp_json_str "$(backup_id "$f")")" "$(hp_json_str "$(backup_host "$f")")" "$(hp_json_str "$f")" \
                "$(hp_json_str "$(backup_meta_get "$f" os)")" "$(hp_json_str "$(backup_meta_get "$f" created)")" \
                "$(hp_file_size "$f")" "$(hp_json_str "$(backup_meta_get "$f" method)")" \
                "$(hp_json_str "$(backup_meta_get "$f" verified)")"
        done
        printf ']\n'
        return 0
    fi
    if ((${#files[@]} == 0)); then
        msg "No backups found in $(backup_root)"
        return 0
    fi
    local -a c_id=() c_host=() c_created=() c_size=() c_method=() c_ver=()
    local wi=2 wh=4 wm=6 i
    for f in "${files[@]}"; do
        h=$(backup_host "$f")
        created=$(backup_meta_get "$f" created) || created=''
        created=${created%[+-][0-9][0-9][0-9][0-9]}
        created=${created/T/ }
        size=$(hp_human_size "$(hp_file_size "$f")")
        method=$(backup_meta_get "$f" method) || method='?'
        verified=$(backup_meta_get "$f" verified) || verified='?'
        [[ -f $f.sha256 ]] || verified='no-sum'
        c_id+=("$(backup_id "$f")") c_host+=("$h") c_created+=("${created:-?}")
        c_size+=("$size") c_method+=("$method") c_ver+=("$verified")
        ((${#c_id[-1]} > wi)) && wi=${#c_id[-1]}
        ((${#h} > wh)) && wh=${#h}
        ((${#method} > wm)) && wm=${#method}
        n=$((n + 1))
    done
    printf '%-*s  %-*s  %-19s  %7s  %-*s  %s\n' "$wi" ID "$wh" HOST CREATED SIZE "$wm" METHOD VERIFIED
    for i in "${!c_id[@]}"; do
        printf '%-*s  %-*s  %-19s  %7s  %-*s  %s\n' "$wi" "${c_id[i]}" "$wh" "${c_host[i]}" "${c_created[i]}" \
            "${c_size[i]}" "$wm" "${c_method[i]}" "${c_ver[i]}"
    done
    printf '\n%s in %s\n' "$(hp_plural "$n" backup)" "$(hp_tilde "$(backup_root)")"
}

# ------------------------------------------------------------------ verify

# backup_verify [REF...]  (all backups when none given)
backup_verify() {
    local ref f reason bad=0 n=0
    local -a files=()
    if (($#)); then
        for ref in "$@"; do
            f=$(backup_resolve "$ref") || return 2
            files+=("$f")
        done
    else
        mapfile -t files < <(backup_files)
    fi
    if ((${#files[@]} == 0)); then
        if [[ $HP_JSON -eq 1 ]]; then printf '[]\n'; else msg "No backups to verify."; fi
        return 0
    fi
    log_begin backup-verify "$(_backup_hosts_csv "${files[@]}")" "$*"
    HP_LOG_IDS=$(_backup_ids_csv "${files[@]}")
    # JSON: [{"id":..,"host":..,"path":..,"ok":bool,"status":"ok|failed","error":".."}]
    local json='' ok
    for f in "${files[@]}"; do
        n=$((n + 1))
        if reason=$(backup_check_file "$f"); then
            ok=true reason=''
            [[ $QUIET -eq 1 || $HP_JSON -eq 1 ]] || printf '%sOK%s      %s\n' "$C_GREEN" "$C_RESET" "$(backup_id "$f")"
            printf 'OK      %s\n' "$f" | log_write
            [[ $DRY_RUN -eq 1 ]] || { backup_meta_set "$f" verified yes; backup_meta_set "$f" verified_at "$(hp_iso_now)"; }
        else
            ok=false reason=${reason%$'\n'}
            bad=$((bad + 1))
            [[ $HP_JSON -eq 1 ]] || printf '%sFAILED%s  %s: %s\n' "$C_RED" "$C_RESET" "$(backup_id "$f")" "$reason"
            printf 'FAILED  %s: %s\n' "$f" "$reason" | log_write
            [[ $DRY_RUN -eq 1 ]] || backup_meta_set "$f" verified FAILED
        fi
        json+="${json:+,}{\"id\":$(hp_json_str "$(backup_id "$f")"),\"host\":$(hp_json_str "$(backup_host "$f")"),\"path\":$(hp_json_str "$f"),\"ok\":$ok,\"status\":\"$( [[ $ok == true ]] && echo ok || echo failed)\",\"error\":$(hp_json_str "$reason")}"
    done
    if [[ $HP_JSON -eq 1 ]]; then
        printf '[%s]\n' "$json"
    else
        printf '\n%d checked, %d ok, %d failed\n' "$n" "$((n - bad))" "$bad"
    fi
    log_end "$((n - bad))ok/${bad}failed/0unreachable" "$((bad > 0))"
    ((bad == 0))
}

# ------------------------------------------------------------------ restore

BK_RESTORE_FILE=''
BK_RESTORE_DEST=''

_ph_backup_restore() {
    local h=$1 f=$BK_RESTORE_FILE dest=$BK_RESTORE_DEST rc
    printf 'Restoring %s to %s:%s\n' "$(backup_id "$f")" "$h" "$dest"
    if [[ ${HOST_OS[$h]} == windows ]]; then
        local tmp
        tmp="$WIN_TEMP_DIR/hostpilot-restore-$(hp_ts)-$RANDOM.tar.gz"
        remote_copy_to "$h" "$f" "$tmp"
        rc=$?
        if ((rc != 0)); then
            printf 'Upload failed (scp exit %d).\n' "$rc"
            remote_ps "$h" "Remove-Item -LiteralPath '$tmp' -Force -ErrorAction SilentlyContinue" >/dev/null 2>&1
            return "$rc"
        fi
        local q
        q=$(_ps_sq "$dest")
        remote_ps "$h" "\$ErrorActionPreference='Stop';\$rc=1;try{New-Item -ItemType Directory -Force -LiteralPath '$q'|Out-Null;& tar.exe -xzf '$tmp' -C '$q';\$rc=\$LASTEXITCODE}catch{[Console]::Error.WriteLine(\$_.Exception.Message)}finally{Remove-Item -LiteralPath '$tmp' -Force -ErrorAction SilentlyContinue};exit \$rc" \
            "PowerShell: create $dest and extract $tmp into it (tar.exe -xzf), then delete $tmp"
        rc=$?
        [[ $DRY_RUN -eq 1 ]] && return 0
    else
        local inner remote
        # shellcheck disable=SC2016 # $1 is expanded by the remote shell, not here
        inner='mkdir -p -- "$1" && tar -xzf - -C "$1"'
        remote="sh -c $(hp_shquote "$inner") hostpilot-restore $(hp_shquote "$dest")"
        [[ ${HOST_USER[$h]} != root ]] && remote="sudo -n $remote"
        if [[ $DRY_RUN -eq 1 ]]; then
            remote_raw "$h" "$remote" "$([[ ${HOST_USER[$h]} != root ]] && printf 'as root through sudo -n: ')mkdir -p $(hp_shquote "$dest") && tar -xzf - -C $(hp_shquote "$dest"), with ${f##*/} on stdin"
            return 0
        fi
        remote_raw "$h" "$remote" <"$f"
        rc=$?
    fi
    if ((rc == 0)); then
        printf 'Restore completed successfully.\n'
    else
        printf 'Restore FAILED (exit %d).\n' "$rc"
    fi
    return "$rc"
}

# backup_restore REF [TARGET_HOST] [DEST]
# Default target: the host the backup came from. Default destination: / (Linux) or C:\ (Windows).
# Restoring to a staging directory (e.g. /root/restore) is safer and recommended.
backup_restore() {
    local ref=$1 target=${2:-} dest=${3:-} f src os reason
    f=$(backup_resolve "$ref") || return 2
    src=$(backup_host "$f")
    os=$(backup_meta_get "$f" os) || os=''
    [[ -z $target ]] && target=$src
    if ! host_exists "$target"; then
        err "target host '$target' is not in the inventory (use --target HOST)"
        return 2
    fi
    if [[ -z $os ]] && host_exists "$src"; then os=${HOST_OS[$src]}; fi
    if [[ -n $os && $os != "${HOST_OS[$target]}" ]]; then
        err "backup '$(backup_id "$f")' is a $os backup; '$target' is ${HOST_OS[$target]}"
        return 2
    fi
    if [[ -z $dest ]]; then
        if [[ ${HOST_OS[$target]} == windows ]]; then dest="C:\\"; else dest=/; fi
    fi
    if [[ ${HOST_OS[$target]} == linux && ${dest:0:1} != / ]]; then
        err "destination must be an absolute path (got '$dest')"
        return 2
    fi
    if [[ ${HOST_OS[$target]} == windows ]]; then
        if [[ ! $dest =~ ^[A-Za-z]:([\\/]|$) ]]; then
            err "destination must be an absolute Windows path like C:\\restore (got '$dest')"
            return 2
        fi
        # a trailing backslash would escape the closing quote on the tar.exe command line
        while ((${#dest} > 3)) && [[ $dest == *[\\/] ]]; do dest=${dest%?}; done
        [[ ${#dest} -eq 2 ]] && dest+="\\"
        [[ ${#dest} -eq 3 ]] && dest="${dest:0:2}\\"
    fi
    if ! reason=$(backup_check_file "$f"); then
        err "backup integrity check failed: $reason"
        if [[ $HP_JSON -eq 1 ]]; then
            printf '{"id":%s,"target":%s,"destination":%s,"ok":false,"status":"failed","rc":1,"output":"","error":%s}\n' \
                "$(hp_json_str "$(backup_id "$f")")" "$(hp_json_str "$target")" "$(hp_json_str "$dest")" \
                "$(hp_json_str "backup integrity check failed: ${reason%$'\n'}")"
        fi
        return 1
    fi
    msg "Backup:      $(backup_id "$f") (from $src, $(hp_human_size "$(hp_file_size "$f")"))"
    msg "Target:      $target (${HOST_ADDR[$target]}, ${HOST_OS[$target]})"
    msg "Destination: $dest"
    local root_dest=0
    [[ $dest == / || $dest =~ ^[A-Za-z]:[\\/]?$ ]] && root_dest=1
    if ((root_dest)); then
        warn "restoring to $dest OVERWRITES files on $target with the versions from the backup."
    fi
    local crc
    hp_confirm "Restore $(backup_id "$f") to $target:$dest?"
    crc=$?
    if ((crc != 0)); then msg "Aborted, nothing was done."; return $((crc == 2 ? 2 : 1)); fi
    if ((root_dest)); then
        hp_confirm "Are you REALLY sure you want to overwrite system files on $target?"
        crc=$?
        if ((crc != 0)); then msg "Aborted, nothing was done."; return $((crc == 2 ? 2 : 1)); fi
    fi
    BK_RESTORE_FILE=$f BK_RESTORE_DEST=$dest
    ENGINE_JSON_FN=_backup_restore_json
    engine_run backup-restore "Restore" 0 _ph_backup_restore "$target"
}

# JSON for restore: ONE object, the per-host element (see runner_json) with the backup id,
# target and destination first:
#   {"id":..,"target":..,"destination":..,"host":..,"address":..,"os":..,"ok":bool,
#    "status":"ok|failed|unreachable|would_run","rc":N,"duration_ms":N,"data":null,
#    "output":"..","error":".."}
_backup_restore_json() {
    local h=${RUN_HOSTS[0]} elem
    elem=$(runner_json_host "$h")
    printf '{"id":%s,"target":%s,"destination":%s,%s\n' "$(hp_json_str "$(backup_id "$BK_RESTORE_FILE")")" \
        "$(hp_json_str "$h")" "$(hp_json_str "$BK_RESTORE_DEST")" "${elem#\{}"
}

# ------------------------------------------------------------------ delete / prune

# backup_delete REF...
backup_delete() {
    local ref f crc
    local -a files=()
    (($#)) || { err "which backup? (see 'hostpilot backup list')"; return 2; }
    for ref in "$@"; do
        f=$(backup_resolve "$ref" 1) || return 2
        files+=("$f")
    done
    msg "Backups to delete:"
    for f in "${files[@]}"; do msg "  $(backup_id "$f")"; done
    hp_confirm "Delete $(hp_plural ${#files[@]} backup) permanently?"
    crc=$?
    if ((crc != 0)); then msg "Aborted, nothing was deleted."; return $((crc == 2 ? 2 : 1)); fi
    log_begin backup-delete "$(_backup_hosts_csv "${files[@]}")" "$*"
    HP_LOG_IDS=$(_backup_ids_csv "${files[@]}")
    # JSON: [{"id":..,"host":..,"path":..,"ok":bool,"status":"deleted|would_run|failed","error":".."}]
    local json='' st e rc=0
    for f in "${files[@]}"; do
        st=deleted e=''
        if [[ $DRY_RUN -eq 1 ]]; then
            st=would_run
            [[ $HP_JSON -eq 1 ]] || printf '[dry-run] would delete %s\n' "$f"
        elif _backup_remove "$f"; then
            [[ $HP_JSON -eq 1 ]] || printf 'Deleted %s\n' "$(backup_id "$f")"
            printf 'Deleted %s\n' "$f" | log_write
        else
            st=failed e="cannot delete $f" rc=1
            err "$e"
        fi
        json+="${json:+,}{\"id\":$(hp_json_str "$(backup_id "$f")"),\"host\":$(hp_json_str "$(backup_host "$f")"),\"path\":$(hp_json_str "$f"),\"ok\":$( [[ $st == failed ]] && echo false || echo true),\"status\":\"$st\",\"error\":$(hp_json_str "$e")}"
    done
    [[ $HP_JSON -eq 1 ]] && printf '[%s]\n' "$json"
    log_end "${#files[@]}deleted" "$rc"
    return "$rc"
}

# backup_prune [HOST...]   keep BK_KEEP_OVERRIDE or BACKUP_RETENTION newest per host
backup_prune() {
    local keep=${BK_KEEP_OVERRIDE:-${CFG[BACKUP_RETENTION]}} h root crc out
    local -a hosts=("$@")
    if ! hp_is_int "$keep" || ((keep < 1)); then
        err "nothing to prune: retention is ${keep} (unlimited). Use --keep N."
        return 2
    fi
    root=$(backup_root)
    if ((${#hosts[@]} == 0)) && [[ -d $root ]]; then
        local d
        for d in "$root"/*/; do
            [[ -d $d ]] || continue
            d=${d%/}
            hosts+=("${d##*/}")
        done
        ((${#hosts[@]})) && mapfile -t hosts < <(printf '%s\n' "${hosts[@]}" | LC_ALL=C sort)
    fi
    # only hosts that have more backups than we keep
    local -a todo=()
    local nb
    for h in "${hosts[@]}"; do
        nb=$(backup_files "$h" | wc -l)
        ((nb > keep)) && todo+=("$h")
    done
    if ((${#todo[@]} == 0)); then
        msg "No backups to prune (nothing beyond the newest $keep per host)."
        [[ $HP_JSON -eq 1 ]] && printf '[]\n'
        return 0
    fi
    hosts=("${todo[@]}")
    if [[ $DRY_RUN -ne 1 ]]; then
        hp_confirm "Delete all but the newest $(hp_plural "$keep" backup) of: ${hosts[*]}?"
        crc=$?
        if ((crc != 0)); then msg "Aborted, nothing was deleted."; return $((crc == 2 ? 2 : 1)); fi
    fi
    log_begin backup-prune "$(hp_join , "${hosts[@]}")" "keep=$keep"
    # JSON: [{"host":..,"keep":N,"removed":[ids],"ok":true,"status":"ok|would_run"}]
    local json='' line removed
    for h in "${hosts[@]}"; do
        out=$(_backup_retention "$h" "$keep")
        if [[ -n $out ]]; then
            [[ $HP_JSON -eq 1 ]] || printf '%s\n' "$out"
            printf '%s\n' "$out" | log_write
        fi
        removed=''
        while IFS= read -r line; do
            [[ -n $line ]] && removed+="${removed:+,}$(hp_json_str "${line##* }")"
        done <<<"$out"
        json+="${json:+,}{\"host\":$(hp_json_str "$h"),\"keep\":$keep,\"removed\":[$removed],\"ok\":true,\"status\":\"$( [[ $DRY_RUN -eq 1 ]] && echo would_run || echo ok)\"}"
    done
    [[ $HP_JSON -eq 1 ]] && printf '[%s]\n' "$json"
    log_end "pruned" 0
    if [[ $DRY_RUN -eq 1 ]]; then
        msg "[dry-run] nothing was deleted (would keep $keep per host)."
    else
        msg "Prune done (keeping $keep per host)."
    fi
    return 0
}
