"""Plan -> confirmation_token -> apply, and the optional elicitation dialog, on both protocol eras."""

from __future__ import annotations

from collections.abc import Callable
from typing import Any

import pytest
from mcp import Client
from mcp.server import MCPServer
from mcp.types import ElicitResult

from conftest import FakeLog, text_of
from hostpilot_mcp.service import Hostpilot

pytestmark = pytest.mark.anyio
Factory = Callable[..., tuple[MCPServer, Hostpilot]]
MODES = ["auto", "legacy"]  # 2026-07-28 (input_required round trips) and 2025-11-25 (elicitation/create)


def executed(log: FakeLog, verb: str) -> list[list[str]]:
    return [a for a in log.actions() if a[0] == verb and "--yes" in a]


def planned(log: FakeLog, verb: str) -> list[list[str]]:
    return [a for a in log.actions() if a[0] == verb and "--dry-run" in a]


@pytest.mark.parametrize("mode", MODES)
async def test_plan_then_execute(make_server: Factory, fake_log: FakeLog, mode: str) -> None:
    server, _ = make_server(allow_write=True)
    args = {"name": "nginx", "action": "restart", "targets": "tag:web"}
    async with Client(server, mode=mode) as c:  # type: ignore[arg-type]
        r = await c.call_tool("manage_service", args)
        sc = r.structured_content
        assert not r.is_error and sc["status"] == "confirmation_required"
        assert sc["confirmation_token"].startswith("hp1.") and sc["expires_in_seconds"] == 300
        assert [p["status"] for p in sc["plan"]] == ["would_run", "would_run"]
        assert planned(fake_log, "services") == [
            ["services", "restart", "nginx", "-t", "web01,web02", "--dry-run", "--json"]
        ]
        assert executed(fake_log, "services") == []

        r = await c.call_tool("manage_service", {**args, "confirmation_token": sc["confirmation_token"]})
        assert not r.is_error, text_of(r)
        assert r.structured_content["status"] == "executed"
        assert r.structured_content["summary"]["ok"] == 2
        assert executed(fake_log, "services") == [
            ["services", "restart", "nginx", "-t", "web01,web02", "--yes", "--json"]
        ]

        # replay
        r = await c.call_tool("manage_service", {**args, "confirmation_token": sc["confirmation_token"]})
        assert r.is_error and "already used" in text_of(r)
    assert len(executed(fake_log, "services")) == 1


async def test_changed_args_rejected(make_server: Factory, fake_log: FakeLog) -> None:
    server, _ = make_server(allow_write=True)
    async with Client(server) as c:
        r = await c.call_tool("reboot_hosts", {"targets": "web02"})
        token = r.structured_content["confirmation_token"]
        r = await c.call_tool("reboot_hosts", {"targets": "web01,web02", "confirmation_token": token})
        assert r.is_error and "arguments differ" in text_of(r)
        # the token is still good for the original arguments
        r = await c.call_tool("reboot_hosts", {"targets": "web02", "confirmation_token": token})
        assert not r.is_error and r.structured_content["status"] == "executed"
    assert executed(fake_log, "reboot") == [["reboot", "-t", "web02", "--yes", "--json"]]


async def test_wrong_tool_rejected(make_server: Factory, fake_log: FakeLog) -> None:
    server, _ = make_server(allow_write=True)
    async with Client(server) as c:
        r = await c.call_tool("reboot_hosts", {"targets": "web02"})
        token = r.structured_content["confirmation_token"]
        r = await c.call_tool("shutdown_hosts", {"targets": "web02", "confirmation_token": token})
        assert r.is_error and "issued for tool 'reboot_hosts'" in text_of(r)
    assert executed(fake_log, "shutdown") == []


async def test_expired_token(make_server: Factory, fake_log: FakeLog) -> None:
    server, hp = make_server(allow_write=True)
    now = [1_000_000.0]
    hp.tokens.clock = lambda: now[0]
    async with Client(server) as c:
        r = await c.call_tool("reboot_hosts", {"targets": "web02"})
        token = r.structured_content["confirmation_token"]
        now[0] += 301
        r = await c.call_tool("reboot_hosts", {"targets": "web02", "confirmation_token": token})
        assert r.is_error and "expired" in text_of(r)
    assert executed(fake_log, "reboot") == []


async def test_forged_and_foreign_tokens(make_server: Factory, fake_log: FakeLog) -> None:
    server, _ = make_server(allow_write=True)
    other, _ = make_server(allow_write=True)
    async with Client(other) as c:
        foreign = (await c.call_tool("reboot_hosts", {"targets": "web02"})).structured_content[
            "confirmation_token"
        ]
    async with Client(server) as c:
        r = await c.call_tool("reboot_hosts", {"targets": "web02", "confirmation_token": "yes please"})
        assert r.is_error and "invalid confirmation_token" in text_of(r)
        r = await c.call_tool("reboot_hosts", {"targets": "web02", "confirmation_token": foreign})
        assert r.is_error and "unknown confirmation_token" in text_of(r)
        good = (await c.call_tool("reboot_hosts", {"targets": "web02"})).structured_content[
            "confirmation_token"
        ]
        prefix, exp, nonce, sig = good.split(".")
        tampered = f"{prefix}.{int(exp) + 1000}.{nonce}.{sig}"
        r = await c.call_tool("reboot_hosts", {"targets": "web02", "confirmation_token": tampered})
        assert r.is_error
    assert executed(fake_log, "reboot") == []


def _elicitation(action: str, content: dict[str, Any] | None = None) -> tuple[Callable[..., Any], list[str]]:
    asked: list[str] = []

    async def callback(ctx: Any, params: Any) -> ElicitResult:
        asked.append(params.message)
        return ElicitResult(action=action, content=content)  # type: ignore[arg-type]

    return callback, asked


@pytest.mark.parametrize("mode", MODES)
@pytest.mark.parametrize("action", ["decline", "cancel"])
async def test_elicitation_decline(make_server: Factory, fake_log: FakeLog, mode: str, action: str) -> None:
    server, _ = make_server(allow_write=True)
    callback, asked = _elicitation(action)
    async with Client(server, mode=mode, elicitation_callback=callback) as c:  # type: ignore[arg-type]
        r = await c.call_tool("reboot_hosts", {"targets": "web02"})
        assert asked == []  # the plan step never asks
        token = r.structured_content["confirmation_token"]
        r = await c.call_tool("reboot_hosts", {"targets": "web02", "confirmation_token": token})
        assert not r.is_error, text_of(r)
        assert r.structured_content["status"] == "cancelled"
        assert len(asked) == 1 and "REBOOT on 1 host(s): web02" in asked[0]
        # a declined plan cannot be replayed
        r = await c.call_tool("reboot_hosts", {"targets": "web02", "confirmation_token": token})
        assert r.is_error and "already used" in text_of(r)
    assert executed(fake_log, "reboot") == []


@pytest.mark.parametrize("mode", MODES)
async def test_elicitation_accept_unchecked_is_decline(
    make_server: Factory, fake_log: FakeLog, mode: str
) -> None:
    server, _ = make_server(allow_write=True)
    callback, _ = _elicitation("accept", {"confirm": False})
    async with Client(server, mode=mode, elicitation_callback=callback) as c:  # type: ignore[arg-type]
        token = (await c.call_tool("reboot_hosts", {"targets": "web02"})).structured_content[
            "confirmation_token"
        ]
        r = await c.call_tool("reboot_hosts", {"targets": "web02", "confirmation_token": token})
        assert r.structured_content["status"] == "cancelled"
    assert executed(fake_log, "reboot") == []


@pytest.mark.parametrize("mode", MODES)
async def test_elicitation_accept(make_server: Factory, fake_log: FakeLog, mode: str) -> None:
    server, _ = make_server(allow_write=True)
    callback, asked = _elicitation("accept", {"confirm": True})
    async with Client(server, mode=mode, elicitation_callback=callback) as c:  # type: ignore[arg-type]
        token = (await c.call_tool("reboot_hosts", {"targets": "web02"})).structured_content[
            "confirmation_token"
        ]
        r = await c.call_tool("reboot_hosts", {"targets": "web02", "confirmation_token": token})
        assert r.structured_content["status"] == "executed"
        assert "confirmed by the user" in r.structured_content["message"]
    assert len(asked) == 1
    assert executed(fake_log, "reboot") == [["reboot", "-t", "web02", "--yes", "--json"]]


@pytest.mark.parametrize("mode", MODES)
async def test_bad_token_never_asks_the_user(make_server: Factory, fake_log: FakeLog, mode: str) -> None:
    server, _ = make_server(allow_write=True)
    callback, asked = _elicitation("accept", {"confirm": True})
    async with Client(server, mode=mode, elicitation_callback=callback) as c:  # type: ignore[arg-type]
        r = await c.call_tool("reboot_hosts", {"targets": "web02", "confirmation_token": "hp1.1.abc.def"})
        assert r.is_error
    assert asked == [] and executed(fake_log, "reboot") == []


async def test_run_command_flags_before_separator(make_server: Factory, fake_log: FakeLog) -> None:
    server, _ = make_server(allow_write=True, allow_run=True)
    args = {"command": "uptime --pretty", "targets": "web01", "sudo": True}
    async with Client(server) as c:
        token = (await c.call_tool("run_command", args)).structured_content["confirmation_token"]
        r = await c.call_tool("run_command", {**args, "confirmation_token": token})
        assert r.structured_content["hosts"][0]["output"] == "ran: uptime --pretty"
    assert executed(fake_log, "run") == [
        ["run", "-t", "web01", "--sudo", "--yes", "--json", "--", "uptime --pretty"]
    ]


async def test_restore_requires_staging_dir(make_server: Factory, fake_log: FakeLog) -> None:
    server, _ = make_server(allow_write=True)
    async with Client(server) as c:
        r = await c.call_tool("restore_backup", {"backup_id": "web01_20261201-020000"})
        assert r.is_error and "in-place restores" in text_of(r)
        r = await c.call_tool("restore_backup", {"backup_id": "web01_20261201-020000", "destination": "/"})
        assert r.is_error and "in-place restores" in text_of(r)
        r = await c.call_tool(
            "restore_backup", {"backup_id": "web01_20261201-020000", "destination": "rel/dir"}
        )
        assert r.is_error and "absolute" in text_of(r)
        r = await c.call_tool("restore_backup", {"backup_id": "/etc/passwd", "destination": "/tmp/x"})
        assert r.is_error and "invalid backup id" in text_of(r)
        args = {"backup_id": "web01_20261201-020000", "destination": "/root/restore", "target_host": "web02"}
        r = await c.call_tool("restore_backup", args)
        assert r.structured_content["status"] == "confirmation_required", text_of(r)
        r = await c.call_tool(
            "restore_backup", {**args, "confirmation_token": r.structured_content["confirmation_token"]}
        )
        assert r.structured_content["status"] == "executed"
    assert executed(fake_log, "backup") == [
        [
            "backup",
            "restore",
            "web01_20261201-020000",
            "--target",
            "web02",
            "--to",
            "/root/restore",
            "--yes",
            "--json",
        ]
    ]


async def test_restore_in_place_when_allowed(make_server: Factory) -> None:
    server, _ = make_server(allow_write=True, allow_restore_in_place=True)
    async with Client(server) as c:
        r = await c.call_tool("restore_backup", {"backup_id": "db01:latest"})
        assert r.structured_content["status"] == "confirmation_required", text_of(r)
        assert "IN PLACE" in r.structured_content["message"]


async def test_backup_write_tools(make_server: Factory, fake_log: FakeLog) -> None:
    server, _ = make_server(allow_write=True, write_targets="web01,web02")
    async with Client(server) as c:
        r = await c.call_tool("delete_backups", {"backup_ids": ["db01_20261201-020000"]})
        assert r.is_error and "not allowed to change host(s) db01" in text_of(r)
        r = await c.call_tool("delete_backups", {"backup_ids": []})
        assert r.is_error
        args: dict[str, Any] = {"backup_ids": ["web01_20261201-020000"]}
        token = (await c.call_tool("delete_backups", args)).structured_content["confirmation_token"]
        r = await c.call_tool("delete_backups", {**args, "confirmation_token": token})
        assert r.structured_content["status"] == "executed"
        args = {"targets": "web01", "keep": 3}
        token = (await c.call_tool("prune_backups", args)).structured_content["confirmation_token"]
        r = await c.call_tool("prune_backups", {**args, "confirmation_token": token})
        assert r.structured_content["status"] == "executed"
        args = {"targets": "web02", "paths": "/etc /srv"}
        token = (await c.call_tool("create_backup", args)).structured_content["confirmation_token"]
        r = await c.call_tool("create_backup", {**args, "confirmation_token": token})
        assert r.structured_content["status"] == "executed"
        args = {"targets": "web02", "reboot_after_update": True}
        token = (await c.call_tool("apply_updates", args)).structured_content["confirmation_token"]
        r = await c.call_tool("apply_updates", {**args, "confirmation_token": token})
        assert r.structured_content["status"] == "executed"
    acts = [a for a in fake_log.actions() if "--yes" in a]
    assert ["backup", "delete", "web01_20261201-020000", "--yes", "--json"] in acts
    assert ["backup", "prune", "-t", "web01", "--keep", "3", "--yes", "--json"] in acts
    assert ["backup", "create", "-t", "web02", "--paths", "/etc /srv", "--yes", "--json"] in acts
    assert ["update", "apply", "-t", "web02", "--reboot", "--yes", "--json"] in acts
