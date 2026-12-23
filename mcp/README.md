# hostpilot MCP server

<!-- mcp-name: io.github.joeldin/hostpilot -->

Let AI assistants that speak the [Model Context Protocol](https://modelcontextprotocol.io) (Claude Desktop and Claude Code, Codex, Cursor, VS Code Copilot, Gemini CLI, Zed, Cline and others) inspect your Linux and Windows servers through [hostpilot](https://github.com/JoelDin/hostpilot). When you explicitly allow it, they can also operate them.

- **Read-only by default.** Tools that change something are only registered with `--allow-write`. `run_command` also needs `--allow-run-command`.
- **Server-side policy.** You choose which hosts are visible (`--targets`) and which can be changed (`--write-targets`). The server enforces this whatever the client does.
- **Plan, then apply.** Every state-changing tool first returns a dry-run plan and a single-use confirmation token. It runs only when called again with that token. Clients that support elicitation also show the user a confirmation dialog.
- **Untrusted output is handled.** Remote logs and command output have escape, control and invisible Unicode characters stripped, are size-capped, and are labelled as data, not instructions (a `notice` field in every result).

The package also installs the `hostpilot` command (the bash CLI is bundled), so both commands work on Linux, macOS and Windows (through Git Bash or WSL).

```bash
uvx --from git+https://github.com/JoelDin/hostpilot@v1.2.0 hostpilot-mcp doctor   # check the setup
```

```json
{ "mcpServers": { "hostpilot": { "command": "uvx",
  "args": ["--from", "git+https://github.com/JoelDin/hostpilot@v1.2.0", "hostpilot-mcp"] } } }
```

The full guide covers per-client setup, Docker, the safety model, the tool reference and troubleshooting: **[docs/mcp.md](https://github.com/JoelDin/hostpilot/blob/main/docs/mcp.md)**.

## Development

```bash
uv sync                                   # from the repository root
uv run ruff check . && uv run ruff format --check .
uv run pytest -m "not integration"        # unit tests (fake CLI, any OS)
tests/lab/lab.sh up && uv run pytest -m integration   # against the docker lab
mcp/tests/smoke_inspector.sh              # MCP Inspector CLI smoke test
```
