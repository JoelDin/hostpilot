"""All version numbers must match (package, pyproject, bash CLI, MCP registry manifest)."""

from __future__ import annotations

import json
import re
import tomllib

import pytest

import hostpilot_mcp
from conftest import REPO


def test_versions_match() -> None:
    pyproject = tomllib.loads((REPO / "pyproject.toml").read_text(encoding="utf-8"))
    assert pyproject["project"]["version"] == hostpilot_mcp.__version__
    common = (REPO / "lib" / "common.sh").read_text(encoding="utf-8")
    match = re.search(r'^HP_VERSION="([^"]+)"', common, re.MULTILINE)
    assert match, "HP_VERSION not found in lib/common.sh"
    assert match.group(1) == hostpilot_mcp.__version__, "lib/common.sh HP_VERSION differs"


def test_server_json_version() -> None:
    path = REPO / "server.json"
    if not path.exists():
        pytest.skip("server.json not present")
    manifest = json.loads(path.read_text(encoding="utf-8"))
    assert manifest["version"] == hostpilot_mcp.__version__
    for package in manifest.get("packages", []):
        assert package.get("version", hostpilot_mcp.__version__) == hostpilot_mcp.__version__ or package[
            "identifier"
        ].endswith(f":{hostpilot_mcp.__version__}")
