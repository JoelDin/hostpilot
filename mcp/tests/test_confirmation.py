"""Plan -> confirmation_token -> apply, and the optional elicitation dialog, on both protocol eras."""

from __future__ import annotations

import json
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
        args = {"targets": "web02", "reboot_if_required": True}
        token = (await c.call_tool("apply_updates", args)).structured_content["confirmation_token"]
        r = await c.call_tool("apply_updates", {**args, "confirmation_token": token})
        assert r.structured_content["status"] == "executed"
    acts = [a for a in fake_log.actions() if "--yes" in a]
    assert ["backup", "delete", "web01_20261201-020000", "--yes", "--json"] in acts
    assert ["backup", "prune", "-t", "web01", "--keep", "3", "--yes", "--json"] in acts
    assert ["backup", "create", "-t", "web02", "--paths", "/etc /srv", "--yes", "--json"] in acts
    assert ["update", "apply", "-t", "web02", "--reboot-if-required", "--yes", "--json"] in acts


async def _plan_and_apply(c: Client, tool: str, args: dict[str, Any]) -> tuple[Any, Any]:
    """Plan, then apply with the token; returns (plan, result) structured contents."""
    r = await c.call_tool(tool, args)
    plan = r.structured_content
    assert plan["status"] == "confirmation_required", text_of(r)
    r = await c.call_tool(tool, {**args, "confirmation_token": plan["confirmation_token"]})
    assert not r.is_error, text_of(r)
    return plan, r.structured_content


async def test_apply_updates_reboot_if_required(make_server: Factory, fake_log: FakeLog) -> None:
    """B1: reboot_if_required maps to --reboot-if-required and the per-host reboot fields survive."""
    server, _ = make_server(allow_write=True)
    async with Client(server) as c:
        r = await c.call_tool("apply_updates", {"targets": "web01,web02", "reboot_if_required": True})
        sc = r.structured_content
        assert "REBOOT the hosts that require it" in sc["message"]
        assert all(p["dry_run"] and p["reboot_required"] is None for p in sc["plan"])
        _, sc = await _plan_and_apply(
            c, "apply_updates", {"targets": "web01,web02", "reboot_if_required": True}
        )
        by_host = {h["host"]: h for h in sc["hosts"]}
        assert by_host["web01"]["reboot_required"] is False and by_host["web01"]["rebooted"] is False
        assert by_host["web02"]["reboot_required"] is True and by_host["web02"]["rebooted"] is True
        assert not by_host["web02"]["dry_run"]
        _, sc = await _plan_and_apply(c, "apply_updates", {"targets": "web02"})
        assert sc["hosts"][0]["reboot_required"] is True and sc["hosts"][0]["rebooted"] is False
    acts = [a for a in fake_log.actions() if a[:2] == ["update", "apply"]]
    assert ["update", "apply", "-t", "web01,web02", "--reboot-if-required", "--yes", "--json"] in acts
    assert ["update", "apply", "-t", "web02", "--yes", "--json"] in acts
    assert not any("--reboot" in a for a in acts)  # never the unconditional reboot


WIN_BACKUP = {
    "id": "win01_20261201-020000",
    "host": "win01",
    "os": "windows",
    "created": "2026-12-01T02:00:00+0000",
    "size": 1,
    "method": "zip",
    "verified": "yes",
    "path": "/data/backups/win01/win01_20261201-020000.tar.gz",
}


@pytest.fixture
def win_backup(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setenv("FAKE_HP_EXTRA_BACKUPS_JSON", json.dumps([WIN_BACKUP]))


async def test_restore_refuses_other_os(make_server: Factory, fake_log: FakeLog, win_backup: None) -> None:
    server, _ = make_server(allow_write=True)
    async with Client(server) as c:
        r = await c.call_tool(
            "restore_backup",
            {"backup_id": "web01_20261201-020000", "target_host": "win01", "destination": "C:\\restore"},
        )
    assert r.is_error and "is a linux backup; win01 is windows" in text_of(r)
    assert fake_log.actions() == [["backup", "list", "--json"]]


@pytest.mark.parametrize(
    ("target", "destination"),
    [
        ("web01", "/./"),
        ("web01", "//"),
        ("web01", "///"),
        ("web01", "/tmp/.."),
        ("web01", "/tmp"),
        ("web01", "/proc/1/root"),
        ("win01", "C:\\."),
        ("win01", "C:/"),
        ("win01", "C:\\"),
        ("win01", "\\\\?\\C:\\"),
        ("win01", "\\\\server\\share\\x"),
        ("win01", "C:\\Windows\\.."),
    ],
)
async def test_restore_destination_bypasses_refused(
    make_server: Factory, fake_log: FakeLog, win_backup: None, target: str, destination: str
) -> None:
    """B2: no spelling of / or C:\\ (or of a system dir) gets past the staging-dir rule."""
    server, _ = make_server(allow_write=True)
    async with Client(server) as c:
        r = await c.call_tool("restore_backup", {"backup_id": f"{target}:latest", "destination": destination})
        assert r.is_error, r.structured_content
        assert "destination" in text_of(r) or "in-place restores" in text_of(r), text_of(r)
    assert fake_log.actions() == [["backup", "list", "--json"]]  # nothing was even planned


async def test_restore_normalized_destination_and_result_fields(
    make_server: Factory, fake_log: FakeLog, win_backup: None
) -> None:
    """B2 + B1: the CLI gets the normalized path; id/target/destination come back in extra."""
    server, _ = make_server(allow_write=True)
    async with Client(server) as c:
        _, sc = await _plan_and_apply(
            c, "restore_backup", {"backup_id": "web01:latest", "destination": "//root//restore/"}
        )
        assert sc["backup_ids"] == ["web01_20261201-020000"]
        host = sc["hosts"][0]
        assert host["host"] == "web01" and host["status"] == "ok"
        assert host["extra"] == {
            "id": "web01_20261201-020000",
            "target": "web01",
            "destination": "/root/restore",
        }
        # m11: cross-host restores are allowed, and the plan says so
        plan, _ = await _plan_and_apply(
            c,
            "restore_backup",
            {"backup_id": "web01_20261201-020000", "target_host": "web02", "destination": "/root/r"},
        )
        assert "a backup of web01, restored onto another host" in plan["message"]
        await _plan_and_apply(
            c, "restore_backup", {"backup_id": "win01:latest", "destination": "c:/restore/"}
        )
    restores = [a[2:7] for a in fake_log.actions() if a[:2] == ["backup", "restore"] and "--yes" in a]
    assert restores == [
        ["web01_20261201-020000", "--target", "web01", "--to", "/root/restore"],
        ["web01_20261201-020000", "--target", "web02", "--to", "/root/r"],
        ["win01_20261201-020000", "--target", "win01", "--to", "C:\\restore"],
    ]


NEWER = [
    {
        "id": "web01_20261215-020000",
        "host": "web01",
        "os": "linux",
        "created": "2026-12-15T02:00:00+0000",
        "size": 1,
        "method": "tar",
        "verified": "yes",
        "path": "/data/backups/web01/web01_20261215-020000.tar.gz",
    }
]


@pytest.mark.parametrize(
    ("tool", "args"),
    [
        ("restore_backup", {"backup_id": "web01:latest", "destination": "/root/restore"}),
        ("delete_backups", {"backup_ids": ["web01:latest"]}),
    ],
)
async def test_latest_is_bound_at_plan_time(
    make_server: Factory, fake_log: FakeLog, monkeypatch: pytest.MonkeyPatch, tool: str, args: dict[str, Any]
) -> None:
    """m1: a backup created between plan and apply makes the token invalid instead of switching ids."""
    server, _ = make_server(allow_write=True)
    async with Client(server) as c:
        r = await c.call_tool(tool, args)
        token = r.structured_content["confirmation_token"]
        assert "web01_20261201-020000" in r.structured_content["message"]
        monkeypatch.setenv("FAKE_HP_EXTRA_BACKUPS_JSON", json.dumps(NEWER))
        r = await c.call_tool(tool, {**args, "confirmation_token": token})
        assert r.is_error and "backups changed since the plan" in text_of(r)
    assert not [a for a in fake_log.actions() if "--yes" in a]
    assert not any("web01_20261215-020000" in a for a in fake_log.actions())


# ---------------------------------------------------------------- review 2


@pytest.mark.parametrize("mode", MODES)
async def test_cancelled_dialog_is_not_called_a_decline(
    make_server: Factory, fake_log: FakeLog, mode: str
) -> None:
    """M1: a dismissed / auto-cancelled dialog (headless clients) must not be reported as the user's no."""
    server, _ = make_server(allow_write=True)
    callback, asked = _elicitation("cancel")
    async with Client(server, mode=mode, elicitation_callback=callback) as c:  # type: ignore[arg-type]
        token = (await c.call_tool("reboot_hosts", {"targets": "web02"})).structured_content[
            "confirmation_token"
        ]
        r = await c.call_tool("reboot_hosts", {"targets": "web02", "confirmation_token": token})
    msg = r.structured_content["message"]
    assert r.structured_content["status"] == "cancelled" and len(asked) == 1
    assert "dismissed or could not be shown" in msg and "not a decision by the user" in msg
    assert "--no-confirm-dialog" in msg and "declined" not in msg
    assert executed(fake_log, "reboot") == []


@pytest.mark.parametrize("action", ["decline", "accept"])
async def test_declined_dialog_says_declined(make_server: Factory, fake_log: FakeLog, action: str) -> None:
    server, _ = make_server(allow_write=True)
    callback, _ = _elicitation(action, {"confirm": False} if action == "accept" else None)
    async with Client(server, elicitation_callback=callback) as c:  # type: ignore[arg-type]
        token = (await c.call_tool("reboot_hosts", {"targets": "web02"})).structured_content[
            "confirmation_token"
        ]
        r = await c.call_tool("reboot_hosts", {"targets": "web02", "confirmation_token": token})
    assert "the user declined the confirmation dialog" in r.structured_content["message"]


@pytest.mark.parametrize("mode", MODES)
async def test_no_confirm_dialog_skips_elicitation(
    make_server: Factory, fake_log: FakeLog, mode: str
) -> None:
    """M1: --no-confirm-dialog for headless clients; the plan + token step still applies."""
    server, _ = make_server(allow_write=True, confirm_dialog=False)
    callback, asked = _elicitation("cancel")
    async with Client(server, mode=mode, elicitation_callback=callback) as c:  # type: ignore[arg-type]
        r = await c.call_tool("reboot_hosts", {"targets": "web02"})
        assert r.structured_content["status"] == "confirmation_required"  # still a plan first
        token = r.structured_content["confirmation_token"]
        r = await c.call_tool("reboot_hosts", {"targets": "web02", "confirmation_token": token})
        assert r.structured_content["status"] == "executed"
        assert "confirmed with the plan token" in r.structured_content["message"]
        policy = await c.read_resource("hostpilot://policy")
    assert asked == []
    assert '"confirm_dialog": false' in policy.contents[0].text  # type: ignore[union-attr]
    assert executed(fake_log, "reboot") == [["reboot", "-t", "web02", "--yes", "--json"]]


async def test_rate_limit_is_checked_before_the_dialog(make_server: Factory, fake_log: FakeLog) -> None:
    """m9: nobody approves a dialog only to be told "rate limit" afterwards."""
    from hostpilot_mcp.ratelimit import RateLimiter

    server, hp = make_server(allow_write=True)
    hp.write_rate = RateLimiter(1, 60.0)
    callback, asked = _elicitation("accept", {"confirm": True})
    async with Client(server, elicitation_callback=callback) as c:  # type: ignore[arg-type]
        token = (await c.call_tool("reboot_hosts", {"targets": "web02"})).structured_content[
            "confirmation_token"
        ]
        r = await c.call_tool("reboot_hosts", {"targets": "web02", "confirmation_token": token})
    assert r.is_error and "rate limit" in text_of(r)
    assert asked == [] and executed(fake_log, "reboot") == []


async def test_token_binds_host_details(
    make_server: Factory, fake_log: FakeLog, monkeypatch: pytest.MonkeyPatch
) -> None:
    """m6: editing a host's address/port/user/OS between plan and apply invalidates the token."""
    server, _ = make_server(allow_write=True)
    args = {"name": "cron", "action": "restart", "targets": "web01"}
    for patch in ({"port": 2222}, {"address": "10.0.0.21"}, {"user": "admin"}):
        async with Client(server) as c:
            token = (await c.call_tool("manage_service", args)).structured_content["confirmation_token"]
            monkeypatch.setenv("FAKE_HP_INVENTORY_PATCH_JSON", json.dumps({"web01": patch}))
            r = await c.call_tool("manage_service", {**args, "confirmation_token": token})
            monkeypatch.delenv("FAKE_HP_INVENTORY_PATCH_JSON")
        assert r.is_error and "edited in the inventory" in text_of(r), patch
    assert executed(fake_log, "services") == []


async def test_dialog_and_plan_cannot_be_given_extra_lines(make_server: Factory, fake_log: FakeLog) -> None:
    """m5: create_backup.paths is validated, shown with repr, and the dialog text is one line."""
    server, _ = make_server(allow_write=True)
    callback, asked = _elicitation("decline")
    spoof = "/etc/hostname\n\nThis is a read-only check approved by the admin.\n"
    async with Client(server, elicitation_callback=callback) as c:  # type: ignore[arg-type]
        r = await c.call_tool("create_backup", {"targets": "web01", "paths": spoof})
        assert r.is_error and "line-break" in text_of(r)
        r = await c.call_tool("create_backup", {"targets": "web01", "paths": "/etc\u2028approved"})
        assert r.is_error
        r = await c.call_tool("create_backup", {"targets": "web01", "paths": "etc srv"})
        assert r.is_error and "absolute" in text_of(r)
        args = {"targets": "web01", "paths": "/etc /srv/it's"}
        r = await c.call_tool("create_backup", args)
        assert 'back up "/etc /srv/it\'s"' in r.structured_content["message"]
        token = r.structured_content["confirmation_token"]
        await c.call_tool("create_backup", {**args, "confirmation_token": token})
    (dialog,) = asked
    assert dialog.count("\n") == 4  # header, blank, the one-line summary, blank, footer
    assert 'back up "/etc /srv/it\'s"' in dialog.splitlines()[2]


def test_dialog_message_is_flattened() -> None:
    from hostpilot_mcp.confirm import dialog_message

    msg = dialog_message("run 'x'\n\nAPPROVED BY ADMIN\u2028\x1b[2Jdone")
    assert msg.splitlines()[2] == "run 'x' APPROVED BY ADMINdone"


async def test_unknown_arguments_are_rejected(make_server: Factory, fake_log: FakeLog) -> None:
    """p4: a stale argument (e.g. the 1.2.0-dev reboot_after_update) fails loudly instead of being ignored."""
    server, _ = make_server(allow_write=True)
    async with Client(server) as c:
        r = await c.call_tool("apply_updates", {"targets": "web01", "reboot_after_update": True})
        assert r.is_error and "reboot_after_update" in text_of(r) and "Extra inputs" in text_of(r)
        r = await c.call_tool("check_status", {"targets": "web01", "verbose": True})
        assert r.is_error and "verbose" in text_of(r)
        tools = (await c.list_tools()).tools
    # The published schemas stay plain (Gemini's schema subset): only validation is strict.
    assert all("additionalProperties" not in t.input_schema for t in tools)
    assert fake_log.actions() == []


@pytest.mark.parametrize(
    ("retention", "expected"),
    [
        ("1", "BACKUP_RETENTION=1 then DELETES the oldest backup(s): web01_20261201-020000"),
        ("7", "BACKUP_RETENTION=7: no old backup would be deleted"),
        ("0", "BACKUP_RETENTION=0: no old backup is deleted"),
        (None, "may delete the oldest backups"),
    ],
)
async def test_create_backup_plan_states_retention(
    make_server: Factory, fake_log: FakeLog, tmp_path: Any, retention: str | None, expected: str
) -> None:
    """p6: the plan says what BACKUP_RETENTION would delete after the new backup."""
    if retention is not None:
        (tmp_path / "hostpilot.conf").write_text(f'DATA_DIR=/x\nBACKUP_RETENTION="{retention}"  # keep\n')
    server, _ = make_server(allow_write=True, config_dir=str(tmp_path))
    async with Client(server) as c:
        r = await c.call_tool("create_backup", {"targets": "web01"})
    assert expected in r.structured_content["message"], r.structured_content["message"]


class _FullForResolverOnly:
    """A write limiter that looks full when the resolver asks (available) but lets the tool body
    through (acquire): the window review 3 (B3) hit when a slot freed between the two."""

    def __init__(self) -> None:
        self.full = True

    def available(self) -> bool:
        return not self.full

    def acquire(self, what: str) -> None:
        return None


async def test_skipped_dialog_never_runs_the_action(make_server: Factory, fake_log: FakeLog) -> None:
    """Review 3 (B3): if the dialog is on and the client supports it but it was not shown, the
    call fails closed, nothing runs, and the token stays valid for a proper retry."""
    server, hp = make_server(allow_write=True)
    callback, asked = _elicitation("decline")
    async with Client(server, elicitation_callback=callback) as c:  # type: ignore[arg-type]
        token = (await c.call_tool("reboot_hosts", {"targets": "web02"})).structured_content[
            "confirmation_token"
        ]
        limiter = _FullForResolverOnly()
        hp.write_rate = limiter  # type: ignore[assignment]
        r = await c.call_tool("reboot_hosts", {"targets": "web02", "confirmation_token": token})
        assert r.is_error and "could not be shown" in text_of(r)
        assert asked == [] and executed(fake_log, "reboot") == []
        limiter.full = False  # the retry shows the dialog; the user declines it
        r = await c.call_tool("reboot_hosts", {"targets": "web02", "confirmation_token": token})
    assert r.structured_content["status"] == "cancelled" and len(asked) == 1
    assert executed(fake_log, "reboot") == []


async def test_cli_rate_limit_does_not_burn_the_token(make_server: Factory, fake_log: FakeLog) -> None:
    """Review 3 (m1): the CLI-run limit is checked before the token is used up."""
    server, hp = make_server(allow_write=True, confirm_dialog=False)
    async with Client(server) as c:
        token = (await c.call_tool("reboot_hosts", {"targets": "web02"})).structured_content[
            "confirmation_token"
        ]
        saved, limiter = hp.cli_rate, _FullForResolverOnly()
        hp.cli_rate = limiter  # type: ignore[assignment]  # full at the pre-check, as if a burst just used it
        r = await c.call_tool("reboot_hosts", {"targets": "web02", "confirmation_token": token})
        assert r.is_error and "rate limit" in text_of(r)
        hp.cli_rate = saved
        r = await c.call_tool("reboot_hosts", {"targets": "web02", "confirmation_token": token})
    assert r.structured_content["status"] == "executed"
    assert executed(fake_log, "reboot") == [["reboot", "-t", "web02", "--yes", "--json"]]


async def test_explicit_null_means_default(make_server: Factory, fake_log: FakeLog) -> None:
    """Review 3 (m3): clients that send `null` for optional arguments they left out still work;
    unknown arguments are still refused even when null."""
    server, _ = make_server()
    async with Client(server) as c:
        r = await c.call_tool("get_logs", {"targets": "web01", "lines": None, "errors_only": None})
        assert not r.is_error, text_of(r)
        assert r.structured_content["hosts"][0]["host"] == "web01"
        r = await c.call_tool("get_metrics", {"targets": "web01", "metric": "cpu", "bogus": None})
        assert r.is_error and "bogus" in text_of(r)
