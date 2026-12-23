"""Shared fixtures: a fake hostpilot CLI and in-memory MCP clients."""

from __future__ import annotations

import json
from collections.abc import AsyncIterator, Callable
from dataclasses import replace
from pathlib import Path
from typing import Any

import pytest
from mcp import Client
from mcp.server import MCPServer

from hostpilot_mcp.config import Settings
from hostpilot_mcp.server import build_server
from hostpilot_mcp.service import Hostpilot

TESTS = Path(__file__).resolve().parent
FAKE = TESTS / "fake_hostpilot.py"
REPO = TESTS.parents[1]


@pytest.fixture
def anyio_backend() -> str:
    return "asyncio"


class FakeLog:
    """Reads the invocations recorded by the fake CLI."""

    def __init__(self, path: Path) -> None:
        self.path = path

    def calls(self) -> list[dict[str, Any]]:
        if not self.path.exists():
            return []
        return [json.loads(line) for line in self.path.read_text(encoding="utf-8").splitlines() if line]

    def argvs(self) -> list[list[str]]:
        return [c["argv"] for c in self.calls()]

    def actions(self) -> list[list[str]]:
        """Invocations other than the inventory lookups."""
        return [a for a in self.argvs() if a[:2] != ["hosts", "list"]]


@pytest.fixture
def fake_log(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> FakeLog:
    path = tmp_path / "calls.jsonl"
    monkeypatch.setenv("FAKE_HP_LOG", str(path))
    for var in (
        "FAKE_HP_SCENARIO",
        "FAKE_HP_OUTPUT",
        "FAKE_HP_EXTRA_BACKUPS_JSON",
        "FAKE_HP_SLEEP_ON_APPLY",
        "FAKE_HP_HISTORY_JSON",
        "FAKE_HP_RAW_STDOUT",
        "FAKE_HP_BAD_JSON_HOSTS",
        "FAKE_HP_INVENTORY_PATCH_JSON",
        "FAKE_HP_RAW_RC",
        "HOSTPILOT_ACTOR_CLIENT",
    ):
        monkeypatch.delenv(var, raising=False)
    return FakeLog(path)


@pytest.fixture
def base_settings(fake_log: FakeLog, tmp_path: Path) -> Settings:
    # An empty config dir: nothing in the tests may depend on the developer's own hostpilot config.
    return Settings(hostpilot_bin=str(FAKE), config_dir=str(tmp_path / "cfg"), timeout=30, long_timeout=30)


@pytest.fixture
def make_server(base_settings: Settings) -> Callable[..., tuple[MCPServer, Hostpilot]]:
    def factory(**overrides: Any) -> tuple[MCPServer, Hostpilot]:
        settings = replace(base_settings, **overrides).validate()
        hp = Hostpilot.from_settings(settings)
        return build_server(settings, hp), hp

    return factory


@pytest.fixture
async def ro_client(make_server: Callable[..., tuple[MCPServer, Hostpilot]]) -> AsyncIterator[Client]:
    server, _ = make_server()
    async with Client(server) as client:
        yield client


def text_of(result: Any) -> str:
    return "".join(getattr(c, "text", "") for c in result.content)
