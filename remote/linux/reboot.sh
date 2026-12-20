#!/usr/bin/env bash
# hostpilot remote agent - reboot the machine (Linux)
#
# Usage:   bash -s < reboot.sh          (must run as root; hostpilot uses sudo -n for other users)
# The reboot is scheduled ~2 seconds in the future, detached from the SSH session,
# so the SSH command returns cleanly with exit code 0 before the connection drops.
# Prefers systemd (systemd-run timer / systemctl reboot), falls back to
# "shutdown -r now" and finally "reboot".
set -u
export LC_ALL=C

if [ "${1:-}" = -h ] || [ "${1:-}" = --help ]; then
    echo "usage: reboot.sh"
    exit 0
fi

if [ "$(id -u)" -ne 0 ]; then
    echo "reboot.sh: must be run as root" >&2
    exit 1
fi

host=$(cat /proc/sys/kernel/hostname 2>/dev/null || uname -n)
DELAY=2

if [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1; then
    sc=$(command -v systemctl)
    # A transient timer runs outside this SSH session, so it survives the logout.
    if command -v systemd-run >/dev/null 2>&1 &&
        systemd-run --quiet --collect --unit="hostpilot-reboot-$$" --on-active="$DELAY" "$sc" reboot >/dev/null 2>&1; then
        echo "Reboot of $host scheduled in ${DELAY}s (systemd)"
        exit 0
    fi
    cmd="$sc reboot"
elif command -v shutdown >/dev/null 2>&1; then
    cmd="$(command -v shutdown) -r now"
elif command -v reboot >/dev/null 2>&1; then
    cmd="$(command -v reboot)"
else
    echo "reboot.sh: no way to reboot found (systemctl, shutdown, reboot)" >&2
    exit 1
fi

if command -v setsid >/dev/null 2>&1; then
    setsid nohup sh -c "sleep $DELAY; $cmd" >/dev/null 2>&1 < /dev/null &
else
    nohup sh -c "sleep $DELAY; $cmd" >/dev/null 2>&1 < /dev/null &
fi
echo "Reboot of $host scheduled in ${DELAY}s ($cmd)"
exit 0
