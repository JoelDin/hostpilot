#!/usr/bin/env bash
# hostpilot remote agent - package updates (Linux)
#
# Usage:   bash -s -- check [--json] | apply < update.sh
#   check  refresh package metadata (when root) and list pending updates; installs nothing
#          --json: one JSON object on one line:
#          {"manager":"apt","pending":N,"security":N,"security_known":true,"held_back":N,
#           "reboot_required":false,"reboot_reason":"","warnings":[".."],
#           "packages":[{"name":"openssl","current":"3.0.2-0ubuntu1.1","available":"3.0.2-0ubuntu1.2","security":true}]}
#          (security counts are only known for apt and dnf/yum; current is "" when unknown)
#   apply  non-interactive upgrade of all packages (requires root); never reboots
# Supported package managers: apt (Debian/Ubuntu), dnf / yum (RHEL, Rocky, Alma, Fedora),
# zypper (SUSE), pacman (Arch). Always reports whether a reboot is required.
# Exit codes: 0 ok, 1 failure, 3 no supported package manager.
set -u
export LC_ALL=C

MODE=${1:-}
JSON=0
case "$MODE" in
    check|apply) ;;
    -h|--help) echo "usage: update.sh check [--json] | apply"; exit 0 ;;
    *) echo "update.sh: expected 'check' or 'apply', got '${MODE}'" >&2; exit 1 ;;
esac
if [ "${2:-}" = --json ]; then
    [ "$MODE" = check ] || { echo "update.sh: --json is only supported with 'check'" >&2; exit 1; }
    JSON=1
elif [ -n "${2:-}" ]; then
    echo "update.sh: unknown argument: $2" >&2
    exit 1
fi

json_str() {
    local s=$1
    s=${s//\\/\\\\}
    s=${s//\"/\\\"}
    s=${s//[[:cntrl:]]/ }
    printf '"%s"' "$s"
}

kv() { printf '%-17s %s\n' "$1:" "$2"; }
warn() { echo "WARNING: $*" >&2; }
IS_ROOT=0
[ "$(id -u)" -eq 0 ] && IS_ROOT=1

# ------------------------------------------------------------------ detection
PM=""
for c in apt-get dnf yum zypper pacman; do
    if command -v "$c" >/dev/null 2>&1; then PM=$c; break; fi
done
if [ -z "$PM" ]; then
    echo "update.sh: no supported package manager found (apt-get, dnf, yum, zypper, pacman)" >&2
    exit 3
fi
[ "$PM" = apt-get ] && PM_LABEL=apt || PM_LABEL=$PM

if [ "$MODE" = apply ] && [ "$IS_ROOT" -ne 1 ]; then
    echo "update.sh: 'apply' requires root privileges" >&2
    exit 1
fi

# ------------------------------------------------------------------ reboot detection
REBOOT=no
REBOOT_REASON=""
detect_rpm_reboot() {
    local out="" kern newest=""
    if command -v needs-restarting >/dev/null 2>&1; then
        out=$(timeout 30 needs-restarting -r 2>&1)
    elif command -v dnf >/dev/null 2>&1; then
        out=$(timeout 30 dnf -q --disablerepo='*' needs-restarting -r 2>&1)
    fi
    if printf '%s' "$out" | grep -qi 'reboot is required'; then
        REBOOT=yes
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
            REBOOT=yes
            REBOOT_REASON="newer kernel installed ($newest, running $(uname -r))"
        fi
    fi
}

detect_reboot_required() {
    local running newest
    REBOOT=no; REBOOT_REASON=""
    if [ -f /var/run/reboot-required ] || [ -f /run/reboot-required ]; then
        REBOOT=yes; REBOOT_REASON="/var/run/reboot-required exists"; return
    fi
    if [ -f /var/run/reboot-needed ] || [ -f /run/reboot-needed ]; then
        REBOOT=yes; REBOOT_REASON="/run/reboot-needed exists"; return
    fi
    case "$PM" in
        dnf|yum)
            detect_rpm_reboot ;;
        zypper)
            zypper -q needs-rebooting >/dev/null 2>&1
            [ $? -eq 102 ] && { REBOOT=yes; REBOOT_REASON="zypper needs-rebooting"; } ;;
        pacman)
            running=$(uname -r)
            if [ -d /usr/lib/modules ] && [ ! -d "/usr/lib/modules/$running" ]; then
                newest=$(find /usr/lib/modules -mindepth 1 -maxdepth 1 -type d -printf '%f\n' 2>/dev/null | sort -V | tail -n 1)
                [ -n "$newest" ] && { REBOOT=yes; REBOOT_REASON="running kernel $running was replaced by $newest"; }
            fi ;;
    esac
}

print_reboot() {
    detect_reboot_required
    if [ "$REBOOT" = yes ]; then
        kv "Reboot required" "yes ($REBOOT_REASON)"
    else
        kv "Reboot required" "no"
    fi
}

# Prints "name current new [security]" lines into the global PENDING (newline separated).
PENDING=""
REFRESH_NOTE=""

check_apt() {
    if [ "$IS_ROOT" -eq 1 ]; then
        if ! apt-get -qq -o DPkg::Lock::Timeout=120 update >/dev/null 2>&1; then
            REFRESH_NOTE="metadata refresh failed (apt-get update); results may be stale"
        fi
    else
        REFRESH_NOTE="not root: package lists were not refreshed; results may be stale"
    fi
    local sim
    if ! sim=$(apt-get -s -o Debug::NoLocking=true upgrade --with-new-pkgs 2>&1); then
        echo "$sim" >&2
        return 1
    fi
    PENDING=$(printf '%s\n' "$sim" | awk '/^Inst / {
        name = $2; cur = "-"
        if ($3 ~ /^\[/) { cur = $3; gsub(/[\[\]]/, "", cur); nw = $4 } else nw = $3
        gsub(/^\(/, "", nw)
        sec = ($0 ~ /-security/) ? " security" : ""
        print name, cur, nw sec
    }')
    HELD=$(printf '%s\n' "$sim" | awk '/kept back:/ { f = 1; next } f && /^  / { n += NF; next } f { f = 0 } END { print n + 0 }')
}

check_dnf() {
    local out rc errf
    local cmd=("$PM" -q check-update)
    [ "$IS_ROOT" -eq 1 ] && cmd+=(--refresh)
    errf=$(mktemp 2>/dev/null || echo /tmp/hostpilot-update.$$)
    out=$("${cmd[@]}" 2>"$errf"); rc=$?
    if [ "$rc" -ne 0 ] && [ "$rc" -ne 100 ]; then
        cat "$errf" >&2
        rm -f "$errf"
        return 1
    fi
    rm -f "$errf"
    # check-update table: "name.arch  new-version  repo" (stop at the obsoletes section)
    PENDING=$(printf '%s\n' "$out" | awk '
        /^Obsoleting/ { exit }
        NF == 3 && $1 ~ /\./ && $2 ~ /[0-9]/ { print $1, "-", $2 }')
    [ -n "$PENDING" ] || return 0
    # packages (name.arch) that have at least one pending security advisory
    local secpk
    secpk=$("$PM" -q updateinfo list --security --available 2>/dev/null | awk '
        NF >= 3 { n = $3; a = n; sub(/.*\./, "", a); sub(/\.[^.]*$/, "", n); sub(/-[^-]*-[^-]*$/, "", n); print n "." a }' | sort -u)
    local name cur nw res=""
    while read -r name _ nw; do
        cur=-
        if command -v rpm >/dev/null 2>&1; then
            cur=$(rpm -q --qf '%|EPOCH?{%{EPOCH}:}:{}|%{VERSION}-%{RELEASE}\n' "$name" 2>/dev/null | tail -n 1)
            [[ -z $cur || $cur == *" "* ]] && cur=-
        fi
        if [ -n "$secpk" ] && printf '%s\n' "$secpk" | grep -qxF "$name"; then
            res+="$name $cur $nw security"$'\n'
        else
            res+="$name $cur $nw"$'\n'
        fi
    done <<< "$PENDING"
    PENDING=${res%$'\n'}
}

check_zypper() {
    if [ "$IS_ROOT" -eq 1 ]; then
        zypper --non-interactive --quiet refresh >/dev/null 2>&1 || REFRESH_NOTE="metadata refresh failed (zypper refresh)"
    else
        REFRESH_NOTE="not root: repositories were not refreshed; results may be stale"
    fi
    local out
    if ! out=$(zypper --non-interactive --quiet list-updates 2>&1); then
        echo "$out" >&2
        return 1
    fi
    PENDING=$(printf '%s\n' "$out" | awk -F'|' '$1 ~ /^v *$/ {
        for (i = 1; i <= NF; i++) gsub(/^ +| +$/, "", $i)
        print $3, $4, $5 }')
}

check_pacman() {
    local out
    if command -v checkupdates >/dev/null 2>&1; then
        out=$(checkupdates 2>/dev/null)
        [ $? -le 2 ] || return 1
    else
        if [ "$IS_ROOT" -eq 1 ]; then
            pacman -Sy >/dev/null 2>&1 || REFRESH_NOTE="metadata refresh failed (pacman -Sy)"
        else
            REFRESH_NOTE="not root: sync database not refreshed; results may be stale"
        fi
        out=$(pacman -Qu 2>/dev/null)
    fi
    PENDING=$(printf '%s\n' "$out" | awk 'NF >= 4 && $3 == "->" { print $1, $2, $4 }')
}

# ------------------------------------------------------------------ check
if [ "$MODE" = check ]; then
    HELD=0
    case "$PM" in
        apt-get) check_apt ;;
        dnf|yum) check_dnf ;;
        zypper)  check_zypper ;;
        pacman)  check_pacman ;;
    esac || { echo "update.sh: failed to query pending updates with $PM_LABEL" >&2; exit 1; }

    count=0
    [ -n "$PENDING" ] && count=$(printf '%s\n' "$PENDING" | grep -c .)
    sec=$(printf '%s\n' "$PENDING" | grep -c ' security$')

    if [ "$JSON" -eq 1 ]; then
        detect_reboot_required
        pk=""
        while read -r name cur nw flag; do
            [ -n "$name" ] || continue
            [ "$cur" = - ] && cur=""
            if [ "$flag" = security ]; then flag=true; else flag=false; fi
            pk+="${pk:+,}{\"name\":$(json_str "$name"),\"current\":$(json_str "$cur"),\"available\":$(json_str "$nw"),\"security\":$flag}"
        done <<< "$PENDING"
        case "$PM" in apt-get|dnf|yum) sk=true ;; *) sk=false ;; esac
        [ "$REBOOT" = yes ] && rb=true || rb=false
        wl=""
        [ -n "$REFRESH_NOTE" ] && wl=$(json_str "$REFRESH_NOTE")
        printf '{"manager":%s,"pending":%d,"security":%d,"security_known":%s,"held_back":%d,"reboot_required":%s,"reboot_reason":%s,"warnings":[%s],"packages":[%s]}\n' \
            "$(json_str "$PM_LABEL")" "$count" "$sec" "$sk" "${HELD:-0}" "$rb" "$(json_str "$REBOOT_REASON")" "$wl" "$pk"
        exit 0
    fi

    [ -n "$REFRESH_NOTE" ] && warn "$REFRESH_NOTE"

    kv "Package manager" "$PM_LABEL"
    kv "Pending updates" "$count"
    case "$PM" in apt-get|dnf|yum) kv "Security updates" "$sec" ;; esac
    [ "${HELD:-0}" -gt 0 ] && kv "Held back" "$HELD"
    print_reboot
    if [ "$count" -gt 0 ]; then
        echo
        printf '%s\n' "$PENDING" | awk '
            { n[NR] = $1; c[NR] = $2; v[NR] = $3; s[NR] = $4; if (length($1) > w) w = length($1) }
            END { for (i = 1; i <= NR; i++) printf "  %-" w "s  %s -> %s%s\n", n[i], c[i], v[i], (s[i] != "" ? "  [security]" : "") }'
    fi
    exit 0
fi

# ------------------------------------------------------------------ apply
echo "Package manager: $PM_LABEL"
echo "Applying updates (non-interactive)..."
echo
rc=0
case "$PM" in
    apt-get)
        export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l APT_LISTCHANGES_FRONTEND=none
        APT_OPTS=(-y -q -o DPkg::Lock::Timeout=300 -o Dpkg::Use-Pty=0 -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold)
        apt-get "${APT_OPTS[@]}" update || rc=$?
        if [ "$rc" -eq 0 ]; then
            apt-get "${APT_OPTS[@]}" upgrade --with-new-pkgs || rc=$?
        fi ;;
    dnf|yum)
        "$PM" -y upgrade || rc=$? ;;
    zypper)
        zypper --non-interactive refresh || rc=$?
        if [ "$rc" -eq 0 ]; then
            zypper --non-interactive update --auto-agree-with-licenses || rc=$?
            # 100-104 are informational (reboot / restart needed), not failures.
            [ "$rc" -ge 100 ] && [ "$rc" -le 104 ] && rc=0
        fi ;;
    pacman)
        pacman -Syu --noconfirm || rc=$? ;;
esac

echo
if [ "$rc" -ne 0 ]; then
    kv "Result" "FAILED ($PM_LABEL exit code $rc)"
    print_reboot
    exit 1
fi
kv "Result" "updates applied successfully"
print_reboot
exit 0
