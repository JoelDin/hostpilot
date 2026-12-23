"""``hostpilot-mcp doctor``."""

from __future__ import annotations

import json
from pathlib import Path

import pytest

from conftest import FAKE, FakeLog
from hostpilot_mcp.config import Settings
from hostpilot_mcp.doctor import client_config, run_doctor


def test_doctor_ok(capsys: pytest.CaptureFixture[str], fake_log: FakeLog) -> None:
    rc = run_doctor(
        Settings(hostpilot_bin=str(FAKE), targets="tag:prod", allow_write=True, write_targets="web01")
    )
    out = capsys.readouterr().out
    assert rc == 0, out
    assert "[ok]   hostpilot CLI: version 1.2.0" in out
    assert "3 visible: web01, db01, win01" in out
    assert "[ok]   write scope: web01" in out
    assert '"write_tools_enabled": true' in out
    config = json.loads(
        out.split("Client config (mcpServers format; see docs/mcp.md for each client):\n", 1)[1].split(
            "\n\nResult:"
        )[0]
    )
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
    assert cfg["mcpServers"]["hostpilot"]["env"] == {"HOSTPILOT_CONFIG_DIR": "/c"}
