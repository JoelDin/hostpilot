"""Hatch build hook: bundle the bash CLI into the wheel as hostpilot_mcp/_bundled/.

Bundled: hostpilot, lib/*.sh, remote/**, config/*.example, docs/*.md, LICENSE. Works from a
git checkout and from the sdist (which contains the same files), so wheel-from-sdist works.
"""

from __future__ import annotations

from pathlib import Path
from typing import Any

from hatchling.builders.hooks.plugin.interface import BuildHookInterface

PATTERNS = ["hostpilot", "lib/*.sh", "remote/**/*", "config/*.example", "docs/*.md", "LICENSE"]
DEST = "hostpilot_mcp/_bundled"


class BundleCliHook(BuildHookInterface):  # type: ignore[type-arg]
    PLUGIN_NAME = "custom"

    def initialize(self, version: str, build_data: dict[str, Any]) -> None:
        if self.target_name != "wheel" or version == "editable":
            return  # editable installs find the CLI in the source checkout
        root = Path(self.root)
        files = sorted({p for pattern in PATTERNS for p in root.glob(pattern) if p.is_file()})
        if not (root / "hostpilot").is_file() or not any(p.parent.name == "lib" for p in files):
            raise RuntimeError("the hostpilot CLI (hostpilot, lib/) is missing from the build root")
        for path in files:
            build_data["force_include"][str(path)] = f"{DEST}/{path.relative_to(root).as_posix()}"
