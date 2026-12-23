# Client config examples

Ready-to-copy configs for `hostpilot-mcp`. All of them are **read-only** (`HOSTPILOT_MCP_ALLOW_WRITE=0`). The full
guide is [docs/mcp.md](../../docs/mcp.md).

File names are flat so nothing here is hidden or git-ignored. Copy each file to the path in the second column.

| Client | File | Copy to |
|---|---|---|
| Claude Desktop | [`claude_desktop_config.json`](claude_desktop_config.json) | macOS `~/Library/Application Support/Claude/claude_desktop_config.json`, Windows `%APPDATA%\Claude\claude_desktop_config.json`, Linux `~/.config/Claude/claude_desktop_config.json` |
| Claude Code | [`claude-code.mcp.json`](claude-code.mcp.json) | `<project>/.mcp.json` (or `claude mcp add ...`, see the guide) |
| OpenAI Codex | [`codex.config.toml`](codex.config.toml) | append to `~/.codex/config.toml` (or `<project>/.codex/config.toml`) |
| Cursor | [`cursor.mcp.json`](cursor.mcp.json) | `<project>/.cursor/mcp.json` or `~/.cursor/mcp.json` |
| VS Code (portable format, `mcpServers`) | [`vscode.mcp.json`](vscode.mcp.json) | `<workspace>/.mcp.json` or `~/.copilot/mcp-config.json` |
| VS Code (editor format, `servers` + `inputs`) | [`vscode-legacy.mcp.json`](vscode-legacy.mcp.json) | `<workspace>/.vscode/mcp.json` or the user-profile `mcp.json` |
| Gemini CLI | [`gemini.settings.json`](gemini.settings.json) | merge into `~/.gemini/settings.json` or `<project>/.gemini/settings.json` |
| Windsurf / Devin Desktop | [`devin.mcp_config.json`](devin.mcp_config.json) | `<project>/.devin/mcp_config.json` or `~/.config/devin/mcp_config.json` |
| Zed | [`zed.settings.json`](zed.settings.json) | merge into Zed's `settings.json` (`zed: open settings file`) |
| Cline | [`cline_mcp_settings.json`](cline_mcp_settings.json) | MCP Servers → Configure, or `~/.cline/data/settings/cline_mcp_settings.json` |
| Continue | [`continue.hostpilot.yaml`](continue.hostpilot.yaml) | `<project>/.continue/mcpServers/hostpilot.yaml` |
| LM Studio | [`lmstudio.mcp.json`](lmstudio.mcp.json) | Program tab → Install → Edit mcp.json |
| Any client, via Docker | [`docker.mcp.json`](docker.mcp.json) | replace `/home/YOU` with absolute paths, then merge into your client's config |
| Windows with Git Bash in a custom place | [`windows-gitbash.mcp.json`](windows-gitbash.mcp.json) | same as your client, with `HOSTPILOT_BASH` set |

If your client config already has a `mcpServers` block, add only the `"hostpilot": {...}` entry to it.

Installed with `uv tool install git+https://github.com/JoelDin/hostpilot@v1.2.0`? Then set
`"command": "hostpilot-mcp"` and `"args": []` for a faster start.
