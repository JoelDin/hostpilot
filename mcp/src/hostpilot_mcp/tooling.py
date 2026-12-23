"""Tool registration: readable descriptions, strict arguments and replies that always encode."""

from __future__ import annotations

import functools
import inspect
import logging
from collections.abc import Callable
from typing import Any, TypeVar

from mcp.server import MCPServer
from mcp.types import CallToolResult, TextContent, ToolAnnotations
from pydantic import BaseModel, ConfigDict, model_validator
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


def _nulls_mean_default(cls: type[BaseModel], data: Any) -> Any:
    """``"lines": null`` for an optional argument means "use the default" (several clients send
    explicit nulls for arguments the model left out)."""
    if not isinstance(data, dict):
        return data
    fields = cls.model_fields
    return {k: v for k, v in data.items() if not (v is None and k in fields and not fields[k].is_required())}


def _strict_arguments(server: MCPServer, name: str) -> None:
    """Unknown arguments become a validation error instead of being silently ignored, and an
    explicit null for an optional argument means its default.

    Only validation changes: the published inputSchema stays as generated (no
    ``additionalProperties``), so clients with strict schema subsets (Gemini) keep working.
    This reaches into SDK internals (there is no public accessor in 2.x), so any surprise there
    only logs a warning: the server must always start.
    """
    try:
        registered = server._tool_manager.get_tool(name)
        meta = registered.fn_metadata  # type: ignore[union-attr]
        base = meta.arg_model
        meta.arg_model = type(
            base.__name__,
            (base,),
            {
                "model_config": ConfigDict(**{**base.model_config, "extra": "forbid"}),
                "__module__": base.__module__,
                "_nulls_mean_default": model_validator(mode="before")(classmethod(_nulls_mean_default)),  # pyright: ignore[reportArgumentType]
            },
        )
    except Exception:  # pragma: no cover - only with an incompatible SDK
        log.warning(
            "could not make %s's arguments strict (unexpected MCP SDK internals)", name, exc_info=True
        )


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
        _strict_arguments(server, fn.__name__)
        return fn

    return decorator
