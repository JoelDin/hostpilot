"""``hostpilot-mcp doctor``: check the setup and print a ready-to-paste client config."""

from __future__ import annotations

import asyncio
import importlib.metadata
import json
import platform
import subprocess
import sys
from dataclasses import dataclass, field

from hostpilot_mcp import __version__
from hostpilot_mcp.cli_runner import CliNotFoundError, CliRunner, CliTimeoutError, bash_version_ok
from hostpilot_mcp.config import Settings
from hostpilot_mcp.safety import Host, Policy, TargetError, resolve_targets


@dataclass
class Report:
    """Collected check results."""

    lines: list[str] = field(default_factory=list)
    problems: int = 0
    warnings: int = 0

    def ok(self, what: str, detail: str = "") -> None:
        self.lines.append(f"  [ok]   {what}" + (f": {detail}" if detail else ""))

    def warn(self, what: str, detail: str) -> None:
        self.warnings += 1
        self.lines.append(f"  [warn] {what}: {detail}")

    def fail(self, what: str, detail: str) -> None:
        self.problems += 1
        self.lines.append(f"  [FAIL] {what}: {detail}")


def client_config(settings: Settings) -> dict[str, object]:
    """A generic ``mcpServers`` entry reflecting the current settings (no secrets)."""
    env: dict[str, str] = {}
    if settings.config_dir:
        env["HOSTPILOT_CONFIG_DIR"] = settings.config_dir
    if settings.targets != "all":
        env["HOSTPILOT_MCP_TARGETS"] = settings.targets
    if settings.allow_write:
        env["HOSTPILOT_MCP_ALLOW_WRITE"] = "1"
        if settings.write_targets:
            env["HOSTPILOT_MCP_WRITE_TARGETS"] = settings.write_targets
    if settings.allow_run:
        env["HOSTPILOT_MCP_ALLOW_RUN"] = "1"
    if settings.allow_restore_in_place:
        env["HOSTPILOT_MCP_ALLOW_RESTORE_IN_PLACE"] = "1"
    entry: dict[str, object] = {
        "command": "uvx",
        "args": ["--from", "git+https://github.com/JoelDin/hostpilot", "hostpilot-mcp"],
    }
    if env:
        entry["env"] = env
    return {"mcpServers": {"hostpilot": entry}}


def _check(report: Report, settings: Settings) -> None:
    report.ok("python", f"{platform.python_version()} ({sys.executable})")
    try:
        report.ok("mcp SDK", importlib.metadata.version("mcp"))
    except importlib.metadata.PackageNotFoundError:
        report.fail("mcp SDK", "the 'mcp' package is not installed")

    runner = CliRunner(settings.hostpilot_bin, settings.bash, settings.config_dir)
    try:
        script = runner.script
        report.ok("hostpilot script", str(script))
        bash = runner.bash_info()
    except CliNotFoundError as exc:
        report.fail("hostpilot/bash", str(exc))
        return
    if bash is not None:
        if bash_version_ok(bash.version):
            report.ok("bash", bash.describe())
        else:
            report.fail("bash", f"{bash.describe()}: bash >= 4.4 is required (macOS: brew install bash)")

    async def cli(*args: str) -> tuple[int, str, str]:
        res = await runner.run(list(args), timeout=60)
        return res.rc, res.stdout, res.stderr

    try:
        rc, out, err = asyncio.run(cli("version"))
        version = out.strip().removeprefix("hostpilot ").strip()
        if rc != 0:
            report.fail("hostpilot version", (err or out).strip()[:300])
            return
        if version == __version__:
            report.ok("hostpilot CLI", f"version {version}")
        else:
            report.warn("hostpilot CLI", f"version {version} differs from hostpilot-mcp {__version__}")

        rc, out, err = asyncio.run(cli("hosts", "check"))
        if rc == 0:
            report.ok("config", settings.config_dir or "default config dir (~/.config/hostpilot)")
        else:
            report.fail(
                "config", (err or out).strip().splitlines()[-1][:300] if (err or out).strip() else f"rc={rc}"
            )
        rc, out, err = asyncio.run(cli("hosts", "list", "--json"))
        hosts = [Host.from_json(o) for o in json.loads(out)] if rc == 0 and out.strip() else []
    except (CliTimeoutError, CliNotFoundError, OSError, json.JSONDecodeError) as exc:
        report.fail("hostpilot CLI", str(exc))
        return

    policy = Policy(settings.targets, settings.effective_write_targets, settings.allow_write)
    visible = policy.visible(hosts)
    if not hosts:
        report.warn("inventory", "no hosts (hostpilot hosts add NAME ADDRESS linux|windows)")
    elif not visible:
        report.fail("inventory", f"--targets '{settings.targets}' matches none of the {len(hosts)} hosts")
    else:
        report.ok(
            "inventory", f"{len(hosts)} host(s), {len(visible)} visible: {', '.join(h.name for h in visible)}"
        )
    if settings.allow_write and visible:
        try:
            writable = resolve_targets(settings.effective_write_targets, visible)
            report.ok("write scope", ", ".join(writable))
        except TargetError as exc:
            report.fail("write scope", f"--write-targets: {exc}")

    if bash is not None:
        try:
            ssh = subprocess.run(
                [*bash.argv, "-c", "command -v ssh"],
                capture_output=True,
                text=True,
                timeout=15,
                stdin=subprocess.DEVNULL,
                check=False,
            )
            if ssh.returncode == 0:
                report.ok("ssh", ssh.stdout.strip())
            else:
                report.fail("ssh", "ssh not found in bash's PATH (install OpenSSH client)")
        except (OSError, subprocess.SubprocessError) as exc:
            report.warn("ssh", str(exc))


def run_doctor(settings: Settings) -> int:
    """Print the checks, the effective policy and a client config. Exit 1 on problems."""
    report = Report()
    _check(report, settings)
    print(f"hostpilot-mcp {__version__} doctor")
    print("\nChecks:")
    print("\n".join(report.lines))
    print("\nEffective policy:")
    print(json.dumps(settings.policy_summary(), indent=2))
    print("\nClient config (mcpServers format; see docs/mcp.md for each client):")
    print(json.dumps(client_config(settings), indent=2))
    verdict = "OK" if not report.problems else f"{report.problems} problem(s)"
    print(f"\nResult: {verdict}" + (f", {report.warnings} warning(s)" if report.warnings else ""))
    return 1 if report.problems else 0
