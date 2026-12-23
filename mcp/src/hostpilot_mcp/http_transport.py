"""Streamable HTTP transport: loopback by default, optional static bearer token."""

from __future__ import annotations

import hmac
import json
import logging

from mcp.server import MCPServer
from mcp.server.transport_security import TransportSecuritySettings
from starlette.types import ASGIApp, Receive, Scope, Send

from hostpilot_mcp.config import Settings, is_loopback

log = logging.getLogger("hostpilot_mcp.http")


class BearerTokenMiddleware:
    """Reject HTTP requests without ``Authorization: Bearer <token>`` (constant-time compare)."""

    def __init__(self, app: ASGIApp, token: str) -> None:
        self.app = app
        self._expected = f"Bearer {token}".encode()

    async def __call__(self, scope: Scope, receive: Receive, send: Send) -> None:
        if scope["type"] != "http":
            await self.app(scope, receive, send)
            return
        supplied = b""
        for key, value in scope.get("headers", []):
            if key.lower() == b"authorization":
                supplied = value
                break
        if not hmac.compare_digest(supplied, self._expected):
            body = json.dumps(
                {"error": "unauthorized", "error_description": "missing or invalid bearer token"}
            )
            await send(
                {
                    "type": "http.response.start",
                    "status": 401,
                    "headers": [
                        (b"content-type", b"application/json"),
                        (b"www-authenticate", b'Bearer realm="hostpilot"'),
                    ],
                }
            )
            await send({"type": "http.response.body", "body": body.encode()})
            return
        await self.app(scope, receive, send)


def security_settings(host: str) -> TransportSecuritySettings | None:
    """DNS-rebinding protection for loopback binds (Host/Origin must be local)."""
    if not is_loopback(host):
        return None
    hosts = ["127.0.0.1:*", "localhost:*", "[::1]:*"]
    origins = ["http://127.0.0.1:*", "http://localhost:*", "http://[::1]:*"]
    shown = f"[{host}]" if ":" in host else host
    if f"{shown}:*" not in hosts:
        hosts.append(f"{shown}:*")
        origins.append(f"http://{shown}:*")
    return TransportSecuritySettings(
        enable_dns_rebinding_protection=True, allowed_hosts=hosts, allowed_origins=origins
    )


def build_http_app(server: MCPServer, settings: Settings) -> ASGIApp:
    """The ASGI app served at ``/mcp`` (wrapped in the token check when a token is set)."""
    app: ASGIApp = server.streamable_http_app(
        streamable_http_path="/mcp",
        transport_security=security_settings(settings.host),
        host=settings.host,
    )
    if settings.auth_token:
        app = BearerTokenMiddleware(app, settings.auth_token)
    return app


def run_http(server: MCPServer, settings: Settings) -> None:
    """Serve over streamable HTTP until interrupted."""
    import uvicorn

    app = build_http_app(server, settings)
    log.info(
        "listening on http://%s:%d/mcp (%s)",
        settings.host,
        settings.port,
        "bearer token required" if settings.auth_token else "no token, loopback only",
    )
    uvicorn.run(
        app, host=settings.host, port=settings.port, log_config=None, log_level=settings.log_level.lower()
    )
