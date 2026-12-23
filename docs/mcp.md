# hostpilot for AI assistants (MCP server)

`hostpilot-mcp` is a [Model Context Protocol](https://modelcontextprotocol.io) server that lets an AI assistant
(Claude Desktop, Claude Code, Codex, Cursor, VS Code Copilot, Gemini CLI, Windsurf/Devin, Zed, Cline, Continue,
LM Studio and others) **look at your servers through hostpilot**. It can check status, read health, metrics, logs,
services, pending updates and backups. If you explicitly allow it, it can also **act** on them: restart services,
install updates, reboot, back up and restore.

It is **read-only by default**. Every change goes through a plan, then a confirmation token, then your approval.
Every action is written to hostpilot's audit log with `actor=mcp`.

> [!TIP]
> Just want to try it? Run the [30-second quick start](#30-second-quick-start), then ask your assistant
> *"Which of my servers need a reboot?"*

**Contents:**
[How it works](#how-it-works) ·
[Quick start](#30-second-quick-start) ·
[Install per client](#install-per-client) ·
[Docker](#docker) ·
[Windows, macOS, Linux](#windows-macos-and-linux) ·
[Configuration](#configuration) ·
[Safety model](#safety-model) ·
[Tools](#tool-reference) ·
[Resources and prompts](#resources-and-prompts) ·
[Example prompts](#example-prompts) ·
[HTTP transport](#http-transport) ·
[Troubleshooting](#troubleshooting) ·
[FAQ](#faq)

---

## How it works

```mermaid
flowchart LR
    subgraph you["Your machine"]
        A["AI assistant<br/>(Claude, Codex, Cursor, VS Code, Gemini...)"]
        M["hostpilot-mcp<br/>policy · tokens · sanitizer"]
        C["hostpilot CLI (bash)<br/>--json"]
        L[("audit log<br/>actor=mcp")]
    end
    subgraph fleet["Your servers (nothing installed)"]
        H1["Linux<br/>sshd"]
        H2["Windows<br/>OpenSSH"]
    end
    A <-- "MCP over stdio<br/>(or HTTP + token)" --> M
    M -- "argv, no shell" --> C
    C -- SSH --> H1
    C -- SSH --> H2
    C --> L
```

- The server is a thin, safe layer over the **same hostpilot CLI** you use in the terminal. It runs it with `--json`
  and returns structured results. The CLI ships inside the Python package, so nothing else needs to be installed.
- It uses **your** hostpilot config (`hosts.conf`, `hostpilot.conf`) and **your** SSH keys. Nothing is installed on
  the servers.
- The assistant only sees what the tools return. It never gets a shell, your keys or your passwords.

---

## 30-second quick start

You need [`uv`](https://docs.astral.sh/uv/getting-started/installation/), `bash` 4.4+ and `ssh`, plus a working
hostpilot inventory. If `hostpilot status` works in your terminal, you're ready.

```bash
# 1. Check the setup. It also prints a ready-to-paste client config.
uvx --from git+https://github.com/JoelDin/hostpilot@v1.2.0 hostpilot-mcp doctor

# 2. Register it with your assistant, for example Claude Code:
claude mcp add --env HOSTPILOT_MCP_TARGETS=all --transport stdio hostpilot -- \
  uvx --from git+https://github.com/JoelDin/hostpilot@v1.2.0 hostpilot-mcp
```

No hostpilot config yet? The package also contains the `hostpilot` CLI:

```bash
uvx --from git+https://github.com/JoelDin/hostpilot@v1.2.0 hostpilot init
uvx --from git+https://github.com/JoelDin/hostpilot@v1.2.0 hostpilot hosts add web01 10.0.0.10 linux --tags prod
```

Or install it once with `uv tool install git+https://github.com/JoelDin/hostpilot@v1.2.0` and run plain
`hostpilot init` / `hostpilot hosts add ...`. See the [main README](../README.md).

> [!NOTE]
> hostpilot is not on PyPI. `uvx --from git+https://github.com/JoelDin/hostpilot@v1.2.0` builds it from the tagged
> source. The first start takes a few seconds, and later starts use uv's cache. For the fastest start, install it once:
> `uv tool install git+https://github.com/JoelDin/hostpilot@v1.2.0`. That gives you the `hostpilot-mcp` and
> `hostpilot` commands, so every config below can use `"command": "hostpilot-mcp", "args": []`.

---

## Install per client

Every example below is **read-only** (`HOSTPILOT_MCP_ALLOW_WRITE=0`). Ready-to-copy files are in
[`mcp/examples/`](../mcp/examples/). To allow changes, see [Configuration](#configuration).

> [!IMPORTANT]
> GUI apps (Claude Desktop, Cursor, VS Code, LM Studio) often don't inherit your shell's `PATH`. If the server
> doesn't start with `uvx: command not found`, use the **absolute path** of `uvx` (`which uvx`, usually
> `~/.local/bin/uvx`, `/opt/homebrew/bin/uvx` on macOS, or `%USERPROFILE%\.local\bin\uvx.exe` on Windows).

<details>
<summary><b>Claude Desktop</b></summary>

Settings → Developer → **Edit Config**. That opens `claude_desktop_config.json`:

| OS | Path |
|---|---|
| macOS | `~/Library/Application Support/Claude/claude_desktop_config.json` |
| Windows | `%APPDATA%\Claude\claude_desktop_config.json` |
| Linux | `~/.config/Claude/claude_desktop_config.json` |

```json
{
  "mcpServers": {
    "hostpilot": {
      "command": "uvx",
      "args": ["--from", "git+https://github.com/JoelDin/hostpilot@v1.2.0", "hostpilot-mcp"],
      "env": {
        "HOSTPILOT_MCP_TARGETS": "all",
        "HOSTPILOT_MCP_ALLOW_WRITE": "0"
      }
    }
  }
}
```

Restart the app after editing. Server logs (its stderr) are written to `mcp-server-hostpilot.log` in
`~/Library/Logs/Claude` (macOS), `%APPDATA%\Claude\logs` (Windows) or `~/.config/Claude/logs` (Linux).
File: [`mcp/examples/claude_desktop_config.json`](../mcp/examples/claude_desktop_config.json)
</details>

<details>
<summary><b>Claude Code</b></summary>

One command (scope `local` by default, `--scope user` for all projects, or `--scope project` to write `.mcp.json`):

```bash
claude mcp add --env HOSTPILOT_MCP_TARGETS=all --transport stdio hostpilot -- \
  uvx --from git+https://github.com/JoelDin/hostpilot@v1.2.0 hostpilot-mcp
```

Keep another option between `--env` and the server name, as above, so the name isn't read as a second env value.

Or commit a project-level `.mcp.json` (Claude Code expands `${VAR}` and `${VAR:-default}`):

```json
{
  "mcpServers": {
    "hostpilot": {
      "command": "uvx",
      "args": ["--from", "git+https://github.com/JoelDin/hostpilot@v1.2.0", "hostpilot-mcp"],
      "env": {
        "HOSTPILOT_MCP_TARGETS": "${HOSTPILOT_MCP_TARGETS:-all}",
        "HOSTPILOT_MCP_ALLOW_WRITE": "0"
      }
    }
  }
}
```

Check with `/mcp`. Prompts show up as `/mcp__hostpilot__fleet_health_report`, and resources can be added with `@`.
Claude Code supports elicitation, so write actions also show a confirmation dialog in interactive sessions.

> [!NOTE]
> **Headless use (`claude -p`, the Agent SDK, CI agents).** In print mode Claude Code cancels every elicitation
> dialog automatically, so writes end with *"the confirmation dialog was dismissed or could not be shown"* and nothing
> runs. That is not a decision by the user. To use write tools headless, start the server with
> `--no-confirm-dialog` (`HOSTPILOT_MCP_CONFIRM_DIALOG=0`). The plan, then confirmation token step stays, so the
> model still has to plan first and repeat the exact arguments, and Claude Code's own permission rules
> (`--allowedTools`) decide which tools may run. Keep `--write-targets` narrow in that setup.
> Each `claude -p` run starts a new server process, and tokens live only in that process: in a multi-turn
> headless flow (`--resume`), the model has to plan again in the turn where it applies. It does this on its own
> when the old token is refused.
File: [`mcp/examples/claude-code.mcp.json`](../mcp/examples/claude-code.mcp.json)
</details>

<details>
<summary><b>OpenAI Codex</b> (CLI, IDE extension)</summary>

```bash
codex mcp add hostpilot --env HOSTPILOT_MCP_TARGETS=all -- \
  uvx --from git+https://github.com/JoelDin/hostpilot@v1.2.0 hostpilot-mcp
```

Then **raise the timeouts** in `~/.codex/config.toml`. The defaults (10 s startup, 60 s per tool) are too short for
a first `uvx` build and for updates or backups:

```toml
[mcp_servers.hostpilot]
command = "uvx"
args = ["--from", "git+https://github.com/JoelDin/hostpilot@v1.2.0", "hostpilot-mcp"]
startup_timeout_sec = 120
tool_timeout_sec = 1800
default_tools_approval_mode = "writes"   # prompt for every tool not marked read-only

[mcp_servers.hostpilot.env]
HOSTPILOT_MCP_TARGETS = "all"
HOSTPILOT_MCP_ALLOW_WRITE = "0"
```

File: [`mcp/examples/codex.config.toml`](../mcp/examples/codex.config.toml)
</details>

<details>
<summary><b>Cursor</b></summary>

Project: `.cursor/mcp.json`. Global: `~/.cursor/mcp.json`. Cursor interpolates `${env:NAME}`, `${userHome}` and
`${workspaceFolder}`.

```json
{
  "mcpServers": {
    "hostpilot": {
      "type": "stdio",
      "command": "uvx",
      "args": ["--from", "git+https://github.com/JoelDin/hostpilot@v1.2.0", "hostpilot-mcp"],
      "env": {
        "HOSTPILOT_MCP_TARGETS": "all",
        "HOSTPILOT_MCP_ALLOW_WRITE": "0"
      }
    }
  }
}
```

File: [`mcp/examples/cursor.mcp.json`](../mcp/examples/cursor.mcp.json)
</details>

<details>
<summary><b>VS Code (GitHub Copilot)</b></summary>

**Portable format** (workspace-root `.mcp.json`, or `~/.copilot/mcp-config.json`), with key `mcpServers`:

```json
{
  "mcpServers": {
    "hostpilot": {
      "type": "stdio",
      "command": "uvx",
      "args": ["--from", "git+https://github.com/JoelDin/hostpilot@v1.2.0", "hostpilot-mcp"],
      "env": {
        "HOSTPILOT_MCP_TARGETS": "all",
        "HOSTPILOT_MCP_ALLOW_WRITE": "0"
      }
    }
  }
}
```

**Editor format** (`.vscode/mcp.json` or the user-profile `mcp.json`), with key `servers`. VS Code labels it
legacy, but it's still supported and allows `inputs` prompts:

```json
{
  "servers": {
    "hostpilot": {
      "type": "stdio",
      "command": "uvx",
      "args": ["--from", "git+https://github.com/JoelDin/hostpilot@v1.2.0", "hostpilot-mcp"],
      "env": {
        "HOSTPILOT_MCP_TARGETS": "${input:hostpilot-targets}",
        "HOSTPILOT_MCP_ALLOW_WRITE": "0"
      }
    }
  },
  "inputs": [
    {
      "id": "hostpilot-targets",
      "type": "promptString",
      "description": "hostpilot: hosts the assistant may see (all, tag:NAME, host1,host2)",
      "default": "all"
    }
  ]
}
```

Or from a terminal (writes the user profile):

```bash
code --add-mcp '{"name":"hostpilot","command":"uvx","args":["--from","git+https://github.com/JoelDin/hostpilot@v1.2.0","hostpilot-mcp"]}'
```

Files: [`mcp/examples/vscode.mcp.json`](../mcp/examples/vscode.mcp.json) (copy to `.mcp.json`) and
[`mcp/examples/vscode-legacy.mcp.json`](../mcp/examples/vscode-legacy.mcp.json) (copy to `.vscode/mcp.json`)
</details>

<details>
<summary><b>Gemini CLI</b></summary>

`~/.gemini/settings.json` (user) or `.gemini/settings.json` (project). `timeout` is in milliseconds.

```json
{
  "mcpServers": {
    "hostpilot": {
      "command": "uvx",
      "args": ["--from", "git+https://github.com/JoelDin/hostpilot@v1.2.0", "hostpilot-mcp"],
      "env": {
        "HOSTPILOT_MCP_TARGETS": "all",
        "HOSTPILOT_MCP_ALLOW_WRITE": "0"
      },
      "timeout": 1800000,
      "trust": false
    }
  }
}
```

Keep `trust: false`: `true` skips every confirmation. Tools appear as `mcp_hostpilot_<tool>`, and prompts become
slash commands. CLI alternative: `gemini mcp add -s user -e HOSTPILOT_MCP_TARGETS=all hostpilot uvx -- --from
git+https://github.com/JoelDin/hostpilot@v1.2.0 hostpilot-mcp`
File: [`mcp/examples/gemini.settings.json`](../mcp/examples/gemini.settings.json)
</details>

<details>
<summary><b>Windsurf / Devin Desktop</b></summary>

Windsurf is now Devin Desktop. Config files: project `.devin/mcp_config.json` (local override
`.devin/mcp_config.local.json`), user `~/.config/devin/mcp_config.json`. Older Windsurf builds used `~/.codeium/windsurf/mcp_config.json`.

```json
{
  "mcpServers": {
    "hostpilot": {
      "command": "uvx",
      "args": ["--from", "git+https://github.com/JoelDin/hostpilot@v1.2.0", "hostpilot-mcp"],
      "env": {
        "HOSTPILOT_MCP_TARGETS": "all",
        "HOSTPILOT_MCP_ALLOW_WRITE": "0"
      }
    }
  }
}
```

File: [`mcp/examples/devin.mcp_config.json`](../mcp/examples/devin.mcp_config.json)
</details>

<details>
<summary><b>Zed</b></summary>

Command palette → `zed: open settings file`, then add a `context_servers` entry. Zed supports tools and prompts.
It doesn't support resources or elicitation, so you approve write tools through its tool permissions.

```jsonc
{
  "context_servers": {
    "hostpilot": {
      "command": "uvx",
      "args": ["--from", "git+https://github.com/JoelDin/hostpilot@v1.2.0", "hostpilot-mcp"],
      "env": {
        "HOSTPILOT_MCP_TARGETS": "all",
        "HOSTPILOT_MCP_ALLOW_WRITE": "0"
      }
    }
  }
}
```

Per-tool permissions: `agent.tool_permissions` with keys like `mcp:hostpilot:reboot_hosts`.
File: [`mcp/examples/zed.settings.json`](../mcp/examples/zed.settings.json)
</details>

<details>
<summary><b>Cline</b></summary>

IDE: MCP Servers → Configure. CLI: `~/.cline/data/settings/cline_mcp_settings.json` (or `$CLINE_MCP_SETTINGS_PATH`).

```json
{
  "mcpServers": {
    "hostpilot": {
      "command": "uvx",
      "args": ["--from", "git+https://github.com/JoelDin/hostpilot@v1.2.0", "hostpilot-mcp"],
      "env": {
        "HOSTPILOT_MCP_TARGETS": "all",
        "HOSTPILOT_MCP_ALLOW_WRITE": "0"
      },
      "disabled": false,
      "autoApprove": ["list_hosts", "check_status", "get_health"]
    }
  }
}
```

Only auto-approve read-only tools. File: [`mcp/examples/cline_mcp_settings.json`](../mcp/examples/cline_mcp_settings.json)
</details>

<details>
<summary><b>Continue</b></summary>

Save as `.continue/mcpServers/hostpilot.yaml`. MCP tools are available in **agent** mode only. Any of the JSON files
above also works when dropped into `.continue/mcpServers/`.

```yaml
name: hostpilot
version: 1.2.0
schema: v1
mcpServers:
  - name: hostpilot
    type: stdio
    command: uvx
    args:
      - "--from"
      - "git+https://github.com/JoelDin/hostpilot@v1.2.0"
      - "hostpilot-mcp"
    env:
      HOSTPILOT_MCP_TARGETS: "all"
      HOSTPILOT_MCP_ALLOW_WRITE: "0"
```

File: [`mcp/examples/continue.hostpilot.yaml`](../mcp/examples/continue.hostpilot.yaml)
</details>

<details>
<summary><b>LM Studio</b></summary>

Program tab (right sidebar) → **Install → Edit mcp.json**. LM Studio follows Cursor's `mcpServers` notation:

```json
{
  "mcpServers": {
    "hostpilot": {
      "command": "uvx",
      "args": ["--from", "git+https://github.com/JoelDin/hostpilot@v1.2.0", "hostpilot-mcp"],
      "env": {
        "HOSTPILOT_MCP_TARGETS": "all",
        "HOSTPILOT_MCP_ALLOW_WRITE": "0"
      }
    }
  }
}
```

Local models have small context windows. Keep `HOSTPILOT_MCP_MAX_OUTPUT` low (e.g. `8000`) and target a few hosts at a time.
File: [`mcp/examples/lmstudio.mcp.json`](../mcp/examples/lmstudio.mcp.json)
</details>

<details>
<summary><b>Any other MCP client</b></summary>

Every stdio client needs the same three things: command `uvx`, args
`["--from", "git+https://github.com/JoelDin/hostpilot@v1.2.0", "hostpilot-mcp"]`, and optional `HOSTPILOT_*` env
vars. Clients that only support remote servers can use the [HTTP transport](#http-transport).
</details>

---

## Docker

The image `ghcr.io/joeldin/hostpilot-mcp` contains the server **and** the CLI, with bash, OpenSSH, sshpass, gzip and
coreutils. It runs anywhere Docker runs (Linux, macOS, Windows), with no local Python or bash needed.

```bash
docker run -i --rm \
  -v ~/.config/hostpilot:/home/hostpilot/.config/hostpilot:ro \
  -v ~/.ssh:/home/hostpilot/.ssh:ro \
  -v ~/.local/share/hostpilot:/home/hostpilot/.local/share/hostpilot \
  ghcr.io/joeldin/hostpilot-mcp:1.2.0
```

> [!WARNING]
> stdio needs **`-i`** (keep stdin open) and must **not** use `-t`, because a TTY corrupts the JSON-RPC stream.
> `--rm` removes the container when the client disconnects.

| Mount (inside the container) | What | Mode |
|---|---|---|
| `/home/hostpilot/.config/hostpilot` | `hostpilot.conf`, `hosts.conf`, `secrets` | `ro` is fine |
| `/home/hostpilot/.ssh` | private keys, `known_hosts`, `config` | `ro` |
| `/home/hostpilot/.ssh/known_hosts` | optional: mount this file **rw** on top of the read-only `~/.ssh` so `accept-new` can record new host keys | `rw` |
| `/home/hostpilot/.local/share/hostpilot` | `DATA_DIR`: run logs, audit log (`hostpilot history`), backups | `rw` |

Client config (Claude Desktop, Cursor and others). Use **absolute paths**, because most clients don't expand `~` or
`${HOME}` in `args`:

```json
{
  "mcpServers": {
    "hostpilot": {
      "command": "docker",
      "args": [
        "run", "-i", "--rm",
        "-v", "/home/YOU/.config/hostpilot:/home/hostpilot/.config/hostpilot:ro",
        "-v", "/home/YOU/.ssh:/home/hostpilot/.ssh:ro",
        "-v", "/home/YOU/.local/share/hostpilot:/home/hostpilot/.local/share/hostpilot",
        "-e", "HOSTPILOT_MCP_TARGETS=all",
        "-e", "HOSTPILOT_MCP_ALLOW_WRITE=0",
        "ghcr.io/joeldin/hostpilot-mcp:1.2.0"
      ]
    }
  }
}
```

File: [`mcp/examples/docker.mcp.json`](../mcp/examples/docker.mcp.json). On Windows the paths look like
`C:\\Users\\YOU\\.ssh:/home/hostpilot/.ssh:ro`.

<details>
<summary><b>Docker details: paths in hostpilot.conf, UID, networking, CLI in the image</b></summary>

- **Paths in `hostpilot.conf`.** If `SSH_KEY`, `SSH_KNOWN_HOSTS` or `DATA_DIR` hold absolute host paths (e.g.
  `/home/you/.ssh/id_ed25519`), they don't exist inside the container. Either leave them empty (the defaults point at
  the mounts above) or override them with env vars, which beat the config file:
  `-e HOSTPILOT_SSH_KEY=/home/hostpilot/.ssh/id_ed25519 -e HOSTPILOT_DATA_DIR=/home/hostpilot/.local/share/hostpilot`.
- **UID.** The container user is `hostpilot` with UID/GID **1000**, so it can read a 0600 key owned by the first
  user of a typical Linux desktop. If your UID is different, rebuild with
  `docker build --build-arg UID=$(id -u) --build-arg GID=$(id -g) -t hostpilot-mcp:local .`.
  OpenSSH refuses to run for a UID that has no `/etc/passwd` entry, so `--user` alone isn't enough.
  On Docker Desktop (macOS and Windows), bind mounts are readable whatever the UID.
- **Networking.** The default bridge network reaches anything your machine can route to. To reach hosts on
  `127.0.0.1` (SSH tunnels, local labs), use `--network host` (Linux).
- **SELinux (Fedora, RHEL, Rocky).** Bind mounts are blocked unless they carry a container label. Add `:z` to the
  **data** mount (`...:/home/hostpilot/.local/share/hostpilot:z`), and to the others if reads fail too. Use `:z`, never
  `:Z`, and prefer mounting dedicated directories over your whole `~/.ssh`: the flag relabels the host directory.
- **The CLI is in the image too:** `docker run --rm -it --entrypoint hostpilot -v ... ghcr.io/joeldin/hostpilot-mcp:1.2.0 status`
  (`-t` is fine here, because this isn't MCP).
- **Doctor:** `docker run -i --rm -v ... ghcr.io/joeldin/hostpilot-mcp:1.2.0 doctor`. Inside the container it prints
  the `docker run` client config (with `/home/YOU` placeholders for your paths) instead of the `uvx` one.
- **Build it yourself:** `docker build -t hostpilot-mcp:dev .` from the repo root.
- **Try it against the test lab** (contributors; `tests/lab/lab.sh up` first). The lab's `hostpilot.conf` holds host
  paths, so the key and data dir are overridden:

  ```bash
  mkdir -p /tmp/hp-data
  # Inspector options first, then `--`, so it doesn't swallow docker's -e/-v flags
  npx -y @modelcontextprotocol/inspector@2.20.0 --cli \
    --method tools/call --tool-name get_health --tool-arg targets=tag:lab -- \
    docker run -i --rm --network host \
      -v "$PWD/tests/lab/config:/home/hostpilot/.config/hostpilot:ro" \
      -v "$PWD/tests/lab/.keys:/home/hostpilot/.ssh:ro" \
      -v /tmp/hp-data:/home/hostpilot/.local/share/hostpilot:z \
      -e HOSTPILOT_SSH_KEY=/home/hostpilot/.ssh/id_ed25519 \
      -e HOSTPILOT_DATA_DIR=/home/hostpilot/.local/share/hostpilot \
      hostpilot-mcp:dev
  ```

</details>

---

## Windows, macOS and Linux

The server is pure Python, and the bundled hostpilot CLI needs **bash 4.4+** and **OpenSSH**. `hostpilot-mcp`
finds bash by itself:

| OS | How bash is found | What to install |
|---|---|---|
| **Linux** | `bash` on `PATH` | nothing (bash, ssh and coreutils are standard) |
| **macOS** | Homebrew bash first (`/opt/homebrew/bin/bash`, `/usr/local/bin/bash`), because `/bin/bash` is 3.2 | `brew install bash` |
| **Windows** | `HOSTPILOT_BASH`, else **Git Bash** (`%ProgramFiles%\Git\bin\bash.exe`, or next to `git.exe`), else **WSL** (`wsl.exe -e bash`) | [Git for Windows](https://git-scm.com/download/win) (includes bash and OpenSSH), or WSL |
| **anywhere** | inside the image | Docker: see [Docker](#docker) |

Run `hostpilot-mcp doctor` to see which bash, hostpilot script and config dir it picked.

<details>
<summary><b>Windows notes</b></summary>

- **Git Bash** is the simplest route. Install Git for Windows, then `uv tool install
  git+https://github.com/JoelDin/hostpilot@v1.2.0`. Your keys in `%USERPROFILE%\.ssh` are used.
- If bash lives somewhere unusual, set it explicitly ([`mcp/examples/windows-gitbash.mcp.json`](../mcp/examples/windows-gitbash.mcp.json)):

  ```json
  "env": { "HOSTPILOT_BASH": "C:\\Program Files\\Git\\bin\\bash.exe" }
  ```

- With **WSL**, the CLI runs inside your WSL distribution, so it uses the WSL user's `~/.ssh` and
  `~/.config/hostpilot`, not the Windows ones. Point `HOSTPILOT_CONFIG_DIR` at a path that WSL can read, or keep the
  config inside WSL.
- `uvx.exe` can be started directly by every client, so you don't need a `cmd /c` wrapper (that's only for `.cmd`
  shims like `npx`).
- Windows support is **best effort**. In CI, the CLI unit tests run under Git Bash (`Unit tests (windows-latest)` in
  [`ci.yml`](../.github/workflows/ci.yml)), and the server's Windows tests ([`mcp.yml`](../.github/workflows/mcp.yml))
  use a fake CLI plus one end-to-end check that runs the bundled CLI through Git Bash and verifies that a command
  with quotes, `*`, `$var` and backslashes arrives unchanged. The server runs Git Bash with `MSYS=noglob` and
  `MSYS2_ARG_CONV_EXCL=*`, so arguments are never glob-expanded or path-converted on the way.
- Docker Desktop is the zero-surprise option if Git Bash gives you trouble.

</details>

<details>
<summary><b>macOS notes</b></summary>

- `brew install bash`. The server picks Homebrew's bash automatically, and the CLI re-executes itself with it if
  started from `/bin/bash`.
- GUI apps don't see Homebrew's `PATH`. Use `/opt/homebrew/bin/uvx` (Apple silicon), `/usr/local/bin/uvx` (Intel) or
  `~/.local/bin/uvx` as `command`.

</details>

---

## Configuration

Every flag has an environment variable, so you can set everything from a client's `env` block. Flags win over env vars.

| Flag | Env var | Default | Meaning |
|---|---|---|---|
| `--config DIR` | `HOSTPILOT_CONFIG_DIR` | hostpilot's default (`~/.config/hostpilot`) | config dir passed to the CLI |
| `--targets EXPR` | `HOSTPILOT_MCP_TARGETS` | `all` | hosts the server may **see at all**. Others are invisible and refused |
| `--allow-write` / `--no-allow-write` | `HOSTPILOT_MCP_ALLOW_WRITE=1` | off | register the state-changing tools |
| `--write-targets EXPR` | `HOSTPILOT_MCP_WRITE_TARGETS` | same as `--targets` | hosts the write tools may touch |
| `--allow-run-command` / `--no-allow-run-command` | `HOSTPILOT_MCP_ALLOW_RUN=1` | off | also register `run_command` (needs `--allow-write`) |
| `--allow-restore-in-place` / `--no-allow-restore-in-place` | `HOSTPILOT_MCP_ALLOW_RESTORE_IN_PLACE=1` | off | allow restores onto `/` or `C:\`. Otherwise only to a staging dir |
| `--confirm-dialog` / `--no-confirm-dialog` | `HOSTPILOT_MCP_CONFIRM_DIALOG=0` | on | ask the user in an elicitation dialog before a write runs. Turn off for headless clients that cancel every dialog; the plan, then token step stays |
| `--transport stdio\|http` | `HOSTPILOT_MCP_TRANSPORT` | `stdio` | see [HTTP transport](#http-transport) |
| `--host` / `--port` | `HOSTPILOT_MCP_HOST` / `HOSTPILOT_MCP_PORT` | `127.0.0.1` / `8765` | HTTP only |
| `--auth-token` | `HOSTPILOT_MCP_TOKEN` | none | HTTP bearer token. **Required** off loopback (prefer the env var). Never passed on to the CLI or ssh |
| `--allowed-hosts NAMES` | `HOSTPILOT_MCP_ALLOWED_HOSTS` | none | HTTP off loopback: the only `Host`/`Origin` names accepted (comma-separated), e.g. `mcp.lan,10.0.0.5` |
| `--max-output-chars N` | `HOSTPILOT_MCP_MAX_OUTPUT` | `20000` | text budget per tool result, shared between hosts |
| `--timeout SEC` | `HOSTPILOT_MCP_TIMEOUT` | `120` | timeout of read tools |
| `--long-timeout SEC` | `HOSTPILOT_MCP_LONG_TIMEOUT` | `1800` | timeout of updates, backups and power actions |
| `--log-level` | `HOSTPILOT_MCP_LOG_LEVEL` | `INFO` | logging to stderr (never stdout) |
| `--hostpilot-bin PATH` | `HOSTPILOT_BIN` | bundled copy | use another hostpilot script (e.g. a git checkout) |
| `--bash PATH` | `HOSTPILOT_BASH` | auto-detect | bash executable |

Target expressions are the CLI's: `all`, `linux`, `windows`, `tag:NAME`, host names or addresses, combined with
commas (`tag:prod,win-ad01`).

The `--no-...` forms switch off a permission that an env var turned on, e.g. `HOSTPILOT_MCP_ALLOW_WRITE=1` in your
shell profile but `--no-allow-write` in one client's args.

Also: `hostpilot-mcp --version`, `hostpilot-mcp --help`, and `hostpilot-mcp doctor`. Doctor checks Python, bash, the
hostpilot script, the config dir, inventory and ssh, prints the effective policy and a client config, and exits
non-zero on problems. The config is pinned to the running version (`@v1.2.0`), uses an absolute
`HOSTPILOT_CONFIG_DIR`, and doctor also prints the absolute path of `uvx` for GUI apps that don't see your `PATH`.

**Typical setups:**

```bash
# Look but don't touch (default)
hostpilot-mcp

# Let it restart services and patch staging, but never touch production
hostpilot-mcp --allow-write --write-targets tag:staging

# The assistant only ever sees the web tier
hostpilot-mcp --targets tag:web
```

---

## Safety model

An assistant with SSH access to your fleet is powerful, so hostpilot-mcp layers several independent safeguards.
**All of them are enforced by the server**, whatever the client does.

| Layer | What it does |
|---|---|
| **Read-only by default** | Without `--allow-write`, the write tools **aren't registered at all**, so the model can't even see them. `run_command` also needs `--allow-run-command`. |
| **Target allowlists** | `--targets` limits what the server can see. `--write-targets` limits what it can change. The server reads the inventory (`hostpilot hosts list --json`) and resolves every request's target expression itself, with the same rules as the CLI, then passes the CLI the explicit host names. If any host falls outside the allowlist, the call is refused and the error names the offending hosts. |
| **Plan → apply** | The first call to any write tool runs a **dry run** and returns the plan (exactly what would run on each host) plus a `confirmation_token`. Nothing has executed at that point. |
| **Confirmation token** | The token is an HMAC over the tool name, the exact arguments, the hosts resolved for the plan with their inventory entry (address, port, user, OS) and, for backup tools, the concrete backup ids, plus an expiry (5 minutes), keyed per server process. It works once. If you change an argument, wait too long or reuse it, the call is refused. It is also refused if the hosts or backups behind the plan change: a host added, removed or re-pointed in `hosts.conf`, or a new backup that makes `HOST:latest` mean another archive. Unknown arguments are rejected too, so a stale argument name fails loudly. |
| **Human confirmation** | When the client supports MCP **elicitation** (e.g. Claude Code, VS Code, Cursor), the server also asks *you* in a dialog before executing: tick *"Yes, run exactly this plan"* and accept. If you decline or leave the box unticked, nothing runs and the model is told you declined. If the dialog is dismissed or the client cancels it on its own (headless/print mode), nothing runs either, and the model is told that no one was asked. `--no-confirm-dialog` turns the dialog off for headless clients: the plan, then token step stays. The dialog text is one line built from validated values: no argument can add lines to it. Write tools are annotated `destructiveHint`, so most clients ask for approval of each call anyway. |
| **Untrusted output** | Logs and command output come from the servers and may contain text written by attackers. Output is stripped of ANSI escapes, control characters and invisible Unicode (zero-width and bidi characters, the Unicode TAG block used for "ASCII smuggling", line/paragraph separators, soft hyphens, variation selectors and every other format character), truncated (`truncated: true` + dropped char count) and kept in its own fields (`output`, `data`, `error`). Every result starts with a `notice` field saying those fields are untrusted data, and the text result carries the same warning in a separate block, so the model sees it whichever form the client passes on. A host cannot step outside its own entry: results that name a host that was not requested, or name one twice, are refused as forged (the CLI also only accepts one complete JSON object per host). Text that could not be encoded, such as lone surrogates, is removed, so no host output can crash the server. |
| **No shell injection** | On Linux and macOS the CLI is started with an argv list, never through a shell. On Windows, the command line passed to Git Bash/WSL is a fixed bootstrap (`bash -c 'IFS=; set -f; eval $HOSTPILOT_BOOT'`), and the real arguments travel shell-quoted (`shlex.quote`) in the `HOSTPILOT_BOOT` environment variable. The Windows command line would otherwise be re-parsed and altered. No user or model input is ever parsed by a shell unquoted. Host names, service names, backup ids and backup paths are validated, and `run_command`'s command is always one argument after `--`. |
| **Audit trail** | Every call is logged by hostpilot with `actor=mcp` (and the client name when known). Review it with `hostpilot history` or the `get_history` tool. |
| **Rate limits** | At most 600 CLI runs and 30 write-tool calls (plans and applies) per minute, **per server process**. Over HTTP, all clients of one server share them. Over the limit the call fails with *"rate limit: ... try again in Ns"*. Both limits are checked before the confirmation token is used: if the dialog can't be shown because of the limit, the call fails without running anything and the token stays valid until it expires, so the same call can simply be repeated a minute later. You are never asked to approve a call that would then be refused, and nothing ever runs without the dialog when the dialog is on. |
| **Timeouts and cancellation** | Every call has a timeout. On timeout or cancellation the **local** process tree (bash, ssh) is killed. A command that already started on a host may keep running there (an update, a long `run_command`): the error says so, and for write tools it tells the model to check `get_history` / `check_status` / `check_updates` before retrying, because the token was already used. |
| **Restores** | Without `--allow-restore-in-place`, `restore_backup` only extracts into a staging directory. The destination is normalized first (`//`, trailing slashes) and refused when it is relative, contains `.` or `..`, is any spelling of the root (`/`, `C:\`, `C:/`, `\\?\C:\`...), is a UNC or device path, is top-level on Linux (`/tmp`: use `/tmp/restore`), or is under `/proc`, `/sys`, `/dev`, `/run` or their symlinks `/var/run`, `/var/lock`. On Windows it is also refused when it is inside `C:\Windows`, `Program Files` or `ProgramData`, or contains `:` after the drive (alternate data streams), `< > " \| ? *`, an 8.3 short name (`PROGRA~1`) or a reserved device name (`CON`, `NUL`, `COM1`, `LPT1`..., with or without extension). The checks are lexical: they don't follow symlinks that exist on the host. |

```mermaid
sequenceDiagram
    autonumber
    participant U as You
    participant A as Assistant
    participant S as hostpilot-mcp
    participant H as Hosts
    A->>S: reboot_hosts(targets="web01")
    S->>S: policy: write allowed? web01 in --write-targets?
    S->>H: hostpilot reboot --dry-run --json
    S-->>A: confirmation_required + plan + token (5 min)
    A->>U: "This will reboot web01. OK?"
    U-->>A: yes
    A->>S: reboot_hosts(targets="web01", confirmation_token=...)
    S->>S: verify token (same tool, same args, not expired, unused)
    S->>U: elicitation dialog (if the client supports it)
    U-->>S: accept
    S->>H: hostpilot reboot --yes --json
    S-->>A: per-host result (audit: actor=mcp)
```

> [!NOTE]
> **Expect up to three approvals per change** in clients that ask before every tool call (Claude Code, Codex...):
> the client asks before the plan call and before the apply call, and the server's own dialog asks once more before
> anything runs. Only the last one is enforced by the server; the plan call changes nothing.

> [!CAUTION]
> Tool results go to whatever model your assistant uses, and that may be a cloud service. Use `--targets` to keep
> hosts whose logs you can't share out of reach.

Found a security problem? Please report it privately: see [SECURITY.md](../SECURITY.md), which also
summarizes the threat model.

---

## Tool reference

Read-only tools are always available. Write tools need `--allow-write`. Every write tool takes an optional
`confirmation_token` (see [Plan → apply](#safety-model)). Every tool returns structured content and the same data as
a JSON text block, so clients that ignore structured output still work.

Annotations below are the ones the server actually sends (a test compares them with the code). Read tools are all
`readOnlyHint: true` and `idempotentHint: true`. "open-world" means the tool talks to remote hosts.

| Tool | Parameters | What it does | Kind | Annotations |
|---|---|---|---|---|
| `list_hosts` | `targets="all"` | inventory: names, addresses, OS, user, port, tags | read | read-only |
| `check_status` | `targets="all"` | reachability and SSH latency per host | read | read-only, open-world |
| `get_health` | `targets="all"` | dashboard: CPU, memory, worst disk, uptime, reboot required, failed services, warnings | read | read-only, open-world |
| `get_metrics` | `metric` (`cpu`/`memory`/`disk`/`sysinfo`), `targets="all"` | one metric per host | read | read-only, open-world |
| `get_logs` | `targets="all"`, `lines=100` (max 500), `errors_only=false` | recent system logs (journald, syslog, Event Log) | read | read-only, open-world |
| `list_services` | `targets="all"` | services with state and description | read | read-only, open-world |
| `get_service_status` | `name`, `targets="all"` | one service: active, enabled, description | read | read-only, open-world |
| `check_updates` | `targets="all"` | pending updates, security updates, reboot required, package list | read | read-only, open-world |
| `list_backups` | `targets="all"` | backups in the local store, per host | read | read-only |
| `verify_backups` | `backup_ids=[]` (empty = all) | SHA-256 and gzip check of backups | read | read-only |
| `get_history` | `limit=20` | last N audit records (who, actor, what, which hosts and backup ids, result) | read | read-only |
| `manage_service` | `name`, `action` (`start`/`stop`/`restart`), `targets` | start, stop or restart a service | write | destructive, open-world |
| `apply_updates` | `targets`, `reboot_if_required=false` | install pending updates. With `reboot_if_required=true`, reboots only the hosts that need it afterwards. Each host reports `reboot_required` and `rebooted` | write | destructive, open-world |
| `reboot_hosts` | `targets` | reboot hosts cleanly | write | destructive, open-world |
| `shutdown_hosts` | `targets` | power hosts off | write | destructive, open-world |
| `create_backup` | `targets`, `paths=""` (empty = configured paths; absolute, space separated, or `;` for Windows) | back up into the local store (LVM snapshot when possible). Destructive because `BACKUP_RETENTION` may delete the oldest backups afterwards: the plan names the backups that would be deleted | write | destructive, open-world |
| `restore_backup` | `backup_id` (exact id or `HOST:latest`; a bare host name is refused), `target_host=""`, `destination=""` | restore to a staging `destination` (in place only with `--allow-restore-in-place`). `target_host` may be **another** writable host of the same OS: see below | write | destructive, open-world |
| `delete_backups` | `backup_ids` (exact ids or `HOST:latest`) | delete local backups | write | destructive, idempotent |
| `prune_backups` | `targets`, `keep` | keep the newest `keep` backups per host, delete the rest | write | destructive, idempotent |
| `run_command` | `command`, `targets`, `sudo=false` | run a command (bash on Linux, PowerShell on Windows). Needs `--allow-run-command` | write | destructive, open-world |

Every write tool also takes `confirmation_token=""`. Write tools have **no default target**: the model must name
the hosts.

**Cross-host restores.** `restore_backup` can restore the backup of any host the server can **see** onto any host it
may **change**, e.g. a backup of `db01` (visible, read-only) into `/root/restore` on `db02` (writable). This is on
purpose (copying configs to a rebuilt server), but it means files of a read-only host can land on a writable one.
The plan says so (*"a backup of db01, restored onto another host"*). If that is not acceptable, keep such hosts out
of `--targets`. `HOST:latest` is resolved to a concrete id when the plan is made, so a backup created between plan
and apply can never be restored or deleted by mistake: the token is refused instead.

Per-host results look like the CLI's `--json` output:
`{"host","address","os","ok","status":"ok|failed|unreachable|would_run","rc","duration_ms","data","output","error"}`,
plus `dry_run`, `reboot_required` / `rebooted` (`apply_updates`) and `extra` (other fields the CLI sent, e.g. the
`id`, `target` and `destination` of a restore). `output` is empty when it would only repeat `error`.
One unreachable host doesn't make the call fail: you get a per-host status and a summary. Configuration and usage
errors come back as tool errors with the CLI's message, so the model can correct itself.

---

## Resources and prompts

These are extras: many clients ignore them, and no tool depends on them.

| Resource | Content |
|---|---|
| `hostpilot://inventory` | the visible inventory (JSON) |
| `hostpilot://hosts/{name}` | one host (template) |
| `hostpilot://history` | recent audit records |
| `hostpilot://backups` | backup list |
| `hostpilot://policy` | the effective safety policy: visible targets, write targets, enabled tool groups, whether the confirmation dialog is on, timeouts, rate limits |

| Prompt | What it does |
|---|---|
| `fleet_health_report(targets="all")` | walks the model through `check_status` → `get_health` → `check_updates` and asks for a short report |
| `diagnose_host(host)` | health, failed services, error logs and pending updates (`check_updates`) for one host, ending in a diagnosis |
| `plan_patching(targets)` | checks pending updates and reboot needs, and proposes an order and a maintenance plan (read-only) |

---

## Example prompts

- *"Which production servers need a reboot?"*
- *"Give me a health report of the fleet. Anything with a disk over 85 %?"*
- *"Why is web02 slow? Check its load, memory and the last error logs."*
- *"Which hosts have pending security updates? Make a patching plan, staging first."*
- *"Is nginx running on every host tagged web?"*
- *"List the backups of db01 and verify the last three."*
- *"What did the assistant change yesterday?"* (uses `get_history`, filtered on `actor=mcp`)
- With `--allow-write`: *"Restart php-fpm on web01"* or *"Apply updates to tag:staging and reboot the ones that need it"*.
  The assistant shows you the plan, then asks before it runs.

---

## HTTP transport

stdio is the default and the safest option, because only the client that started the server can talk to it. Use
Streamable HTTP for clients that only speak HTTP, or to share one server:

```bash
export HOSTPILOT_MCP_TOKEN=$(openssl rand -hex 32)
hostpilot-mcp --transport http                      # http://127.0.0.1:8765/mcp
```

- Binds to **127.0.0.1** by default, with DNS-rebinding protection (requests with a foreign `Host` header get `421`).
- When a token is set, every request needs `Authorization: Bearer <token>` (scheme case-insensitive, token checked
  in constant time). The token is never passed on to the CLI or ssh.
- Browser-based clients: CORS preflights (`OPTIONS`) from `localhost`/`127.0.0.1` origins (and the
  `--allowed-hosts` names) are answered without a token; the actual requests still need it.
- Binding to anything other than loopback (`--host 0.0.0.0`) **refuses to start without a token**. Put TLS in front
  of it with a reverse proxy.
- In Docker: `docker run --rm -p 127.0.0.1:8765:8765 -e HOSTPILOT_MCP_TOKEN ... ghcr.io/joeldin/hostpilot-mcp:1.2.0
  --transport http --host 0.0.0.0`. Inside the container, a non-loopback bind is needed, so the token is too.
  Off loopback, the bearer token is what protects the server (a rebinding web page can't send it). To keep the
  `Host`/`Origin` check too, list the names clients use: `--allowed-hosts mcp.lan,10.0.0.5`. Publish the port on
  loopback only (`-p 127.0.0.1:...`) unless a TLS proxy sits in front.

<details>
<summary><b>Client configs for HTTP</b></summary>

Claude Code:

```bash
claude mcp add --transport http hostpilot http://127.0.0.1:8765/mcp --header "Authorization: Bearer $HOSTPILOT_MCP_TOKEN"
```

Codex (`~/.codex/config.toml`):

```toml
[mcp_servers.hostpilot]
url = "http://127.0.0.1:8765/mcp"
bearer_token_env_var = "HOSTPILOT_MCP_TOKEN"
tool_timeout_sec = 1800
```

VS Code (`.vscode/mcp.json`):

```json
{
  "servers": {
    "hostpilot": {
      "type": "http",
      "url": "http://127.0.0.1:8765/mcp",
      "headers": { "Authorization": "Bearer ${input:hostpilot-token}" }
    }
  },
  "inputs": [{ "id": "hostpilot-token", "type": "promptString", "description": "hostpilot MCP token", "password": true }]
}
```

Gemini CLI: `"hostpilot": { "httpUrl": "http://127.0.0.1:8765/mcp", "headers": { "Authorization": "Bearer ..." } }`

Cline: `"type": "streamableHttp"` with `"url"`. Without the type it defaults to legacy SSE.

Test it with the MCP Inspector:
`npx -y @modelcontextprotocol/inspector@2.20.0 --cli http://127.0.0.1:8765/mcp --transport http --method tools/list`
(add `--header "Authorization: Bearer $HOSTPILOT_MCP_TOKEN"` when a token is set).
</details>

ChatGPT's custom connectors need a public HTTPS URL with OAuth. hostpilot-mcp only implements a static bearer token,
so it isn't supported there out of the box.

---

## Troubleshooting

<details>
<summary><b>The server doesn't start / "uvx: command not found"</b></summary>

Use the absolute path to `uvx` in the client config (GUI apps don't inherit your shell `PATH`). Run
`uvx --from git+https://github.com/JoelDin/hostpilot@v1.2.0 hostpilot-mcp doctor` in a terminal: it shows exactly
what's missing. Check the client's MCP log for the server's stderr.
</details>

<details>
<summary><b>"bash not found" (Windows) or "bash 4.4+ required" (macOS)</b></summary>

Windows: install Git for Windows, or set `HOSTPILOT_BASH` to `bash.exe`, or use WSL or Docker. macOS:
`brew install bash`. `/bin/bash` 3.2 is too old. `hostpilot-mcp doctor` prints the bash it found.
</details>

<details>
<summary><b>Timeouts on long operations</b></summary>

- **Codex**: `tool_timeout_sec` defaults to 60 s. Set `tool_timeout_sec = 1800` (and `startup_timeout_sec = 120` for
  the first `uvx` build) under `[mcp_servers.hostpilot]`.
- **Gemini CLI**: `"timeout": 1800000` (milliseconds).
- **Claude Code**: `MCP_TIMEOUT` (startup, ms) and `MCP_TOOL_TIMEOUT` (per call, ms) env vars.
- **Server side**: `--timeout` (read tools, 120 s) and `--long-timeout` (updates, backups, power, 1800 s). When a
  call times out, the server kills its **local** bash/ssh processes and returns a clear error. Commands that already
  started on a host may still be running there, so check `get_history` / `check_status` before retrying. Progress notifications (`[i/n] host`)
  are sent while hosts complete, if the client shows them.
</details>

<details>
<summary><b>Output is cut off / "output too large"</b></summary>

The server caps each result at `--max-output-chars` (20,000 by default) and marks it `truncated: true`. Target fewer
hosts, or use `errors_only` or fewer `lines` for logs. **Claude Code** warns above 10,000 tokens and stops at 25,000
by default. Raise it with `MAX_MCP_OUTPUT_TOKENS=50000 claude` if you also raise `--max-output-chars`.
</details>

<details>
<summary><b>SSH host keys: "Host key verification failed"</b></summary>

The server can't answer interactive prompts: stdin is never a terminal. Connect once from a terminal
(`hostpilot status -t web01` or `ssh web01`) so the key lands in `known_hosts`, or keep `STRICT_HOST_KEYS=accept-new`
(the default) in `hostpilot.conf`. In Docker, a read-only `~/.ssh` can't record new keys, so mount `known_hosts` rw
(see [Docker](#docker)). Never use `STRICT_HOST_KEYS=no` against real servers.
</details>

<details>
<summary><b>Password prompts / "Permission denied (publickey)"</b></summary>

Use key-based login. An encrypted key needs `ssh-agent`: GUI apps and Docker don't see your terminal's agent. For
Docker, mount the agent socket (`-v $SSH_AUTH_SOCK:/ssh-agent -e SSH_AUTH_SOCK=/ssh-agent`) or use a dedicated key
without a passphrase limited by `--write-targets`. Windows hosts with password login need `sshpass` (it's in the image).
</details>

<details>
<summary><b>The write tools don't show up</b></summary>

They're only registered with `--allow-write` / `HOSTPILOT_MCP_ALLOW_WRITE=1` (and `run_command` also needs
`--allow-run-command`). Restart the client after changing the config. Read `hostpilot://policy` or run
`hostpilot-mcp doctor` to see the effective policy.
</details>

<details>
<summary><b>"Host X is not in the allowed targets"</b></summary>

The requested targets resolve to a host outside `--targets` (or `--write-targets` for write tools). The error lists
the hosts. Widen the allowlist in the server config, or ask for fewer hosts.
</details>

<details>
<summary><b>"confirmation token expired / already used / arguments changed"</b></summary>

Tokens are valid for 5 minutes, work once, and are bound to the exact arguments and to the hosts and backups the plan
resolved. *"the selected hosts or backups changed since the plan"* means the inventory changed (a host added, removed
or edited) or `HOST:latest` now names a newer backup. Call the tool again without a token to get a fresh plan.
</details>

<details>
<summary><b>"the confirmation dialog was dismissed or could not be shown"</b></summary>

The client cancelled the server's confirmation dialog without asking anyone. Claude Code does this in print mode
(`claude -p`), and the Agent SDK and CI agents do it too. Approve in an interactive session, or start the server with
`--no-confirm-dialog` for headless use (see the [Claude Code](#install-per-client) note).
</details>

<details>
<summary><b>"hostpilot returned results for unexpected or duplicate hosts"</b></summary>

A managed host printed output that tried to pass as other hosts' results, for example a compromised host or a broken
login script that prints JSON. The server refuses the whole result instead of showing forged data. Run the same
action with the `hostpilot` CLI and check that host's output and its shell startup files (`.bashrc`, profile
scripts).
</details>

---

## FAQ

**Does the AI get my SSH keys or passwords?**
No. They stay on your machine (or in the container) and are used only by `ssh`. The model sees tool results only.

**Is anything installed on my servers?**
No. hostpilot is agentless, like the CLI.

**Which clients ask me before changing something?**
All write tools need the plan → token round trip, and all of them are annotated as destructive, so expect up to
three approvals per change (plan call, apply call, server dialog). Clients with
elicitation (Claude Code, VS Code, Cursor) also show a dialog from the server itself. Clients without it (e.g. Zed,
Gemini CLI, Codex) rely on their own tool-approval prompt. Headless runs (`claude -p`) cancel the server's dialog,
see the [Claude Code](#install-per-client) note. Don't auto-approve write tools.

**Can I keep production read-only and still let it fix staging?**
Yes: `--allow-write --write-targets tag:staging`. Production stays visible but can't be changed.

**Can I see what the assistant did?**
`hostpilot history`: MCP actions are marked `actor=mcp` (plus the client name). Full output of every run is under
`DATA_DIR/logs/`.

**Do I need Python?**
`uv` downloads a suitable Python by itself. With Docker you need nothing but Docker.

**Is it on PyPI or the MCP Registry?**
It installs from GitHub (`uvx --from git+https://github.com/JoelDin/hostpilot@v1.2.0 ...`) and as a container image
(`ghcr.io/joeldin/hostpilot-mcp`). The image is published to the MCP Registry as `io.github.joeldin/hostpilot` on
release.

**Which protocol versions are supported?**
It's built on the official MCP Python SDK 2.x, which serves both 2025-era clients (`2025-06-18`, `2025-11-25`) and the
stateless `2026-07-28` revision from the same server.
