#!/usr/bin/env bash
# hostpilot remote agent - one-shot health summary (Linux)
#
# Usage:   bash -s -- [--json] < health.sh
# Output:  aligned "Key: value" lines, or one JSON object with --json:
#          {"hostname":..,"os":..,"status":"ok|warning","warnings":[..],"cpu_percent":..,
#           "mem_percent":..,"disk_percent":..,"disk_mount":..,"load_1":..,"uptime_seconds":..,
#           "uptime":..,"reboot_required":true|false,"reboot_reason":..,
#           "failed_services":N|null,"failed_units":[..]}
# failed_services is null when the host does not run systemd.
set -u
export LC_ALL=C

# Thresholds (percent) above which the host is reported as "warning".
WARN_CPU=90
WARN_MEM=90
WARN_DISK=90

JSON=0
for arg in "$@"; do
    case "$arg" in
        --json) JSON=1 ;;
        -h|--help) echo "usage: health.sh [--json]"; exit 0 ;;
        *) echo "health.sh: unknown argument: $arg" >&2; exit 1 ;;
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

kv() { printf '%-16s %s\n' "$1:" "$2"; }

fmt_uptime() {
    local s=$1 d h m
    d=$((s / 86400)); h=$((s % 86400 / 3600)); m=$((s % 3600 / 60))
    if [ "$d" -gt 0 ]; then printf '%dd %dh %dm' "$d" "$h" "$m"
    elif [ "$h" -gt 0 ]; then printf '%dh %dm' "$h" "$m"
    else printf '%dm' "$m"; fi
}

cpu_sample() {
    awk '/^cpu / {
        t = 0
        for (i = 2; i <= 9 && i <= NF; i++) t += $i
        idle = $5 + (NF >= 6 ? $6 : 0)
        printf "%.0f %.0f\n", t, idle
        exit
    }' /proc/stat
}

# Sets REBOOT (true/false) and REBOOT_REASON.
detect_reboot_required() {
    REBOOT=false
    REBOOT_REASON=""
    if [ -f /var/run/reboot-required ] || [ -f /run/reboot-required ]; then
        REBOOT=true
        REBOOT_REASON="/var/run/reboot-required exists"
        if [ -r /var/run/reboot-required.pkgs ]; then
            REBOOT_REASON+=" ($(sort -u /var/run/reboot-required.pkgs | head -n 5 | tr '\n' ' ' | sed 's/ $//'))"
        fi
        return
    fi
    if [ -f /var/run/reboot-needed ] || [ -f /run/reboot-needed ]; then   # SUSE
        REBOOT=true
        REBOOT_REASON="/run/reboot-needed exists"
        return
    fi
    local out="" kern newest=""
    if command -v needs-restarting >/dev/null 2>&1; then
        out=$(timeout 30 needs-restarting -r 2>&1)
    elif command -v dnf >/dev/null 2>&1; then
        out=$(timeout 30 dnf -q --disablerepo='*' needs-restarting -r 2>&1)
    fi
    if printf '%s' "$out" | grep -qi 'reboot is required'; then
        REBOOT=true
        REBOOT_REASON="core libraries or kernel updated since boot (needs-restarting -r)"
        return
    fi
    printf '%s' "$out" | grep -qi 'reboot should not be necessary' && return
    # needs-restarting unavailable: compare the running kernel with the newest installed one
    if command -v rpm >/dev/null 2>&1; then
        for kern in kernel-core kernel; do
            rpm -q "$kern" >/dev/null 2>&1 || continue
            newest=$(rpm -q --last "$kern" 2>/dev/null | awk 'NR == 1 { print $1 }')
            [ -n "$newest" ] && break
            newest=""
        done
        newest=${newest#kernel-core-}
        newest=${newest#kernel-}
        if [ -n "$newest" ] && [ "$newest" != "$(uname -r)" ]; then
            REBOOT=true
            REBOOT_REASON="newer kernel installed ($newest, running $(uname -r))"
        fi
    fi
}

hostname=$(cat /proc/sys/kernel/hostname 2>/dev/null || uname -n)
os=$(awk -F= '$1 == "PRETTY_NAME" { v = $0; sub(/^[^=]*=/, "", v); gsub(/^["'\'']|["'\'']$/, "", v); print v; exit }' /etc/os-release 2>/dev/null)
[ -n "$os" ] || os=$(uname -s)

# --- CPU (1 second sample) ---
read -r t1 i1 < <(cpu_sample)
sleep 1
read -r t2 i2 < <(cpu_sample)
cpu=$(awk -v t="$((t2 - t1))" -v i="$((i2 - i1))" \
    'BEGIN { if (t <= 0) printf "0.0"; else { u = 100 * (t - i) / t; if (u < 0) u = 0; printf "%.1f", u } }')
load_1=$(awk '{ print $1 }' /proc/loadavg 2>/dev/null)
load_1=${load_1:-null}

# --- Memory ---
mem=$(awk '{ v[$1] = $2 } END {
    t = v["MemTotal:"]; a = ("MemAvailable:" in v) ? v["MemAvailable:"] : v["MemFree:"] + v["Buffers:"] + v["Cached:"]
    printf "%.1f", (t > 0 ? 100 * (t - a) / t : 0) }' /proc/meminfo)

# --- Worst filesystem ---
SKIP_FS_RE='^(tmpfs|devtmpfs|overlay|overlayfs|aufs|squashfs|efivarfs|proc|sysfs|devpts|cgroup|cgroup2|mqueue|ramfs|nsfs|autofs|tracefs|debugfs|securityfs|pstore|bpf|configfs|fusectl|hugetlbfs|binfmt_misc|rpc_pipefs|nfsd|selinuxfs|shm|zram|iso9660|fuse\.lxcfs|fuse\.gvfsd-fuse|fuse\.portal|fuse\.snapfuse)$'
disk=0.0
disk_mount=/
while read -r _dev fstype _size used avail _cap mnt; do
    [ -n "${mnt:-}" ] || continue
    if [ "$mnt" != / ]; then
        [[ $fstype =~ $SKIP_FS_RE ]] && continue
        [ -d "$mnt" ] || continue
    fi
    [[ $used =~ ^[0-9]+$ && $avail =~ ^[0-9]+$ ]] || continue
    p=$(awk -v u="$used" -v a="$avail" 'BEGIN { printf "%.1f", (u + a > 0 ? 100 * u / (u + a) : 0) }')
    if awk -v a="$p" -v b="$disk" 'BEGIN { exit !(a > b) }'; then
        disk=$p
        disk_mount=$mnt
    fi
done < <(df -P -T -k 2>/dev/null | tail -n +2)

# --- Uptime ---
up=$(awk '{ printf "%d", $1 }' /proc/uptime 2>/dev/null)
up=${up:-0}

# --- Pending reboot ---
detect_reboot_required

# --- Failed services ---
failed=null
failed_units=()
if [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1; then
    while read -r unit _; do
        [ -n "$unit" ] && failed_units+=("$unit")
    done < <(systemctl list-units --state=failed --no-legend --plain --no-pager 2>/dev/null | sed 's/^[^[:alnum:]@_.-]*//')
    failed=${#failed_units[@]}
fi

# --- Overall status ---
warnings=()
awk -v a="$cpu" -v b="$WARN_CPU" 'BEGIN { exit !(a >= b) }' && warnings+=("cpu ${cpu}%")
awk -v a="$mem" -v b="$WARN_MEM" 'BEGIN { exit !(a >= b) }' && warnings+=("memory ${mem}%")
awk -v a="$disk" -v b="$WARN_DISK" 'BEGIN { exit !(a >= b) }' && warnings+=("disk ${disk}% on ${disk_mount}")
[ "$REBOOT" = true ] && warnings+=("reboot required")
[ "$failed" != null ] && [ "$failed" -gt 0 ] && warnings+=("$failed failed service(s)")
status=ok
[ "${#warnings[@]}" -gt 0 ] && status=warning

if [ "$JSON" -eq 1 ]; then
    wl=""; for w in "${warnings[@]}"; do wl+="${wl:+,}$(json_str "$w")"; done
    fl=""; for u in "${failed_units[@]}"; do fl+="${fl:+,}$(json_str "$u")"; done
    printf '{"hostname":%s,"os":%s,"status":"%s","warnings":[%s],"cpu_percent":%s,"mem_percent":%s,"disk_percent":%s,"disk_mount":%s,"load_1":%s,"uptime_seconds":%s,"uptime":%s,"reboot_required":%s,"reboot_reason":%s,"failed_services":%s,"failed_units":[%s]}\n' \
        "$(json_str "$hostname")" "$(json_str "$os")" "$status" "$wl" "$cpu" "$mem" "$disk" \
        "$(json_str "$disk_mount")" "$load_1" "$up" "$(json_str "$(fmt_uptime "$up")")" \
        "$REBOOT" "$(json_str "$REBOOT_REASON")" "$failed" "$fl"
else
    kv "Hostname" "$hostname"
    kv "OS" "$os"
    if [ "$status" = ok ]; then
        kv "Status" "OK"
    else
        kv "Status" "WARNING ($(IFS=';'; printf '%s' "${warnings[*]}" | sed 's/;/, /g'))"
    fi
    kv "CPU" "${cpu}% (load ${load_1})"
    kv "Memory" "${mem}%"
    kv "Disk (worst)" "${disk}% on ${disk_mount}"
    kv "Uptime" "$(fmt_uptime "$up")"
    if [ "$REBOOT" = true ]; then
        kv "Reboot required" "yes - $REBOOT_REASON"
    else
        kv "Reboot required" "no"
    fi
    if [ "$failed" = null ]; then
        kv "Failed services" "n/a (no systemd)"
    elif [ "$failed" -gt 0 ]; then
        kv "Failed services" "$failed (${failed_units[*]})"
    else
        kv "Failed services" "0"
    fi
fi
exit 0
