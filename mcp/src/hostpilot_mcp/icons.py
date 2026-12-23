"""The server icon (MCP 2025-11-25 ``Implementation.icons``), embedded as a data URI."""

from __future__ import annotations

import base64

from mcp.types import Icon

# Three stacked servers with a prompt, on a rounded square. Plain SVG, no scripts or links.
ICON_SVG = (
    '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64">'
    '<rect width="64" height="64" rx="14" fill="#1f2937"/>'
    '<g fill="none" stroke="#38bdf8" stroke-width="3">'
    '<rect x="12" y="12" width="40" height="11" rx="3"/>'
    '<rect x="12" y="27" width="40" height="11" rx="3"/>'
    "</g>"
    '<g fill="#34d399"><circle cx="18" cy="17.5" r="2"/><circle cx="18" cy="32.5" r="2"/></g>'
    '<path d="M14 45l6 4.5-6 4.5" fill="none" stroke="#f9fafb" stroke-width="3" '
    'stroke-linecap="round" stroke-linejoin="round"/>'
    '<path d="M25 54h14" stroke="#f9fafb" stroke-width="3" stroke-linecap="round"/>'
    "</svg>"
)
ICON_DATA_URI = "data:image/svg+xml;base64," + base64.b64encode(ICON_SVG.encode()).decode()
ICONS = [Icon(src=ICON_DATA_URI, mime_type="image/svg+xml", sizes=["any"])]
