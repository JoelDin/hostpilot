"""``python -m hostpilot_mcp`` runs the MCP server (same as ``hostpilot-mcp``)."""

import sys

from hostpilot_mcp.server import main

sys.exit(main())
