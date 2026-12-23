"""HTTP transport: bearer token middleware and DNS-rebinding settings."""

from __future__ import annotations

from typing import Any

import pytest

from hostpilot_mcp.http_transport import BearerTokenMiddleware, security_settings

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
