"""Human confirmation through MCP elicitation, safe for every client.

The resolver runs before the tool body (SDK resolver pattern), on both protocol eras:
2025-era connections get a standalone ``elicitation/create`` request, 2026-07-28 connections
an ``input_required`` round trip. It only asks when all of these hold:

* the call carries a ``confirmation_token`` that is known, unused, unexpired and for this tool
  (so the plan step and bad tokens never trigger a dialog), and
* the client declared form elicitation (otherwise asking would be a protocol error), and
* on a 2025-era connection, the channel can actually carry a server->client request.

Otherwise it returns a :class:`NotAsked` value and the two-step token remains the gate. It has
no side effects (the SDK may run it more than once per call); the token is consumed by the tool.
"""

from __future__ import annotations

from collections.abc import Callable
from typing import Any

from mcp.server.mcpserver import Context, Elicit
from pydantic import BaseModel, Field

from hostpilot_mcp.safety import TokenManager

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


def make_confirm_resolver(tool: str, tokens: TokenManager) -> Callable[..., Any]:
    """A resolver for ``tool``: asks the user to confirm the plan bound to the token."""

    async def resolve_confirmation(
        confirmation_token: str, ctx: Context
    ) -> Confirmation | Elicit[Confirmation]:
        if not confirmation_token:
            return NotAsked()
        record = tokens.pending(tool, confirmation_token)
        if record is None or not client_supports_elicitation(ctx):
            return NotAsked()  # the tool body reports the precise token error, if any
        return Elicit(
            f"An AI assistant wants to run this through hostpilot:\n\n{record.summary}\n\n"
            "Tick 'Yes, run exactly this plan' and accept to run it. Anything else cancels it.",
            Confirmation,
        )

    resolve_confirmation.__name__ = f"confirm_{tool}"
    resolve_confirmation.__qualname__ = f"confirm_{tool}"
    return resolve_confirmation
