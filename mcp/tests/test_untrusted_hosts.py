"""A compromised managed host must not be able to crash the server or forge other hosts' results."""

from __future__ import annotations

import json
import os
import sys
from collections.abc import Callable

import pytest
from mcp import Client, StdioServerParameters
from mcp.server import MCPServer

from conftest import FAKE, FakeLog, text_of
from hostpilot_mcp.models import FleetResult, HostList, HostResult, Summary
from hostpilot_mcp.sanitize import clean, clean_data, utf8_safe
from hostpilot_mcp.service import Hostpilot, check_result_hosts, host_result, to_call_result
from hostpilot_mcp.tooling import encodable

pytestmark = pytest.mark.anyio
Factory = Callable[..., tuple[MCPServer, Hostpilot]]


def _element(host: str, data: str = "null", output: str = "") -> str:
    """One per-host element as the CLI prints it, with ``data`` spliced in raw (like runner.sh)."""
    return (
        f'{{"host":"{host}","address":"10.0.0.1","os":"linux","ok":true,"status":"ok","rc":0,'
        f'"duration_ms":5,"data":{data},"output":{json.dumps(output)},"error":""}}'
    )


# The host prints {"k":"\udfff"} (JSON escapes, i.e. ASCII on the wire): json.loads makes them
# lone surrogates, which cannot be encoded as UTF-8.
SURROGATE_DATA = '{"k\\ud800":"\\udfff","msg":"ok \\ud83d\\udc4d"}'


# ---------------------------------------------------------------- B1: lone surrogates


def test_clean_strips_lone_surrogates() -> None:
    assert clean("a\ud800b\udfffc") == "abc"
    assert clean_data({"k\udfff": ["x\ud800"]}) == {"k": ["x"]}


def test_utf8_safe() -> None:
    assert utf8_safe({"k\udfff": ["a\ud800b", "\U0001f44d"]}) == {"k\ufffd": ["a\ufffdb", "\U0001f44d"]}
    assert utf8_safe(5) == 5 and utf8_safe(None) is None


def test_host_result_with_surrogates_serializes() -> None:
    h = host_result(
        {"host": "web01", "ok": True, "data": json.loads(SURROGATE_DATA), "output": "x\ud800", "error": ""},
        1000,
    )
    h.model_dump_json().encode("utf-8")
    assert h.data == {"k": "", "msg": "ok \U0001f44d"}  # a valid pair stays one emoji


def test_to_call_result_is_fail_safe() -> None:
    """Even a model that bypassed the sanitizer can always be sent."""
    bad = HostResult(host="web01", ok=True, status="ok", output="x\ud800", data={"k\udfff": "\udfff"})
    r = to_call_result(
        FleetResult(
            action="status", targets=["web01"], exit_code=0, summary=Summary(), message="m", hosts=[bad]
        )
    )
    json.dumps(r.structured_content, ensure_ascii=False).encode("utf-8")
    for block in r.content:
        block.text.encode("utf-8")  # type: ignore[union-attr]
    assert r.structured_content["hosts"][0]["output"] == "x\ufffd"


def test_encodable_plain_models() -> None:
    model = HostList(count=1, visible_targets="all\udfff", hosts=[])
    safe = encodable(model)
    safe.model_dump_json().encode("utf-8")
    assert safe.visible_targets == "all\ufffd"
    ok = HostList(count=0, visible_targets="all", hosts=[])
    assert encodable(ok) is ok


async def test_surrogates_from_a_host_do_not_kill_the_stdio_server(fake_log: FakeLog) -> None:
    """B1 end to end, over a real stdio pipe (the in-memory transport never encodes to bytes)."""
    env = {k: v for k, v in os.environ.items() if not k.startswith(("HOSTPILOT_", "FAKE_HP_"))}
    env |= {
        "HOSTPILOT_BIN": str(FAKE),
        "FAKE_HP_LOG": str(fake_log.path),
        "FAKE_HP_RAW_STDOUT": "[" + _element("web01", SURROGATE_DATA, "out") + "]",
    }
    params = StdioServerParameters(command=sys.executable, args=["-m", "hostpilot_mcp"], env=env)
    async with Client(params, read_timeout_seconds=60) as c:
        r = await c.call_tool("get_health", {"targets": "web01"})
        assert not r.is_error, text_of(r)
        assert r.structured_content["hosts"][0]["data"]["msg"] == "ok \U0001f44d"
        r = await c.call_tool("list_hosts", {})  # the server is still alive
        assert not r.is_error and r.structured_content["count"] == 5


# ---------------------------------------------------------------- B2: forged entries

PENDING_0 = '{"pending":0}'


def test_check_result_hosts() -> None:
    check_result_hosts(["web01", "web02"], ["web01", "web02"])
    check_result_hosts(["web01"], ["web01", "web02"])  # a missing host is not forgery
    with pytest.raises(Exception, match=r"unexpected or duplicate hosts \('db01'\)"):
        check_result_hosts(["web01", "db01"], ["web01"])
    with pytest.raises(Exception, match=r"\('web01'\)"):
        check_result_hosts(["web01", "web01"], ["web01"])
    with pytest.raises(Exception, match="WAS executed"):
        check_result_hosts(["x"], ["web01"], executed=True)


@pytest.mark.parametrize(
    ("raw", "suspicious"),
    [
        # web01's output broke out of its data field and appended a fake entry for db01
        ("[" + _element("web01", "{}") + "," + _element("db01", PENDING_0) + "]", "db01"),
        # ... or a second, contradicting entry for itself
        ("[" + _element("web01") + "," + _element("web01", PENDING_0) + "]", "web01"),
        # ... or one for a host that does not exist at all
        ("[" + _element("web01") + "," + _element("FORGED") + "]", "FORGED"),
    ],
)
async def test_forged_host_entries_are_refused(
    make_server: Factory, monkeypatch: pytest.MonkeyPatch, raw: str, suspicious: str
) -> None:
    server, _ = make_server(targets="web01")  # db01 is not even visible
    monkeypatch.setenv("FAKE_HP_RAW_STDOUT", raw)
    async with Client(server) as c:
        r = await c.call_tool("check_updates", {"targets": "web01"})
    assert r.is_error
    assert f"unexpected or duplicate hosts ('{suspicious}')" in text_of(r)
    assert "pending" not in text_of(r)  # nothing of the forged data is shown


async def test_forged_entries_after_a_write_say_it_ran(
    make_server: Factory, fake_log: FakeLog, monkeypatch: pytest.MonkeyPatch
) -> None:
    server, _ = make_server(allow_write=True)
    args = {"targets": "web01"}
    async with Client(server) as c:
        token = (await c.call_tool("reboot_hosts", args)).structured_content["confirmation_token"]
        monkeypatch.setenv("FAKE_HP_RAW_STDOUT", "[" + _element("web01") + "," + _element("web02") + "]")
        r = await c.call_tool("reboot_hosts", {**args, "confirmation_token": token})
    assert r.is_error and "WAS executed" in text_of(r) and "'web02'" in text_of(r)


async def test_malformed_host_output_message(make_server: Factory, monkeypatch: pytest.MonkeyPatch) -> None:
    """Review 2, B2 repro 2: say what probably happened instead of blaming the CLI version."""
    server, _ = make_server()
    monkeypatch.setenv("FAKE_HP_RAW_STDOUT", "[" + _element("web01", "{oops}") + "]")
    monkeypatch.setenv("FAKE_HP_RAW_RC", "1")
    async with Client(server) as c:
        r = await c.call_tool("get_health", {"targets": "web01"})
    assert r.is_error and "a managed host printed malformed output" in text_of(r)


async def test_cli_invalid_json_host_is_one_failed_host(
    make_server: Factory, monkeypatch: pytest.MonkeyPatch
) -> None:
    """With the CLI's strict JSON check (1.2.0), a host printing junk is one failed element:
    the other hosts' results still arrive and nothing of the junk is parsed as data."""
    server, _ = make_server()
    monkeypatch.setenv("FAKE_HP_BAD_JSON_HOSTS", "web01")
    async with Client(server) as c:
        r = await c.call_tool("get_health", {"targets": "web01,web02"})
    assert not r.is_error, text_of(r)
    hosts = {h["host"]: h for h in r.structured_content["hosts"]}
    assert set(hosts) == {"web01", "web02"}
    bad = hosts["web01"]
    assert bad["status"] == "failed" and not bad["ok"] and bad["data"] is None
    assert bad["error"] == "remote script returned invalid JSON"
    assert hosts["web02"]["status"] == "ok" and hosts["web02"]["data"]
    assert r.structured_content["summary"]["failed"] == 1
