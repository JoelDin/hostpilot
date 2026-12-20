# Preparing a Linux server for hostpilot

hostpilot is agentless: a Linux target only needs a running **OpenSSH server**
and a user the admin workstation can log in to with an **SSH key**. This guide
covers Ubuntu/Debian and RHEL-family (Rocky, Alma, RHEL, Fedora) servers.

- [1. Static IP address](#1-static-ip-address)
- [2. OpenSSH server](#2-openssh-server)
- [3. Firewall](#3-firewall)
- [4. Key-based authentication](#4-key-based-authentication)
- [5. Root or a sudo user?](#5-root-or-a-sudo-user)
- [6. Add the host to the inventory](#6-add-the-host-to-the-inventory)
- [Troubleshooting](#troubleshooting)

## 1. Static IP address

Managed servers should keep the same address (or a DNS name that always
resolves to it). In a lab with VirtualBox/VMware, add a *host-only* adapter
and give it a static IP.

**Ubuntu (netplan)** - create `/etc/netplan/01-hostpilot.yaml`
(the interface name, e.g. `enp0s8`, comes from `ip -br link`):

```yaml
network:
  version: 2
  ethernets:
    enp0s8:
      dhcp4: no
      addresses: [192.168.56.10/24]
```

```bash
sudo chmod 600 /etc/netplan/01-hostpilot.yaml
sudo netplan apply
```

**RHEL / Rocky / Alma (NetworkManager)**:

```bash
sudo nmcli con mod "Wired connection 2" ipv4.method manual ipv4.addresses 192.168.56.20/24
sudo nmcli con up "Wired connection 2"
```

## 2. OpenSSH server

```bash
# Ubuntu / Debian
sudo apt install -y openssh-server
sudo systemctl enable --now ssh

# RHEL / Rocky / Alma / Fedora
sudo dnf install -y openssh-server
sudo systemctl enable --now sshd
```

Check that it is running and starts at boot:

```bash
systemctl status ssh      # "sshd" on RHEL-family systems
```

## 3. Firewall

hostpilot decides whether a host is online by opening a **TCP connection to the
SSH port** (22 by default). It does **not** use ping, so ICMP does not need to
be allowed. Only the SSH port must be reachable from the admin workstation:

```bash
# Ubuntu with ufw enabled
sudo ufw allow OpenSSH

# RHEL family with firewalld
sudo firewall-cmd --permanent --add-service=ssh && sudo firewall-cmd --reload
```

To restrict SSH to the admin network only (recommended):

```bash
sudo ufw allow from 192.168.56.0/24 to any port 22 proto tcp
```

## 4. Key-based authentication

hostpilot runs SSH in batch mode for Linux hosts, so it never prompts for a
password: **key authentication is required**.

On the **admin workstation** (where hostpilot runs):

```bash
# 1. Create a key once (skip if you already have ~/.ssh/id_ed25519)
ssh-keygen -t ed25519 -C "hostpilot@$(hostname)"

# 2. Install the public key on each server
ssh-copy-id -i ~/.ssh/id_ed25519.pub root@192.168.56.10

# 3. Test: must log in WITHOUT asking for a password
ssh -o BatchMode=yes root@192.168.56.10 'hostname; id -un'
```

If you use a dedicated key for hostpilot, set it in `hostpilot.conf`:

```ini
SSH_KEY=/home/you/.ssh/hostpilot_ed25519
```

**Host keys.** The default `STRICT_HOST_KEYS=accept-new` trusts a server the
first time it is seen and refuses to connect if its key changes later (protects
against man-in-the-middle attacks). Use `yes` if you pre-populate
`~/.ssh/known_hosts`; avoid `no` outside throwaway test labs.

## 5. Root or a sudo user?

hostpilot can log in as `root` or as a normal user (per host, `user` column in
`hosts.conf`, default `DEFAULT_LINUX_USER`).

**Option A - root with key only** (simple, common in labs). In
`/etc/ssh/sshd_config` (or a file in `/etc/ssh/sshd_config.d/`):

```
PermitRootLogin prohibit-password
```

`prohibit-password` allows root **only** with a key; never enable root password
logins. Then `sudo systemctl restart ssh` (or `sshd`). Install the key into
root's account, e.g. `sudo install -d -m 700 /root/.ssh` and append your public
key to `/root/.ssh/authorized_keys`.

**Option B - a dedicated admin user with passwordless sudo** (recommended for
production). Actions that need root (update apply, reboot, shutdown, services
start/stop/restart, backup, restore) are run with `sudo -n`, which fails
immediately instead of hanging if a password would be required.

```bash
sudo useradd -m -s /bin/bash hostpilot
echo 'hostpilot ALL=(ALL) NOPASSWD:ALL' | sudo tee /etc/sudoers.d/hostpilot
sudo chmod 440 /etc/sudoers.d/hostpilot
sudo visudo -c
# then, from the admin workstation:
ssh-copy-id hostpilot@192.168.56.10
```

Read-only actions (status, monitor) and `run` are executed as the login user
without sudo.

## 6. Add the host to the inventory

```bash
hostpilot hosts add web01 192.168.56.10 linux --user root --tags web,prod
hostpilot hosts check
hostpilot status -t web01
```

or edit `hosts.conf` directly:

```
# name | address        | os    | user | port | tags
web01  | 192.168.56.10  | linux | root | 22   | web,prod
```

## Troubleshooting

| Symptom | Cause / fix |
|---|---|
| `unreachable` | Nothing answers on TCP 22: sshd stopped, wrong IP/port, or a firewall in between. Try `nc -vz 192.168.56.10 22`. |
| `Permission denied (publickey)` | Key not in `authorized_keys` of that user, wrong `SSH_KEY`, or `PermitRootLogin` forbids root. Test with `ssh -v`. |
| `Host key verification failed` | The server was reinstalled. If expected, remove the old key: `ssh-keygen -R 192.168.56.10`. |
| `sudo: a password is required` | The login user lacks passwordless sudo (see option B). |
| Backups without LVM snapshot | Normal when `/` is not on LVM or the volume group has no free space; hostpilot falls back to a plain `tar` (set `LVM_SNAPSHOT=no` to silence it). |
