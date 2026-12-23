"""A fake hostpilot CLI for unit tests (cross-platform: run with the current Python).

It implements the ``--json`` contract of the real CLI with canned data and records every
invocation (argv + selected env) as a JSON line in ``$FAKE_HP_LOG``.

Scenarios (``$FAKE_HP_SCENARIO``): usage_error, none_reachable, garbage, big_output, sleep.
"""

from __future__ import annotations

import json
import os
import subprocess
import sys
import time

INVENTORY = [
    {"name": "web01", "address": "10.0.0.11", "os": "linux", "user": "root", "port": 22, "tags": "web,prod"},
    {
        "name": "web02",
        "address": "10.0.0.12",
        "os": "linux",
        "user": "root",
        "port": 22,
        "tags": "web,staging",
    },
    {"name": "db01", "address": "10.0.0.21", "os": "linux", "user": "admin", "port": 2222, "tags": "db,prod"},
    {
        "name": "win01",
        "address": "10.0.0.31",
        "os": "windows",
        "user": "Administrator",
        "port": 22,
        "tags": "prod",
    },
    {"name": "down01", "address": "10.0.0.99", "os": "linux", "user": "root", "port": 22, "tags": "ghost"},
]
BACKUPS = [
    {
        "id": "web01_20261201-020000",
        "host": "web01",
        "os": "linux",
        "created": "2026-12-01T02:00:00+0000",
        "size": 1000,
        "method": "tar",
        "verified": "yes",
        "path": "/data/backups/web01/web01_20261201-020000.tar.gz",
    },
    {
        "id": "db01_20261201-020000",
        "host": "db01",
        "os": "linux",
        "created": "2026-12-01T02:00:00+0000",
        "size": 2000,
        "method": "lvm",
        "verified": "no",
        "path": "/data/backups/db01/db01_20261201-020000.tar.gz",
    },
]
HISTORY = [
    {
        "time": "2026-12-01T02:00:00+0000",
        "user": "root",
        "actor": "",
        "action": "backup-create",
        "targets": ["web01", "db01"],
        "ok": 2,
        "failed": 0,
        "unreachable": 0,
        "rc": 0,
        "log": "/x/1.log",
    },
    {
        "time": "2026-12-02T02:00:00+0000",
        "user": "root",
        "actor": "mcp",
        "client": "test",
        "action": "status",
        "targets": ["win01"],
        "ok": 1,
        "failed": 0,
        "unreachable": 0,
        "rc": 0,
        "log": "/x/2.log",
    },
    {
        "time": "2026-12-03T02:00:00+0000",
        "user": "root",
        "actor": "mcp",
        "client": "test",
        "action": "backup-delete",
        "targets": ["web01"],
        "ok": 1,
        "failed": 0,
        "unreachable": 0,
        "rc": 0,
        "ids": ["web01_20261130-020000"],
        "log": "/x/3.log",
    },
]
DESTRUCTIVE = {"reboot", "shutdown", "run"}


def record(argv: list[str]) -> None:
    path = os.environ.get("FAKE_HP_LOG")
    if not path:
        return
    env = {k: v for k, v in os.environ.items() if k.startswith(("HOSTPILOT_", "NO_COLOR"))}
    with open(path, "a", encoding="utf-8") as fh:
        fh.write(json.dumps({"argv": argv, "env": env}) + "\n")


def die(msg: str, rc: int = 2) -> None:
    print(f"error: {msg}", file=sys.stderr)
    sys.exit(rc)


def option(argv: list[str], name: str) -> str | None:
    if name in argv:
        i = argv.index(name)
        return argv[i + 1] if i + 1 < len(argv) else None
    return None


def targets(argv: list[str]) -> list[dict]:
    expr = option(argv, "-t") or "all"
    if expr == "all":
        return INVENTORY
    names = expr.split(",")
    known = {h["name"]: h for h in INVENTORY}
    for n in names:
        if n not in known:
            die(f"unknown host '{n}'")
    return [known[n] for n in names]


def host_entry(h: dict, dry: bool, data: object = None, output: str = "") -> dict:
    base = {"host": h["name"], "address": h["address"], "os": h["os"]}
    unreachable = os.environ.get("FAKE_HP_SCENARIO") == "none_reachable" or h["name"].startswith("down")
    if unreachable and not dry:
        return {
            **base,
            "ok": False,
            "status": "unreachable",
            "rc": 255,
            "duration_ms": 3000,
            "data": None,
            "output": "",
            "error": "unreachable",
        }
    if dry:
        return {
            **base,
            "ok": True,
            "status": "would_run",
            "rc": 0,
            "duration_ms": 1,
            "data": None,
            "output": f"[dry-run] would run on {h['name']}",
            "error": "",
            "dry_run": True,
        }
    if h["name"] in os.environ.get("FAKE_HP_BAD_JSON_HOSTS", "").split(",") and data is not None:
        # The CLI's strict check (1.2.0): a host printed something that is not one valid JSON object.
        return {
            **base,
            "ok": False,
            "status": "failed",
            "rc": 0,
            "duration_ms": 42,
            "data": None,
            "output": '{"cpu": 1}}, {"host": "db01"',
            "error": "remote script returned invalid JSON",
        }
    return {
        **base,
        "ok": True,
        "status": "ok",
        "rc": 0,
        "duration_ms": 42,
        "data": data,
        "output": "" if data is not None else output,
        "error": "",
    }


def progress(hosts: list[dict], results: list[dict]) -> None:
    if os.environ.get("HOSTPILOT_PROGRESS") != "1" or len(hosts) < 2:
        return
    for i, r in enumerate(results, 1):
        label = "OK" if r["ok"] else r["status"].upper()
        print(f"  [{i}/{len(results)}] {r['host']} {label} (0.1s)", file=sys.stderr, flush=True)


def finish(results: list[dict]) -> None:
    print(json.dumps(results))
    if results and all(r["status"] == "unreachable" for r in results):
        sys.exit(3)
    sys.exit(0 if all(r["ok"] for r in results) else 1)


def data_for(argv: list[str], h: dict) -> tuple[object, str]:
    cmd = argv[0]
    sub = argv[1] if len(argv) > 1 else ""
    if cmd == "status":
        if "--deep" in argv:
            return {
                "cpu_percent": 5.0,
                "mem_percent": 40.0,
                "disk_percent": 50.0,
                "reboot_required": False,
                "failed_units": [],
                "warnings": [],
            }, ""
        return {"reachable": True, "port": h["port"], "latency_ms": 3}, ""
    if cmd == "monitor":
        return {"metric": sub, "usage_percent": 12.5}, ""
    if cmd == "logs":
        n = int(option(argv, "--lines") or 10)
        msg = json.loads(os.environ.get("FAKE_HP_LOG_MESSAGE_JSON", '"something happened"'))
        return {
            "source": "journal",
            "entries": [{"time": f"t{i}", "level": "err", "unit": "x", "message": msg} for i in range(n)],
        }, ""
    if cmd == "services":
        if sub == "list":
            return {
                "manager": "systemd",
                "running": 1,
                "failed": 0,
                "services": [{"name": "sshd", "state": "running", "description": "OpenSSH"}],
            }, ""
        if sub == "status":
            return {"name": argv[2], "active": "active", "enabled": "enabled", "description": "svc"}, ""
        return None, f"{sub} {argv[2]}: done"
    if cmd == "update":
        if sub == "check":
            return {
                "manager": "apt",
                "pending": 2,
                "security": 1,
                "reboot_required": False,
                "packages": [],
            }, ""
        return None, "updated"
    if cmd == "run":
        script = argv[argv.index("--") + 1] if "--" in argv else ""
        return None, os.environ.get("FAKE_HP_OUTPUT", f"ran: {script}")
    return None, f"{cmd} done"


def main() -> None:
    argv = sys.argv[1:]
    record(argv)
    scenario = os.environ.get("FAKE_HP_SCENARIO", "")
    if not argv:
        die("no command")
    if scenario == "usage_error" and argv[:2] != ["hosts", "list"]:
        die("option --frobnicate is not valid for 'status'")
    sleep_here = argv[:2] != ["hosts", "list"] and not (
        os.environ.get("FAKE_HP_SLEEP_ON_APPLY") and "--yes" not in argv
    )
    if scenario == "sleep" and sleep_here:
        child = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(60)"])
        pidfile = os.environ.get("FAKE_HP_PIDFILE")
        if pidfile:
            with open(pidfile, "w") as fh:
                fh.write(f"{os.getpid()} {child.pid}")
        time.sleep(60)
        sys.exit(0)
    if scenario == "garbage" and argv[:2] != ["hosts", "list"]:
        print("this is not json")
        sys.exit(0)

    cmd = argv[0]
    dry = "--dry-run" in argv
    raw = os.environ.get("FAKE_HP_RAW_STDOUT")
    if raw is not None and cmd in ("status", "monitor", "logs", "services", "update", "run", "reboot"):
        # A compromised host's output escaping into the CLI's JSON (see test_untrusted_hosts).
        sys.stdout.write(raw + "\n")
        sys.exit(int(os.environ.get("FAKE_HP_RAW_RC", "0")))
    if cmd == "version":
        print("hostpilot 1.2.0")
        return
    if cmd == "hosts":
        if len(argv) > 1 and argv[1] == "check":
            print("ok")
            return
        patch = json.loads(os.environ.get("FAKE_HP_INVENTORY_PATCH_JSON", "{}"))  # {"web01": {"port": 2}}
        print(json.dumps([{**h, **patch.get(h["name"], {})} for h in INVENTORY]))
        return
    if "--json" not in argv:
        die("this fake only speaks --json")
    if cmd == "history":
        history = json.loads(os.environ.get("FAKE_HP_HISTORY_JSON", "null")) or HISTORY
        print(json.dumps(history[-int(option(argv, "--lines") or 20) :]))
        return
    if cmd == "backup":
        sub = argv[1]
        if sub == "list":
            names = {h["name"] for h in targets(argv)}
            extra = json.loads(os.environ.get("FAKE_HP_EXTRA_BACKUPS_JSON", "[]"))  # created "later"
            print(json.dumps([b for b in BACKUPS + extra if b["host"] in names]))
            return
        if sub == "verify":
            ids = [a for a in argv[2:] if not a.startswith("-")]
            print(json.dumps([{"id": i, "ok": True, "error": ""} for i in ids]))
            return
        if sub == "restore":
            if not (dry or "--yes" in argv):
                die("restore needs --yes without a terminal")
            # Like the real CLI: the per-host element plus id/target/destination.
            tname = option(argv, "--target") or argv[2].split("_")[0]
            host = next(h for h in INVENTORY if h["name"] == tname)
            entry = host_entry(host, dry, None, "restored")
            entry |= {"id": argv[2], "target": tname, "destination": option(argv, "--to") or "/"}
            print(json.dumps(entry))
            return
        if sub == "delete":
            ids = [a for a in argv[2:] if not a.startswith("-")]
            print(
                json.dumps(
                    [
                        {
                            "host": i.split("_")[0],
                            "id": i,
                            "ok": True,
                            "status": "would_run" if dry else "ok",
                            "output": f"deleted {i}",
                        }
                        for i in ids
                    ]
                )
            )
            return
        if sub == "prune":
            print(
                json.dumps(
                    [
                        {
                            "host": h["name"],
                            "ok": True,
                            "status": "would_run" if dry else "ok",
                            "output": "pruned",
                        }
                        for h in targets(argv)
                    ]
                )
            )
            return
    if (
        cmd in DESTRUCTIVE
        or argv[:2] in (["update", "apply"], ["backup", "create"])
        or (cmd == "services" and argv[1] in ("start", "stop", "restart"))
    ) and not (dry or "--yes" in argv):
        die(f"'{cmd}' needs --yes when there is no terminal")
    hosts = targets(argv)
    results = []
    for h in hosts:
        data, output = data_for(argv, h)
        if scenario == "big_output":
            data, output = None, "\x1b[31mRED\x1b[0m line\r\n" * 20000
        entry = host_entry(h, dry, data, output)
        if argv[:2] == ["update", "apply"]:  # RUN_JSON_REBOOT=1 in the real CLI
            needs = None if dry or not entry["ok"] else h["name"].endswith("2")
            rebooted = "--reboot" in argv or (needs is True and "--reboot-if-required" in argv)
            entry |= {"reboot_required": needs, "rebooted": rebooted and entry["ok"] and not dry}
        results.append(entry)
    progress(hosts, results)
    finish(results)


if __name__ == "__main__":
    main()
