"""Command line flags and environment variables -> :class:`Settings`.

Every flag has an environment variable, so the server can be configured from any MCP
client's ``env`` block. Flags win over environment variables.
"""

from __future__ import annotations

import argparse
import ipaddress
import os
from collections.abc import Mapping, Sequence
from dataclasses import dataclass, field, replace
from typing import Literal

from hostpilot_mcp import __version__
from hostpilot_mcp.ratelimit import MAX_CLI_RUNS_PER_MINUTE, MAX_WRITE_CALLS_PER_MINUTE

Transport = Literal["stdio", "http"]
LogLevel = Literal["DEBUG", "INFO", "WARNING", "ERROR", "CRITICAL"]

_TRUE = {"1", "true", "yes", "on"}
_FALSE = {"0", "false", "no", "off", ""}


class SettingsError(ValueError):
    """Invalid configuration: the server must not start."""


@dataclass(frozen=True)
class Settings:
    """Effective server configuration (see ``hostpilot-mcp --help``)."""

    command: Literal["serve", "doctor"] = "serve"
    config_dir: str = ""
    targets: str = "all"
    allow_write: bool = False
    write_targets: str = ""
    allow_run: bool = False
    allow_restore_in_place: bool = False
    confirm_dialog: bool = True
    transport: Transport = "stdio"
    host: str = "127.0.0.1"
    port: int = 8765
    auth_token: str = field(default="", repr=False)
    allowed_hosts: str = ""
    max_output_chars: int = 20000
    log_level: LogLevel = "INFO"
    hostpilot_bin: str = ""
    bash: str = ""
    timeout: float = 120.0
    long_timeout: float = 1800.0

    @property
    def allowed_host_list(self) -> list[str]:
        """``--allowed-hosts`` as a list."""
        return [h.strip() for h in self.allowed_hosts.split(",") if h.strip()]

    @property
    def effective_write_targets(self) -> str:
        """Hosts state-changing tools may touch (defaults to ``targets``)."""
        return self.write_targets or self.targets

    def validate(self) -> Settings:
        """Raise :class:`SettingsError` for combinations that must not start."""
        if self.allow_run and not self.allow_write:
            raise SettingsError("--allow-run-command needs --allow-write (HOSTPILOT_MCP_ALLOW_WRITE=1)")
        if self.allow_restore_in_place and not self.allow_write:
            raise SettingsError("--allow-restore-in-place needs --allow-write (HOSTPILOT_MCP_ALLOW_WRITE=1)")
        if not self.targets.strip():
            raise SettingsError("--targets must not be empty")
        if not 1 <= self.port <= 65535:
            raise SettingsError(f"--port must be 1-65535, got {self.port}")
        if self.max_output_chars < 1000:
            raise SettingsError("--max-output-chars must be at least 1000")
        if self.timeout <= 0 or self.long_timeout <= 0:
            raise SettingsError("timeouts must be positive")
        if (
            self.command == "serve"
            and self.transport == "http"
            and not is_loopback(self.host)
            and not self.auth_token
        ):
            raise SettingsError(
                f"refusing to listen on non-loopback address {self.host!r} without a token: "
                "set --auth-token / HOSTPILOT_MCP_TOKEN (and put TLS in front of it), or bind to 127.0.0.1"
            )
        return self

    def policy_summary(self) -> dict[str, object]:
        """The safety policy as plain data (for doctor and the policy resource)."""
        return {
            "visible_targets": self.targets,
            "write_tools_enabled": self.allow_write,
            "write_targets": self.effective_write_targets if self.allow_write else "",
            "run_command_enabled": self.allow_run,
            "restore_in_place_allowed": self.allow_restore_in_place,
            "confirmation": "two-step: plan (dry run) -> confirmation_token -> apply; "
            + (
                "plus a confirmation dialog (elicitation) when the client supports it"
                if self.confirm_dialog
                else "no confirmation dialog (--no-confirm-dialog): the token step is the only confirmation"
            ),
            "confirm_dialog": self.confirm_dialog,
            "max_output_chars": self.max_output_chars,
            **({"http_allowed_hosts": self.allowed_host_list} if self.allowed_host_list else {}),
            "timeouts_seconds": {"read": self.timeout, "long": self.long_timeout},
            "rate_limits_per_minute_per_server_process": {
                "hostpilot_runs": MAX_CLI_RUNS_PER_MINUTE,
                "write_tool_calls": MAX_WRITE_CALLS_PER_MINUTE,
            },
        }


def is_loopback(host: str) -> bool:
    """True for 127.0.0.0/8, ::1 and ``localhost``."""
    if host.lower() == "localhost":
        return True
    try:
        return ipaddress.ip_address(host.strip("[]")).is_loopback
    except ValueError:
        return False


def _env_bool(env: Mapping[str, str], name: str) -> bool:
    raw = env.get(name, "").strip().lower()
    if raw in _TRUE:
        return True
    if raw in _FALSE:
        return False
    raise SettingsError(f"{name} must be 1/0/true/false, got {raw!r}")


def _env_int(env: Mapping[str, str], name: str, default: int) -> int:
    raw = env.get(name, "").strip()
    if not raw:
        return default
    try:
        return int(raw)
    except ValueError:
        raise SettingsError(f"{name} must be an integer, got {raw!r}") from None


def _env_float(env: Mapping[str, str], name: str, default: float) -> float:
    raw = env.get(name, "").strip()
    if not raw:
        return default
    try:
        return float(raw)
    except ValueError:
        raise SettingsError(f"{name} must be a number, got {raw!r}") from None


def from_env(env: Mapping[str, str]) -> Settings:
    """Settings from environment variables only."""
    transport = env.get("HOSTPILOT_MCP_TRANSPORT", "stdio").strip().lower() or "stdio"
    if transport in ("streamable-http", "streamable_http"):
        transport = "http"
    if transport not in ("stdio", "http"):
        raise SettingsError(f"HOSTPILOT_MCP_TRANSPORT must be stdio or http, got {transport!r}")
    level = env.get("HOSTPILOT_MCP_LOG_LEVEL", "INFO").strip().upper() or "INFO"
    if level not in ("DEBUG", "INFO", "WARNING", "ERROR", "CRITICAL"):
        raise SettingsError(f"HOSTPILOT_MCP_LOG_LEVEL must be DEBUG/INFO/WARNING/ERROR, got {level!r}")
    return Settings(
        config_dir=env.get("HOSTPILOT_CONFIG_DIR", ""),
        targets=env.get("HOSTPILOT_MCP_TARGETS", "").strip() or "all",
        allow_write=_env_bool(env, "HOSTPILOT_MCP_ALLOW_WRITE"),
        write_targets=env.get("HOSTPILOT_MCP_WRITE_TARGETS", "").strip(),
        allow_run=_env_bool(env, "HOSTPILOT_MCP_ALLOW_RUN"),
        allow_restore_in_place=_env_bool(env, "HOSTPILOT_MCP_ALLOW_RESTORE_IN_PLACE"),
        confirm_dialog=not env.get("HOSTPILOT_MCP_CONFIRM_DIALOG", "").strip()
        or _env_bool(env, "HOSTPILOT_MCP_CONFIRM_DIALOG"),
        transport=transport,  # type: ignore[arg-type]
        host=env.get("HOSTPILOT_MCP_HOST", "").strip() or "127.0.0.1",
        port=_env_int(env, "HOSTPILOT_MCP_PORT", 8765),
        auth_token=env.get("HOSTPILOT_MCP_TOKEN", ""),
        allowed_hosts=env.get("HOSTPILOT_MCP_ALLOWED_HOSTS", ""),
        max_output_chars=_env_int(env, "HOSTPILOT_MCP_MAX_OUTPUT", 20000),
        log_level=level,  # type: ignore[arg-type]
        hostpilot_bin=env.get("HOSTPILOT_BIN", ""),
        bash=env.get("HOSTPILOT_BASH", ""),
        timeout=_env_float(env, "HOSTPILOT_MCP_TIMEOUT", 120.0),
        long_timeout=_env_float(env, "HOSTPILOT_MCP_LONG_TIMEOUT", 1800.0),
    )


def build_parser() -> argparse.ArgumentParser:
    """The ``hostpilot-mcp`` argument parser."""
    p = argparse.ArgumentParser(
        prog="hostpilot-mcp",
        description="MCP server for hostpilot: lets AI assistants inspect (and, when explicitly "
        "allowed, operate) a Linux/Windows server fleet over SSH. Read-only by default.",
        epilog="Every flag also has an environment variable (shown in brackets). "
        "Docs: https://github.com/JoelDin/hostpilot/blob/main/docs/mcp.md",
    )
    p.add_argument(
        "command",
        nargs="?",
        choices=["serve", "doctor"],
        default="serve",
        help="serve (default) runs the server; doctor checks the setup and prints a client config",
    )
    p.add_argument("--version", action="version", version=f"hostpilot-mcp {__version__}")
    a = p.add_argument
    a("--config", dest="config_dir", metavar="DIR", help="hostpilot config dir [HOSTPILOT_CONFIG_DIR]")
    a(
        "--targets",
        metavar="EXPR",
        help="hosts the server may see at all, default all [HOSTPILOT_MCP_TARGETS]",
    )
    a(
        "--allow-write",
        action=argparse.BooleanOptionalAction,
        default=None,
        help="register state-changing tools [HOSTPILOT_MCP_ALLOW_WRITE=1]",
    )
    a(
        "--write-targets",
        metavar="EXPR",
        help="hosts state-changing tools may touch, default = --targets [HOSTPILOT_MCP_WRITE_TARGETS]",
    )
    a(
        "--allow-run-command",
        dest="allow_run",
        action=argparse.BooleanOptionalAction,
        default=None,
        help="also register run_command (needs --allow-write) [HOSTPILOT_MCP_ALLOW_RUN=1]",
    )
    a(
        "--allow-restore-in-place",
        action=argparse.BooleanOptionalAction,
        default=None,
        help="allow restores to / or C:\\ instead of only a staging dir [HOSTPILOT_MCP_ALLOW_RESTORE_IN_PLACE=1]",
    )
    a(
        "--confirm-dialog",
        action=argparse.BooleanOptionalAction,
        default=None,
        help="ask the user in a dialog (elicitation) before a write runs, default on; --no-confirm-dialog "
        "for headless clients that cancel every dialog: the plan + token step stays [HOSTPILOT_MCP_CONFIRM_DIALOG=0]",
    )
    a("--transport", choices=["stdio", "http"], help="stdio (default) or http [HOSTPILOT_MCP_TRANSPORT]")
    a("--host", help="HTTP bind address, default 127.0.0.1 [HOSTPILOT_MCP_HOST]")
    a("--port", type=int, help="HTTP port, default 8765 [HOSTPILOT_MCP_PORT]")
    a(
        "--auth-token",
        metavar="TOKEN",
        help="HTTP bearer token, required off loopback [HOSTPILOT_MCP_TOKEN] (prefer the env var)",
    )
    a(
        "--allowed-hosts",
        metavar="H1,H2",
        help="off loopback: also check the Host/Origin headers against these names [HOSTPILOT_MCP_ALLOWED_HOSTS]",
    )
    a(
        "--max-output-chars",
        type=int,
        metavar="N",
        help="text budget per tool result, default 20000 [HOSTPILOT_MCP_MAX_OUTPUT]",
    )
    a(
        "--log-level",
        type=str.upper,
        choices=["DEBUG", "INFO", "WARNING", "ERROR", "CRITICAL"],
        help="stderr log level, default INFO [HOSTPILOT_MCP_LOG_LEVEL]",
    )
    a(
        "--hostpilot-bin",
        metavar="PATH",
        help="hostpilot bash script to run, default: bundled [HOSTPILOT_BIN]",
    )
    a("--bash", metavar="PATH", help="bash executable, default: auto-detect [HOSTPILOT_BASH]")
    a(
        "--timeout",
        type=float,
        metavar="SEC",
        help="timeout of read tools, default 120 [HOSTPILOT_MCP_TIMEOUT]",
    )
    a(
        "--long-timeout",
        type=float,
        metavar="SEC",
        help="timeout of updates/backups/power actions, default 1800 [HOSTPILOT_MCP_LONG_TIMEOUT]",
    )
    return p


def parse_settings(argv: Sequence[str] | None = None, env: Mapping[str, str] | None = None) -> Settings:
    """Parse flags over environment variables and validate the result."""
    env = os.environ if env is None else env
    ns = build_parser().parse_args(argv)
    base = from_env(env)
    overrides = {k: v for k, v in vars(ns).items() if v is not None}
    return replace(base, **overrides).validate()
