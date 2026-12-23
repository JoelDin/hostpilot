"""The ``hostpilot`` console script (runs the bash CLI)."""

from __future__ import annotations

import sys

import pytest

from conftest import FAKE
from hostpilot_mcp import launcher


def test_launcher_runs_cli(monkeypatch: pytest.MonkeyPatch, capfd: pytest.CaptureFixture[str]) -> None:
    monkeypatch.setenv("HOSTPILOT_BIN", str(FAKE))
    assert launcher.main(["version"]) == 0
    assert capfd.readouterr().out.strip() == "hostpilot 1.2.0"


def test_launcher_missing(
    monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str], tmp_path: object
) -> None:
    monkeypatch.setenv("HOSTPILOT_BIN", str(tmp_path) + "/nope")
    assert launcher.main(["version"]) == 2
    assert "HOSTPILOT_BIN" in capsys.readouterr().err


@pytest.mark.skipif(
    sys.platform == "win32", reason="needs bash; the Windows CI job has Git Bash but not lib deps"
)
def test_launcher_runs_real_cli(monkeypatch: pytest.MonkeyPatch, capfd: pytest.CaptureFixture[str]) -> None:
    monkeypatch.delenv("HOSTPILOT_BIN", raising=False)
    assert launcher.main(["version"]) == 0
    assert capfd.readouterr().out.startswith("hostpilot ")
