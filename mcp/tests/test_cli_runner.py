"""CLI discovery, subprocess handling, timeouts and cancellation."""

from __future__ import annotations

import os
import sys
import time
from pathlib import Path
from typing import Any

import anyio
import pytest

from conftest import FAKE
from hostpilot_mcp import cli_runner
from hostpilot_mcp.cli_runner import (
    CliNotFoundError,
    CliResult,
    CliRunner,
    CliTimeoutError,
    _wsl_path,
    find_hostpilot,
)
from hostpilot_mcp.service import with_flags


def _alive(pid: int) -> bool:
    if sys.platform == "win32":
        import subprocess

        out = subprocess.run(
            ["tasklist", "/FI", f"PID eq {pid}"], capture_output=True, text=True, check=False
        )
        return str(pid) in out.stdout
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    # a zombie still answers kill(0); check /proc when available
    stat = Path(f"/proc/{pid}/stat")
    return not (stat.exists() and stat.read_text().split()[2] == "Z")


def _wait_dead(pid: int, seconds: float = 10) -> bool:
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        if not _alive(pid):
            return True
        time.sleep(0.1)
    return False


def test_find_hostpilot_explicit(tmp_path: Path) -> None:
    assert find_hostpilot(str(FAKE)) == FAKE
    with pytest.raises(CliNotFoundError, match="HOSTPILOT_BIN"):
        find_hostpilot(str(tmp_path / "missing"))


def test_find_hostpilot_default_is_bundled_or_checkout() -> None:
    script = find_hostpilot()
    assert script.name == "hostpilot"
    assert (script.parent / "lib" / "common.sh").is_file()


def test_path_launcher_is_not_used(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    """The Python `hostpilot` console script on PATH must not be picked (it would recurse)."""
    if sys.platform == "win32":
        pytest.skip("on Windows the launcher is hostpilot.exe, never a bash script")
    fake_launcher = tmp_path / "hostpilot"
    fake_launcher.write_text("#!/usr/bin/env python3\nprint('launcher')\n")
    fake_launcher.chmod(0o755)
    monkeypatch.setattr(cli_runner, "BUNDLED_DIR", tmp_path / "nope")
    monkeypatch.setattr(cli_runner, "PACKAGE_DIR", tmp_path / "a" / "b" / "c")
    monkeypatch.setenv("PATH", str(tmp_path))
    with pytest.raises(CliNotFoundError):
        find_hostpilot()
    fake_launcher.write_text("#!/usr/bin/env bash\necho real\n")
    assert find_hostpilot() == fake_launcher.resolve()


def test_wsl_path() -> None:
    assert _wsl_path(Path("C:\\Users\\me\\hp\\hostpilot")) in (
        "/mnt/c/Users/me/hp/hostpilot",
        "C:/Users/me/hp/hostpilot",
    )
    assert _wsl_path(Path("/usr/bin/hostpilot")) == "/usr/bin/hostpilot"


def test_error_message() -> None:
    r = CliResult([], 2, "", "some noise\nerror: unknown host 'x'\nRun 'hostpilot help'\n")
    assert r.error_message() == "error: unknown host 'x'"
    assert CliResult([], 5, "", "a\nb\n").error_message() == "a b"
    assert "exited with code 7" in CliResult([], 7, "", "").error_message()


def test_with_flags() -> None:
    assert with_flags(["status", "-t", "a"], "--json") == ["status", "-t", "a", "--json"]
    assert with_flags(["run", "-t", "a", "--", "x", "--json"], "--yes") == [
        "run",
        "-t",
        "a",
        "--yes",
        "--",
        "x",
        "--json",
    ]


def test_env_for_runs(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setenv("HOSTPILOT_ACTOR_CLIENT", "spoofed")
    env = CliRunner(str(FAKE), config_dir="/cfg").build_env("Claude Code / 2.x")
    assert env["HOSTPILOT_ACTOR"] == "mcp" and env["NO_COLOR"] == "1" and env["HOSTPILOT_PROGRESS"] == "1"
    assert env["HOSTPILOT_ACTOR_CLIENT"] == "Claude_Code___2.x"
    assert env["HOSTPILOT_CONFIG_DIR"] == "/cfg"
    assert "HOSTPILOT_ACTOR_CLIENT" not in CliRunner(str(FAKE)).build_env("")


def test_bash_discovery_posix() -> None:
    if sys.platform == "win32":
        pytest.skip("POSIX only")
    info = cli_runner.find_bash()
    assert info.kind == "posix" and Path(info.argv[0]).is_file()
    assert info.version.count(".") == 2


def test_windows_candidates(monkeypatch: pytest.MonkeyPatch, tmp_path: Path) -> None:
    git = tmp_path / "Git" / "cmd" / "git.exe"
    git.parent.mkdir(parents=True)
    git.write_text("")
    monkeypatch.setattr(cli_runner.shutil, "which", lambda name: str(git) if name == "git" else None)
    cands = cli_runner._windows_bash_candidates({"ProgramFiles": "C:\\Program Files"})
    assert Path("C:\\Program Files") / "Git" / "bin" / "bash.exe" in cands
    assert git.resolve().parent.parent / "bin" / "bash.exe" in cands


@pytest.mark.anyio
async def test_timeout_kills_process_group(monkeypatch: pytest.MonkeyPatch, tmp_path: Path) -> None:
    pidfile = tmp_path / "pids"
    monkeypatch.setenv("FAKE_HP_SCENARIO", "sleep")
    monkeypatch.setenv("FAKE_HP_PIDFILE", str(pidfile))
    runner = CliRunner(str(FAKE))
    start = time.monotonic()
    with pytest.raises(CliTimeoutError, match="did not finish within"):
        await runner.run(["status", "--json"], timeout=2)
    assert time.monotonic() - start < 15
    parent, child = (int(x) for x in pidfile.read_text().split())
    assert _wait_dead(parent), "hostpilot process survived"
    assert _wait_dead(child), "grandchild (e.g. ssh) survived: process group not killed"


@pytest.mark.anyio
async def test_cancellation_kills_process_group(monkeypatch: pytest.MonkeyPatch, tmp_path: Path) -> None:
    pidfile = tmp_path / "pids"
    monkeypatch.setenv("FAKE_HP_SCENARIO", "sleep")
    monkeypatch.setenv("FAKE_HP_PIDFILE", str(pidfile))
    runner = CliRunner(str(FAKE))
    with anyio.move_on_after(2) as scope:
        await runner.run(["status", "--json"], timeout=60)
    assert scope.cancelled_caught
    parent, child = (int(x) for x in pidfile.read_text().split())
    assert _wait_dead(parent) and _wait_dead(child)


@pytest.mark.anyio
async def test_run_captures_output_and_progress() -> None:
    seen: list[tuple[int, int, str]] = []

    async def cb(done: int, total: int, msg: str) -> None:
        seen.append((done, total, msg))

    res = await CliRunner(str(FAKE)).run(
        ["status", "-t", "web01,web02", "--json"], timeout=30, on_progress=cb
    )
    assert res.rc == 0 and res.stdout.startswith("[")
    assert seen == [(1, 2, "web01 OK (0.1s)"), (2, 2, "web02 OK (0.1s)")]


@pytest.mark.anyio
@pytest.mark.parametrize("mode", ["auto", "legacy"])
async def test_mcp_cancellation_kills_cli(
    make_server: Any, monkeypatch: pytest.MonkeyPatch, tmp_path: Path, mode: str
) -> None:
    """A client-side cancel of tools/call reaches the server and stops the hostpilot process tree."""
    from mcp import Client

    pidfile = tmp_path / "pids"
    monkeypatch.setenv("FAKE_HP_SCENARIO", "sleep")
    monkeypatch.setenv("FAKE_HP_PIDFILE", str(pidfile))
    server, _ = make_server(timeout=60)
    async with Client(server, mode=mode) as c:
        with anyio.move_on_after(3):
            await c.call_tool("check_status", {"targets": "web01"})
        for _ in range(50):
            if pidfile.exists() and pidfile.read_text().strip():
                break
            await anyio.sleep(0.1)
        parent, child = (int(x) for x in pidfile.read_text().split())
        deadline = time.monotonic() + 10
        while time.monotonic() < deadline and (_alive(parent) or _alive(child)):
            await anyio.sleep(0.1)
        assert not _alive(parent) and not _alive(child)


def test_forward_to_wsl() -> None:
    env = {
        "WSLENV": "FOO",
        "HOSTPILOT_CONFIG_DIR": "C:\\cfg",
        "HOSTPILOT_ACTOR": "mcp",
        "NO_COLOR": "1",
        "HOSTPILOT_BIN": "x",
        "PATH": "y",
    }
    cli_runner.forward_to_wsl(env)
    parts = env["WSLENV"].split(":")
    assert parts[0] == "FOO" and "HOSTPILOT_CONFIG_DIR/p" in parts and "HOSTPILOT_ACTOR" in parts
    assert "NO_COLOR" in parts and "HOSTPILOT_BIN" not in parts and "PATH" not in parts


def test_base_argv_per_bash_kind(monkeypatch: pytest.MonkeyPatch, tmp_path: Path) -> None:
    script = tmp_path / "hostpilot"
    script.write_text("#!/usr/bin/env bash\n")
    wsl = cli_runner.BashInfo("wsl", ("wsl.exe", "-e", "bash"), "5.2.0")
    monkeypatch.setattr(cli_runner, "find_bash", lambda explicit="": wsl)
    argv = CliRunner(str(script)).base_argv()
    assert argv[:3] == ["wsl.exe", "-e", "bash"] and len(argv) == 4
