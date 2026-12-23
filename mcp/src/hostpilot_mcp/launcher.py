"""The ``hostpilot`` console script: runs the bundled bash CLI on any OS.

``uv tool install`` / ``pip install`` of this package gives a working ``hostpilot`` command on
Linux, macOS and Windows (through Git Bash or WSL), with the interactive menu and every
subcommand, using the same bash/script discovery as the MCP server.
"""

from __future__ import annotations

import os
import subprocess
import sys
from collections.abc import Sequence

from hostpilot_mcp.cli_runner import (
    IS_WINDOWS,
    CliNotFoundError,
    CliRunner,
    child_env,
    forward_to_wsl,
    git_bash_env,
)


def main(argv: Sequence[str] | None = None) -> int:
    """Run ``hostpilot ARGS`` with the terminal attached and return its exit code."""
    args = list(sys.argv[1:] if argv is None else argv)
    runner = CliRunner(os.environ.get("HOSTPILOT_BIN", ""), os.environ.get("HOSTPILOT_BASH", ""))
    env = child_env(os.environ)
    try:
        cmd, boot_env = runner.command(args)
        bash = runner.bash_info()
    except CliNotFoundError as exc:
        print(f"hostpilot: error: {exc}", file=sys.stderr)
        return 2
    env.update(boot_env)
    if bash is not None and bash.kind == "wsl":
        forward_to_wsl(env)
    if bash is not None and bash.kind == "gitbash":
        git_bash_env(env)
    if not IS_WINDOWS and argv is None:
        os.execve(cmd[0], cmd, env)  # replaces this process: signals and the TTY behave exactly as with bash
    try:
        return subprocess.call(cmd, env=env)
    except KeyboardInterrupt:
        return 130


if __name__ == "__main__":
    sys.exit(main())
