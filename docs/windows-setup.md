# Preparing a Windows server for hostpilot

hostpilot manages Windows Server 2019+ / Windows 10 (1809+) and 11 through the
built-in **OpenSSH Server** and **Windows PowerShell 5.1**: nothing else is
installed on the server.

> **Windows Server 2016** has no built-in OpenSSH Server and no `tar.exe`. It
> can work after installing [Win32-OpenSSH](https://github.com/PowerShell/Win32-OpenSSH/releases)
> (sshd) and a `tar` build, but this setup is not covered by this guide. Each step below has a GUI version (with screenshots) and a
PowerShell equivalent. Run PowerShell **as Administrator**.

- [1. Static IP address](#1-static-ip-address)
- [2. Install OpenSSH Server](#2-install-openssh-server)
- [3. Start sshd automatically](#3-start-sshd-automatically)
- [4. Firewall](#4-firewall)
- [5. Authentication](#5-authentication)
  - [Recommended: SSH keys](#recommended-ssh-keys)
  - [Optional: password via sshpass](#optional-password-via-sshpass)
- [6. Add the host to the inventory](#6-add-the-host-to-the-inventory)
- [Troubleshooting](#troubleshooting)

## 1. Static IP address

**GUI**

1. Open **Network Connections** (`ncpa.cpl`).
2. Right-click the adapter used for management and choose **Properties**.
3. Select **Internet Protocol Version 4 (TCP/IPv4)** and click **Properties**.

   ![Adapter properties](img/windows-adapter-properties.png)

4. Choose **Use the following IP address** and enter the address and subnet
   mask (gateway and DNS can stay empty on an isolated host-only network).

   ![Static IPv4 configuration](img/windows-ipv4-static.png)

**PowerShell**

```powershell
Get-NetAdapter                                   # find the interface alias
New-NetIPAddress -InterfaceAlias "Ethernet 2" -IPAddress 192.168.56.30 -PrefixLength 24
```

## 2. Install OpenSSH Server

**GUI** - **Settings > Apps > Apps & features > Optional features**, then
**Add a feature**, search for **OpenSSH Server** and click **Install**.

![Optional features](img/windows-optional-features.png)

![Add the OpenSSH Server feature](img/windows-openssh-feature.png)

**PowerShell**

```powershell
Add-WindowsCapability -Online -Name OpenSSH.Server~~~~0.0.1.0
```

## 3. Start sshd automatically

**GUI** - open `services.msc`, find **OpenSSH SSH Server**, set **Startup type**
to **Automatic** and start it.

![OpenSSH SSH Server service set to Automatic](img/windows-sshd-service-automatic.png)

**PowerShell**

```powershell
Set-Service -Name sshd -StartupType Automatic
Start-Service sshd
Get-Service sshd        # Status must be Running
```

## 4. Firewall

hostpilot checks whether a host is online with a **TCP connection to the SSH
port**, not with ping. Windows blocks ICMP by default, which is why the original
version of this project needed an extra ICMP rule - **that is no longer
necessary**. Only inbound TCP 22 must be allowed.

The OpenSSH installer normally creates the rule `OpenSSH-Server-In-TCP`. Check
it and create it if it is missing:

```powershell
Get-NetFirewallRule -Name OpenSSH-Server-In-TCP -ErrorAction SilentlyContinue

New-NetFirewallRule -Name OpenSSH-Server-In-TCP -DisplayName "OpenSSH Server (sshd)" `
  -Enabled True -Direction Inbound -Protocol TCP -Action Allow -LocalPort 22 `
  -Profile Domain,Private,Public
```

**GUI** - *Windows Defender Firewall with Advanced Security > Inbound Rules >
New Rule*. Choose **Port** (or **Custom**), protocol **TCP**, local port
**22**, action **Allow the connection**, and tick the profiles that apply.

![Rule type](img/windows-firewall-rule-type.png)

![Allow the connection](img/windows-firewall-action.png)

![Profiles](img/windows-firewall-profile.png)

> Optional: if you also want to `ping` the server for your own diagnostics, the
> same wizard with protocol **ICMPv4** creates an echo rule, or run
> `New-NetFirewallRule -DisplayName "Allow ICMPv4 echo" -Protocol ICMPv4 -IcmpType 8 -Direction Inbound -Action Allow`.
>
> ![ICMPv4 protocol selection](img/windows-firewall-protocol.png)

## 5. Authentication

hostpilot connects as `DEFAULT_WINDOWS_USER` (default `Administrator`) unless a
different user is set for the host in `hosts.conf`. The account must be a member
of the local **Administrators** group.

### Recommended: SSH keys

For members of the Administrators group, Windows OpenSSH ignores
`%USERPROFILE%\.ssh\authorized_keys` and reads
**`C:\ProgramData\ssh\administrators_authorized_keys`** instead. The file must
only be accessible by Administrators and SYSTEM, otherwise sshd silently
ignores it.

1. On the **admin workstation**, print your public key:

   ```bash
   cat ~/.ssh/id_ed25519.pub          # create one with: ssh-keygen -t ed25519
   ```

2. On the **Windows server** (PowerShell as Administrator), paste it into the
   file and fix the permissions:

   ```powershell
   $key = 'ssh-ed25519 AAAA...your-key... you@workstation'
   Add-Content -Path C:\ProgramData\ssh\administrators_authorized_keys -Value $key -Encoding ascii
   icacls.exe "C:\ProgramData\ssh\administrators_authorized_keys" /inheritance:r /grant "Administrators:F" /grant "SYSTEM:F"
   ```

3. Test from the workstation - no password prompt must appear:

   ```bash
   ssh -o BatchMode=yes Administrator@192.168.56.30 hostname
   ```

Once keys work you can disable password logins in
`C:\ProgramData\ssh\sshd_config` (`PasswordAuthentication no`) and run
`Restart-Service sshd`.

### Optional: password via sshpass

If keys are not an option, hostpilot can log in with a password using
[`sshpass`](https://sourceforge.net/projects/sshpass/) (`sudo apt install sshpass`
/ `sudo dnf install sshpass`). The password is handed to `sshpass` through an
environment variable (`sshpass -e`), so it never appears in the process list,
in the logs or in the repository. Provide it in **one** of these ways:

- environment variable, e.g. for a single run:

  ```bash
  read -rsp 'Windows password: ' HOSTPILOT_WINDOWS_PASSWORD; export HOSTPILOT_WINDOWS_PASSWORD
  hostpilot status -t windows
  ```

- a `secrets` file next to `hostpilot.conf` (hostpilot refuses to use it
  unless its permissions are `600`):

  ```bash
  install -m 600 /dev/null ~/.config/hostpilot/secrets
  echo 'WINDOWS_PASSWORD=your-password' >> ~/.config/hostpilot/secrets
  ```

- in the interactive menu: the first time you select Windows hosts in a
  session (and no password is configured and `sshpass` is installed),
  hostpilot offers a password box; leave it empty to use SSH keys. You can
  also set or forget it any time in *Help & settings > Set Windows password*.
  The password is kept in memory only.

If a Windows host refuses the login, the output ends with a hint pointing
here.

Password authentication must be enabled on the server
(`PasswordAuthentication yes` in `C:\ProgramData\ssh\sshd_config`, which is the
default).

## 6. Add the host to the inventory

```bash
hostpilot hosts add win-ad01 192.168.56.30 windows --user Administrator --tags ad
hostpilot hosts check
hostpilot status -t win-ad01
hostpilot monitor sysinfo -t win-ad01
```

## Troubleshooting

| Symptom | Cause / fix |
|---|---|
| `unreachable` | sshd not running or TCP 22 blocked: `Get-Service sshd`, `Get-NetFirewallRule -Name OpenSSH-Server-In-TCP`. From Linux: `nc -vz 192.168.56.30 22`. |
| Key is ignored, password still asked | Wrong file (admins use `administrators_authorized_keys`) or wrong ACL: re-run the `icacls` command above. Check `Get-WinEvent -LogName OpenSSH/Operational -MaxEvents 20`. |
| `secrets file ... must be chmod 600` | `chmod 600 ~/.config/hostpilot/secrets`. |
| `sshpass: command not found` | Install `sshpass`, or switch to key authentication. |
| Update check is slow | The first Windows Update search can take several minutes on a fresh server; this is normal. |
| Backup fails with `tar.exe not found` | `tar.exe` ships with Windows 10 1803+ / Server 2019+. Server 2016 does not have it (see the note at the top). |
