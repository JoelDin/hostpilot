#!/usr/bin/env bash
# hostpilot remote agent - service management (Linux)
#
# Usage:   bash -s -- list                 < services.sh
#          bash -s -- status|start|stop|restart NAME < services.sh
# Uses systemd (systemctl) when it is running, otherwise the SysV `service` command.
# start/stop/restart need root (hostpilot uses `sudo -n` for non-root users).
# Exit codes: 0 ok, 1 failure / unknown service, 3 no supported service manager.
set -u
export LC_ALL=C

usage() { echo "usage: services.sh list | status|start|stop|restart NAME"; }

ACTION=${1:-list}
NAME=${2:-}
case "$ACTION" in
    -h|--help) usage; exit 0 ;;
    list) ;;
    status|start|stop|restart)
        if [ -z "$NAME" ]; then
            echo "services.sh: '$ACTION' needs a service name" >&2
            usage >&2
            exit 1
        fi
        # Never let the name be interpreted as an option or shell syntax.
        if ! [[ $NAME =~ ^[A-Za-z0-9][A-Za-z0-9@._:+-]*$ ]]; then
            echo "services.sh: invalid service name: $NAME" >&2
            exit 1
        fi ;;
    *) echo "services.sh: unknown action: $ACTION" >&2; usage >&2; exit 1 ;;
esac

kv() { printf '%-12s %s\n' "$1:" "$2"; }

need_root() {
    if [ "$(id -u)" -ne 0 ]; then
        echo "services.sh: '$ACTION' requires root privileges" >&2
        exit 1
    fi
}

# ---------------------------------------------------------------- systemd
if [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1; then
    SC=(systemctl --no-pager)
    unit=$NAME
    [ -n "$unit" ] && [[ $unit != *.* ]] && unit="$unit.service"

    unit_exists() {
        local state
        state=$("${SC[@]}" show -p LoadState --value "$unit" 2>/dev/null)
        [ -n "$state" ] && [ "$state" != not-found ]
    }

    case "$ACTION" in
        list)
            running=$("${SC[@]}" list-units --type=service --state=running --no-legend --plain 2>/dev/null \
                | sed 's/^[^[:alnum:]@_.-]*//')
            failed=$("${SC[@]}" list-units --state=failed --no-legend --plain 2>/dev/null \
                | sed 's/^[^[:alnum:]@_.-]*//')
            nrun=$(printf '%s' "$running" | grep -c . )
            nfail=$(printf '%s' "$failed" | grep -c . )
            kv "Manager" "systemd"
            kv "Running" "$nrun"
            kv "Failed" "$nfail"
            if [ "$nfail" -gt 0 ]; then
                echo
                echo "FAILED UNITS"
                printf '%s\n' "$failed" | awk '{ d = ""; for (i = 5; i <= NF; i++) d = d (i > 5 ? " " : "") $i; printf "  %-40s %s\n", $1, d }'
            fi
            echo
            echo "RUNNING SERVICES"
            printf '%s\n' "$running" | awk 'NF { d = ""; for (i = 5; i <= NF; i++) d = d (i > 5 ? " " : "") $i; printf "  %-40s %s\n", $1, d }'
            exit 0 ;;
        status)
            if ! unit_exists; then
                echo "services.sh: service not found: $NAME" >&2
                exit 1
            fi
            kv "Service" "$unit"
            kv "Active" "$("${SC[@]}" is-active "$unit" 2>/dev/null)"
            kv "Enabled" "$("${SC[@]}" is-enabled "$unit" 2>/dev/null || true)"
            echo
            "${SC[@]}" status -n 10 "$unit" 2>&1
            exit 0 ;;
        start|stop|restart)
            need_root
            if ! unit_exists; then
                echo "services.sh: service not found: $NAME" >&2
                exit 1
            fi
            "${SC[@]}" "$ACTION" "$unit"
            rc=$?
            if [ "$rc" -eq 0 ]; then
                kv "Service" "$unit"
                kv "Action" "$ACTION: ok"
                kv "Active" "$("${SC[@]}" is-active "$unit" 2>/dev/null)"
                exit 0
            fi
            echo "services.sh: systemctl $ACTION $unit failed (exit $rc)" >&2
            "${SC[@]}" status -n 10 "$unit" 2>&1 | sed 's/^/  /' >&2
            exit 1 ;;
    esac
fi

# ---------------------------------------------------------------- SysV fallback
if command -v service >/dev/null 2>&1; then
    case "$ACTION" in
        list)
            kv "Manager" "sysvinit (service)"
            echo
            service --status-all 2>&1
            exit 0 ;;
        status)
            service "$NAME" status 2>&1
            rc=$?
            # LSB: 0 running, 3 stopped are both valid answers; anything else is an error.
            if [ "$rc" -eq 0 ] || [ "$rc" -eq 3 ]; then exit 0; fi
            echo "services.sh: could not query service $NAME (exit $rc)" >&2
            exit 1 ;;
        start|stop|restart)
            need_root
            if service "$NAME" "$ACTION"; then
                kv "Service" "$NAME"
                kv "Action" "$ACTION: ok"
                exit 0
            fi
            echo "services.sh: service $NAME $ACTION failed" >&2
            exit 1 ;;
    esac
fi

echo "services.sh: no supported service manager (systemd is not running and 'service' is not installed)" >&2
exit 3
