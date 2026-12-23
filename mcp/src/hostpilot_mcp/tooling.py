"""Small helper to register tools with descriptions that read well in client UIs."""

from __future__ import annotations

import inspect
from collections.abc import Callable
from typing import Any, TypeVar

from mcp.server import MCPServer
from mcp.types import ToolAnnotations

F = TypeVar("F", bound=Callable[..., Any])


def reflow(doc: str | None) -> str:
    """Docstring -> description: paragraphs kept, hard line breaks inside a paragraph removed."""
    text = inspect.cleandoc(doc or "")
    paragraphs = [" ".join(line.strip() for line in p.splitlines()) for p in text.split("\n\n")]
    return "\n\n".join(p for p in paragraphs if p)


def tool(server: MCPServer, title: str, annotations: ToolAnnotations) -> Callable[[F], F]:
    """Like ``@server.tool(title=..., annotations=...)``, with a reflowed description."""

    def decorator(fn: F) -> F:
        server.add_tool(fn, title=title, description=reflow(fn.__doc__), annotations=annotations)
        return fn

    return decorator
