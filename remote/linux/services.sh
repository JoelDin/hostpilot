#!/usr/bin/env bash
# hostpilot remote agent - service management (Linux)
#
# Usage:   bash -s -- list [--json]                  < services.sh
#          bash -s -- status NAME [--json]           < services.sh
#          bash -s -- start|stop|restart NAME        < services.sh
# Uses systemd (systemctl) when it is running, otherwise the SysV `service` command.
# start/stop/restart need root (hostpilot uses `sudo -n` for non-root users).
# --json prints one JSON object on one line:
#   list:   {"manager":"systemd","running":N,"failed":N,
#            "services":[{"name":"ssh.service","state":"running|failed|stopped|unknown","description":".."}]}
#           (systemd: running services and failed units; SysV: every script of 'service --status-all')
#   status: {"name":"ssh.service","active":"active|inactive|failed|..","enabled":"enabled|disabled|..|unknown",
#            "description":"..","manager":"systemd|sysvinit"}
# Exit codes: 0 ok, 1 failure / unknown service, 3 no supported service manager.
set -u
export LC_ALL=C

usage() { echo "usage: services.sh list [--json] | status NAME [--json] | start|stop|restart NAME"; }

JSON=0
POS=()
for a in "$@"; do
    if [ "$a" = --json ]; then JSON=1; else POS+=("$a"); fi
done
ACTION=${POS[0]:-list}
NAME=${POS[1]:-}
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

json_str() {
    local s=$1 out='' c i
    s=${s//\\/\\\\}
    s=${s//\"/\\\"}
    s=${s//$'\t'/ }
    if [[ $s == *[[:cntrl:]]* ]]; then
        for ((i = 0; i < ${#s}; i++)); do
            c=${s:i:1}
            [[ $c == [[:cntrl:]] ]] || out+=$c
        done
        s=$out
    fi
    printf '"%s"' "$s"
}
# "unit load active sub description..." lines (stdin) -> JSON service objects (one per line)
units_json() {
    local state=$1 name rest
    while read -r name _ _ _ rest; do
        [ -n "$name" ] || continue
        printf '{"name":%s,"state":"%s","description":%s}\n' "$(json_str "$name")" "$state" "$(json_str "$rest")"
    done
}
# Join lines (stdin) with commas.
join_lines() { paste -sd, - 2>/dev/null || awk 'NR > 1 { printf "," } { printf "%s", $0 } END { print "" }'; }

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
            if [ "$JSON" -eq 1 ]; then
                list=$({ printf '%s\n' "$failed" | units_json failed; printf '%s\n' "$running" | units_json running; } | join_lines)
                printf '{"manager":"systemd","running":%d,"failed":%d,"services":[%s]}\n' "$nrun" "$nfail" "$list"
                exit 0
            fi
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
            if [ "$JSON" -eq 1 ]; then
                printf '{"name":%s,"active":%s,"enabled":%s,"description":%s,"sub_state":%s,"manager":"systemd"}\n' \
                    "$(json_str "$unit")" "$(json_str "$("${SC[@]}" is-active "$unit" 2>/dev/null)")" \
                    "$(json_str "$("${SC[@]}" is-enabled "$unit" 2>/dev/null || true)")" \
                    "$(json_str "$("${SC[@]}" show -p Description --value "$unit" 2>/dev/null)")" \
                    "$(json_str "$("${SC[@]}" show -p SubState --value "$unit" 2>/dev/null)")"
                exit 0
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
# "Short-Description:" of an init script's LSB header, or nothing.
lsb_description() {
    [ -r "/etc/init.d/$1" ] || return 0
    sed -n 's/^#[[:space:]]*Short-Description:[[:space:]]*//p' "/etc/init.d/$1" 2>/dev/null | head -n 1
}

if command -v service >/dev/null 2>&1; then
    case "$ACTION" in
        list)
            if [ "$JSON" -eq 1 ]; then
                # Debian style: " [ + ]  cron" (running), " [ - ]  procps" (stopped), " [ ? ]  x"
                out=$(service --status-all 2>&1)
                list=$(printf '%s\n' "$out" | while IFS= read -r line; do
                    if [[ $line =~ ^[[:space:]]*\[[[:space:]]*([-+?])[[:space:]]*\][[:space:]]+([^[:space:]]+) ]]; then
                        case ${BASH_REMATCH[1]} in + ) st=running ;; - ) st=stopped ;; * ) st=unknown ;; esac
                        printf '{"name":%s,"state":"%s","description":%s}\n' "$(json_str "${BASH_REMATCH[2]}")" "$st" \
                            "$(json_str "$(lsb_description "${BASH_REMATCH[2]}")")"
                    fi
                done)
                nrun=$(printf '%s' "$list" | grep -c '"state":"running"')
                printf '{"manager":"sysvinit","running":%d,"failed":0,"services":[%s]}\n' "$nrun" \
                    "$(printf '%s' "$list" | join_lines)"
                exit 0
            fi
            kv "Manager" "sysvinit (service)"
            echo
            service --status-all 2>&1
            exit 0 ;;
        status)
            if [ "$JSON" -eq 1 ]; then
                out=$(service "$NAME" status 2>&1)
                rc=$?
                case $rc in
                    0) active=active ;;
                    3) active=inactive ;;
                    *) printf '%s\n' "$out" >&2
                       echo "services.sh: could not query service $NAME (exit $rc)" >&2
                       exit 1 ;;
                esac
                enabled=unknown
                if ls /etc/rc[2345].d/S[0-9][0-9]"$NAME" >/dev/null 2>&1; then enabled=enabled
                elif [ -e "/etc/init.d/$NAME" ]; then enabled=disabled; fi
                printf '{"name":%s,"active":"%s","enabled":"%s","description":%s,"manager":"sysvinit"}\n' \
                    "$(json_str "$NAME")" "$active" "$enabled" "$(json_str "$(lsb_description "$NAME")")"
                exit 0
            fi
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
