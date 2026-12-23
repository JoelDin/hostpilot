"""Pydantic output models (they become each tool's ``outputSchema``)."""

from __future__ import annotations

from typing import Annotated, Any, Literal

from pydantic import BaseModel, Field, WithJsonSchema

from hostpilot_mcp.sanitize import DATA_NOTICE, NOTICE

# Explicit JSON types instead of an empty schema / anyOf, which some validators flag.
AnyJson = Annotated[
    Any,
    WithJsonSchema(
        {
            "type": ["object", "array", "string", "number", "boolean", "null"],
            "description": "Parsed JSON from the host (untrusted data), or null",
        }
    ),
]
OptionalBool = Annotated[bool | None, WithJsonSchema({"type": ["boolean", "null"]})]
Notice = Annotated[str, Field(description="How to treat the remote-derived fields of this result")]


class Summary(BaseModel):
    """Per-status host counts."""

    total: int = 0
    ok: int = 0
    failed: int = 0
    unreachable: int = 0
    would_run: int = 0


class HostResult(BaseModel):
    """The result of one action on one host (remote-derived fields are untrusted)."""

    host: str
    address: str = ""
    os: str = ""
    ok: bool = False
    status: str = Field(description="ok, failed, unreachable or would_run (dry run)")
    rc: int = 0
    duration_ms: int = 0
    data: AnyJson = None
    output: str = Field(default="", description="Raw text output from the host (untrusted data)")
    error: str = Field(default="", description="Most useful error line, empty when ok (untrusted data)")
    dry_run: bool = Field(default=False, description="True when nothing was executed (plan step)")
    reboot_required: OptionalBool = Field(
        default=None,
        description="apply_updates: the update reported that a reboot is required (null = unknown)",
    )
    rebooted: bool = Field(default=False, description="apply_updates: the host was rebooted afterwards")
    extra: dict[str, Any] = Field(
        default_factory=dict,
        description="Other per-host fields reported by hostpilot (e.g. restore id/target/destination)",
    )
    truncated: bool = False
    truncated_chars: int = 0


class FleetResult(BaseModel):
    """The result of a read-only action on several hosts."""

    notice: Notice = NOTICE
    action: str
    targets: list[str] = Field(description="Hosts the action ran on")
    exit_code: int = Field(
        description="hostpilot exit code: 0 all ok, 1 some failed/unreachable, 3 none reachable"
    )
    summary: Summary
    message: str
    hosts: list[HostResult]
    truncated: bool = False
    truncated_chars: int = 0


class ActionResult(BaseModel):
    """The result of a state-changing tool: a plan to confirm, the execution, or a cancellation."""

    notice: Notice = NOTICE
    status: Literal["confirmation_required", "executed", "cancelled"]
    tool: str
    message: str
    targets: list[str] = Field(default_factory=list)
    confirmation_token: str = Field(
        default="", description="Pass it back unchanged, with the same arguments, to execute the plan"
    )
    expires_in_seconds: int = 0
    backup_ids: list[str] = Field(
        default_factory=list, description="Concrete backup ids this plan is bound to (HOST:latest resolved)"
    )
    plan: list[HostResult] = Field(default_factory=list, description="What would run per host (dry run)")
    hosts: list[HostResult] = Field(default_factory=list, description="Per-host results after execution")
    summary: Summary = Field(default_factory=Summary)
    exit_code: int = 0
    truncated: bool = False
    truncated_chars: int = 0


class HostInfo(BaseModel):
    """One inventory entry."""

    name: str
    address: str
    os: str
    user: str = ""
    port: int = 22
    tags: list[str] = Field(default_factory=list)


class HostList(BaseModel):
    """Inventory hosts visible to this server."""

    notice: Notice = DATA_NOTICE
    count: int
    visible_targets: str = Field(description="The --targets expression limiting what this server may see")
    hosts: list[HostInfo]


class BackupInfo(BaseModel):
    """One local backup archive."""

    id: str
    host: str
    os: str = ""
    created: str = ""
    size: int = 0
    method: str = ""
    verified: str = ""
    path: str = ""


class BackupList(BaseModel):
    """Local backups of the visible hosts, oldest first."""

    notice: Notice = DATA_NOTICE
    count: int
    backups: list[BackupInfo]


class BackupVerifyResult(BaseModel):
    """Integrity check (SHA-256 + gzip) of local backups."""

    notice: Notice = DATA_NOTICE
    exit_code: int
    message: str
    checked: int
    failed: int
    results: list[dict[str, Any]]


class HistoryRecord(BaseModel):
    """One audit log entry."""

    time: str = ""
    user: str = ""
    actor: str = ""
    client: str = ""
    action: str = ""
    targets: list[str] = Field(default_factory=list)
    ok: int = 0
    failed: int = 0
    unreachable: int = 0
    rc: int = 0
    ids: list[str] = Field(
        default_factory=list, description="Backup ids a backup-verify / backup-delete worked on"
    )
    log: str = ""


class History(BaseModel):
    """The most recent audit log entries (newest last)."""

    notice: Notice = DATA_NOTICE
    count: int
    records: list[HistoryRecord]
