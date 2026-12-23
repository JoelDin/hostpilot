"""Human confirmation through MCP elicitation, safe for every client.

The resolver runs before the tool body (SDK resolver pattern), on both protocol eras:
2025-era connections get a standalone ``elicitation/create`` request, 2026-07-28 connections
an ``input_required`` round trip. It only asks when all of these hold:

* the call carries a ``confirmation_token`` that is known, unused, unexpired and for this tool
  (so the plan step and bad tokens never trigger a dialog), and
* the client declared form elicitation (otherwise asking would be a protocol error), and
* on a 2025-era connection, the channel can actually carry a server->client request, and
* the operator did not turn the dialog off (``--no-confirm-dialog``, for headless clients that
  cancel every dialog), and
* the write rate limit would let the call through (so nobody approves a dialog only to hit
  "rate limit" afterwards).

Otherwise it returns a :class:`NotAsked` value and the two-step token remains the gate. It has
no side effects (the SDK may run it more than once per call); the token is consumed by the tool.

The resolvers are module-level ``Annotated`` aliases (one per tool) so that type checkers accept
them; they find the server's state through :func:`bind`.
"""

from __future__ import annotations

import weakref
from collections.abc import Callable
from typing import Annotated, Any, Protocol, TypeAlias

from mcp.server import MCPServer
from mcp.server.mcpserver import Context, Elicit, ElicitationResult, Resolve
from pydantic import BaseModel, Field

from hostpilot_mcp.ratelimit import RateLimiter
from hostpilot_mcp.safety import TokenManager
from hostpilot_mcp.sanitize import clean

# First protocol revision that carries elicitation as an input_required round trip.
MRTR_PROTOCOL = "2026-07-28"


class Confirmation(BaseModel):
    """The form shown to the user."""

    confirm: bool = Field(
        default=False,
        title="Yes, run exactly this plan",
        description="Tick this box and accept to run the plan. Leaving it unticked (or declining) cancels it.",
    )


class NotAsked(Confirmation):
    """No dialog was shown (plan step, invalid token, or the client has no elicitation)."""


def client_supports_elicitation(ctx: Context) -> bool:
    """True when the client declared form elicitation and this request can carry it."""
    caps = ctx.client_capabilities
    elicitation = caps.elicitation if caps is not None else None
    # A bare `elicitation: {}` (pre-modes shape) means form; url-only does not.
    if elicitation is None or (elicitation.form is None and elicitation.url is not None):
        return False
    version = ctx.protocol_version
    if version is not None and version >= MRTR_PROTOCOL:  # YYYY-MM-DD strings sort by date
        return True
    try:
        return bool(ctx.session.can_send_request)
    except (AttributeError, ValueError):
        return False


class ConfirmState(Protocol):
    """What the resolvers need from the server (``Hostpilot`` provides it)."""

    tokens: TokenManager
    write_rate: RateLimiter

    @property
    def confirm_dialog(self) -> bool: ...


_STATE: weakref.WeakKeyDictionary[MCPServer, ConfirmState] = weakref.WeakKeyDictionary()


def bind(server: MCPServer, state: ConfirmState) -> None:
    """Make ``state`` (tokens, rate limit, dialog switch) available to the resolvers of ``server``."""
    _STATE[server] = state


def dialog_message(summary: str) -> str:
    """The dialog text. The summary is cleaned and flattened so no argument can add lines to it."""
    flat = " ".join(clean(summary).split())
    return (
        f"An AI assistant wants to run this through hostpilot:\n\n{flat}\n\n"
        "Tick 'Yes, run exactly this plan' and accept to run it. Anything else cancels it."
    )


def make_confirm_resolver(tool: str) -> Callable[..., Any]:
    """A resolver for ``tool``: asks the user to confirm the plan bound to the token."""

    async def resolve_confirmation(
        confirmation_token: str, ctx: Context
    ) -> Confirmation | Elicit[Confirmation]:
        if not confirmation_token:
            return NotAsked()
        try:
            state = _STATE.get(ctx.mcp_server)
        except ValueError:
            state = None
        if state is None or not state.confirm_dialog or not state.write_rate.available():
            return NotAsked()  # the tool body then reports the rate limit, if that was the reason
        record = state.tokens.pending(tool, confirmation_token)
        if record is None or not client_supports_elicitation(ctx):
            return NotAsked()  # the tool body reports the precise token error, if any
        return Elicit(dialog_message(record.summary), Confirmation)

    resolve_confirmation.__name__ = f"confirm_{tool}"
    resolve_confirmation.__qualname__ = f"confirm_{tool}"
    return resolve_confirmation


def _confirm(tool: str) -> Resolve:
    return Resolve(make_confirm_resolver(tool))


# One alias per write tool (a call expression is not allowed directly in an annotation).
ConfirmManageService: TypeAlias = Annotated[ElicitationResult[Confirmation], _confirm("manage_service")]
ConfirmApplyUpdates: TypeAlias = Annotated[ElicitationResult[Confirmation], _confirm("apply_updates")]
ConfirmRebootHosts: TypeAlias = Annotated[ElicitationResult[Confirmation], _confirm("reboot_hosts")]
ConfirmShutdownHosts: TypeAlias = Annotated[ElicitationResult[Confirmation], _confirm("shutdown_hosts")]
ConfirmCreateBackup: TypeAlias = Annotated[ElicitationResult[Confirmation], _confirm("create_backup")]
ConfirmRestoreBackup: TypeAlias = Annotated[ElicitationResult[Confirmation], _confirm("restore_backup")]
ConfirmDeleteBackups: TypeAlias = Annotated[ElicitationResult[Confirmation], _confirm("delete_backups")]
ConfirmPruneBackups: TypeAlias = Annotated[ElicitationResult[Confirmation], _confirm("prune_backups")]
ConfirmRunCommand: TypeAlias = Annotated[ElicitationResult[Confirmation], _confirm("run_command")]
