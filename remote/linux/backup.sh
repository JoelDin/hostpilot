#!/usr/bin/env bash
# hostpilot remote agent - streaming backup (Linux)
#
# Usage:   bash -s -- [--lvm auto|yes|no] [--snap-size 1G] -- PATH... < backup.sh > archive.tar.gz
#
#   --lvm auto   (default) use an LVM snapshot when every path lives on an LVM logical
#                volume with enough free space in its volume group; otherwise fall back
#                to a plain tar of the live filesystem (with a warning)
#   --lvm yes    require a consistent LVM snapshot; fail if it is not possible
#   --lvm no     plain tar of the live filesystem
#   --snap-size  copy-on-write space reserved for each (thick) snapshot, e.g. 512M, 1G
#
# The gzip-compressed tar archive is written to STDOUT (no temporary file on the host).
# Every message goes to STDERR; the last STDERR line is HOSTPILOT_METHOD=lvm|tar on success.
# Paths are stored relative to "/" (etc/..., home/...), so they can be extracted with
# "tar -xzf ARCHIVE -C /" or into a staging directory.
# Missing paths are skipped with a warning. GNU tar exit code 1 ("file changed as we read
# it") is reported as a warning. Snapshots and mounts are always cleaned up.
# Exit codes: 0 ok, 1 failure (nothing archived / snapshot required but impossible / tar error).
set -u
export LC_ALL=C

# fd 3 = archive stream; anything else that would go to stdout goes to stderr instead.
exec 3>&1 1>&2
# Survive a dropped SSH connection long enough to clean up (EPIPE instead of SIGPIPE).
trap '' PIPE

log()  { echo "hostpilot-backup: $*" >&2; }
warn() { echo "hostpilot-backup: WARNING: $*" >&2; }

LVM_MODE=auto
SNAP_SIZE=1G
REQ_PATHS=()
while [ "$#" -gt 0 ]; do
    case "$1" in
        --lvm)
            [ "$#" -ge 2 ] || { log "ERROR: --lvm needs a value"; exit 1; }
            LVM_MODE=$2; shift 2 ;;
        --lvm=*) LVM_MODE=${1#--lvm=}; shift ;;
        --snap-size)
            [ "$#" -ge 2 ] || { log "ERROR: --snap-size needs a value"; exit 1; }
            SNAP_SIZE=$2; shift 2 ;;
        --snap-size=*) SNAP_SIZE=${1#--snap-size=}; shift ;;
        -h|--help)
            echo "usage: backup.sh [--lvm auto|yes|no] [--snap-size 1G] -- PATH... > archive.tar.gz" >&2
            exit 0 ;;
        --) shift; REQ_PATHS+=("$@"); break ;;
        -*) log "ERROR: unknown option: $1"; exit 1 ;;
        *) REQ_PATHS+=("$1"); shift ;;
    esac
done

case "$LVM_MODE" in auto|yes|no) ;; *) log "ERROR: --lvm must be auto, yes or no (got '$LVM_MODE')"; exit 1 ;; esac
if ! [[ $SNAP_SIZE =~ ^[0-9]+[KkMmGgTt]?$ ]]; then
    log "ERROR: invalid --snap-size '$SNAP_SIZE' (examples: 512M, 1G)"
    exit 1
fi
if [ "${#REQ_PATHS[@]}" -eq 0 ]; then
    log "ERROR: no paths given"
    exit 1
fi
if [ -t 3 ]; then
    log "ERROR: refusing to write a binary archive to a terminal; redirect stdout to a file"
    exit 1
fi
if ! command -v tar >/dev/null 2>&1; then
    log "ERROR: 'tar' is not installed"
    exit 1
fi

# ------------------------------------------------------------------ path validation
PATHS=()
declare -A SEEN=()
for p in "${REQ_PATHS[@]}"; do
    if [[ $p != /* ]]; then
        warn "skipping '$p': not an absolute path"
        continue
    fi
    # normalise: collapse repeated slashes, drop trailing slash
    while [[ $p == *//* ]]; do p=${p//\/\//\/}; done
    [ "$p" != / ] && p=${p%/}
    if [ "$p" = / ]; then
        warn "skipping '/': archiving the whole root filesystem is not supported, list directories instead"
        continue
    fi
    if [[ /$p/ == */../* || /$p/ == */./* ]]; then
        warn "skipping '$p': '.' and '..' components are not allowed"
        continue
    fi
    if [ ! -e "$p" ] && [ ! -L "$p" ]; then
        warn "skipping '$p': no such file or directory"
        continue
    fi
    [ -n "${SEEN[$p]:-}" ] && continue
    SEEN[$p]=1
    PATHS+=("$p")
done
if [ "${#PATHS[@]}" -eq 0 ]; then
    log "ERROR: none of the requested paths exist (or are valid) on $(uname -n); nothing to back up"
    exit 1
fi

# ------------------------------------------------------------------ LVM snapshot handling
SNAPROOT=""
SNAPS=()      # vg/lv of created snapshots
MOUNTED=()    # mount points, in mount order
CLEANED=0

cleanup() {
    [ "$CLEANED" -eq 1 ] && return 0
    CLEANED=1
    local i mp s
    for ((i = ${#MOUNTED[@]} - 1; i >= 0; i--)); do
        mp=${MOUNTED[i]}
        umount "$mp" 2>/dev/null || umount -l "$mp" 2>/dev/null || warn "could not unmount $mp"
    done
    for s in "${SNAPS[@]}"; do
        if lvremove -f "$s" >/dev/null 2>&1; then
            log "removed snapshot $s"
        else
            warn "could not remove snapshot $s - remove it manually with: lvremove -f $s"
        fi
    done
    if [ -n "$SNAPROOT" ] && [ -d "$SNAPROOT" ]; then
        # only empty directories are removed, never data
        find "$SNAPROOT" -depth -type d -empty -delete 2>/dev/null
    fi
    return 0
}
trap cleanup EXIT
trap 'log "interrupted"; exit 130' INT TERM HUP

to_bytes() {
    awk -v s="$1" 'BEGIN {
        n = s + 0; u = toupper(substr(s, length(s)))
        m = (u == "K") ? 1024 : (u == "M") ? 1048576 : (u == "G") ? 1073741824 : (u == "T") ? 1099511627776 : 1048576
        printf "%.0f\n", n * m }'
}

SKIP_FS_RE='^(tmpfs|devtmpfs|overlay|overlayfs|aufs|squashfs|efivarfs|proc|sysfs|devpts|cgroup|cgroup2|mqueue|ramfs|nsfs|autofs|tracefs|debugfs|securityfs|pstore|bpf|configfs|fusectl|hugetlbfs|binfmt_misc|rpc_pipefs|nfsd|selinuxfs|shm)$'

LVM_ERR=""
# Creates snapshots of every filesystem that holds (or is nested under) a requested path
# and mounts them read-only under $SNAPROOT mirroring the real layout. Returns 1 with
# LVM_ERR set when that is not possible (nothing is left behind in that case).
setup_lvm() {
    local c p dev fstype mnt line
    [ "$(id -u)" -eq 0 ] || { LVM_ERR="not running as root"; return 1; }
    for c in lvs vgs lvcreate lvremove mount umount df; do
        command -v "$c" >/dev/null 2>&1 || { LVM_ERR="'$c' not found (LVM tools not installed)"; return 1; }
    done

    # mount point -> "device fstype"
    declare -A MNT_DEV=() MNT_FS=()
    for p in "${PATHS[@]}"; do
        line=$(df -P -T "$p" 2>/dev/null | tail -n 1)
        read -r dev fstype _ _ _ _ mnt <<< "$line"
        [ -n "${mnt:-}" ] || { LVM_ERR="cannot determine the filesystem of $p"; return 1; }
        MNT_DEV[$mnt]=$dev; MNT_FS[$mnt]=$fstype
        # filesystems mounted below the path are part of the backup too
        while read -r dev fstype _ _ _ _ mnt; do
            [ -n "${mnt:-}" ] || continue
            [[ $fstype =~ $SKIP_FS_RE ]] && continue
            [ -d "$mnt" ] || continue       # bind-mounted single files
            if [[ $mnt == "$p"/* ]]; then MNT_DEV[$mnt]=$dev; MNT_FS[$mnt]=$fstype; fi
        done < <(df -P -T 2>/dev/null | tail -n +2)
    done

    # Validate every filesystem before touching anything.
    declare -A NEED=() LV_OF=() THIN=()
    local vg lv attr free want
    want=$(to_bytes "$SNAP_SIZE")
    for mnt in "${!MNT_DEV[@]}"; do
        dev=${MNT_DEV[$mnt]}
        case "${MNT_FS[$mnt]}" in
            ext2|ext3|ext4|xfs) ;;
            *) LVM_ERR="$mnt is ${MNT_FS[$mnt]}; snapshots are supported for ext2/3/4 and xfs only"; return 1 ;;
        esac
        line=$(lvs --noheadings -o vg_name,lv_name,lv_attr "$dev" 2>/dev/null | head -n 1)
        read -r vg lv attr <<< "$line"
        if [ -z "${vg:-}" ] || [ -z "${lv:-}" ]; then
            LVM_ERR="$dev (mounted on $mnt) is not an LVM logical volume"
            return 1
        fi
        LV_OF[$mnt]="$vg/$lv"
        if [ "${attr:0:1}" = V ]; then
            THIN[$mnt]=1
        else
            NEED[$vg]=$(( ${NEED[$vg]:-0} + want ))
        fi
    done
    for vg in "${!NEED[@]}"; do
        free=$(vgs --noheadings --nosuffix --units b -o vg_free "$vg" 2>/dev/null | tr -d ' ')
        free=${free%%.*}
        if ! [[ $free =~ ^[0-9]+$ ]] || [ "$free" -lt "${NEED[$vg]}" ]; then
            LVM_ERR="volume group $vg has $(( ${free:-0} / 1048576 )) MiB free, $(( NEED[$vg] / 1048576 )) MiB needed for snapshots (--snap-size $SNAP_SIZE)"
            return 1
        fi
    done

    SNAPROOT=$(mktemp -d /tmp/hostpilot-snap.XXXXXX) || { LVM_ERR="mktemp failed"; return 1; }
    local i=0 snap mp opts
    # parents before children: sort mount points by length
    while read -r mnt; do
        [ -n "$mnt" ] || continue
        i=$((i + 1))
        vg=${LV_OF[$mnt]%%/*}
        snap="hostpilot_snap_$$_$i"
        if [ -n "${THIN[$mnt]:-}" ]; then
            lvcreate -q -s -kn -n "$snap" "${LV_OF[$mnt]}" >/dev/null 2>&1 \
                || { LVM_ERR="lvcreate (thin snapshot of ${LV_OF[$mnt]}) failed"; return 1; }
        else
            lvcreate -q -s -L "$SNAP_SIZE" -n "$snap" "${LV_OF[$mnt]}" >/dev/null 2>&1 \
                || { LVM_ERR="lvcreate -s -L $SNAP_SIZE ${LV_OF[$mnt]} failed"; return 1; }
        fi
        SNAPS+=("$vg/$snap")
        log "created snapshot $vg/$snap of ${LV_OF[$mnt]} ($mnt)"
        if [ "$mnt" = / ]; then mp=$SNAPROOT; else mp=$SNAPROOT$mnt; fi
        mkdir -p "$mp" 2>/dev/null || { LVM_ERR="cannot create mount point $mp"; return 1; }
        opts=ro
        [ "${MNT_FS[$mnt]}" = xfs ] && opts=ro,nouuid
        if ! mount -o "$opts" "/dev/$vg/$snap" "$mp" 2>/dev/null; then
            case "${MNT_FS[$mnt]}" in
                xfs) opts=ro,nouuid,norecovery ;;
                *)   opts=ro,noload ;;
            esac
            mount -o "$opts" "/dev/$vg/$snap" "$mp" 2>/dev/null \
                || { LVM_ERR="cannot mount snapshot /dev/$vg/$snap"; return 1; }
        fi
        MOUNTED+=("$mp")
    done < <(for mnt in "${!MNT_DEV[@]}"; do printf '%d %s\n' "${#mnt}" "$mnt"; done | sort -n | cut -d' ' -f2-)
    return 0
}

METHOD=tar
BASE=/
if [ "$LVM_MODE" != no ]; then
    if setup_lvm; then
        METHOD=lvm
        BASE=$SNAPROOT
        log "archiving from read-only LVM snapshot(s)"
    else
        # undo anything that was partially created
        cleanup
        CLEANED=0; SNAPS=(); MOUNTED=(); SNAPROOT=""
        if [ "$LVM_MODE" = yes ]; then
            log "ERROR: LVM snapshot required (--lvm yes) but not possible: $LVM_ERR"
            exit 1
        fi
        warn "LVM snapshot not possible ($LVM_ERR); falling back to a plain tar of the live filesystem"
    fi
fi

# ------------------------------------------------------------------ archive
RELS=()
for p in "${PATHS[@]}"; do RELS+=("${p#/}"); done

TAR_OPTS=(--create --file=- --directory="$BASE" --warning=no-file-ignored)
if command -v pigz >/dev/null 2>&1; then
    TAR_OPTS+=(--use-compress-program=pigz)
else
    TAR_OPTS+=(--gzip)
fi

log "archiving ${#PATHS[@]} path(s) with method '$METHOD': ${PATHS[*]}"
tar "${TAR_OPTS[@]}" -- "${RELS[@]}" >&3
rc=$?
exec 3>&-

cleanup
case "$rc" in
    0) log "archive completed" ;;
    1) warn "some files changed while they were being archived (tar exit 1); the archive is usable" ;;
    *) log "ERROR: tar failed with exit code $rc"
       exit 1 ;;
esac
echo "HOSTPILOT_METHOD=$METHOD" >&2
exit 0
