#!/usr/bin/env bash
# hostpilot remote agent - memory usage (Linux)
#
# Usage:   bash -s -- [--json] < memory.sh
# Output:  aligned "Key: value" lines, or one JSON object with --json:
#          {"total_mb":..,"used_mb":..,"available_mb":..,"used_percent":..,
#           "swap_total_mb":..,"swap_used_mb":..,"swap_used_percent":..}
# "used" = MemTotal - MemAvailable (what applications really consume;
# page cache that the kernel can reclaim is counted as available).
set -u
export LC_ALL=C

JSON=0
for arg in "$@"; do
    case "$arg" in
        --json) JSON=1 ;;
        -h|--help) echo "usage: memory.sh [--json]"; exit 0 ;;
        *) echo "memory.sh: unknown argument: $arg" >&2; exit 1 ;;
    esac
done

kv() { printf '%-15s %s\n' "$1:" "$2"; }

# human MB -> "1.5 GB" / "512 MB"
hsize() { awk -v m="$1" 'BEGIN { if (m >= 1024) printf "%.1f GB", m / 1024; else printf "%d MB", m }'; }

if [ ! -r /proc/meminfo ]; then
    echo "memory.sh: /proc/meminfo is not readable" >&2
    exit 1
fi

# Older kernels (< 3.14) have no MemAvailable: approximate it.
read -r total_mb avail_mb used_mb used_pct swap_total_mb swap_used_mb swap_pct < <(
    awk '
        { v[$1] = $2 }
        END {
            total = v["MemTotal:"]
            if ("MemAvailable:" in v) avail = v["MemAvailable:"]
            else avail = v["MemFree:"] + v["Buffers:"] + v["Cached:"]
            used = total - avail
            st = v["SwapTotal:"]; su = st - v["SwapFree:"]
            printf "%d %d %d %.1f %d %d %.1f\n", total / 1024, avail / 1024, used / 1024,
                (total > 0 ? 100 * used / total : 0), st / 1024, su / 1024, (st > 0 ? 100 * su / st : 0)
        }' /proc/meminfo
)

if [ "$JSON" -eq 1 ]; then
    printf '{"total_mb":%s,"used_mb":%s,"available_mb":%s,"used_percent":%s,"swap_total_mb":%s,"swap_used_mb":%s,"swap_used_percent":%s}\n' \
        "$total_mb" "$used_mb" "$avail_mb" "$used_pct" "$swap_total_mb" "$swap_used_mb" "$swap_pct"
else
    kv "Total" "$(hsize "$total_mb")"
    kv "Used" "$(hsize "$used_mb") (${used_pct}%)"
    kv "Available" "$(hsize "$avail_mb")"
    if [ "$swap_total_mb" -gt 0 ]; then
        kv "Swap total" "$(hsize "$swap_total_mb")"
        kv "Swap used" "$(hsize "$swap_used_mb") (${swap_pct}%)"
    else
        kv "Swap" "none"
    fi
fi
exit 0
