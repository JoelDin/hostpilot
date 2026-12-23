"""Target resolution, policy and confirmation tokens."""

from __future__ import annotations

import re

import pytest
from mcp.server.mcpserver.exceptions import ToolError

from hostpilot_mcp.safety import (
    Host,
    Policy,
    TargetError,
    TokenManager,
    normalize_destination,
    resolve_backup_ref,
    resolve_targets,
    validate_backup_id,
    validate_backup_paths,
    validate_service_name,
)

INV = [
    Host("web01", "10.0.0.11", "linux", tags=("web", "prod")),
    Host("web02", "10.0.0.12", "linux", tags=("web", "staging")),
    Host("db01", "10.0.0.21", "linux", tags=("db", "prod")),
    Host("win01", "10.0.0.31", "windows", tags=("prod",)),
]


@pytest.mark.parametrize(
    ("expr", "expected"),
    [
        ("all", ["web01", "web02", "db01", "win01"]),
        ("linux", ["web01", "web02", "db01"]),
        ("windows", ["win01"]),
        ("tag:prod", ["web01", "db01", "win01"]),
        ("win01, tag:web", ["web01", "web02", "win01"]),  # inventory order, no duplicates
        ("10.0.0.21", ["db01"]),
        ("db01,db01,", ["db01"]),
    ],
)
def test_resolve(expr: str, expected: list[str]) -> None:
    assert resolve_targets(expr, INV) == expected


@pytest.mark.parametrize("expr", ["", "  ", "nope", "tag:nope", "web01,nope", ","])
def test_resolve_errors(expr: str) -> None:
    with pytest.raises(TargetError):
        resolve_targets(expr, INV)


def test_from_json() -> None:
    h = Host.from_json(
        {"name": "a", "address": "1.2.3.4", "os": "linux", "user": "", "port": "", "tags": "x,y"}
    )
    assert h.port == 22 and h.tags == ("x", "y")


def test_policy_visibility_and_write_scope() -> None:
    p = Policy(targets="tag:prod", write_targets="db01", allow_write=True)
    assert [h.name for h in p.visible(INV)] == ["web01", "db01", "win01"]
    assert p.resolve_read("all", INV) == ["web01", "db01", "win01"]
    with pytest.raises(TargetError, match="unknown or not allowed host 'web02'"):
        p.resolve_read("web02", INV)
    assert p.resolve_write("db01", INV) == ["db01"]
    with pytest.raises(TargetError, match=r"web01, win01.*'db01'"):
        p.resolve_write("tag:prod", INV)


def test_policy_write_disabled() -> None:
    with pytest.raises(ToolError, match="--allow-write"):
        Policy().resolve_write("all", INV)


def test_policy_targets_matching_nothing() -> None:
    p = Policy(targets="tag:nothing")
    assert p.visible(INV) == []
    with pytest.raises(TargetError, match="no hosts are visible"):
        p.resolve_read("all", INV)


class Clock:
    def __init__(self) -> None:
        self.now = 1000.0

    def __call__(self) -> float:
        return self.now


def test_token_lifecycle() -> None:
    clock = Clock()
    tm = TokenManager(clock=clock)
    args = {"targets": "web01", "confirmation_token": ""}
    tok = tm.issue("reboot_hosts", args, ["web01"], "REBOOT web01")
    assert tm.pending("reboot_hosts", tok) is not None
    assert tm.pending("shutdown_hosts", tok) is None
    tm.check("reboot_hosts", {**args, "confirmation_token": tok}, ["web01"], tok)  # token itself is ignored
    tm.consume("reboot_hosts", args, ["web01"], tok)
    assert tm.pending("reboot_hosts", tok) is None
    with pytest.raises(ToolError, match="already used"):
        tm.check("reboot_hosts", args, ["web01"], tok)


def test_token_rejections() -> None:
    clock = Clock()
    tm = TokenManager(clock=clock)
    args = {"targets": "tag:web"}
    tok = tm.issue("reboot_hosts", args, ["web01", "web02"], "x")
    with pytest.raises(ToolError, match="issued for tool 'reboot_hosts'"):
        tm.check("shutdown_hosts", args, ["web01", "web02"], tok)
    with pytest.raises(ToolError, match="arguments differ"):
        tm.check("reboot_hosts", {"targets": "web01"}, ["web01", "web02"], tok)
    with pytest.raises(ToolError, match="hosts or backups changed"):
        tm.check("reboot_hosts", args, ["web01", "web02", "web03"], tok)
    with pytest.raises(ToolError, match="invalid"):
        tm.check("reboot_hosts", args, ["web01", "web02"], "garbage")
    with pytest.raises(ToolError, match="unknown"):
        tm.check("reboot_hosts", args, ["web01", "web02"], "hp1.99999.nonce.sig")
    p, exp, nonce, sig = tok.split(".")
    with pytest.raises(ToolError):
        tm.check("reboot_hosts", args, ["web01", "web02"], f"{p}.{exp}.{nonce}.{sig[:-2]}AA")
    clock.now += 301
    with pytest.raises(ToolError, match="expired"):
        tm.check("reboot_hosts", args, ["web01", "web02"], tok)


def test_tokens_are_per_process_key() -> None:
    a, b = TokenManager(), TokenManager()
    tok = a.issue("t", {}, ["h"], "")
    with pytest.raises(ToolError, match="unknown"):
        b.check("t", {}, ["h"], tok)


def test_validators() -> None:
    assert validate_service_name(" nginx ") == "nginx"
    assert validate_service_name("getty@tty1.service") == "getty@tty1.service"
    for bad in ("", "a b", "x;y", "$(id)", "-rf"):
        with pytest.raises(ToolError):
            validate_service_name(bad)
    assert validate_backup_id("web01_20260120-151000") == "web01_20260120-151000"
    assert validate_backup_id("web01:latest") == "web01:latest"
    for bad in ("/etc/passwd", "../x", "-x", "a b", "C:\\x"):
        with pytest.raises(ToolError):
            validate_backup_id(bad)


# ---------------------------------------------------------------- B2: restore destinations


@pytest.mark.parametrize(
    ("dest", "expected"),
    [
        ("/root/restore", "/root/restore"),
        ("/tmp/hp-restore/", "/tmp/hp-restore"),
        ("//srv///restore//x", "/srv/restore/x"),
        ("/var/tmp/r", "/var/tmp/r"),
    ],
)
def test_posix_destination_ok(dest: str, expected: str) -> None:
    d = normalize_destination(dest, windows=False)
    assert d == expected and not d.is_root


@pytest.mark.parametrize("dest", ["/", "//", "///", "/./", "/."])
def test_posix_root_forms_are_root(dest: str) -> None:
    """Every spelling of / is in place (the review's bypasses: '/./' and '//' passed as staging dirs)."""
    if dest in ("/./", "/."):
        with pytest.raises(ToolError, match=r"'\.' or '\.\.'"):
            normalize_destination(dest, windows=False)
        return
    assert normalize_destination(dest, windows=False).is_root


@pytest.mark.parametrize(
    ("dest", "needle"),
    [
        ("", "empty"),
        ("   ", "empty"),
        ("rel/dir", "absolute"),
        ("./x", "absolute"),
        ("~/x", "absolute"),
        ("/tmp/..", "'..'"),
        ("/a/../etc", "'..'"),
        ("/tmp/./x", "'.'"),
        ("/tmp", "top-level"),
        ("/etc", "top-level"),
        ("/proc/1/root", "/proc"),
        ("/sys/kernel", "/sys"),
        ("/dev/shm/x", "/dev"),
        ("/run/x", "/run"),
        ("/tmp/x\n/etc", "control"),
        ("C:\\restore", "absolute"),  # a Windows path for a Linux target
    ],
)
def test_posix_destination_refused(dest: str, needle: str) -> None:
    with pytest.raises(ToolError, match=re.escape(needle)):
        normalize_destination(dest, windows=False)


@pytest.mark.parametrize(
    ("dest", "expected"),
    [
        ("C:\\restore", "C:\\restore"),
        ("c:/restore/web01", "C:\\restore\\web01"),
        ("D:\\hp\\\\staging\\", "D:\\hp\\staging"),
    ],
)
def test_windows_destination_ok(dest: str, expected: str) -> None:
    d = normalize_destination(dest, windows=True)
    assert d == expected and not d.is_root


@pytest.mark.parametrize("dest", ["C:\\", "C:/", "c:\\\\"])
def test_windows_root_forms_are_root(dest: str) -> None:
    assert normalize_destination(dest, windows=True).is_root


@pytest.mark.parametrize(
    "dest",
    [
        "C:\\.",  # the review's bypass: C:\. is C:\
        "C:\\restore\\..",
        "C:\\..\\x",
        "\\\\?\\C:\\",  # verbatim path to the root
        "\\\\?\\C:\\restore",
        "\\\\.\\C:\\restore",
        "\\\\server\\share\\x",
        "//server/share/x",
        "\\restore",  # drive-relative
        "C:restore",  # relative to the cwd of drive C
        "C:",  # the cwd of drive C, not its root
        "restore",
        "C:\\Windows",
        "c:\\windows\\system32",
        "C:\\Windows.",  # trailing dot = C:\Windows
        "C:\\Windows \\x",  # trailing space = C:\Windows
        "C:\\Program Files\\x",
        "C:\\Program Files (x86)\\x",
        "C:\\ProgramData\\x",
        "C:\\restore\\x.",
        "C:\\restore\x00",
    ],
)
def test_windows_destination_refused(dest: str) -> None:
    with pytest.raises(ToolError):
        normalize_destination(dest, windows=True)


# ---------------------------------------------------------------- m1: concrete backup ids

INDEX = [
    {"id": "web01_20261201-020000", "host": "web01", "created": "2026-12-01T02:00:00+0000"},
    {"id": "web01_20261202-020000", "host": "web01", "created": "2026-12-02T02:00:00+0000"},
    {"id": "db01_20261201-020000", "host": "db01", "created": "2026-12-01T02:00:00+0000"},
]


def test_resolve_backup_ref() -> None:
    assert resolve_backup_ref("web01_20261201-020000", INDEX) == ("web01_20261201-020000", "web01")
    assert resolve_backup_ref("web01:latest", INDEX) == ("web01_20261202-020000", "web01")
    # m3: a bare host name is refused, like the CLI does
    with pytest.raises(ToolError, match=r"did you mean db01:latest\?"):
        resolve_backup_ref("db01", INDEX)
    with pytest.raises(ToolError, match="unknown backup"):
        resolve_backup_ref("web03:latest", INDEX)
    with pytest.raises(ToolError, match="unknown backup"):
        resolve_backup_ref("web01_20990101-000000", INDEX)


# ---------------------------------------------------------------- review 2


@pytest.mark.parametrize(
    "dest",
    [
        "C:\\Windows::$INDEX_ALLOCATION",  # NTFS alternate data stream alias of the directory
        "C:\\Windows::$INDEX_ALLOCATION\\x",
        "C:\\.::$INDEX_ALLOCATION",
        "C:\\restore:stream",
        "C:\\PROGRA~1\\x",  # 8.3 short names
        "C:\\PROGRA~2",
        "C:\\WINDOW~1\\x",
        "C:\\NUL",  # reserved device names, with or without an extension, any component
        "C:\\CON\\x",
        "C:\\restore\\aux.txt",
        "C:\\restore\\com1",
        "C:\\restore\\LPT9.log",
        "C:\\restore\\nul \\x",
        "C:\\restore\\COM\u00b9",
        "C:\\x|y",  # characters Windows forbids / treats as wildcards
        "C:\\x*",
        "C:\\x?",
        'C:\\x"y',
        "C:\\<x>",
    ],
)
def test_windows_destination_refused_round2(dest: str) -> None:
    """Review 2, m1."""
    with pytest.raises(ToolError):
        normalize_destination(dest, windows=True)


@pytest.mark.parametrize(
    "dest", ["C:\\restore\\console", "C:\\restore\\com10", "C:\\my~files\\x", "D:\\a (b)\\c-d_e"]
)
def test_windows_destination_near_misses_ok(dest: str) -> None:
    assert not normalize_destination(dest, windows=True).is_root


@pytest.mark.parametrize("dest", ["/var/run/x", "/var/run", "/var/lock/x", "//var//lock//y/"])
def test_posix_symlinks_to_pseudo_fs_refused(dest: str) -> None:
    """Review 2, m2: /var/run -> /run and /var/lock -> /run/lock."""
    with pytest.raises(ToolError, match="pseudo filesystem"):
        normalize_destination(dest, windows=False)


def test_posix_var_ok() -> None:
    assert normalize_destination("/var/tmp/restore", windows=False) == "/var/tmp/restore"
    assert normalize_destination("/var/running/x", windows=False) == "/var/running/x"


def test_latest_follows_the_cli_order() -> None:
    """Review 2, m4: the CLI lists oldest first, ordering counters numerically (_9 before _10) and
    ignoring UTC offsets; string max() would pick _9 here."""
    index = [
        {"id": "web01_20261201-020000_9", "host": "web01", "created": "2026-12-01T03:00:00+0100"},
        {"id": "web01_20261201-020000_10", "host": "web01", "created": "2026-12-01T02:00:00+0000"},
        {"id": "db01_20261201-020000", "host": "db01", "created": "2026-12-01T02:00:00+0000"},
    ]
    assert resolve_backup_ref("web01:latest", index) == ("web01_20261201-020000_10", "web01")


def test_bare_host_is_not_a_backup_id() -> None:
    """Review 2, m3 (like the CLI's strict backup_resolve)."""
    with pytest.raises(ToolError, match="did you mean web01:latest"):
        resolve_backup_ref("web01", INDEX)


@pytest.mark.parametrize("paths", ["/etc", "/etc /srv/app", "C:\\inetpub;D:\\data", "C:/x", "  /etc  "])
def test_backup_paths_ok(paths: str) -> None:
    assert validate_backup_paths(paths) == paths.strip()


@pytest.mark.parametrize(
    ("paths", "needle"),
    [
        ("/etc\n/srv", "line-break"),
        ("/etc\r/srv", "line-break"),
        ("/etc\u2028x", "invisible"),
        ("/etc\u200b", "invisible"),
        ("/etc\x1b[2J", "control"),
        ("etc", "absolute"),
        ("/etc ~/x", "absolute"),
        ("C:\\x;inetpub", "absolute"),
    ],
)
def test_backup_paths_refused(paths: str, needle: str) -> None:
    """Review 2, m5."""
    with pytest.raises(ToolError, match=needle):
        validate_backup_paths(paths)


@pytest.mark.parametrize(
    "dest", ["C:\\restore\\backup~2024-12", "C:\\restore\\release~candidate", "D:\\a~b\\x"]
)
def test_windows_tilde_in_long_names_ok(dest: str) -> None:
    """Review 3 (p1): only names shaped like an 8.3 alias are refused, not every name with ~."""
    assert not normalize_destination(dest, windows=True).is_root


@pytest.mark.parametrize("dest", ["C:\\PROGRA~1\\x", "C:\\restore\\DOCUM~12.TXT", "C:\\x\\v1~2"])
def test_windows_short_names_still_refused(dest: str) -> None:
    with pytest.raises(ToolError, match=r"8\.3 short names"):
        normalize_destination(dest, windows=True)
