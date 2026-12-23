"""Glue between MCP tools and the hostpilot CLI: run, map exit codes, sanitize, shape results."""

from __future__ import annotations

import asyncio
import json
import logging
import os
import re
import time
from collections.abc import Mapping, Sequence
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

import anyio
from mcp.server.mcpserver import (
    AcceptedElicitation,
    CancelledElicitation,
    Context,
    DeclinedElicitation,
    ElicitationResult,
)
from mcp.server.mcpserver.exceptions import ToolError
from mcp.types import CallToolResult, TextContent
from pydantic import BaseModel
from pydantic_core import PydanticSerializationError

from hostpilot_mcp.cli_runner import CliNotFoundError, CliResult, CliRunner, CliTimeoutError
from hostpilot_mcp.config import Settings
from hostpilot_mcp.confirm import Confirmation, NotAsked, client_supports_elicitation
from hostpilot_mcp.models import ActionResult, FleetResult, HostResult, Summary
from hostpilot_mcp.ratelimit import MAX_CLI_RUNS_PER_MINUTE, MAX_WRITE_CALLS_PER_MINUTE, RateLimiter
from hostpilot_mcp.safety import Host, Policy, TokenManager
from hostpilot_mcp.sanitize import (
    UNTRUSTED_NOTE,
    Budget,
    clean,
    clean_data,
    truncate_data,
    truncate_tail,
    utf8_safe,
)

log = logging.getLogger("hostpilot_mcp")

# Exit codes of the hostpilot CLI.
RC_OK, RC_SOME_FAILED, RC_USAGE, RC_NONE_REACHABLE = 0, 1, 2, 3
MAX_CONCURRENT_RUNS = 4
# Rate limits (per server process, sliding 60 s window).

# Top-level keys of a per-host CLI element that map to HostResult fields.
_KNOWN_KEYS = frozenset(
    {
        "host",
        "name",
        "address",
        "os",
        "ok",
        "status",
        "rc",
        "exit_code",
        "duration_ms",
        "data",
        "output",
        "error",
        "dry_run",
        "reboot_required",
        "rebooted",
    }
)


def client_name(ctx: Context | None) -> str:
    """The MCP client's self-reported name, if any (for the audit log; not an identity)."""
    if ctx is None:
        return ""
    try:
        params = ctx.session.client_params
    except (ValueError, AttributeError):
        return ""
    info = getattr(params, "client_info", None) if params else None
    return str(getattr(info, "name", "") or "")


def to_call_result(model: BaseModel, untrusted: bool = True) -> CallToolResult:
    """Structured content + text blocks: the untrusted-data note, then the serialized JSON.

    The note is also inside the structured result (``notice``), for clients that only pass
    ``structuredContent`` to the model.
    """
    try:
        data = model.model_dump(mode="json")
    except (PydanticSerializationError, UnicodeError, ValueError):
        data = model.model_dump()
    # Never let host output make the reply unencodable (that would end the stdio session).
    data = utf8_safe(data)
    blocks = [TextContent(type="text", text=json.dumps(data, ensure_ascii=False, separators=(",", ":")))]
    if untrusted:
        blocks.insert(0, TextContent(type="text", text=UNTRUSTED_NOTE))
    return CallToolResult(content=list(blocks), structured_content=data)


def with_flags(args: Sequence[str], *flags: str) -> list[str]:
    """Insert ``flags`` before a ``--`` separator (so they never become part of a remote command)."""
    out = list(args)
    idx = out.index("--") if "--" in out else len(out)
    return [*out[:idx], *flags, *out[idx:]]


def _int(value: Any, default: int = 0) -> int:
    try:
        return int(value)
    except (TypeError, ValueError):
        return default


def host_result(obj: Mapping[str, Any], share: int) -> HostResult:
    """Normalize one per-host JSON element of the CLI (§3 contract, tolerant of older output)."""
    ok = bool(obj.get("ok"))
    error = clean(str(obj.get("error") or ""))
    status = str(obj.get("status") or "")
    if not status:
        status = "ok" if ok else ("unreachable" if error == "unreachable" else "failed")
    rc = _int(obj.get("rc", obj.get("exit_code", 0 if ok else 1)))
    data, dropped_data = truncate_data(clean_data(obj.get("data")), share)
    data_len = len(json.dumps(data, ensure_ascii=False)) if data is not None else 0
    output, dropped_out = truncate_tail(clean(str(obj.get("output") or "")), max(200, share - data_len))
    error, dropped_err = truncate_tail(error, 1000)
    if output.strip() == error.strip():
        output = ""  # unreachable hosts repeat the same sentence in both
    others = {k: v for k, v in obj.items() if k not in _KNOWN_KEYS}
    extra, dropped_extra = truncate_data(clean_data(others), 1000)
    reboot_required = obj.get("reboot_required")
    dropped = dropped_data + dropped_out + dropped_err + dropped_extra
    return HostResult(
        host=clean(str(obj.get("host") or obj.get("target") or obj.get("name") or "")),
        address=clean(str(obj.get("address") or "")),
        os=clean(str(obj.get("os") or "")),
        ok=ok,
        status=status,
        rc=rc,
        duration_ms=_int(obj.get("duration_ms")),
        data=data,
        output=output,
        error=error,
        dry_run=bool(obj.get("dry_run")) or status == "would_run",
        reboot_required=reboot_required if isinstance(reboot_required, bool) else None,
        rebooted=bool(obj.get("rebooted")),
        extra=extra if isinstance(extra, dict) else {},
        truncated=dropped > 0,
        truncated_chars=dropped,
    )


def summarize(hosts: Sequence[HostResult]) -> Summary:
    """Count hosts per status."""
    s = Summary(total=len(hosts))
    for h in hosts:
        if h.status == "would_run":
            s.would_run += 1
        elif h.status == "unreachable":
            s.unreachable += 1
        elif h.ok:
            s.ok += 1
        else:
            s.failed += 1
    return s


def describe(summary: Summary, rc: int) -> str:
    """One-line human summary of a run."""
    if rc == RC_NONE_REACHABLE:
        return f"No host was reachable ({summary.unreachable} of {summary.total} unreachable): check the network/SSH."
    parts = [
        f"{n} {label}"
        for n, label in (
            (summary.ok, "ok"),
            (summary.failed, "failed"),
            (summary.unreachable, "unreachable"),
            (summary.would_run, "would run"),
        )
        if n
    ]
    return f"{summary.total} host(s): " + (", ".join(parts) or "nothing to report")


@dataclass
class Hostpilot:
    """Everything a tool needs: settings, the CLI runner, the policy and the token store."""

    settings: Settings
    runner: CliRunner
    policy: Policy
    tokens: TokenManager = field(default_factory=TokenManager)
    # Rate limit: at most this many hostpilot processes at once (each one may fan out over SSH).
    limiter: asyncio.Semaphore = field(default_factory=lambda: asyncio.Semaphore(MAX_CONCURRENT_RUNS))
    cli_rate: RateLimiter = field(default_factory=lambda: RateLimiter(MAX_CLI_RUNS_PER_MINUTE, 60.0))
    write_rate: RateLimiter = field(default_factory=lambda: RateLimiter(MAX_WRITE_CALLS_PER_MINUTE, 60.0))

    @classmethod
    def from_settings(cls, settings: Settings) -> Hostpilot:
        runner = CliRunner(settings.hostpilot_bin, settings.bash, settings.config_dir)
        policy = Policy(
            targets=settings.targets,
            write_targets=settings.effective_write_targets,
            allow_write=settings.allow_write,
            allow_run=settings.allow_run,
            allow_restore_in_place=settings.allow_restore_in_place,
        )
        return cls(settings, runner, policy)

    @property
    def confirm_dialog(self) -> bool:
        """Whether write tools ask the user through elicitation (off: ``--no-confirm-dialog``)."""
        return self.settings.confirm_dialog

    def backup_retention(self) -> int | None:
        """BACKUP_RETENTION from hostpilot.conf (default 7), or None when the file can't be read here.

        Best effort, for the create_backup plan only: the CLI applies the real value.
        """
        base = self.settings.config_dir or os.environ.get("HOSTPILOT_CONFIG_DIR", "")
        if not base:
            xdg = os.environ.get("XDG_CONFIG_HOME") or os.path.join(os.path.expanduser("~"), ".config")
            base = os.path.join(xdg, "hostpilot")
        try:
            text = Path(base, "hostpilot.conf").read_text(encoding="utf-8", errors="replace")
        except OSError:
            return None
        value = 7
        for line in text.splitlines():
            m = re.match(r"""^\s*BACKUP_RETENTION\s*=\s*["']?(\d+)["']?\s*(?:#.*)?$""", line)
            if m:
                value = int(m.group(1))
        return value

    # ---- running -------------------------------------------------------------------------

    async def run(
        self, args: Sequence[str], ctx: Context | None, *, long: bool = False, write: bool = False
    ) -> CliResult:
        """Run the CLI, map launch failures/timeouts to ToolError and exit code 2 to ToolError."""
        self.cli_rate.acquire("hostpilot commands")

        async def progress(done: int, total: int, message: str) -> None:
            if ctx is not None:
                await ctx.report_progress(done, total, clean(message)[:200])

        timeout = self.settings.long_timeout if long else self.settings.timeout
        client = client_name(ctx)
        started = time.monotonic()
        try:
            async with self.limiter:
                res = await self.runner.run(args, timeout=timeout, client=client, on_progress=progress)
        except CliNotFoundError as exc:
            log.warning("hostpilot %s failed: %s", " ".join(args), exc)
            raise ToolError(str(exc)) from None
        except CliTimeoutError as exc:
            log.warning("hostpilot %s failed: %s", " ".join(args), exc)
            hint = (
                " The confirmation token was used: check the hosts (get_history, check_status, check_updates) "
                "before retrying."
                if write
                else ""
            )
            raise ToolError(f"{exc}{hint}") from None
        # Audit trail on stderr (the CLI also writes its own audit log with actor=mcp).
        log.info(
            "hostpilot %s -> rc=%d in %.1fs (client=%s)",
            " ".join(args),
            res.rc,
            time.monotonic() - started,
            client or "?",
        )
        if res.rc == RC_USAGE:
            raise ToolError(f"hostpilot rejected the request: {clean(res.error_message())}")
        if res.rc not in (RC_OK, RC_SOME_FAILED, RC_NONE_REACHABLE):
            raise ToolError(f"hostpilot failed (exit code {res.rc}): {clean(res.error_message())}")
        return res

    async def run_json(
        self, args: Sequence[str], ctx: Context | None, *, long: bool = False, write: bool = False
    ) -> tuple[Any, int]:
        """Run with ``--json`` and parse stdout."""
        res = await self.run(with_flags(args, "--json"), ctx, long=long, write=write)
        out = res.stdout.strip()
        try:
            return json.loads(out), res.rc
        except json.JSONDecodeError:
            snippet = clean(out[:300]) or clean(res.error_message())
            raise ToolError(
                f"hostpilot did not return valid JSON (exit code {res.rc}). Usually a managed host printed "
                "malformed output (or the CLI is older than 1.2.0); run the same action with the hostpilot "
                f"CLI to see which host. Output started with: {snippet!r}"
            ) from None

    async def inventory(self, ctx: Context | None = None) -> list[Host]:
        """The full inventory (``hosts list --json``)."""
        payload, _ = await self.run_json(["hosts", "list"], ctx)
        if not isinstance(payload, list):
            raise ToolError("unexpected 'hosts list --json' output (not a list)")
        return [Host.from_json(o) for o in payload if isinstance(o, dict) and o.get("name")]

    # ---- shaping -------------------------------------------------------------------------

    def host_results(self, payload: Any) -> tuple[list[HostResult], int]:
        """Per-host results from a CLI JSON payload (list of hosts, or one object), budgeted."""
        items: list[Mapping[str, Any]]
        if isinstance(payload, list):
            items = [o for o in payload if isinstance(o, dict)]
        elif isinstance(payload, dict):
            inner = payload.get("results") or payload.get("hosts")
            items = [o for o in inner if isinstance(o, dict)] if isinstance(inner, list) else [payload]
        else:
            items = []
        share = Budget(self.settings.max_output_chars, len(items)).per_part
        results = [host_result(o, share) for o in items]
        return results, sum(r.truncated_chars for r in results)

    async def shape(
        self, payload: Any, expected: Sequence[str], *, executed: bool = False
    ) -> tuple[list[HostResult], int]:
        """:meth:`host_results` on a worker thread (sanitizing big outputs is CPU work).

        The results must name only ``expected`` hosts, each at most once. Anything else means a
        managed host's output escaped its field and forged entries (for other hosts, maybe ones
        this server must not even show): the whole result is refused rather than shown.
        """
        results, dropped = await anyio.to_thread.run_sync(self.host_results, payload)
        check_result_hosts([r.host for r in results], expected, executed=executed)
        return results, dropped

    async def fleet(self, action: str, payload: Any, rc: int, expected: Sequence[str]) -> FleetResult:
        """A :class:`FleetResult` from a host-command payload."""
        hosts, dropped = await self.shape(payload, expected)
        summary = summarize(hosts)
        return FleetResult(
            action=action,
            targets=[h.host for h in hosts],
            exit_code=rc,
            summary=summary,
            message=describe(summary, rc),
            hosts=hosts,
            truncated=dropped > 0,
            truncated_chars=dropped,
        )

    async def read(
        self, action: str, args: Sequence[str], targets: list[str], ctx: Context | None, *, long: bool = False
    ) -> CallToolResult:
        """Run a read-only host command on explicit, already-checked host names."""
        payload, rc = await self.run_json([*args, "-t", ",".join(targets)], ctx, long=long)
        return to_call_result(await self.fleet(action, payload, rc, targets))

    # ---- write flow ----------------------------------------------------------------------

    async def binding(
        self, hosts: Sequence[str], backup_ids: Sequence[str], ctx: Context | None
    ) -> list[str]:
        """Token binding for ``hosts`` as they are in the inventory right now (see :func:`_binding`)."""
        by_name = {h.name: h for h in await self.inventory(ctx)}
        return _binding([by_name.get(n, n) for n in hosts], backup_ids)

    async def plan(
        self,
        tool: str,
        args: Mapping[str, Any],
        hosts: list[str],
        cli_args: Sequence[str],
        what: str,
        ctx: Context | None,
        backup_ids: Sequence[str] = (),
    ) -> CallToolResult:
        """Step 1 of a write tool: dry run, then a confirmation token. Nothing is executed."""
        payload, rc = await self.run_json(with_flags(cli_args, "--dry-run"), ctx)
        plan, dropped = await self.shape(payload, hosts)
        summary_line = f"{what} on {len(hosts)} host(s): {', '.join(hosts)}"
        token = self.tokens.issue(tool, args, await self.binding(hosts, backup_ids, ctx), summary_line)
        result = ActionResult(
            status="confirmation_required",
            tool=tool,
            message=(
                f"Nothing was executed. Plan: {summary_line}. Show this plan to the user and ask for approval; "
                f"if approved, call {tool} again with exactly the same arguments plus "
                f"confirmation_token. The token is single-use and expires in {self.tokens.ttl}s."
            ),
            targets=hosts,
            confirmation_token=token,
            expires_in_seconds=self.tokens.ttl,
            backup_ids=list(backup_ids),
            plan=plan,
            summary=summarize(plan),
            exit_code=rc,
            truncated=dropped > 0,
            truncated_chars=dropped,
        )
        return to_call_result(result)

    def cancelled(self, tool: str, hosts: list[str], message: str) -> CallToolResult:
        """Result when the confirmation dialog did not end in an approval."""
        return to_call_result(
            ActionResult(status="cancelled", tool=tool, targets=hosts, message=message),
            untrusted=False,
        )

    async def execute(
        self,
        tool: str,
        hosts: list[str],
        cli_args: Sequence[str],
        ctx: Context | None,
        *,
        long: bool,
        confirmed_by_user: bool,
        backup_ids: Sequence[str] = (),
    ) -> CallToolResult:
        """Step 2 of a write tool (token already consumed): run for real with ``--yes``."""
        payload, rc = await self.run_json(with_flags(cli_args, "--yes"), ctx, long=long, write=True)
        results, dropped = await self.shape(payload, hosts, executed=True)
        summary = summarize(results)
        how = (
            "confirmed by the user in the client's dialog"
            if confirmed_by_user
            else "confirmed with the plan token"
        )
        return to_call_result(
            ActionResult(
                status="executed",
                tool=tool,
                message=f"Executed ({how}). {describe(summary, rc)}",
                targets=hosts,
                backup_ids=list(backup_ids),
                hosts=results,
                summary=summary,
                exit_code=rc,
                truncated=dropped > 0,
                truncated_chars=dropped,
            )
        )

    async def write(
        self,
        tool: str,
        args: Mapping[str, Any],
        hosts: list[str],
        cli_args: Sequence[str],
        what: str,
        ctx: Context | None,
        confirmation: ElicitationResult[Confirmation] | None,
        *,
        long: bool = False,
        backup_ids: Sequence[str] = (),
    ) -> CallToolResult:
        """The plan -> confirm -> apply flow shared by every state-changing tool.

        ``args`` are the tool's own arguments (including ``confirmation_token``); ``hosts`` the
        resolved, policy-checked host names; ``backup_ids`` concrete backups resolved at plan
        time (bound into the token too); ``confirmation`` the resolver's outcome.
        """
        self.write_rate.acquire("state-changing tool calls")
        token = str(args.get("confirmation_token") or "")
        if not token:
            return await self.plan(tool, args, hosts, cli_args, what, ctx, backup_ids)
        bound = await self.binding(hosts, backup_ids, ctx)
        self.tokens.check(tool, args, bound, token)
        asked = isinstance(confirmation, AcceptedElicitation) and not isinstance(confirmation.data, NotAsked)
        unticked = asked and isinstance(confirmation, AcceptedElicitation) and not confirmation.data.confirm
        answered = asked or isinstance(confirmation, (DeclinedElicitation, CancelledElicitation))
        if not answered and self.confirm_dialog and ctx is not None and client_supports_elicitation(ctx):
            # Fail closed: the dialog is on and the client can show it, but it was not shown for this
            # call (the resolver skips it while the write rate limit is full). Never run unasked.
            raise ToolError(
                "Nothing was executed: the confirmation dialog could not be shown for this call because the "
                "server's rate limit for state-changing calls was reached. The confirmation_token is still "
                "valid until it expires: wait a minute, then repeat the same call."
            )
        if not self.cli_rate.available():
            # Checked before the token is used, so a confirmed plan is not wasted on the rate limit.
            raise ToolError(
                "Nothing was executed: the server's rate limit for hostpilot commands was reached. The "
                "confirmation_token is still valid until it expires: wait a minute, then repeat the same call."
            )
        self.tokens.consume(tool, args, bound, token)
        if isinstance(confirmation, DeclinedElicitation) or unticked:
            log.info("%s: the user declined the confirmation dialog", tool)
            return self.cancelled(
                tool,
                hosts,
                "Nothing was executed: the user declined the confirmation dialog. "
                "Do not retry unless the user asks again.",
            )
        if isinstance(confirmation, CancelledElicitation):
            log.info("%s: the confirmation dialog was cancelled or could not be shown", tool)
            return self.cancelled(
                tool,
                hosts,
                "Nothing was executed: the confirmation dialog was dismissed or could not be shown (for "
                "example a non-interactive or print-mode client cancels it automatically). This is not a "
                "decision by the user. Tell the user, and ask them to approve in an interactive session; "
                "the server operator can also start the server with --no-confirm-dialog for headless use, "
                "where the plan + confirmation_token step is the only confirmation.",
            )
        log.info("%s: executing on %s", tool, ",".join(hosts))
        return await self.execute(
            tool, hosts, cli_args, ctx, long=long, confirmed_by_user=asked, backup_ids=backup_ids
        )


def _binding(hosts: Sequence[Host | str], backup_ids: Sequence[str]) -> list[str]:
    """What a token is bound to besides the arguments: each host as it is in the inventory (name,
    address, port, user, OS) and the concrete backup ids."""
    parts = [h if isinstance(h, str) else f"{h.name}|{h.address}|{h.port}|{h.user}|{h.os}" for h in hosts]
    return [*parts, *(f"backup:{b}" for b in backup_ids)]


def check_result_hosts(names: Sequence[str], expected: Sequence[str], *, executed: bool = False) -> None:
    """Refuse CLI results that name hosts outside ``expected`` or name a host twice (forged entries)."""
    allowed = set(expected)
    seen: set[str] = set()
    suspicious: list[str] = []
    for name in names:
        if name not in allowed or name in seen:
            suspicious.append(name)
        seen.add(name)
    if not suspicious:
        return
    shown = ", ".join(repr(n[:64]) for n in dict.fromkeys(suspicious))
    ran = (
        " The action WAS executed; check the hosts (get_history, check_status) before doing anything else."
        if executed
        else ""
    )
    raise ToolError(
        f"hostpilot returned results for unexpected or duplicate hosts ({shown}) for a request on "
        f"{', '.join(expected) or 'no hosts'}. A managed host probably printed output that forged other "
        f"entries, so the result is not shown.{ran} Inspect the hosts' output with the hostpilot CLI."
    )
