"""``hostpilot-mcp doctor``."""

from __future__ import annotations

import json
import os
from pathlib import Path

import pytest

from conftest import FAKE, FakeLog
from hostpilot_mcp import __version__
from hostpilot_mcp.config import Settings
from hostpilot_mcp.doctor import client_config, in_container, run_doctor


def test_doctor_ok(
    capsys: pytest.CaptureFixture[str], fake_log: FakeLog, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.delenv("HOSTPILOT_IN_CONTAINER", raising=False)
    monkeypatch.setattr("hostpilot_mcp.doctor.DOCKERENV", str(Path(__file__).parent / "no-such-file"))
    rc = run_doctor(
        Settings(hostpilot_bin=str(FAKE), targets="tag:prod", allow_write=True, write_targets="web01")
    )
    out = capsys.readouterr().out
    assert rc == 0, out
    assert "[ok]   hostpilot CLI: version 1.2.0" in out
    assert "3 visible: web01, db01, win01" in out
    assert "[ok]   write scope: web01" in out
    assert '"write_tools_enabled": true' in out
    config = _config_after(out, "for each client):\n")
    assert config["mcpServers"]["hostpilot"]["env"]["HOSTPILOT_MCP_ALLOW_WRITE"] == "1"
    assert out.rstrip().endswith("Result: OK")


def test_doctor_fails_without_cli(capsys: pytest.CaptureFixture[str], tmp_path: Path) -> None:
    rc = run_doctor(Settings(hostpilot_bin=str(tmp_path / "missing")))
    out = capsys.readouterr().out
    assert rc == 1 and "[FAIL]" in out and "problem(s)" in out


def test_doctor_flags_targets_matching_nothing(capsys: pytest.CaptureFixture[str], fake_log: FakeLog) -> None:
    rc = run_doctor(Settings(hostpilot_bin=str(FAKE), targets="tag:nothing"))
    assert rc == 1 and "matches none" in capsys.readouterr().out


def test_client_config_has_no_secrets() -> None:
    cfg = client_config(Settings(auth_token="s3cret", config_dir="/c"))
    assert "s3cret" not in json.dumps(cfg)
    assert cfg["mcpServers"]["hostpilot"]["env"] == {"HOSTPILOT_CONFIG_DIR": os.path.abspath("/c")}


def _config_after(out: str, header: str) -> dict:
    return json.loads(out.split(header, 1)[1].split("\n\n", 1)[0])


def test_doctor_config_is_pinned_and_absolute(
    capsys: pytest.CaptureFixture[str], fake_log: FakeLog, monkeypatch: pytest.MonkeyPatch, tmp_path: Path
) -> None:
    """M2: pinned to this version, absolute config dir, absolute uvx alternative for GUI apps."""
    monkeypatch.delenv("HOSTPILOT_IN_CONTAINER", raising=False)
    monkeypatch.setattr("hostpilot_mcp.doctor.DOCKERENV", str(Path(__file__).parent / "no-such-file"))
    monkeypatch.chdir(tmp_path)
    fake_uvx = str(tmp_path / "bin" / "uvx")
    monkeypatch.setattr("hostpilot_mcp.doctor.shutil.which", lambda name: fake_uvx if name == "uvx" else None)
    run_doctor(Settings(hostpilot_bin=str(FAKE), config_dir="rel/config"))
    out = capsys.readouterr().out
    entry = _config_after(out, "for each client):\n")["mcpServers"]["hostpilot"]
    assert entry["command"] == "uvx"
    assert entry["args"] == [
        "--from",
        f"git+https://github.com/JoelDin/hostpilot@v{__version__}",
        "hostpilot-mcp",
    ]
    assert entry["env"]["HOSTPILOT_CONFIG_DIR"] == str(tmp_path / "rel" / "config")
    assert f'"command": {json.dumps(fake_uvx)}' in out
    assert "docker" not in json.dumps(entry)


def test_doctor_in_container_prints_docker_form(
    capsys: pytest.CaptureFixture[str], fake_log: FakeLog, monkeypatch: pytest.MonkeyPatch
) -> None:
    """M2: inside the image (ENV HOSTPILOT_IN_CONTAINER=1) the uvx form is useless; print docker run."""
    monkeypatch.setenv("HOSTPILOT_IN_CONTAINER", "1")
    run_doctor(Settings(hostpilot_bin=str(FAKE), allow_write=True, write_targets="web01"))
    out = capsys.readouterr().out
    entry = _config_after(out, "for each client):\n")["mcpServers"]["hostpilot"]
    assert entry["command"] == "docker"
    args = entry["args"]
    assert args[:3] == ["run", "-i", "--rm"] and "-t" not in args
    assert args[-1] == f"ghcr.io/joeldin/hostpilot-mcp:{__version__}"
    mounts = [args[i + 1] for i, a in enumerate(args) if a == "-v"]
    assert any(m.endswith(":/home/hostpilot/.config/hostpilot:ro") for m in mounts)
    assert any(m.endswith(":/home/hostpilot/.ssh:ro") for m in mounts)
    assert any(m.endswith(":/home/hostpilot/.local/share/hostpilot") for m in mounts)
    assert args[3:5] == ["-e", "HOSTPILOT_MCP_ALLOW_WRITE"]
    assert entry["env"]["HOSTPILOT_MCP_WRITE_TARGETS"] == "web01"
    assert "uvx" not in out.split("Client config", 1)[1]


def test_in_container_detection(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setenv("HOSTPILOT_IN_CONTAINER", "1")
    assert in_container()
    monkeypatch.delenv("HOSTPILOT_IN_CONTAINER")
    monkeypatch.setattr("hostpilot_mcp.doctor.os.path.exists", lambda p: p == "/.dockerenv")
    assert in_container()
    monkeypatch.setattr("hostpilot_mcp.doctor.DOCKERENV", str(Path(__file__).parent / "no-such-file"))
    assert not in_container()


def test_cli_hint_works_without_install(monkeypatch: pytest.MonkeyPatch) -> None:
    """m8: hints must not assume `hostpilot` is on PATH (it isn't after plain uvx)."""
    from hostpilot_mcp import doctor

    monkeypatch.delenv("HOSTPILOT_IN_CONTAINER", raising=False)
    monkeypatch.setattr(doctor, "DOCKERENV", str(Path(__file__).parent / "no-such-file"))
    monkeypatch.setattr(doctor.shutil, "which", lambda name: None)
    assert (
        doctor.cli_command()
        == f"uvx --from git+https://github.com/JoelDin/hostpilot@v{__version__} hostpilot"
    )
    monkeypatch.setattr(
        doctor.shutil, "which", lambda name: "/usr/bin/hostpilot" if name == "hostpilot" else None
    )
    assert doctor.cli_command() == "hostpilot"


def test_error_line_prefers_cli_errors() -> None:
    from hostpilot_mcp.doctor import _error_line

    out = "Config dir: /c\nerror: SSH_KEY '/k' is not readable\nOK  /c/hosts.conf: 5 hosts\n"
    assert _error_line(out, 2) == "error: SSH_KEY '/k' is not readable"
    assert _error_line("just this\n", 1) == "just this"
    assert _error_line("", 3) == "rc=3"


def test_client_config_carries_no_confirm_dialog() -> None:
    """Review 2, M1: doctor's config keeps --no-confirm-dialog."""
    cfg = client_config(Settings(allow_write=True, confirm_dialog=False))
    assert cfg["mcpServers"]["hostpilot"]["env"]["HOSTPILOT_MCP_CONFIRM_DIALOG"] == "0"
    assert "HOSTPILOT_MCP_CONFIRM_DIALOG" not in json.dumps(client_config(Settings(allow_write=True)))
