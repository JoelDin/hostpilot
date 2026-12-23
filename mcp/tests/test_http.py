"""HTTP transport: bearer token middleware and DNS-rebinding settings."""

from __future__ import annotations

from collections.abc import Callable
from dataclasses import replace
from typing import Any

import httpx2 as httpx  # the HTTP client the mcp SDK depends on
import pytest

from hostpilot_mcp.config import Settings
from hostpilot_mcp.http_transport import BearerTokenMiddleware, build_http_app, security_settings

pytestmark = pytest.mark.anyio


async def _call(app: Any, headers: list[tuple[bytes, bytes]]) -> tuple[int, list[dict[str, Any]]]:
    sent: list[dict[str, Any]] = []

    async def receive() -> dict[str, Any]:
        return {"type": "http.request", "body": b"", "more_body": False}

    async def send(message: dict[str, Any]) -> None:
        sent.append(message)

    await app({"type": "http", "method": "POST", "path": "/mcp", "headers": headers}, receive, send)
    status = next((m["status"] for m in sent if m["type"] == "http.response.start"), 0)
    return status, sent


async def _inner(scope: Any, receive: Any, send: Any) -> None:
    await send({"type": "http.response.start", "status": 200, "headers": []})
    await send({"type": "http.response.body", "body": b"ok"})


async def test_token_required() -> None:
    app = BearerTokenMiddleware(_inner, "s3cret")
    assert (await _call(app, []))[0] == 401
    assert (await _call(app, [(b"authorization", b"Bearer wrong")]))[0] == 401
    assert (await _call(app, [(b"authorization", b"Basic s3cret")]))[0] == 401
    assert (await _call(app, [(b"authorization", b"Bearer s3cret")]))[0] == 200


@pytest.mark.parametrize(
    "value", [b"bearer s3cret", b"BEARER s3cret", b"  Bearer s3cret  ", b"BeArEr s3cret"]
)
async def test_bearer_scheme_is_case_insensitive(value: bytes) -> None:
    """m5: RFC 9110 auth schemes are case-insensitive."""
    app = BearerTokenMiddleware(_inner, "s3cret")
    assert (await _call(app, [(b"authorization", value)]))[0] == 200


@pytest.mark.parametrize(
    "value", [b"Bearer", b"Bearer ", b"Bearers3cret", b"Bearer s3cret extra", b"Bearer S3CRET"]
)
async def test_bearer_rejects_malformed(value: bytes) -> None:
    app = BearerTokenMiddleware(_inner, "s3cret")
    assert (await _call(app, [(b"authorization", value)]))[0] == 401


async def test_lifespan_passes_through() -> None:
    seen: list[str] = []

    async def inner(scope: Any, receive: Any, send: Any) -> None:
        seen.append(scope["type"])

    await BearerTokenMiddleware(inner, "x")({"type": "lifespan"}, None, None)  # type: ignore[arg-type]
    assert seen == ["lifespan"]


def test_dns_rebinding_protection_on_loopback() -> None:
    s = security_settings("127.0.0.1")
    assert s is not None and s.enable_dns_rebinding_protection
    assert "localhost:*" in s.allowed_hosts
    s2 = security_settings("127.0.0.2")
    assert s2 is not None and "127.0.0.2:*" in s2.allowed_hosts
    assert security_settings("0.0.0.0") is None  # off loopback a token is mandatory instead


def test_allowed_hosts_off_loopback() -> None:
    """m5: --allowed-hosts turns on Host/Origin checking off loopback."""
    s = security_settings("0.0.0.0", ["mcp.example.lan", "10.0.0.5"])
    assert s is not None and s.enable_dns_rebinding_protection
    assert {"mcp.example.lan", "mcp.example.lan:*", "10.0.0.5:*"} <= set(s.allowed_hosts)
    assert "https://mcp.example.lan:*" in s.allowed_origins
    assert "localhost:*" not in s.allowed_hosts


def _app(make_server: Callable[..., Any], base_settings: Settings, **kw: Any) -> Any:
    settings = replace(base_settings, transport="http", **kw).validate()
    server, _ = make_server()
    return build_http_app(server, settings)


PREFLIGHT = {
    "Access-Control-Request-Method": "POST",
    "Access-Control-Request-Headers": "authorization,content-type",
}


async def test_cors_preflight(make_server: Callable[..., Any], base_settings: Settings) -> None:
    """m5: browser preflights (no credentials) from a loopback origin succeed; others are refused;
    the real request still needs the token."""
    app = _app(make_server, base_settings, host="127.0.0.1", auth_token="s3cret")
    async with httpx.AsyncClient(
        transport=httpx.ASGITransport(app=app), base_url="http://127.0.0.1:8765"
    ) as c:
        r = await c.options("/mcp", headers={"Origin": "http://localhost:6274", **PREFLIGHT})
        assert r.status_code == 200
        assert r.headers["access-control-allow-origin"] == "http://localhost:6274"
        assert "authorization" in r.headers["access-control-allow-headers"].lower()
        r = await c.options("/mcp", headers={"Origin": "https://evil.example", **PREFLIGHT})
        assert r.status_code == 400 and "access-control-allow-origin" not in r.headers
        r = await c.post("/mcp", headers={"Origin": "http://localhost:6274"}, json={})
        assert r.status_code == 401


async def test_cors_allowed_hosts_origin(make_server: Callable[..., Any], base_settings: Settings) -> None:
    app = _app(
        make_server, base_settings, host="0.0.0.0", auth_token="s3cret", allowed_hosts="mcp.example.lan"
    )
    async with httpx.AsyncClient(
        transport=httpx.ASGITransport(app=app), base_url="http://mcp.example.lan"
    ) as c:
        r = await c.options("/mcp", headers={"Origin": "https://mcp.example.lan", **PREFLIGHT})
        assert r.status_code == 200
        r = await c.options("/mcp", headers={"Origin": "https://other.lan", **PREFLIGHT})
        assert r.status_code == 400
