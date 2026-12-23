# hostpilot

[![CI](https://github.com/JoelDin/hostpilot/actions/workflows/ci.yml/badge.svg)](https://github.com/JoelDin/hostpilot/actions/workflows/ci.yml)
[![MCP server](https://github.com/JoelDin/hostpilot/actions/workflows/mcp.yml/badge.svg)](https://github.com/JoelDin/hostpilot/actions/workflows/mcp.yml)
[![MCP](https://img.shields.io/badge/MCP-2026--07--28-8A2BE2)](docs/mcp.md)
[![Platforms](https://img.shields.io/badge/runs%20on-Linux%20%C2%B7%20macOS%20%C2%B7%20Windows-informational)](#requirements)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)

**Agentless fleet management for Linux and Windows servers over plain SSH, with a built-in MCP server so your AI assistant can check on them too.**

hostpilot is a small Bash tool for sysadmins and small IT teams. From one admin machine (Linux, macOS or Windows) it lets you check, monitor, update, reboot, back up and run commands on many servers at once. The servers can be Linux or Windows, and nothing is installed on them: they only need an SSH server.

It has three front-ends over the same engine:

- an **interactive terminal menu** (`hostpilot`), for day-to-day work
- a **scriptable CLI** (`hostpilot status`, `hostpilot backup create ...`) with exit codes and `--json` output, for cron jobs, CI and scripts
- an **MCP server** (`hostpilot-mcp`), so AI assistants like Claude, Codex, Cursor, VS Code Copilot or Gemini can answer *"which servers need a reboot?"* with real data: [read-only by default](#use-it-from-your-ai-assistant-mcp)

<p align="center">
  <img src="docs/img/screenshots/dashboard.png" width="820" alt="hostpilot dashboard: health of all hosts in the dialog terminal UI">
</p>

## Features

| Area | What you can do |
|------|-----------------|
| Status | See which hosts are online (TCP check on the SSH port, so no ICMP firewall rule is needed), and a health dashboard: CPU, memory, worst disk, uptime, pending reboot, failed services |
| Monitoring | CPU, memory, disks, system info, human-readable or `--json` |
| Logs | Recent system logs (journald / syslog / Windows Event Log), `--errors` for errors only |
| Services | List, status, start, stop, restart (systemd / Windows services) |
| Updates | `check` pending updates, `apply` them non-interactively (apt, dnf, yum, zypper, pacman; Windows Update), reboot only if required (`--reboot-if-required`) |
| Power | Reboot or shut down hosts safely (the SSH session returns cleanly) |
| Run | Run any command on many hosts: bash on Linux, PowerShell on Windows |
| Backups | Create (consistent LVM snapshot when possible), list, verify (SHA-256 + gzip), restore (to a staging folder or in place), delete, prune with retention |
| Inventory | Hosts with per-host user, port and tags; target with `all`, `linux`, `windows`, `tag:prod`, names or addresses |
| Audit | Every action is logged: one full log per run plus an audit trail (`hostpilot history`) |
| AI assistants | Built-in [MCP server](#use-it-from-your-ai-assistant-mcp): read-only by default, with confirmations and host allowlists for any change |

Every action runs on many hosts **in parallel** and ends with a per-host result and a summary. `--dry-run` shows what would happen, and destructive actions ask for confirmation (or need `--yes` in scripts).

## Screenshots

<table>
  <tr>
    <td align="center"><img src="docs/img/screenshots/main-menu.png" alt="Main menu" width="420"><br><sub>Main menu</sub></td>
    <td align="center"><img src="docs/img/screenshots/host-picker.png" alt="Host picker with online/offline state" width="420"><br><sub>Pick hosts (online state checked in parallel)</sub></td>
  </tr>
  <tr>
    <td align="center"><img src="docs/img/screenshots/backups.png" alt="Backup list" width="420"><br><sub>Backups with checksum verification</sub></td>
    <td align="center"><img src="docs/img/screenshots/cli.png" alt="Command-line usage" width="420"><br><sub>The same features from the command line</sub></td>
  </tr>
</table>

<sub>Taken against the Docker test lab described below; the two Windows hosts are offline on purpose to show how failures are reported.</sub>

## Use it from your AI assistant (MCP)

`hostpilot-mcp` is a [Model Context Protocol](https://modelcontextprotocol.io) server. Plug it into your assistant and ask about your fleet in plain language: the assistant calls hostpilot's tools and answers with live data from your servers.

<p align="center">
  <img src="docs/img/screenshots/ai-assistant.png" width="820" alt="An AI assistant answering questions about the fleet through hostpilot's MCP server">
</p>

```mermaid
flowchart LR
    A["🤖 AI assistant<br/>Claude · Codex · Cursor<br/>VS Code · Gemini · ..."] <-- "MCP<br/>(stdio or HTTP)" --> M["hostpilot-mcp<br/>policy · confirmations<br/>sanitizer · audit"]
    M -- "--json" --> C["hostpilot CLI"]
    C -- "SSH" --> L["🐧 Linux servers"]
    C -- "SSH" --> W["🪟 Windows servers"]
    C --> D[("audit log<br/>actor=mcp")]
```

**Set it up in 30 seconds** (needs [`uv`](https://docs.astral.sh/uv/getting-started/installation/), `bash` and `ssh`; the hostpilot CLI comes inside the package):

```bash
# check your setup and print a ready-to-paste config for your client
uvx --from git+https://github.com/JoelDin/hostpilot@v1.2.0 hostpilot-mcp doctor

# example: add it to Claude Code
claude mcp add hostpilot -- uvx --from git+https://github.com/JoelDin/hostpilot@v1.2.0 hostpilot-mcp
```

Then ask things like *"Give me a health report of production"*, *"Why is db01 slow? Check its logs and services"* or *"Which hosts have security updates pending?"*

**Works with** Claude Desktop · Claude Code · OpenAI Codex · Cursor · VS Code (Copilot) · Gemini CLI · Windsurf / Devin · Zed · Cline · Continue · LM Studio. Copy-paste configs for each one are in [`mcp/examples/`](mcp/examples/), and it also runs as a Docker image.

**Safe by design.** Giving an AI access to your servers is serious, so the defaults are strict:

| | |
|---|---|
| 👀 **Read-only by default** | Without `--allow-write` the assistant only gets tools that look: status, health, metrics, logs, services, pending updates, backups, history. |
| 🎯 **You choose the hosts** | `--targets` limits what it can see at all, and `--write-targets` what it can change (e.g. `tag:staging`). |
| ✋ **Plan, then confirm** | Every change first returns a dry-run plan and a single-use token, and your client asks you before it runs. |
| 🧱 **Extra opt-ins** | Running arbitrary commands and restoring backups in place each need their own flag. |
| 🧼 **Untrusted output** | What comes back from servers is sanitized, size-capped and labelled as data, not instructions. |
| 📜 **Audited** | Every call lands in hostpilot's audit log with `actor=mcp` and the client's name. |

📖 **Full guide:** [docs/mcp.md](docs/mcp.md): per-client setup, Docker, Windows/macOS notes, all tools, the safety model and troubleshooting. Found a security issue? See [SECURITY.md](SECURITY.md).

## Requirements

**On the admin machine:** `bash` 4.4+, `ssh`, `scp`, `gzip` and `iconv`, plus `sha256sum` or `shasum`. That covers:

- **Linux**: any distribution.
- **macOS**: run `brew install bash` (the built-in bash 3.2 is too old). hostpilot finds the newer bash on its own.
- **Windows**: [Git for Windows](https://gitforwindows.org/) (Git Bash), or WSL. Git Bash support is best effort; it is covered by CI but less battle-tested than Linux.

You also need:

- `dialog` (or `whiptail`) for the interactive menu
- `sshpass`, only if your Windows servers log in with a password instead of keys
- Python 3.11+ and [`uv`](https://docs.astral.sh/uv/) for the MCP server (Docker works too)

**On the servers:**

- **Linux** (Ubuntu 20.04+, Debian 11+, RHEL/Rocky/Alma 8+, and others): an SSH server and key login, as root or as a user with passwordless `sudo`.
- **Windows** (Server 2019+, Windows 10 1809+ / 11): the built-in OpenSSH Server.

Setup guides: [Linux](docs/linux-setup.md) · [Windows](docs/windows-setup.md)

## Install

```bash
git clone https://github.com/JoelDin/hostpilot.git
cd hostpilot
./hostpilot --help              # runs from the folder, nothing to build

# optional: install system-wide (to /usr/local/share/hostpilot + /usr/local/bin/hostpilot)
sudo make install
```

Or install it as a tool with `uv`, which gives you both `hostpilot` and `hostpilot-mcp` on Linux, macOS and Windows:

```bash
uv tool install git+https://github.com/JoelDin/hostpilot@v1.2.0
```

## Quick start

```bash
hostpilot init                                   # creates ~/.config/hostpilot/
hostpilot hosts add web01 192.168.56.10 linux --tags web,prod
hostpilot hosts add db01  192.168.56.20 linux --user admin --tags db,prod
hostpilot hosts add win01 192.168.56.30 windows
hostpilot status                                 # who is online?
hostpilot                                        # open the interactive menu
```

## CLI examples

```bash
hostpilot status --deep -t tag:prod                  # health dashboard for production
hostpilot monitor disk -t linux --json               # machine-readable disk usage
hostpilot logs -t web01 -n 50 --errors
hostpilot services restart nginx -t tag:web
hostpilot update check -t all
hostpilot update apply -t tag:web --reboot-if-required --yes
hostpilot run -t linux -- 'df -h / && uptime'
hostpilot run -t windows -- 'Get-Service sshd | Select-Object Status,Name'
hostpilot reboot -t db01 --dry-run
hostpilot backup create -t tag:prod
hostpilot backup list
hostpilot backup restore web01:latest --to /root/restore    # safe: restore into a folder
hostpilot history
```

Run `hostpilot help COMMAND` for the options of each command.

**Exit codes:** `0` all ok, `1` some host failed or was unreachable, `2` usage or config error, `3` no host reachable. This makes it easy to use from cron:

```cron
# nightly backups of production, keep 7 per host (BACKUP_RETENTION)
0 2 * * *  /usr/local/bin/hostpilot backup create -t tag:prod --yes --quiet
```

With `--quiet`, a run where everything succeeds prints a single summary line, and a failing host prints its full output. The complete output always goes to the run log.

## Configuration

`hostpilot init` creates two files, in `~/.config/hostpilot/` by default. Use `-c DIR` or `HOSTPILOT_CONFIG_DIR` to pick another folder.

**`hosts.conf`** (the inventory):

```
# name     | address        | os      | user  | port | tags
web01      | 192.168.56.10  | linux   | root  | 22   | web,prod
db01       | 192.168.56.20  | linux   | admin |      | db,prod
win-ad01   | 192.168.56.30  | windows |       |      | ad
```

**`hostpilot.conf`** (settings) covers default users and port, SSH key, host-key policy, parallelism, data folder, backup paths, retention and LVM snapshots. Every key is documented in [`config/hostpilot.conf.example`](config/hostpilot.conf.example). Any key can be overridden with an environment variable, such as `HOSTPILOT_PARALLEL=16`.

Logs and backups are stored in `~/.local/share/hostpilot/` (setting `DATA_DIR`).

**Windows passwords:** SSH keys are recommended. If you must use a password, set `HOSTPILOT_WINDOWS_PASSWORD`, put `WINDOWS_PASSWORD=...` in `<config>/secrets` (the file must be `chmod 600`), or type it once in the interactive menu. It is passed to `sshpass` through the environment, so it never appears on the command line or in logs.

## How it works

- **Linux:** each action is a small script in `remote/linux/`. It is streamed over SSH to `bash -s`, so nothing is copied to or left on the server. Non-root users run privileged actions through `sudo -n`.
- **Windows:** each action is a PowerShell 5.1 script in `remote/windows/`. A tiny `-EncodedCommand` bootstrap reads the script from stdin, which avoids cmd.exe quoting problems and command-length limits.
- **Backups:** on Linux the backup streams `tar | gzip` straight over SSH into a local file. When the data is on LVM it first takes a snapshot, so files are consistent while services keep running. On Windows it uses the built-in `tar.exe` plus `scp`. Every archive gets a `.sha256` and a `.meta` file next to it.

## Testing

The project has a Docker lab (Ubuntu 24.04 and Rocky Linux 9 SSH servers, plus deliberately unreachable hosts) and a dependency-free test runner:

```bash
make lint          # shellcheck (Docker) for all Bash code
make lint-ps       # PowerShell syntax check (Docker)
make test          # unit tests, no servers needed
make lab-up        # start the lab containers
make test-lab      # integration tests against the lab
make lab-down

uv run pytest -m "not integration"   # MCP server unit tests
uv run pytest                        # + integration tests against the lab
```

GitHub Actions runs all of these on every push to `main` and on every pull request: the CLI unit tests on Linux, macOS and Windows; the MCP server on Linux, macOS and Windows with Python 3.11 and 3.13; the lab integration tests; an MCP Inspector smoke test; and the Docker image build.

**Honest limitations:**

- The Linux side is tested end to end in CI against real SSH servers. The lab containers have no systemd, so the systemd paths of `services` and `logs` are only tested by hand.
- The Windows scripts are syntax-checked and the PowerShell bootstrap is tested with `pwsh`, but there is no real Windows Server in CI. Try it on one of your own machines before you rely on it.
- LVM snapshot backups are not covered by the automated tests: they need real LVM volumes, which containers don't have. On hosts without LVM, `LVM_SNAPSHOT=auto` falls back to plain `tar`.
- Pressing Ctrl-C stops hostpilot and logs the run as interrupted, but a command that has already started on a server keeps running there.

## Background

hostpilot started as a university Systems Administration project ([ProjectoCompSys](https://github.com/figurophobia/ProjectoCompSys)): a `dialog` menu to reboot, update, monitor and back up a few Linux and Windows VMs. This repository is a full rewrite of it. It keeps the same idea and features, and fixes what was broken: hardcoded passwords, substring host matching, an update script that never upgraded, slow sequential ping checks, backups tied to one specific disk layout, restores that always reported success, and more. It adds a CLI, parallel execution, audit logs, an MCP server for AI assistants, tests and CI.

## License

MIT, see [LICENSE](LICENSE).
