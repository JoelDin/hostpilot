#!/bin/bash
# Container entrypoint for the hostpilot test lab.
#   --build : one-time image setup (users, sshd config, sample data)
#   (none)  : install keys copied in by lab.sh and run sshd in the foreground
set -euo pipefail

if [[ "${1:-}" == "--build" ]]; then
    # Non-root user with passwordless sudo (exercises the `sudo -n` code path).
    useradd -m -s /bin/bash deploy
    # '*' = no password but NOT locked, so sshd accepts key logins for both accounts.
    usermod -p '*' deploy
    usermod -p '*' root
    echo 'deploy ALL=(ALL) NOPASSWD:ALL' > /etc/sudoers.d/deploy
    chmod 440 /etc/sudoers.d/deploy
    install -d -m 700 /root/.ssh
    install -d -m 700 -o deploy -g deploy /home/deploy/.ssh

    cat > /etc/ssh/sshd_config.d/00-hostpilot-lab.conf <<'CONF'
PermitRootLogin prohibit-password
PubkeyAuthentication yes
PasswordAuthentication no
KbdInteractiveAuthentication no
UsePAM no
HostKey /etc/ssh/ssh_host_ed25519_key
CONF
    grep -q '^Include /etc/ssh/sshd_config.d/' /etc/ssh/sshd_config \
        || sed -i '1i Include /etc/ssh/sshd_config.d/*.conf' /etc/ssh/sshd_config

    # Sample data for backup/restore tests.
    install -d /etc/hostpilot-lab /srv/app/data
    echo "lab-marker" > /etc/hostpilot-lab/marker.txt
    printf '[app]\nname=demo\nport=8080\n' > /srv/app/data/config.ini
    echo "<h1>hostpilot lab</h1>" > /srv/app/index.html
    echo "file with spaces" > "/srv/app/data/file with spaces.txt"
    # Root-only file: proves backups taken as the non-root user really use sudo.
    echo "root-only-secret" > /srv/app/data/secret.key
    chmod 600 /srv/app/data/secret.key

    # No journald in a container: give the logs fallback (syslog/messages) something to read.
    for f in /var/log/syslog /var/log/messages; do
        {
            echo "Jan  1 00:00:01 lab hostpilot-lab[1]: lab log line one"
            echo "Jan  1 00:00:02 lab hostpilot-lab[1]: warning: disk almost full (sample)"
            echo "Jan  1 00:00:03 lab hostpilot-lab[1]: error: sample failure for --errors"
            echo "Jan  1 00:00:04 lab hostpilot-lab[1]: lab log line last"
        } > "$f"
        chmod 640 "$f"
    done
    exit 0
fi

# Keys are copied into /lab by `lab.sh` (docker cp) before the container starts.
install -m 600 /lab/id_ed25519.pub /root/.ssh/authorized_keys
install -m 600 -o deploy -g deploy /lab/id_ed25519.pub /home/deploy/.ssh/authorized_keys
install -m 600 /lab/ssh_host_ed25519_key /etc/ssh/ssh_host_ed25519_key
install -m 644 /lab/ssh_host_ed25519_key.pub /etc/ssh/ssh_host_ed25519_key.pub
mkdir -p /run/sshd /var/run/sshd
rm -f /run/nologin /var/run/nologin

exec /usr/sbin/sshd -D -e
