"""Find bash and the hostpilot script, and run hostpilot as an async subprocess.

* Never inherits stdin/stdout (stdio transport hygiene): stdin is /dev/null, output is piped.
* Every call has a timeout; on timeout or MCP cancellation the whole process group is killed
  (POSIX: new session + killpg; Windows: new process group + ``taskkill /T``).
* Progress lines on stderr (``[i/n] host STATUS (t)``) are forwarded to a callback.
"""

from __future__ import annotations

import asyncio
import contextlib
import functools
import logging
import os
import re
import shlex
import shutil
import signal
import subprocess
import sys
from collections.abc import Awaitable, Callable, Mapping, Sequence
from dataclasses import dataclass, field
from pathlib import Path
from typing import Literal

import anyio

log = logging.getLogger("hostpilot_mcp.cli")

IS_WINDOWS = sys.platform == "win32"
IS_MACOS = sys.platform == "darwin"

PACKAGE_DIR = Path(__file__).resolve().parent
BUNDLED_DIR = PACKAGE_DIR / "_bundled"

ProgressCallback = Callable[[int, int, str], Awaitable[None]]

_PROGRESS_RE = re.compile(r"^\s*\[(\d+)/(\d+)\]\s+(\S+)\s+(.+?)\s*$")
_STDERR_KEEP = 64 * 1024


class CliNotFoundError(RuntimeError):
    """bash or the hostpilot script could not be found (message says how to fix it)."""


class CliTimeoutError(RuntimeError):
    """hostpilot did not finish in time and was killed."""


@dataclass(frozen=True)
class BashInfo:
    """How to start bash on this machine."""

    kind: Literal["posix", "gitbash", "wsl", "custom"]
    argv: tuple[str, ...]
    version: str = ""

    def describe(self) -> str:
        """Human readable description (doctor)."""
        v = f" (bash {self.version})" if self.version else ""
        return f"{self.kind}: {' '.join(self.argv)}{v}"


# --------------------------------------------------------------------------------------------
# Discovery


def _bash_version(argv: Sequence[str]) -> str:
    """``major.minor.patch`` of a bash, or "" if it cannot be run."""
    try:
        out = subprocess.run(
            [*argv, "-c", 'printf "%s" "${BASH_VERSINFO[0]}.${BASH_VERSINFO[1]}.${BASH_VERSINFO[2]}"'],
            capture_output=True,
            text=True,
            timeout=15,
            stdin=subprocess.DEVNULL,
            check=False,
        )
    except (OSError, subprocess.SubprocessError):
        return ""
    v = out.stdout.strip()
    return v if out.returncode == 0 and re.fullmatch(r"\d+\.\d+\.\d+", v) else ""


def bash_version_ok(version: str) -> bool:
    try:
        major, minor = (int(x) for x in version.split(".")[:2])
    except ValueError:
        return False
    return (major, minor) >= (4, 4)


def _windows_bash_candidates(env: Mapping[str, str]) -> list[Path]:
    roots = [
        env.get("ProgramFiles", r"C:\Program Files"),
        env.get("ProgramW6432", ""),
        env.get("ProgramFiles(x86)", ""),
    ]
    local = env.get("LOCALAPPDATA", "")
    cands = [Path(r) / "Git" / "bin" / "bash.exe" for r in roots if r]
    if local:
        cands.append(Path(local) / "Programs" / "Git" / "bin" / "bash.exe")
    git = shutil.which("git")
    if git:
        # <root>\cmd\git.exe, <root>\bin\git.exe or <root>\mingw64\bin\git.exe -> <root>\bin\bash.exe
        p = Path(git).resolve()
        for root in (p.parent.parent, p.parent.parent.parent):
            cands.append(root / "bin" / "bash.exe")
    return cands


@functools.cache
def find_bash(explicit: str = "") -> BashInfo:
    """Locate a usable bash (>= 4.4 preferred).

    Order: ``explicit`` (``--bash`` / ``HOSTPILOT_BASH``); POSIX: Homebrew bash on macOS, then
    ``bash`` on PATH; Windows: Git Bash, then WSL (``wsl.exe -e bash``).

    Raises:
        CliNotFoundError: no bash at all.
    """
    env = os.environ
    if explicit:
        path = shutil.which(explicit) or explicit
        if not Path(path).exists():
            raise CliNotFoundError(f"bash not found at {explicit!r} (--bash / HOSTPILOT_BASH)")
        return BashInfo("custom", (path,), _bash_version((path,)))

    if IS_WINDOWS:
        for cand in _windows_bash_candidates(env):
            if cand.is_file():
                return BashInfo("gitbash", (str(cand),), _bash_version((str(cand),)))
        wsl = shutil.which("wsl.exe") or shutil.which("wsl")
        if wsl:
            argv = (wsl, "-e", "bash")
            version = _bash_version(argv)
            if version:
                return BashInfo("wsl", argv, version)
        raise CliNotFoundError(
            "bash not found. On Windows install Git for Windows (https://git-scm.com/download/win, "
            "it includes Git Bash) or WSL (wsl --install), or set HOSTPILOT_BASH to a bash.exe, "
            "or run the server with Docker (see docs/mcp.md)."
        )

    candidates: list[str] = []
    if IS_MACOS:
        candidates += ["/opt/homebrew/bin/bash", "/usr/local/bin/bash"]
    on_path = shutil.which("bash")
    if on_path:
        candidates.append(on_path)
    candidates.append("/bin/bash")
    seen: set[str] = set()
    fallback: BashInfo | None = None
    for cand in candidates:
        if cand in seen or not Path(cand).is_file():
            continue
        seen.add(cand)
        info = BashInfo("posix", (cand,), _bash_version((cand,)))
        if bash_version_ok(info.version):
            return info
        fallback = fallback or info
    if fallback:
        log.warning(
            "bash %s at %s is older than 4.4; hostpilot needs bash >= 4.4 (macOS: brew install bash)",
            fallback.version or "?",
            fallback.argv[0],
        )
        return fallback
    raise CliNotFoundError("bash not found on PATH; install bash >= 4.4")


def _is_bash_script(path: Path) -> bool:
    try:
        with path.open("rb") as fh:
            first = fh.readline(200)
    except OSError:
        return False
    return first.startswith(b"#!") and b"bash" in first


def find_hostpilot(explicit: str = "") -> Path:
    """Locate the hostpilot bash script.

    Order: ``explicit`` (``--hostpilot-bin`` / ``HOSTPILOT_BIN``) -> copy bundled in the wheel ->
    source checkout (editable install) -> ``hostpilot`` on PATH if it is the bash script (not the
    Python launcher of this package, which would recurse).

    Raises:
        CliNotFoundError: nothing found.
    """
    if explicit:
        p = Path(explicit).expanduser()
        if not p.is_file():
            raise CliNotFoundError(f"hostpilot not found at {explicit!r} (--hostpilot-bin / HOSTPILOT_BIN)")
        return p.resolve()
    bundled = BUNDLED_DIR / "hostpilot"
    if bundled.is_file():
        return bundled
    checkout = PACKAGE_DIR.parents[2] / "hostpilot"
    if checkout.is_file() and (checkout.parent / "lib" / "common.sh").is_file():
        return checkout
    on_path = shutil.which("hostpilot")
    if on_path and _is_bash_script(Path(on_path)):
        return Path(on_path).resolve()
    raise CliNotFoundError(
        "the hostpilot CLI was not found: reinstall the package (it bundles the CLI) or set HOSTPILOT_BIN "
        "to the path of the 'hostpilot' script from https://github.com/JoelDin/hostpilot"
    )


@functools.cache
def _wslpath_tool(path: str) -> str:
    """Ask WSL itself (``wsl.exe wslpath -a``), which honours a custom automount root."""
    wsl = shutil.which("wsl.exe") or shutil.which("wsl")
    if not wsl:
        return ""
    try:
        out = subprocess.run(
            [wsl, "wslpath", "-a", path],
            capture_output=True,
            text=True,
            timeout=15,
            stdin=subprocess.DEVNULL,
            check=False,
        )
    except (OSError, subprocess.SubprocessError):
        return ""
    return out.stdout.strip() if out.returncode == 0 else ""


def _wsl_path(path: Path) -> str:
    """``C:\\x\\y`` -> its WSL path (``wslpath -a``, else the default ``/mnt/c/x/y`` automount)."""
    s = str(path)
    if IS_WINDOWS:
        translated = _wslpath_tool(s)
        if translated:
            return translated
    m = re.match(r"^([A-Za-z]):[\\/](.*)$", s)
    if not m:
        return s.replace("\\", "/")
    return f"/mnt/{m.group(1).lower()}/{m.group(2).replace(chr(92), '/')}"


def is_server_setting(name: str) -> bool:
    """MCP server settings and secrets (e.g. the HTTP bearer token) never reach the CLI."""
    return name.upper().startswith("HOSTPILOT_MCP_") or name.upper() in ("HOSTPILOT_BIN", "HOSTPILOT_BASH")


def child_env(base: Mapping[str, str]) -> dict[str, str]:
    """A copy of ``base`` without the MCP server's own settings and secrets."""
    return {k: v for k, v in base.items() if not is_server_setting(k)}


def git_bash_env(env: dict[str, str]) -> None:
    """Git Bash (MSYS2) globs unquoted ``*?[`` words and rewrites /path arguments: disable both."""
    env["MSYS"] = " ".join(filter(None, [env.get("MSYS", ""), "noglob"]))
    env["MSYS2_ARG_CONV_EXCL"] = "*"


def forward_to_wsl(env: dict[str, str]) -> None:
    """WSL only sees the Windows env vars listed in WSLENV: forward NO_COLOR/TERM and HOSTPILOT_*."""
    names = [
        k
        for k in env
        if k in ("NO_COLOR", "TERM") or (k.startswith("HOSTPILOT_") and not is_server_setting(k))
    ]
    spec = [f"{n}/p" if n in ("HOSTPILOT_CONFIG_DIR", "HOSTPILOT_DATA_DIR") else n for n in names]
    env["WSLENV"] = ":".join(filter(None, [env.get("WSLENV", ""), *spec]))


# The only text that crosses the Windows command line. Windows passes argv as ONE string that the
# MSYS/Cygwin runtime re-parses with its own rules (it also honours single quotes and treats
# backslashes differently from Python's list2cmdline), so arbitrary arguments such as a
# run_command command would arrive split or altered. Environment variables arrive byte for byte,
# so the real argv travels, already quoted for bash, in HOSTPILOT_BOOT. This string has no quotes
# or backslashes; IFS= and set -f stop $HOSTPILOT_BOOT from being split or globbed before eval.
WINDOWS_BOOTSTRAP = "IFS=; set -f; eval $HOSTPILOT_BOOT"


def bootstrap_command(
    bash_argv: Sequence[str], script: str, args: Sequence[str]
) -> tuple[list[str], dict[str, str]]:
    """argv + extra environment that run ``bash SCRIPT ARGS`` without putting ARGS on the command line."""
    words = " ".join(shlex.quote(a) for a in [script, *args])
    boot = f'unset IFS HOSTPILOT_BOOT; set +f; exec "$BASH" {words}'
    return [*bash_argv, "-c", WINDOWS_BOOTSTRAP], {"HOSTPILOT_BOOT": boot}


# --------------------------------------------------------------------------------------------
# Running


@dataclass
class CliResult:
    """Exit code and captured output of one hostpilot run."""

    argv: list[str]
    rc: int
    stdout: str
    stderr: str
    progress: list[str] = field(default_factory=list)

    def error_message(self) -> str:
        """The CLI's own error message (``error: ...`` lines), else the stderr tail."""
        lines = [ln.strip() for ln in self.stderr.splitlines() if ln.strip()]
        errs = [ln for ln in lines if ln.lower().startswith(("error:", "error ", "hostpilot: error"))]
        chosen = errs or lines[-5:]
        return " ".join(chosen)[:2000] or f"hostpilot exited with code {self.rc}"


class CliRunner:
    """Runs the hostpilot CLI. Discovery is lazy so import/startup never crash."""

    def __init__(
        self,
        hostpilot_bin: str = "",
        bash: str = "",
        config_dir: str = "",
        extra_env: Mapping[str, str] | None = None,
    ) -> None:
        self._hostpilot_bin = hostpilot_bin
        self._bash = bash
        self.config_dir = config_dir
        self.extra_env = dict(extra_env or {})

    @property
    def script(self) -> Path:
        """The hostpilot script (raises :class:`CliNotFoundError`)."""
        return find_hostpilot(self._hostpilot_bin)

    def bash_info(self) -> BashInfo | None:
        """The bash used, or None when the script is a Python fake (tests)."""
        if self.script.suffix == ".py":
            return None
        return find_bash(self._bash)

    def base_argv(self) -> list[str]:
        """argv prefix that starts hostpilot on this OS."""
        script = self.script
        if script.suffix == ".py":  # test double: run with this interpreter on every OS
            return [sys.executable, str(script)]
        bash = find_bash(self._bash)
        if bash.kind == "wsl":
            return [*bash.argv, _wsl_path(script)]
        if IS_WINDOWS:
            return [*bash.argv, str(script).replace("\\", "/")]
        return [*bash.argv, str(script)]

    def command(self, args: Sequence[str]) -> tuple[list[str], dict[str, str]]:
        """argv that runs ``hostpilot ARGS`` on this OS, plus environment it needs.

        On Windows the arguments travel in the environment (see :data:`WINDOWS_BOOTSTRAP`).
        """
        script = self.script
        if script.suffix == ".py" or not IS_WINDOWS:
            return [*self.base_argv(), *args], {}
        bash = find_bash(self._bash)
        path = _wsl_path(script) if bash.kind == "wsl" else str(script).replace("\\", "/")
        return bootstrap_command(bash.argv, path, args)

    def build_env(self, client: str = "", extra: Mapping[str, str] | None = None) -> dict[str, str]:
        """Environment for a run: no colors, actor tagging for the audit log, forced progress."""
        env = child_env(os.environ)
        env.update(self.extra_env)
        env.update(extra or {})
        env.update({"NO_COLOR": "1", "HOSTPILOT_ACTOR": "mcp", "HOSTPILOT_PROGRESS": "1", "TERM": "dumb"})
        if client:
            env["HOSTPILOT_ACTOR_CLIENT"] = re.sub(r"[^A-Za-z0-9._-]", "_", client)[:64]
        else:
            env.pop("HOSTPILOT_ACTOR_CLIENT", None)
        config_dir = self.config_dir
        bash = None if self.script.suffix == ".py" else find_bash(self._bash)
        if config_dir:
            if bash and bash.kind == "gitbash":
                config_dir = config_dir.replace("\\", "/")
            env["HOSTPILOT_CONFIG_DIR"] = config_dir
        if bash and bash.kind == "gitbash":
            git_bash_env(env)
        if bash and bash.kind == "wsl":
            forward_to_wsl(env)
        return env

    async def run(
        self,
        args: Sequence[str],
        *,
        timeout: float,
        client: str = "",
        on_progress: ProgressCallback | None = None,
    ) -> CliResult:
        """Run ``hostpilot ARGS`` and capture its output.

        Raises:
            CliNotFoundError: bash/hostpilot missing.
            CliTimeoutError: the timeout expired (the process tree was killed).
        """
        argv, boot_env = self.command(args)
        env = self.build_env(client, boot_env)
        log.debug("run: %s %s", argv, boot_env.get("HOSTPILOT_BOOT", ""))
        kwargs: dict[str, object] = {}
        if IS_WINDOWS:
            kwargs["creationflags"] = subprocess.CREATE_NEW_PROCESS_GROUP  # type: ignore[attr-defined]
        else:
            kwargs["start_new_session"] = True
        try:
            proc = await asyncio.create_subprocess_exec(
                *argv,
                stdin=subprocess.DEVNULL,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                env=env,
                **kwargs,  # type: ignore[arg-type]
            )
        except OSError as exc:
            raise CliNotFoundError(f"could not start hostpilot ({argv[0]}): {exc}") from exc

        progress: list[str] = []
        stderr_chunks: list[str] = []

        async def read_stderr() -> None:
            assert proc.stderr is not None
            size = 0
            while True:
                raw = await proc.stderr.readline()
                if not raw:
                    return
                line = raw.decode("utf-8", "replace")
                if size < _STDERR_KEEP:
                    stderr_chunks.append(line)
                    size += len(line)
                m = _PROGRESS_RE.match(line)
                if m and on_progress is not None:
                    done, total = int(m.group(1)), int(m.group(2))
                    msg = f"{m.group(3)} {m.group(4)}"
                    progress.append(msg)
                    try:
                        await on_progress(done, total, msg)
                    except Exception:  # progress must never break the call
                        log.debug("progress callback failed", exc_info=True)

        async def read_stdout() -> bytes:
            assert proc.stdout is not None
            return await proc.stdout.read()

        try:
            async with asyncio.timeout(timeout):
                out_task = asyncio.ensure_future(read_stdout())
                err_task = asyncio.ensure_future(read_stderr())
                try:
                    stdout_b, _ = await asyncio.gather(out_task, err_task)
                    rc = await proc.wait()
                finally:
                    for t in (out_task, err_task):
                        if not t.done():
                            t.cancel()
        except TimeoutError:
            await _kill_tree(proc)
            raise CliTimeoutError(
                f"hostpilot did not finish within {timeout:.0f}s. The local hostpilot process was stopped, "
                "but commands already started on the hosts may still be running there. "
                "(Raise HOSTPILOT_MCP_TIMEOUT / HOSTPILOT_MCP_LONG_TIMEOUT if the hosts are just slow.)"
            ) from None
        except BaseException:
            # MCP cancellation (anyio cancel scope) or any other failure: never leave orphans.
            await _kill_tree(proc)
            log.warning(
                "hostpilot %s was cancelled: the local process was stopped, but commands already started "
                "on the hosts may still be running there",
                " ".join(args),
            )
            raise
        return CliResult(argv, rc, stdout_b.decode("utf-8", "replace"), "".join(stderr_chunks), progress)


async def _kill_tree(proc: asyncio.subprocess.Process) -> None:
    """Terminate the process and all its children, then reap it (shielded from cancellation)."""
    if proc.returncode is not None:
        return
    with anyio.CancelScope(shield=True):
        if IS_WINDOWS:
            with contextlib.suppress(OSError):
                killer = await asyncio.create_subprocess_exec(
                    "taskkill",
                    "/F",
                    "/T",
                    "/PID",
                    str(proc.pid),
                    stdout=subprocess.DEVNULL,
                    stderr=subprocess.DEVNULL,
                )
                await killer.wait()
            with contextlib.suppress(ProcessLookupError):
                proc.kill()
        else:
            with contextlib.suppress(ProcessLookupError, PermissionError):
                os.killpg(proc.pid, signal.SIGTERM)
            try:
                with anyio.fail_after(3):
                    await proc.wait()
            except TimeoutError:
                pass
            with contextlib.suppress(ProcessLookupError, PermissionError):
                os.killpg(proc.pid, signal.SIGKILL)
        with anyio.move_on_after(5):
            await proc.wait()
        log.info("hostpilot process %s stopped", proc.pid)
