#!/usr/bin/env bash
# hostpilot remote agent - system information (Linux)
#
# Usage:   bash -s -- [--json] < sysinfo.sh
# Output:  aligned "Key: value" lines, or one JSON object with --json:
#          {"hostname":..,"os":..,"kernel":..,"arch":..,"virtualization":..,"uptime_seconds":..,
#           "uptime":..,"last_boot":..,"cpu_model":..,"cores":..,"memory_mb":..,"ip_addresses":[..]}
set -u
export LC_ALL=C

JSON=0
for arg in "$@"; do
    case "$arg" in
        --json) JSON=1 ;;
        -h|--help) echo "usage: sysinfo.sh [--json]"; exit 0 ;;
        *) echo "sysinfo.sh: unknown argument: $arg" >&2; exit 1 ;;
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

kv() { printf '%-15s %s\n' "$1:" "$2"; }

fmt_uptime() {
    local s=$1 d h m
    d=$((s / 86400)); h=$((s % 86400 / 3600)); m=$((s % 3600 / 60))
    if [ "$d" -gt 0 ]; then printf '%dd %dh %dm' "$d" "$h" "$m"
    elif [ "$h" -gt 0 ]; then printf '%dh %dm' "$h" "$m"
    else printf '%dm' "$m"; fi
}

hostname=$(cat /proc/sys/kernel/hostname 2>/dev/null || hostname 2>/dev/null || uname -n)

os=""
for f in /etc/os-release /usr/lib/os-release; do
    if [ -r "$f" ]; then
        os=$(awk -F= '$1 == "PRETTY_NAME" { v = $0; sub(/^[^=]*=/, "", v); gsub(/^["'\'']|["'\'']$/, "", v); print v; exit }' "$f")
        break
    fi
done
[ -n "$os" ] || os="$(uname -s) (unknown distribution)"

kernel=$(uname -r)
arch=$(uname -m)

virt=""
if command -v systemd-detect-virt >/dev/null 2>&1; then
    virt=$(systemd-detect-virt 2>/dev/null)
fi
if [ -z "$virt" ] || [ "$virt" = none ]; then
    if [ -f /.dockerenv ]; then virt=docker
    elif [ -f /run/.containerenv ]; then virt=podman
    elif grep -qw hypervisor /proc/cpuinfo 2>/dev/null; then virt=vm
    else virt=${virt:-none}; fi
fi

up=$(awk '{ printf "%d", $1 }' /proc/uptime 2>/dev/null)
up=${up:-0}
btime=$(awk '/^btime/ { print $2; exit }' /proc/stat 2>/dev/null)
[ -n "$btime" ] || btime=$(( $(date +%s) - up ))
last_boot=$(date -d "@$btime" '+%Y-%m-%d %H:%M:%S %Z' 2>/dev/null || echo unknown)

cpu_model=$(awk -F': *' '/^(model name|Hardware|Processor|cpu model)[[:space:]]*:/ { print $2; exit }' /proc/cpuinfo 2>/dev/null)
cpu_model=$(printf '%s' "${cpu_model:-unknown}" | tr -s ' \t' ' ')
cores=$(nproc 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null || echo 0)
mem_mb=$(awk '/^MemTotal:/ { printf "%d", $2 / 1024 }' /proc/meminfo 2>/dev/null)
mem_mb=${mem_mb:-0}

# Global IP addresses (v4 + v6), several fallbacks for minimal systems.
ips=()
if command -v ip >/dev/null 2>&1; then
    while read -r addr; do ips+=("${addr%/*}"); done < <(ip -o addr show scope global 2>/dev/null | awk '{ print $4 }')
fi
if [ "${#ips[@]}" -eq 0 ] && command -v hostname >/dev/null 2>&1; then
    for addr in $(hostname -I 2>/dev/null); do ips+=("$addr"); done
fi
if [ "${#ips[@]}" -eq 0 ] && [ -r /proc/net/fib_trie ]; then
    while read -r addr; do ips+=("$addr"); done < <(
        awk '/32 host LOCAL/ { print prev } { prev = $2 }' /proc/net/fib_trie | grep -v '^127\.' | sort -u)
fi

if [ "$JSON" -eq 1 ]; then
    iplist=""
    for addr in "${ips[@]}"; do iplist+="${iplist:+,}$(json_str "$addr")"; done
    printf '{"hostname":%s,"os":%s,"kernel":%s,"arch":%s,"virtualization":%s,"uptime_seconds":%s,"uptime":%s,"last_boot":%s,"cpu_model":%s,"cores":%s,"memory_mb":%s,"ip_addresses":[%s]}\n' \
        "$(json_str "$hostname")" "$(json_str "$os")" "$(json_str "$kernel")" "$(json_str "$arch")" \
        "$(json_str "$virt")" "$up" "$(json_str "$(fmt_uptime "$up")")" "$(json_str "$last_boot")" \
        "$(json_str "$cpu_model")" "$cores" "$mem_mb" "$iplist"
else
    kv "Hostname" "$hostname"
    kv "OS" "$os"
    kv "Kernel" "$kernel ($arch)"
    kv "Virtualization" "$virt"
    kv "Uptime" "$(fmt_uptime "$up")"
    kv "Last boot" "$last_boot"
    kv "CPU" "$cpu_model ($cores cores)"
    kv "Memory" "$mem_mb MB"
    if [ "${#ips[@]}" -gt 0 ]; then
        kv "IP addresses" "${ips[*]}"
    else
        kv "IP addresses" "none"
    fi
fi
exit 0
