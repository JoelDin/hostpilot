#!/usr/bin/env bash
# hostpilot remote agent - filesystem usage (Linux)
#
# Usage:   bash -s -- [--json] < disk.sh
# Output:  an aligned table, or one JSON object with --json:
#          {"filesystems":[{"mount":"/","fs":"ext4","device":"/dev/sda1","size_gb":..,
#            "used_gb":..,"avail_gb":..,"used_percent":..}, ...]}
# Pseudo / virtual filesystems (tmpfs, overlay, squashfs, ...) are skipped,
# except "/" which is always reported (in containers it is often an overlay).
set -u
export LC_ALL=C

JSON=0
for arg in "$@"; do
    case "$arg" in
        --json) JSON=1 ;;
        -h|--help) echo "usage: disk.sh [--json]"; exit 0 ;;
        *) echo "disk.sh: unknown argument: $arg" >&2; exit 1 ;;
    esac
done

json_str() {
    local s=$1 out='' c i
    s=${s//\\/\\\\}
    s=${s//\"/\\\"}
    s=${s//$'\n'/\\n}
    s=${s//$'\r'/\\r}
    s=${s//$'\t'/\\t}
    if [[ $s == *[[:cntrl:]]* ]]; then
        for ((i = 0; i < ${#s}; i++)); do
            c=${s:i:1}
            if [[ $c == [[:cntrl:]] ]]; then printf -v c '\\u%04x' "'$c"; fi
            out+=$c
        done
        s=$out
    fi
    printf '"%s"' "$s"
}

SKIP_FS_RE='^(tmpfs|devtmpfs|overlay|overlayfs|aufs|squashfs|efivarfs|proc|sysfs|devpts|cgroup|cgroup2|mqueue|ramfs|nsfs|autofs|tracefs|debugfs|securityfs|pstore|bpf|configfs|fusectl|hugetlbfs|binfmt_misc|rpc_pipefs|nfsd|selinuxfs|shm|zram|iso9660|fuse\.lxcfs|fuse\.gvfsd-fuse|fuse\.portal|fuse\.snapfuse)$'

if ! command -v df >/dev/null 2>&1; then
    echo "disk.sh: 'df' not found" >&2
    exit 1
fi

mounts=() types=() devs=() sizes=() useds=() avails=() pcts=()
declare -A seen=()
while read -r dev fstype size used avail _cap mnt; do
    [ -n "${mnt:-}" ] || continue
    if [ "$mnt" != / ]; then
        [[ $fstype =~ $SKIP_FS_RE ]] && continue
        [ -d "$mnt" ] || continue          # bind-mounted files (/etc/hosts in containers)
    fi
    [ -n "${seen[$mnt]:-}" ] && continue
    seen[$mnt]=1
    [[ $size =~ ^[0-9]+$ && $used =~ ^[0-9]+$ && $avail =~ ^[0-9]+$ ]] || continue
    mounts+=("$mnt"); types+=("$fstype"); devs+=("$dev")
    read -r s u a p < <(awk -v s="$size" -v u="$used" -v a="$avail" 'BEGIN {
        g = 1048576
        printf "%.2f %.2f %.2f %.1f\n", s / g, u / g, a / g, (u + a > 0 ? 100 * u / (u + a) : 0) }')
    sizes+=("$s"); useds+=("$u"); avails+=("$a"); pcts+=("$p")
done < <(df -P -T -k 2>/dev/null | tail -n +2)

if [ "${#mounts[@]}" -eq 0 ]; then
    echo "disk.sh: no filesystems found" >&2
    exit 1
fi

if [ "$JSON" -eq 1 ]; then
    out='{"filesystems":['
    for i in "${!mounts[@]}"; do
        [ "$i" -gt 0 ] && out+=','
        out+="{\"mount\":$(json_str "${mounts[i]}"),\"fs\":$(json_str "${types[i]}"),\"device\":$(json_str "${devs[i]}")"
        out+=",\"size_gb\":${sizes[i]},\"used_gb\":${useds[i]},\"avail_gb\":${avails[i]},\"used_percent\":${pcts[i]}}"
    done
    printf '%s]}\n' "$out"
else
    w=5
    for m in "${mounts[@]}"; do [ "${#m}" -gt "$w" ] && w=${#m}; done
    printf "%-${w}s  %-8s %10s %10s %10s %6s\n" "Mount" "Type" "Size" "Used" "Avail" "Use%"
    for i in "${!mounts[@]}"; do
        printf "%-${w}s  %-8s %7s GB %7s GB %7s GB %5s%%\n" "${mounts[i]}" "${types[i]}" \
            "${sizes[i]}" "${useds[i]}" "${avails[i]}" "${pcts[i]}"
    done
fi
exit 0
