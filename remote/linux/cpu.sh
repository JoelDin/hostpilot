#!/usr/bin/env bash
# hostpilot remote agent - CPU usage (Linux)
#
# Usage:   bash -s -- [--json] < cpu.sh
# Output:  aligned "Key: value" lines, or one JSON object with --json:
#          {"usage_percent":12.3,"load_1":0.5,"load_5":0.4,"load_15":0.3,"cores":4,"model":"..."}
# Usage is measured from two /proc/stat samples taken ~1 second apart
# (locale independent, no dependency on top/mpstat).
set -u
export LC_ALL=C

JSON=0
for arg in "$@"; do
    case "$arg" in
        --json) JSON=1 ;;
        -h|--help) echo "usage: cpu.sh [--json]"; exit 0 ;;
        *) echo "cpu.sh: unknown argument: $arg" >&2; exit 1 ;;
    esac
done

# json_str STRING -> prints a JSON string literal (quotes included)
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

# prints "total idle" jiffies from the aggregate cpu line
cpu_sample() {
    awk '/^cpu / {
        t = 0
        for (i = 2; i <= 9 && i <= NF; i++) t += $i
        idle = $5 + (NF >= 6 ? $6 : 0)
        printf "%.0f %.0f\n", t, idle
        exit
    }' /proc/stat
}

if [ ! -r /proc/stat ]; then
    echo "cpu.sh: /proc/stat is not readable" >&2
    exit 1
fi

read -r t1 i1 < <(cpu_sample)
sleep 1
read -r t2 i2 < <(cpu_sample)
usage=$(awk -v t="$((t2 - t1))" -v i="$((i2 - i1))" \
    'BEGIN { if (t <= 0) printf "0.0"; else { u = 100 * (t - i) / t; if (u < 0) u = 0; printf "%.1f", u } }')

load_1=null; load_5=null; load_15=null
if [ -r /proc/loadavg ]; then
    read -r load_1 load_5 load_15 _ < /proc/loadavg
fi

cores=$(nproc 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null || grep -c '^processor' /proc/cpuinfo 2>/dev/null)
[[ $cores =~ ^[0-9]+$ ]] || cores=null

model=$(awk -F': *' '/^(model name|Hardware|Processor|cpu model)[[:space:]]*:/ { print $2; exit }' /proc/cpuinfo 2>/dev/null)
if [ -z "$model" ] && command -v lscpu >/dev/null 2>&1; then
    model=$(lscpu 2>/dev/null | awk -F': *' '/^Model name/ { print $2; exit }')
fi
model=$(printf '%s' "${model:-unknown}" | tr -s ' \t' ' ')

if [ "$JSON" -eq 1 ]; then
    printf '{"usage_percent":%s,"load_1":%s,"load_5":%s,"load_15":%s,"cores":%s,"model":%s}\n' \
        "$usage" "$load_1" "$load_5" "$load_15" "$cores" "$(json_str "$model")"
else
    kv "CPU usage" "${usage}%"
    if [ "$load_1" != null ]; then
        kv "Load average" "$load_1, $load_5, $load_15 (1/5/15 min)"
    fi
    kv "Cores" "$cores"
    kv "Model" "$model"
fi
exit 0
