"""History scan, rate limits, output schemas, the untrusted-data notice and other hardening."""

from __future__ import annotations

import json
from collections.abc import Callable
from typing import Any

import pytest
from mcp import Client
from mcp.server import MCPServer
from mcp.server.mcpserver.exceptions import ToolError

from conftest import FakeLog, text_of
from hostpilot_mcp.confirm import Confirmation
from hostpilot_mcp.ratelimit import RateLimiter
from hostpilot_mcp.sanitize import DATA_NOTICE, NOTICE, UNTRUSTED_NOTE
from hostpilot_mcp.service import Hostpilot, host_result
from hostpilot_mcp.tooling import reflow

pytestmark = pytest.mark.anyio
Factory = Callable[..., tuple[MCPServer, Hostpilot]]


async def test_history_limit_with_restricted_targets(
    make_server: Factory, fake_log: FakeLog, monkeypatch: pytest.MonkeyPatch
) -> None:
    """m9: with --targets restricting the view, get_history reads further back so it still returns
    `limit` entries (newest last) instead of the few visible ones among the last `limit` lines."""
    records = [
        {"time": f"t{i:03d}", "action": "status", "targets": ["web01" if i % 4 == 0 else "db01"], "ok": 1}
        for i in range(200)
    ]
    monkeypatch.setenv("FAKE_HP_HISTORY_JSON", json.dumps(records))
    server, _ = make_server(targets="web01")
    async with Client(server) as c:
        r = await c.call_tool("get_history", {"limit": 5})
    recs = r.structured_content["records"]
    assert [x["time"] for x in recs] == ["t180", "t184", "t188", "t192", "t196"]
    assert ["history", "--lines", "100", "--json"] in fake_log.argvs()
    assert r.structured_content["notice"] == DATA_NOTICE


async def test_history_unrestricted_reads_exactly_limit(make_server: Factory, fake_log: FakeLog) -> None:
    server, _ = make_server()
    async with Client(server) as c:
        await c.call_tool("get_history", {"limit": 7})
    assert ["history", "--lines", "7", "--json"] in fake_log.argvs()


def test_rate_limiter() -> None:
    """m10: sliding-window rate limit."""
    now = [0.0]
    rl = RateLimiter(3, 60.0, clock=lambda: now[0])
    for _ in range(3):
        rl.acquire("calls")
    with pytest.raises(ToolError, match=r"rate limit: at most 3 calls per 60s.*try again in 60s"):
        rl.acquire("calls")
    now[0] = 30.0
    with pytest.raises(ToolError):
        rl.acquire("calls")
    now[0] = 60.0
    rl.acquire("calls")  # the first three expired


async def test_write_calls_are_rate_limited(make_server: Factory, fake_log: FakeLog) -> None:
    """m10: state-changing calls have their own, lower limit (plans and applies both count)."""
    server, hp = make_server(allow_write=True)
    hp.write_rate = RateLimiter(2, 60.0)
    args = {"name": "nginx", "action": "restart", "targets": "web01"}
    async with Client(server) as c:
        assert not (await c.call_tool("manage_service", args)).is_error
        assert not (await c.call_tool("manage_service", args)).is_error
        r = await c.call_tool("manage_service", args)
        assert r.is_error and "rate limit" in text_of(r)
        r = await c.call_tool("check_status", {"targets": "web01"})  # reads are unaffected
        assert not r.is_error


async def test_cli_runs_are_rate_limited(make_server: Factory, fake_log: FakeLog) -> None:
    server, hp = make_server()
    hp.cli_rate = RateLimiter(1, 60.0)
    async with Client(server) as c:
        r = await c.call_tool("check_status", {"targets": "web01"})  # inventory + status = 2 runs
    assert r.is_error and "rate limit" in text_of(r)


async def test_output_schemas_have_types(make_server: Factory) -> None:
    """Polish: no property of any outputSchema is an untyped {} (the old `data: Any`)."""
    server, _ = make_server(allow_write=True, allow_run=True)

    def walk(schema: Any, path: str) -> None:
        if isinstance(schema, dict):
            props = schema.get("properties", {})
            for name, sub in props.items():
                assert sub != {} and ("type" in sub or "$ref" in sub or "anyOf" in sub or "allOf" in sub), (
                    f"{path}.{name}: {sub}"
                )
            for key, sub in schema.items():
                walk(sub, f"{path}.{key}")
        elif isinstance(schema, list):
            for i, sub in enumerate(schema):
                walk(sub, f"{path}[{i}]")

    async with Client(server) as c:
        tools = (await c.list_tools()).tools
    for t in tools:
        assert t.output_schema, t.name
        walk(t.output_schema, t.name)
    fleet = next(t for t in tools if t.name == "check_status").output_schema
    host = fleet["$defs"]["HostResult"]["properties"]
    assert host["data"]["type"] == ["object", "array", "string", "number", "boolean", "null"]
    assert host["reboot_required"]["type"] == ["boolean", "null"]
    assert next(iter(fleet["properties"])) == "notice"


async def test_notice_in_structured_and_separate_text_block(make_server: Factory, fake_log: FakeLog) -> None:
    """M3: the untrusted-data notice is in structuredContent (first field) and in its own text block."""
    server, _ = make_server(allow_write=True)
    async with Client(server) as c:
        r = await c.call_tool("manage_service", {"name": "nginx", "action": "restart", "targets": "web01"})
    assert next(iter(r.structured_content)) == "notice" and r.structured_content["notice"] == NOTICE
    assert [b.type for b in r.content] == ["text", "text"]
    assert r.content[0].text == UNTRUSTED_NOTE
    assert json.loads(r.content[1].text)["status"] == "confirmation_required"


def test_output_blank_when_it_repeats_error() -> None:
    """Polish: unreachable hosts repeat the error in output; keep it once."""
    h = host_result(
        {"host": "x", "ok": False, "status": "unreachable", "output": "boom\n", "error": "boom"}, 1000
    )
    assert h.error == "boom" and h.output == ""
    h = host_result(
        {"host": "x", "ok": False, "status": "failed", "output": "more\nboom", "error": "boom"}, 1000
    )
    assert h.output == "more\nboom"


def test_reflow_docstrings() -> None:
    """Polish: tool descriptions have no hard line breaks inside paragraphs."""
    doc = """First line
        continues here.

        Second paragraph
        also wraps.
        """
    assert reflow(doc) == "First line continues here.\n\nSecond paragraph also wraps."


async def test_tool_descriptions_are_reflowed(make_server: Factory) -> None:
    server, _ = make_server(allow_write=True, allow_run=True)
    async with Client(server) as c:
        tools = (await c.list_tools()).tools
    for t in tools:
        for para in (t.description or "").split("\n\n"):
            assert "\n" not in para.strip(), (t.name, para)


def test_elicitation_field_label() -> None:
    """Polish: the checkbox says what it does."""
    field = Confirmation.model_json_schema()["properties"]
    (prop,) = field.values()
    assert prop["title"] == "Yes, run exactly this plan"
    assert "cancels" in prop["description"]
