"""Streamable HTTP transport: loopback by default, optional static bearer token."""

from __future__ import annotations

import hmac
import json
import logging

from mcp.server import MCPServer
from mcp.server.transport_security import TransportSecuritySettings
from starlette.middleware.cors import CORSMiddleware
from starlette.types import ASGIApp, Receive, Scope, Send

from hostpilot_mcp.config import Settings, is_loopback

log = logging.getLogger("hostpilot_mcp.http")


class BearerTokenMiddleware:
    """Reject HTTP requests without ``Authorization: Bearer <token>``.

    The scheme is case-insensitive (RFC 7235); the credential is compared in constant time.
    CORS preflights never reach this middleware (the CORS layer outside it answers them).
    """

    def __init__(self, app: ASGIApp, token: str) -> None:
        self.app = app
        self._token = token.encode()

    def _authorized(self, value: bytes) -> bool:
        scheme, _, credential = value.strip().partition(b" ")
        ok_scheme = scheme.lower() == b"bearer"
        return hmac.compare_digest(credential.strip(), self._token) and ok_scheme

    async def __call__(self, scope: Scope, receive: Receive, send: Send) -> None:
        if scope["type"] != "http":
            await self.app(scope, receive, send)
            return
        supplied = b""
        for key, value in scope.get("headers", []):
            if key.lower() == b"authorization":
                supplied = value
                break
        if not self._authorized(supplied):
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


LOOPBACK_ORIGIN_RE = r"https?://(localhost|127\.\d{1,3}\.\d{1,3}\.\d{1,3}|\[::1\])(:\d+)?"


def _host_patterns(names: list[str]) -> tuple[list[str], list[str]]:
    hosts: list[str] = []
    origins: list[str] = []
    for name in names:
        shown = f"[{name}]" if ":" in name and not name.startswith("[") else name
        hosts += [shown, f"{shown}:*"]
        origins += [f"http://{shown}", f"http://{shown}:*", f"https://{shown}", f"https://{shown}:*"]
    return hosts, origins


def security_settings(host: str, allowed_hosts: list[str] | None = None) -> TransportSecuritySettings | None:
    """Host/Origin checking (DNS-rebinding protection).

    Loopback binds always allow only local names. Off loopback the bearer token protects the
    server; ``allowed_hosts`` (``--allowed-hosts``) additionally restricts Host/Origin.
    """
    if is_loopback(host):
        names = ["127.0.0.1", "localhost", "::1"]
        if host not in names:
            names.append(host)
    elif allowed_hosts:
        names = list(allowed_hosts)
    else:
        return None
    hosts, origins = _host_patterns(names)
    return TransportSecuritySettings(
        enable_dns_rebinding_protection=True, allowed_hosts=hosts, allowed_origins=origins
    )


def build_http_app(server: MCPServer, settings: Settings) -> ASGIApp:
    """The ASGI app served at ``/mcp``: CORS (answers preflights) -> bearer token -> MCP."""
    allowed = settings.allowed_host_list
    app: ASGIApp = server.streamable_http_app(
        streamable_http_path="/mcp",
        transport_security=security_settings(settings.host, allowed),
        host=settings.host,
    )
    if settings.auth_token:
        app = BearerTokenMiddleware(app, settings.auth_token)
    _, origins = _host_patterns(allowed)
    return CORSMiddleware(
        app,
        allow_origins=[o for o in origins if "*" not in o],
        allow_origin_regex=LOOPBACK_ORIGIN_RE,
        allow_methods=["GET", "POST", "DELETE", "OPTIONS"],
        allow_headers=[
            "Authorization",
            "Content-Type",
            "Accept",
            "Mcp-Session-Id",
            "Mcp-Protocol-Version",
            "Last-Event-ID",
            "Mcp-Method",
            "Mcp-Name",
        ],
        expose_headers=["Mcp-Session-Id"],
    )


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
