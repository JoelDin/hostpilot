#!/usr/bin/env bash
# hostpilot remote agent - power off the machine (Linux)
#
# Usage:   bash -s < shutdown.sh          (must run as root; hostpilot uses sudo -n for other users)
# The power off is scheduled ~2 seconds in the future, detached from the SSH session,
# so the SSH command returns cleanly with exit code 0 before the connection drops.
# Prefers systemd (systemd-run timer / systemctl poweroff), falls back to
# "shutdown -h now" and finally "poweroff".
set -u
export LC_ALL=C

if [ "${1:-}" = -h ] || [ "${1:-}" = --help ]; then
    echo "usage: shutdown.sh"
    exit 0
fi

if [ "$(id -u)" -ne 0 ]; then
    echo "shutdown.sh: must be run as root" >&2
    exit 1
fi

host=$(cat /proc/sys/kernel/hostname 2>/dev/null || uname -n)
DELAY=2

if [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1; then
    sc=$(command -v systemctl)
    # A transient timer runs outside this SSH session, so it survives the logout.
    if command -v systemd-run >/dev/null 2>&1 &&
        systemd-run --quiet --collect --unit="hostpilot-shutdown-$$" --on-active="$DELAY" "$sc" poweroff >/dev/null 2>&1; then
        echo "Power-off of $host scheduled in ${DELAY}s (systemd)"
        exit 0
    fi
    cmd="$sc poweroff"
elif command -v shutdown >/dev/null 2>&1; then
    cmd="$(command -v shutdown) -h now"
elif command -v poweroff >/dev/null 2>&1; then
    cmd="$(command -v poweroff)"
else
    echo "shutdown.sh: no way to power off found (systemctl, shutdown, poweroff)" >&2
    exit 1
fi

if command -v setsid >/dev/null 2>&1; then
    setsid nohup sh -c "sleep $DELAY; $cmd" >/dev/null 2>&1 < /dev/null &
else
    nohup sh -c "sleep $DELAY; $cmd" >/dev/null 2>&1 < /dev/null &
fi
echo "Power-off of $host scheduled in ${DELAY}s ($cmd)"
exit 0
