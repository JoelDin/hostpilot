"""Server-side safety policy.

* Visibility: hosts outside ``--targets`` do not exist for this server.
* Write scope: state-changing tools may only touch hosts inside ``--write-targets``.
* Target expressions are resolved here with the same rules as the CLI (``resolve_targets`` in
  lib/config.sh), and the CLI then receives the explicit, already-checked host names, so the
  CLI can never act on a host the policy did not approve.
* Confirmation tokens: every write tool first returns a plan and a token; the token is an
  HMAC over (tool, canonical arguments, resolved hosts, expiry, nonce) with a per-process
  random key, single-use, compared in constant time.
"""

from __future__ import annotations

import base64
import hashlib
import hmac
import json
import re
import secrets
import time
from collections.abc import Iterable, Mapping, Sequence
from dataclasses import dataclass, field
from typing import Any

from mcp.server.mcpserver.exceptions import ToolError

RESERVED = frozenset({"all", "linux", "windows"})
SERVICE_NAME_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9@._:+-]{0,127}$")
BACKUP_ID_RE = re.compile(r"^[A-Za-z0-9._-]+(?::latest)?$")


@dataclass(frozen=True)
class Host:
    """One inventory entry (from ``hostpilot hosts list --json``)."""

    name: str
    address: str
    os: str
    user: str = ""
    port: int = 22
    tags: tuple[str, ...] = ()

    @classmethod
    def from_json(cls, obj: Mapping[str, Any]) -> Host:
        tags = obj.get("tags") or ""
        tag_list = tags if isinstance(tags, list) else [t for t in str(tags).split(",") if t]
        try:
            port = int(obj.get("port") or 22)
        except (TypeError, ValueError):
            port = 22
        return cls(
            name=str(obj.get("name", "")),
            address=str(obj.get("address", "")),
            os=str(obj.get("os", "")),
            user=str(obj.get("user") or ""),
            port=port,
            tags=tuple(str(t) for t in tag_list),
        )


class TargetError(ToolError):
    """A target expression is invalid or not allowed."""


def resolve_targets(expr: str, hosts: Sequence[Host]) -> list[str]:
    """Resolve a hostpilot target expression against ``hosts`` (inventory order, no duplicates).

    Same grammar as the CLI: comma separated ``all | linux | windows | tag:NAME | name | address``.

    Raises:
        TargetError: unknown token or empty selection.
    """
    expr = expr.strip()
    if not expr:
        raise TargetError("empty target expression; use 'all', 'linux', 'windows', 'tag:NAME' or host names")
    picked: set[str] = set()
    errors: list[str] = []
    names = {h.name for h in hosts}
    for raw in expr.split(","):
        tok = raw.strip()
        if not tok:
            continue
        if tok == "all":
            picked.update(names)
        elif tok in ("linux", "windows"):
            sel = {h.name for h in hosts if h.os == tok}
            if not sel:
                errors.append(f"no {tok} hosts are available")
            picked |= sel
        elif tok.startswith("tag:"):
            tag = tok[4:]
            sel = {h.name for h in hosts if tag in h.tags}
            if not sel:
                errors.append(f"no available host has tag '{tag}'")
            picked |= sel
        elif tok in names:
            picked.add(tok)
        else:
            sel = {h.name for h in hosts if h.address == tok}
            if not sel:
                hint = ""
                if any(tok in h.tags for h in hosts):
                    hint = f" (did you mean tag:{tok}?)"
                errors.append(f"unknown or not allowed host '{tok}'{hint}")
            picked |= sel
    if errors:
        raise TargetError("; ".join(errors) + ". Use list_hosts to see the available hosts and tags.")
    result = [h.name for h in hosts if h.name in picked]
    if not result:
        raise TargetError(f"target expression '{expr}' selects no hosts")
    return result


@dataclass
class Policy:
    """What this server may see and touch."""

    targets: str = "all"
    write_targets: str = "all"
    allow_write: bool = False
    allow_run: bool = False
    allow_restore_in_place: bool = False

    def visible(self, inventory: Sequence[Host]) -> list[Host]:
        """Inventory filtered to ``--targets`` (an expression that matches nothing hides everything)."""
        try:
            names = set(resolve_targets(self.targets, inventory))
        except TargetError:
            return []
        return [h for h in inventory if h.name in names]

    def resolve_read(self, expr: str, inventory: Sequence[Host]) -> list[str]:
        """Resolve ``expr`` within the visible hosts."""
        visible = self.visible(inventory)
        if not visible:
            raise TargetError(
                f"no hosts are visible to this server (--targets '{self.targets}' matches nothing in the inventory)"
            )
        return resolve_targets(expr, visible)

    def resolve_write(self, expr: str, inventory: Sequence[Host]) -> list[str]:
        """Resolve ``expr`` and refuse if any host is outside ``--write-targets``."""
        if not self.allow_write:
            raise ToolError("state-changing tools are disabled on this server (start it with --allow-write)")
        names = self.resolve_read(expr, inventory)
        self.check_writable(names, inventory)
        return names

    def check_writable(self, names: Iterable[str], inventory: Sequence[Host]) -> None:
        """Raise unless every host in ``names`` is inside ``--write-targets``."""
        visible = self.visible(inventory)
        try:
            allowed = set(resolve_targets(self.write_targets, visible))
        except TargetError:
            allowed = set()
        offending = [n for n in names if n not in allowed]
        if offending:
            raise TargetError(
                f"not allowed to change host(s) {', '.join(offending)}: this server may only change hosts "
                f"matching '{self.write_targets}'. Narrow the targets; the operator can widen "
                "--write-targets if needed."
            )


# --------------------------------------------------------------------------------------------
# Confirmation tokens


def canonical_args(args: Mapping[str, Any]) -> str:
    """Stable JSON of the tool arguments, without the token itself."""
    clean = {k: v for k, v in args.items() if k != "confirmation_token"}
    return json.dumps(clean, sort_keys=True, separators=(",", ":"), ensure_ascii=True, default=str)


@dataclass
class _Issued:
    tool: str
    args: str
    hosts: tuple[str, ...]
    expires: float
    summary: str
    used: bool = False


@dataclass
class TokenManager:
    """Issues and checks single-use plan confirmation tokens."""

    ttl: int = 300
    key: bytes = field(default_factory=lambda: secrets.token_bytes(32))
    clock: Any = time.time
    max_tokens: int = 1000
    _issued: dict[str, _Issued] = field(default_factory=dict)

    def _sign(self, tool: str, args: str, hosts: Sequence[str], expires: int, nonce: str) -> str:
        msg = "\n".join([tool, args, ",".join(hosts), str(expires), nonce]).encode()
        return base64.urlsafe_b64encode(hmac.new(self.key, msg, hashlib.sha256).digest()).decode().rstrip("=")

    def issue(self, tool: str, args: Mapping[str, Any], hosts: Sequence[str], summary: str) -> str:
        """Create a token bound to this exact tool call and host set."""
        self._prune()
        expires = int(self.clock()) + self.ttl
        nonce = secrets.token_urlsafe(12)
        canon = canonical_args(args)
        sig = self._sign(tool, canon, hosts, expires, nonce)
        self._issued[nonce] = _Issued(tool, canon, tuple(hosts), expires, summary)
        return f"hp1.{expires}.{nonce}.{sig}"

    def _parse(self, token: str) -> tuple[int, str, str]:
        parts = token.strip().split(".")
        if len(parts) != 4 or parts[0] != "hp1" or not parts[1].isdigit():
            raise ToolError(
                "invalid confirmation_token. Call the tool again without confirmation_token to get a new plan "
                "and token, then pass that token back unchanged."
            )
        return int(parts[1]), parts[2], parts[3]

    def check(self, tool: str, args: Mapping[str, Any], hosts: Sequence[str], token: str) -> _Issued:
        """Verify ``token`` for this call without consuming it (safe to call repeatedly).

        Raises:
            ToolError: invalid, expired, already used, issued for another tool, or the arguments /
                resolved hosts changed since the plan.
        """
        expires, nonce, sig = self._parse(token)
        rec = self._issued.get(nonce)
        if rec is None:
            raise ToolError(
                "unknown confirmation_token (not issued by this server process; it may have restarted). "
                "Call the tool again without confirmation_token to get a fresh plan."
            )
        if rec.used:
            raise ToolError(
                "this confirmation_token was already used (tokens are single-use). "
                "Call the tool again without confirmation_token to plan a new run."
            )
        if self.clock() > expires:
            raise ToolError(
                f"the confirmation_token expired (valid for {self.ttl}s). "
                "Call the tool again without confirmation_token to get a fresh plan."
            )
        if rec.tool != tool:
            raise ToolError(
                f"this confirmation_token was issued for tool '{rec.tool}', not '{tool}'. "
                f"Call '{tool}' without confirmation_token first to get its own plan."
            )
        canon = canonical_args(args)
        expected = self._sign(tool, canon, hosts, expires, nonce)
        if not hmac.compare_digest(expected, sig):
            if canon != rec.args:
                raise ToolError(
                    "the arguments differ from the ones that were planned; a token only confirms the exact plan "
                    "it came with. Call the tool again without confirmation_token to plan the new arguments."
                )
            if tuple(hosts) != rec.hosts:
                raise ToolError(
                    "the selected hosts changed since the plan (the inventory changed). "
                    "Call the tool again without confirmation_token to get a fresh plan."
                )
            raise ToolError("invalid confirmation_token. Call the tool again without confirmation_token.")
        return rec

    def consume(self, tool: str, args: Mapping[str, Any], hosts: Sequence[str], token: str) -> _Issued:
        """:meth:`check`, then mark the token as used."""
        rec = self.check(tool, args, hosts, token)
        rec.used = True
        return rec

    def pending(self, tool: str, token: str) -> _Issued | None:
        """The live record of an unused, unexpired token issued for ``tool``, else None (no errors)."""
        try:
            expires, nonce, _ = self._parse(token)
        except ToolError:
            return None
        rec = self._issued.get(nonce)
        if rec is None or rec.used or rec.tool != tool or self.clock() > expires:
            return None
        return rec

    def _prune(self) -> None:
        now = self.clock()
        for nonce in [n for n, r in self._issued.items() if r.expires + self.ttl < now]:
            del self._issued[nonce]
        while len(self._issued) >= self.max_tokens:
            del self._issued[next(iter(self._issued))]


def validate_service_name(name: str) -> str:
    """Service names are passed as one argv item, but still restrict them to sane characters."""
    name = name.strip()
    if not SERVICE_NAME_RE.fullmatch(name):
        raise ToolError(
            f"invalid service name {name!r}: use letters, digits and . _ - @ : + (e.g. nginx, sshd, Spooler)"
        )
    return name


def validate_backup_id(backup_id: str) -> str:
    """Backup ids from list_backups, or HOST:latest. File paths are refused."""
    backup_id = backup_id.strip()
    if not BACKUP_ID_RE.fullmatch(backup_id) or backup_id.startswith(("-", ".")):
        raise ToolError(
            f"invalid backup id {backup_id!r}: use an id from list_backups (e.g. web01_20260120-151000) or HOST:latest"
        )
    return backup_id
