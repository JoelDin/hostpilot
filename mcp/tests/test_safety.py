"""Target resolution, policy and confirmation tokens."""

from __future__ import annotations

import pytest
from mcp.server.mcpserver.exceptions import ToolError

from hostpilot_mcp.safety import (
    Host,
    Policy,
    TargetError,
    TokenManager,
    resolve_targets,
    validate_backup_id,
    validate_service_name,
)

INV = [
    Host("web01", "10.0.0.11", "linux", tags=("web", "prod")),
    Host("web02", "10.0.0.12", "linux", tags=("web", "staging")),
    Host("db01", "10.0.0.21", "linux", tags=("db", "prod")),
    Host("win01", "10.0.0.31", "windows", tags=("prod",)),
]


@pytest.mark.parametrize(
    ("expr", "expected"),
    [
        ("all", ["web01", "web02", "db01", "win01"]),
        ("linux", ["web01", "web02", "db01"]),
        ("windows", ["win01"]),
        ("tag:prod", ["web01", "db01", "win01"]),
        ("win01, tag:web", ["web01", "web02", "win01"]),  # inventory order, no duplicates
        ("10.0.0.21", ["db01"]),
        ("db01,db01,", ["db01"]),
    ],
)
def test_resolve(expr: str, expected: list[str]) -> None:
    assert resolve_targets(expr, INV) == expected


@pytest.mark.parametrize("expr", ["", "  ", "nope", "tag:nope", "web01,nope", ","])
def test_resolve_errors(expr: str) -> None:
    with pytest.raises(TargetError):
        resolve_targets(expr, INV)


def test_from_json() -> None:
    h = Host.from_json(
        {"name": "a", "address": "1.2.3.4", "os": "linux", "user": "", "port": "", "tags": "x,y"}
    )
    assert h.port == 22 and h.tags == ("x", "y")


def test_policy_visibility_and_write_scope() -> None:
    p = Policy(targets="tag:prod", write_targets="db01", allow_write=True)
    assert [h.name for h in p.visible(INV)] == ["web01", "db01", "win01"]
    assert p.resolve_read("all", INV) == ["web01", "db01", "win01"]
    with pytest.raises(TargetError, match="unknown or not allowed host 'web02'"):
        p.resolve_read("web02", INV)
    assert p.resolve_write("db01", INV) == ["db01"]
    with pytest.raises(TargetError, match=r"web01, win01.*'db01'"):
        p.resolve_write("tag:prod", INV)


def test_policy_write_disabled() -> None:
    with pytest.raises(ToolError, match="--allow-write"):
        Policy().resolve_write("all", INV)


def test_policy_targets_matching_nothing() -> None:
    p = Policy(targets="tag:nothing")
    assert p.visible(INV) == []
    with pytest.raises(TargetError, match="no hosts are visible"):
        p.resolve_read("all", INV)


class Clock:
    def __init__(self) -> None:
        self.now = 1000.0

    def __call__(self) -> float:
        return self.now


def test_token_lifecycle() -> None:
    clock = Clock()
    tm = TokenManager(clock=clock)
    args = {"targets": "web01", "confirmation_token": ""}
    tok = tm.issue("reboot_hosts", args, ["web01"], "REBOOT web01")
    assert tm.pending("reboot_hosts", tok) is not None
    assert tm.pending("shutdown_hosts", tok) is None
    tm.check("reboot_hosts", {**args, "confirmation_token": tok}, ["web01"], tok)  # token itself is ignored
    tm.consume("reboot_hosts", args, ["web01"], tok)
    assert tm.pending("reboot_hosts", tok) is None
    with pytest.raises(ToolError, match="already used"):
        tm.check("reboot_hosts", args, ["web01"], tok)


def test_token_rejections() -> None:
    clock = Clock()
    tm = TokenManager(clock=clock)
    args = {"targets": "tag:web"}
    tok = tm.issue("reboot_hosts", args, ["web01", "web02"], "x")
    with pytest.raises(ToolError, match="issued for tool 'reboot_hosts'"):
        tm.check("shutdown_hosts", args, ["web01", "web02"], tok)
    with pytest.raises(ToolError, match="arguments differ"):
        tm.check("reboot_hosts", {"targets": "web01"}, ["web01", "web02"], tok)
    with pytest.raises(ToolError, match="hosts changed"):
        tm.check("reboot_hosts", args, ["web01", "web02", "web03"], tok)
    with pytest.raises(ToolError, match="invalid"):
        tm.check("reboot_hosts", args, ["web01", "web02"], "garbage")
    with pytest.raises(ToolError, match="unknown"):
        tm.check("reboot_hosts", args, ["web01", "web02"], "hp1.99999.nonce.sig")
    p, exp, nonce, sig = tok.split(".")
    with pytest.raises(ToolError):
        tm.check("reboot_hosts", args, ["web01", "web02"], f"{p}.{exp}.{nonce}.{sig[:-2]}AA")
    clock.now += 301
    with pytest.raises(ToolError, match="expired"):
        tm.check("reboot_hosts", args, ["web01", "web02"], tok)


def test_tokens_are_per_process_key() -> None:
    a, b = TokenManager(), TokenManager()
    tok = a.issue("t", {}, ["h"], "")
    with pytest.raises(ToolError, match="unknown"):
        b.check("t", {}, ["h"], tok)


def test_validators() -> None:
    assert validate_service_name(" nginx ") == "nginx"
    assert validate_service_name("getty@tty1.service") == "getty@tty1.service"
    for bad in ("", "a b", "x;y", "$(id)", "-rf"):
        with pytest.raises(ToolError):
            validate_service_name(bad)
    assert validate_backup_id("web01_20260120-151000") == "web01_20260120-151000"
    assert validate_backup_id("web01:latest") == "web01:latest"
    for bad in ("/etc/passwd", "../x", "-x", "a b", "C:\\x"):
        with pytest.raises(ToolError):
            validate_backup_id(bad)
