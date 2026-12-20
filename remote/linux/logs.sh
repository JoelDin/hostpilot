#!/usr/bin/env bash
# hostpilot remote agent - recent system logs (Linux)
#
# Usage:   bash -s -- [-n LINES] [--errors] < logs.sh
#   -n LINES   number of lines/entries to show (default 100, max 10000)
#   --errors   only entries with priority "err" or worse
# Sources, in order: systemd journal, /var/log/syslog, /var/log/messages, dmesg.
# Exit codes: 0 ok, 1 failure (e.g. permission denied), 3 no log source on this system.
set -u
export LC_ALL=C

LINES_N=100
ERRORS=0
while [ "$#" -gt 0 ]; do
    case "$1" in
        -n|--lines)
            [ "$#" -ge 2 ] || { echo "logs.sh: $1 needs a value" >&2; exit 1; }
            LINES_N=$2; shift 2 ;;
        -n*) LINES_N=${1#-n}; shift ;;
        --errors) ERRORS=1; shift ;;
        -h|--help) echo "usage: logs.sh [-n LINES] [--errors]"; exit 0 ;;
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

has_journal() {
    command -v journalctl >/dev/null 2>&1 || return 1
    [ -d /run/systemd/system ] || [ -d /var/log/journal ] || [ -d /run/log/journal ]
}

if has_journal; then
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
