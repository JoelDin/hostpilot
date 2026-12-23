"""Tool registration: readable descriptions, strict arguments and replies that always encode."""

from __future__ import annotations

import functools
import inspect
import logging
from collections.abc import Callable
from typing import Any, TypeVar

from mcp.server import MCPServer
from mcp.types import CallToolResult, TextContent, ToolAnnotations
from pydantic import BaseModel, ConfigDict
from pydantic_core import PydanticSerializationError

from hostpilot_mcp.sanitize import utf8_safe

F = TypeVar("F", bound=Callable[..., Any])
log = logging.getLogger("hostpilot_mcp")


def reflow(doc: str | None) -> str:
    """Docstring -> description: paragraphs kept, hard line breaks inside a paragraph removed."""
    text = inspect.cleandoc(doc or "")
    paragraphs = [" ".join(line.strip() for line in p.splitlines()) for p in text.split("\n\n")]
    return "\n\n".join(p for p in paragraphs if p)


def encodable(result: Any) -> Any:
    """``result`` made safe to send: every string UTF-8 encodable.

    Host output is sanitized long before this point; this is the last line of defence, because
    a reply that cannot be serialized would end the whole stdio session, not just this call.
    """
    if isinstance(result, CallToolResult):
        content = [
            TextContent(type="text", text=utf8_safe(c.text)) if isinstance(c, TextContent) else c
            for c in result.content
        ]
        return result.model_copy(
            update={"content": content, "structured_content": utf8_safe(result.structured_content)}
        )
    if isinstance(result, BaseModel):
        try:
            result.model_dump_json()
            return result
        except (PydanticSerializationError, UnicodeError, ValueError):
            log.warning("a %s result was not encodable; replaced invalid characters", type(result).__name__)
            return type(result).model_validate(utf8_safe(result.model_dump()))
    return utf8_safe(result)


def _forbid_extra_arguments(server: MCPServer, name: str) -> None:
    """Make unknown arguments a validation error instead of silently ignoring them.

    Only validation changes: the published inputSchema stays as generated (no
    ``additionalProperties``), so clients with strict schema subsets (Gemini) keep working.
    """
    registered = server._tool_manager.get_tool(name)  # SDK 2.x: no public accessor for the Tool
    if registered is None:  # pragma: no cover - registration just happened
        return
    meta = registered.fn_metadata
    base = meta.arg_model
    strict = type(
        base.__name__,
        (base,),
        {
            "model_config": ConfigDict(**{**base.model_config, "extra": "forbid"}),
            "__module__": base.__module__,
        },
    )
    meta.arg_model = strict


def tool(server: MCPServer, title: str, annotations: ToolAnnotations) -> Callable[[F], F]:
    """Like ``@server.tool(title=..., annotations=...)``, plus a reflowed description, strict
    arguments and a reply that is always encodable."""

    def decorator(fn: F) -> F:
        @functools.wraps(fn)
        async def safe(*args: Any, **kwargs: Any) -> Any:
            return encodable(await fn(*args, **kwargs))

        server.add_tool(
            safe, name=fn.__name__, title=title, description=reflow(fn.__doc__), annotations=annotations
        )
        _forbid_extra_arguments(server, fn.__name__)
        return fn

    return decorator
