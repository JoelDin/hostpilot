"""Integration tests against the docker lab, through a real stdio server subprocess.

Start the lab first: ``tests/lab/lab.sh up``. Skipped automatically when it is down.
Only lab containers are touched (ubuntu, rocky; ghost-* hosts are unreachable on purpose).
"""

from __future__ import annotations

import os
import socket
import sys
import uuid
from collections.abc import AsyncIterator
from typing import Any

import pytest
from mcp import Client, StdioServerParameters

from conftest import REPO, text_of

LAB_CONFIG = REPO / "tests" / "lab" / "config"


def _lab_up() -> bool:
    if sys.platform == "win32" or not (LAB_CONFIG / "hostpilot.conf").exists():
        return False
    for port in (2221, 2222):
        try:
            with socket.create_connection(("127.0.0.1", port), timeout=1):
                pass
        except OSError:
            return False
    return True


pytestmark = [
    pytest.mark.integration,
    pytest.mark.anyio,
    pytest.mark.skipif(not _lab_up(), reason="docker lab is down (tests/lab/lab.sh up)"),
]


def _params(*flags: str) -> StdioServerParameters:
    env = dict(os.environ)
    env["HOSTPILOT_CONFIG_DIR"] = str(LAB_CONFIG)
    env.pop("HOSTPILOT_BIN", None)
    return StdioServerParameters(command=sys.executable, args=["-m", "hostpilot_mcp", *flags], env=env)


@pytest.fixture
async def ro() -> AsyncIterator[Client]:
    async with Client(_params(), read_timeout_seconds=300) as c:
        yield c


@pytest.fixture
async def rw() -> AsyncIterator[Client]:
    flags = (
        "--allow-write",
        "--allow-run-command",
        "--write-targets",
        "ubuntu,rocky",
        "--log-level",
        "WARNING",
    )
    async with Client(_params(*flags), read_timeout_seconds=300) as c:
        yield c


async def call(c: Client, tool: str, args: dict[str, Any]) -> dict[str, Any]:
    r = await c.call_tool(tool, args)
    assert not r.is_error, f"{tool}: {text_of(r)}"
    assert r.structured_content is not None
    return r.structured_content


async def apply(c: Client, tool: str, args: dict[str, Any]) -> dict[str, Any]:
    """Plan, then confirm with the token; return the execution result."""
    plan = await call(c, tool, args)
    assert plan["status"] == "confirmation_required", plan
    result = await call(c, tool, {**args, "confirmation_token": plan["confirmation_token"]})
    assert result["status"] == "executed", result
    return result


async def test_read_only_server_has_no_write_tools(ro: Client) -> None:
    names = {t.name for t in (await ro.list_tools()).tools}
    assert "list_hosts" in names and "reboot_hosts" not in names and "run_command" not in names


async def test_list_and_status(ro: Client) -> None:
    hosts = await call(ro, "list_hosts", {})
    assert {"ubuntu", "rocky", "ghost-linux"} <= {h["name"] for h in hosts["hosts"]}
    st = await call(ro, "check_status", {"targets": "tag:lab,tag:ghost"})
    by = {h["host"]: h for h in st["hosts"]}
    assert by["ubuntu"]["status"] == "ok" and by["rocky"]["ok"] is True
    assert by["ghost-linux"]["status"] == "unreachable" and st["exit_code"] == 1


async def test_health_metrics_logs_services_updates(ro: Client) -> None:
    health = await call(ro, "get_health", {"targets": "tag:lab"})
    assert all(h["ok"] and "mem_percent" in h["data"] for h in health["hosts"])
    for metric in ("cpu", "memory", "disk", "sysinfo"):
        res = await call(ro, "get_metrics", {"metric": metric, "targets": "ubuntu"})
        assert res["hosts"][0]["ok"], res
    logs = await call(ro, "get_logs", {"targets": "tag:lab", "lines": 5})
    assert all(h["ok"] for h in logs["hosts"])
    services = await call(ro, "list_services", {"targets": "ubuntu"})
    assert services["hosts"][0]["data"]["services"]
    status = await call(ro, "get_service_status", {"name": "ssh", "targets": "ubuntu"})
    assert status["hosts"][0]["ok"], status
    updates = await call(ro, "check_updates", {"targets": "tag:lab"})
    assert all("pending" in (h["data"] or {}) for h in updates["hosts"]), updates


async def test_backups_history_and_resources(ro: Client) -> None:
    backups = await call(ro, "list_backups", {})
    assert backups["count"] == len(backups["backups"])
    verify = await call(ro, "verify_backups", {})
    assert verify["failed"] == 0
    history = await call(ro, "get_history", {"limit": 5})
    assert history["count"] <= 5
    inv = await ro.read_resource("hostpilot://inventory")
    assert "ubuntu" in inv.contents[0].text


async def test_write_flow_backup_restore_run_delete(rw: Client) -> None:
    marker = f"/tmp/hp-mcp-{uuid.uuid4().hex[:8]}"
    # refused outside --write-targets
    r = await rw.call_tool("reboot_hosts", {"targets": "ubuntu-deploy"})
    assert r.is_error and "not allowed to change" in text_of(r)

    created = await apply(rw, "create_backup", {"targets": "ubuntu", "paths": "/etc/hostname"})
    assert created["hosts"][0]["ok"], created
    backups = (await call(rw, "list_backups", {"targets": "ubuntu"}))["backups"]
    newest = backups[-1]["id"]

    r = await rw.call_tool("restore_backup", {"backup_id": newest})
    assert r.is_error and "in-place restores" in text_of(r)
    restored = await apply(rw, "restore_backup", {"backup_id": newest, "destination": marker})
    assert restored["hosts"][0]["ok"], restored

    ran = await apply(
        rw, "run_command", {"command": f"cat {marker}/etc/hostname && rm -rf {marker}", "targets": "ubuntu"}
    )
    assert ran["hosts"][0]["ok"] and ran["hosts"][0]["output"].strip() == "lab-ubuntu", ran

    deleted = await apply(rw, "delete_backups", {"backup_ids": [newest]})
    assert deleted["hosts"] and all(h["ok"] for h in deleted["hosts"]), deleted
    remaining = {b["id"] for b in (await call(rw, "list_backups", {"targets": "ubuntu"}))["backups"]}
    assert newest not in remaining

    history = (await call(rw, "get_history", {"limit": 20}))["records"]
    mine = [
        h
        for h in history
        if h["actor"] == "mcp" and h["action"] in ("backup-create", "run", "backup-restore")
    ]
    assert mine, history
