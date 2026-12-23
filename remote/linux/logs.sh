#!/usr/bin/env bash
# hostpilot remote agent - recent system logs (Linux)
#
# Usage:   bash -s -- [-n LINES] [--errors] [--json] < logs.sh
#   -n LINES   number of lines/entries to show (default 100, max 10000)
#   --errors   only entries with priority "err" or worse
#   --json     one JSON object on one line, entries oldest first:
#              {"source":"systemd journal","levels":"priority|heuristic","errors_only":false,
#               "entries":[{"time":"2026-12-23T10:00:00Z","level":"error","unit":"sshd","message":".."}]}
#              journal: time in UTC, level from the syslog priority (emergency, alert, critical,
#              error, warning, notice, info, debug). Log files / dmesg: time as written in the
#              file, level guessed from the text (error, warning, info). A line that cannot be
#              parsed keeps its raw text in "message" with empty time and unit.
# Sources, in order: systemd journal, /var/log/syslog, /var/log/messages, dmesg.
# Exit codes: 0 ok, 1 failure (e.g. permission denied), 3 no log source on this system.
set -u
export LC_ALL=C

LINES_N=100
ERRORS=0
JSON=0
while [ "$#" -gt 0 ]; do
    case "$1" in
        -n|--lines)
            [ "$#" -ge 2 ] || { echo "logs.sh: $1 needs a value" >&2; exit 1; }
            LINES_N=$2; shift 2 ;;
        -n*) LINES_N=${1#-n}; shift ;;
        --errors) ERRORS=1; shift ;;
        --json) JSON=1; shift ;;
        -h|--help) echo "usage: logs.sh [-n LINES] [--errors] [--json]"; exit 0 ;;
        *) echo "logs.sh: unknown argument: $1" >&2; exit 1 ;;
    esac
done
if ! [[ $LINES_N =~ ^[0-9]+$ ]] || [ "$LINES_N" -lt 1 ]; then
    echo "logs.sh: invalid line count: $LINES_N" >&2
    exit 1
fi
[ "$LINES_N" -gt 10000 ] && LINES_N=10000

ERR_RE='(^|[^[:alnum:]_])(err|error|errors|crit|critical|alert|emerg|emergency|fail|failed|failure|fatal|panic|segfault)([^[:alnum:]_]|$)'
filter_label=""
[ "$ERRORS" -eq 1 ] && filter_label=", errors only"

# ------------------------------------------------------------------ JSON helpers
json_str() {
    local s=$1
    s=${s//\\/\\\\}
    s=${s//\"/\\\"}
    printf '"%s"' "$s"
}
# Text lines (stdin) made safe for a JSON string: invalid UTF-8 dropped, tabs -> spaces,
# other control characters removed, backslash and double quote escaped.
json_escape_lines() {
    if command -v iconv >/dev/null 2>&1; then iconv -c -f UTF-8 -t UTF-8 2>/dev/null; else cat; fi |
        tr '\t' ' ' | tr -d '\000-\011\013-\037\177' | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'
}
# Escaped log file / dmesg lines (stdin) -> JSON entries, comma separated, on one line.
# Recognized prefixes: ISO time "2026-12-23T10:00:00.123+00:00 host unit[pid]: msg" and
# BSD syslog "Dec 23 10:00:00 host unit[pid]: msg"; KERNEL=1: "TIME msg" (dmesg).
json_entries_from_lines() {
    awk -v kernel="${1:-0}" '
    BEGIN { first = 1 }
    {
        line = $0; t = ""; unit = ""; msg = line; rest = ""
        if (match(line, /^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[^ ]* /)) {
            t = substr(line, 1, RLENGTH - 1); rest = substr(line, RLENGTH + 1)
        } else if (match(line, /^[A-Z][a-z][a-z] [ 0-9][0-9] [0-9][0-9]:[0-9][0-9]:[0-9][0-9] /)) {
            t = substr(line, 1, RLENGTH - 1); rest = substr(line, RLENGTH + 1)
        }
        if (t != "") {
            if (kernel == 1) { unit = "kernel"; msg = rest }
            else {
                sp = index(rest, " ")
                r2 = (sp > 0) ? substr(rest, sp + 1) : rest
                c = index(r2, ": ")
                if (c > 0) { unit = substr(r2, 1, c - 1); msg = substr(r2, c + 2); sub(/\[[0-9]+\]$/, "", unit) }
                else msg = r2
            }
        } else if (kernel == 1) unit = "kernel"
        lo = tolower(line)
        lvl = "info"
        if (lo ~ /(^|[^a-z0-9_])(err|error|errors|crit|critical|alert|emerg|emergency|fail|failed|failure|fatal|panic|segfault)([^a-z0-9_]|$)/) lvl = "error"
        else if (lo ~ /(^|[^a-z0-9_])(warn|warning|warnings)([^a-z0-9_]|$)/) lvl = "warning"
        if (!first) printf ","
        first = 0
        printf "{\"time\":\"%s\",\"level\":\"%s\",\"unit\":\"%s\",\"message\":\"%s\"}", t, lvl, unit, msg
    }'
}
# journalctl -o json lines (stdin, one object per line) -> JSON entries on one line.
# Values are copied as journald escaped them (already valid JSON string contents).
json_entries_from_journal() {
    awk '
    function jget(s, key,   re) {
        re = "\"" key "\":\"([^\"\\\\]|\\\\.)*\""
        if (match(s, re)) return substr(s, RSTART + length(key) + 4, RLENGTH - length(key) - 5)
        return ""
    }
    # seconds since the epoch -> ISO 8601 UTC (no strftime: works with mawk too)
    function iso(sec,   d, s, z, era, doe, yoe, y, doy, mp, D, M) {
        d = int(sec / 86400); s = sec - d * 86400
        z = d + 719468; era = int(z / 146097); doe = z - era * 146097
        yoe = int((doe - int(doe / 1460) + int(doe / 36524) - int(doe / 146096)) / 365)
        y = yoe + era * 400; doy = doe - (365 * yoe + int(yoe / 4) - int(yoe / 100))
        mp = int((5 * doy + 2) / 153); D = doy - int((153 * mp + 2) / 5) + 1
        M = (mp < 10) ? mp + 3 : mp - 9
        if (M <= 2) y++
        return sprintf("%04d-%02d-%02dT%02d:%02d:%02dZ", y, M, D, int(s / 3600), int((s % 3600) / 60), s % 60)
    }
    BEGIN {
        first = 1
        split("emergency alert critical error warning notice info debug", P, " ")
    }
    /^\{/ {
        ts = jget($0, "__REALTIME_TIMESTAMP")
        t = (ts ~ /^[0-9]+$/) ? iso(int(ts / 1000000)) : ""
        p = jget($0, "PRIORITY")
        lvl = (p ~ /^[0-7]$/) ? P[p + 1] : "info"
        unit = jget($0, "_SYSTEMD_UNIT")
        if (unit == "") unit = jget($0, "SYSLOG_IDENTIFIER")
        if (unit == "") unit = jget($0, "_COMM")
        msg = jget($0, "MESSAGE")
        if (msg == "" && $0 ~ /"MESSAGE":\[/) msg = "(binary message)"
        if (!first) printf ","
        first = 0
        printf "{\"time\":\"%s\",\"level\":\"%s\",\"unit\":\"%s\",\"message\":\"%s\"}", t, lvl, unit, msg
    }'
}
# json_begin SOURCE LEVELS ; then entries ; then json_end
json_begin() {
    local eo=false
    [ "$ERRORS" -eq 1 ] && eo=true
    printf '{"source":%s,"levels":"%s","errors_only":%s,"entries":[' "$(json_str "$1")" "$2" "$eo"
}
json_end() { printf ']}\n'; }

has_journal() {
    command -v journalctl >/dev/null 2>&1 || return 1
    [ -d /run/systemd/system ] || [ -d /var/log/journal ] || [ -d /run/log/journal ]
}

if has_journal; then
    if [ "$JSON" -eq 1 ]; then
        args=(--no-pager -q -o json -n "$LINES_N")
        [ "$ERRORS" -eq 1 ] && args+=(-p err)
        errf=$(mktemp 2>/dev/null || echo "/tmp/hostpilot-logs.$$")
        # --output-fields (systemd >= 236) keeps the output small; older versions print all
        if ! out=$(journalctl "${args[@]}" --output-fields=__REALTIME_TIMESTAMP,PRIORITY,_SYSTEMD_UNIT,SYSLOG_IDENTIFIER,_COMM,MESSAGE 2>"$errf"); then
            if ! out=$(journalctl "${args[@]}" 2>"$errf"); then
                cat "$errf" >&2; rm -f "$errf"
                echo "logs.sh: journalctl failed" >&2
                exit 1
            fi
        fi
        rm -f "$errf"
        json_begin "systemd journal" priority
        printf '%s\n' "$out" | json_entries_from_journal
        json_end
        exit 0
    fi
    echo "Source: systemd journal (last $LINES_N entries$filter_label)"
    echo "----"
    args=(--no-pager -q -o short-iso -n "$LINES_N")
    [ "$ERRORS" -eq 1 ] && args+=(-p err)
    journalctl "${args[@]}"
    rc=$?
    [ "$rc" -eq 0 ] || { echo "logs.sh: journalctl failed (exit $rc)" >&2; exit 1; }
    exit 0
fi

for f in /var/log/syslog /var/log/messages; do
    [ -e "$f" ] || continue
    if [ ! -r "$f" ]; then
        echo "logs.sh: $f exists but is not readable (run as root or join the adm group)" >&2
        exit 1
    fi
    if [ "$JSON" -eq 1 ]; then
        json_begin "$f" heuristic
        if [ "$ERRORS" -eq 1 ]; then
            grep -iE "$ERR_RE" "$f" | tail -n "$LINES_N"
        else
            tail -n "$LINES_N" "$f"
        fi | json_escape_lines | json_entries_from_lines 0
        json_end
        exit 0
    fi
    echo "Source: $f (last $LINES_N lines$filter_label)"
    echo "----"
    if [ "$ERRORS" -eq 1 ]; then
        grep -iE "$ERR_RE" "$f" | tail -n "$LINES_N"
    else
        tail -n "$LINES_N" "$f"
    fi
    exit 0
done

if command -v dmesg >/dev/null 2>&1 && out=$(dmesg 2>/dev/null) && [ -n "$out" ]; then
    if [ "$JSON" -eq 1 ]; then
        # ISO timestamps when this dmesg supports them (util-linux >= 2.25)
        iso=$(dmesg --time-format iso 2>/dev/null) && [ -n "$iso" ] && out=$iso
        json_begin "kernel ring buffer (dmesg)" heuristic
        if [ "$ERRORS" -eq 1 ]; then
            printf '%s\n' "$out" | grep -iE "$ERR_RE" | tail -n "$LINES_N"
        else
            printf '%s\n' "$out" | tail -n "$LINES_N"
        fi | json_escape_lines | json_entries_from_lines 1
        json_end
        exit 0
    fi
    echo "Source: kernel ring buffer (dmesg, last $LINES_N lines$filter_label)"
    echo "----"
    if [ "$ERRORS" -eq 1 ]; then
        printf '%s\n' "$out" | grep -iE "$ERR_RE" | tail -n "$LINES_N"
    else
        printf '%s\n' "$out" | tail -n "$LINES_N"
    fi
    exit 0
fi

echo "No system log source available (no systemd journal, /var/log/syslog, /var/log/messages or readable dmesg)."
exit 3
