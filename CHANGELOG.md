# Changelog

All notable changes to this project are documented here.
The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and the project
uses [Semantic Versioning](https://semver.org/).

## [1.2.0] - unreleased

### Added
- `--json` on every command that acts on hosts: `logs`, `services` (all actions), `update`
  (check and apply), `reboot`, `shutdown`, `run` and `backup create`, besides `status` and
  `monitor`. Every host element now has `status` (`ok`, `failed`, `unreachable`,
  `would_run`), `rc`, `duration_ms`, `output` (the text, control characters stripped) and
  `error` (the most useful error line), next to the existing `host`, `address`, `os`, `ok` and
  `data`. `--dry-run --json` returns `would_run` elements whose `output` says exactly what
  would run.
- JSON modes in the remote scripts: `logs.sh --json` / `logs.ps1 -Json` (entries with time,
  level, unit and message), `services.sh list|status --json` / `services.ps1 -Json`, and
  `update.sh check --json` / `update.ps1 -Mode check -Json` (package list, security count,
  reboot required). Text output is unchanged.
- `backup create --json` reports the new backup (id, path, size, sha256, method, removed old
  backups); `backup verify`, `delete` and `prune` print JSON arrays, `backup restore --json` one
  object.
- `update apply --reboot-if-required`: reboots only the hosts whose update reports
  `Reboot required: yes`; the others keep running (`--reboot` still reboots every host after a
  successful update). With `--json`, update apply elements have `reboot_required`
  (true/false, null when unknown) and `rebooted`.
- `hosts list -t EXPR` lists only the hosts an expression selects (also with `--json`).
- `history --json` (time, user, actor, client, action, targets, counts, rc, run log).
- Audit actor: `HOSTPILOT_ACTOR` and `HOSTPILOT_ACTOR_CLIENT` are recorded in the audit log
  (`actor=` and `client=`, before `log=`) and in the run log; `history` shows an ACTOR
  column when present. The MCP server sets `actor=mcp`.
- macOS and Windows (Git Bash) as the admin machine: with bash 3.2 (macOS `/bin/bash`)
  hostpilot re-executes itself with a bash >= 4.4 from Homebrew, MacPorts, `HOSTPILOT_BASH` or
  `PATH`, or says how to install one. No GNU-only tool is needed any more: `timeout` falls back
  to `gtimeout` or a built-in watchdog, `sha256sum` to `shasum -a 256` or `openssl`, and
  `readlink -f`, `stat -c`, `base64 -w0`, `date +%N` and `find -printf` were replaced.
  Backup `.sha256` sidecars are byte-identical on every OS (`<hex>  <name>`, never Git
  Bash's `<hex> *<name>`). The Linux code paths are unchanged.
- CI runs the unit tests on Ubuntu, macOS and Windows (Git Bash); new unit tests for the
  JSON contract, progress lines, the audit actor, the portability layer and the remote JSON
  modes (Windows scripts with mocked cmdlets), and lab tests for the JSON of real hosts.

### Changed
- `HOSTPILOT_PROGRESS=1` now also prints progress for a single host and for the quick
  `status` table; every progress line ends with the duration, also for unreachable hosts.
- For an unreachable host the JSON `error` is the explanation (`Unreachable: TCP port ...`)
  instead of the word `unreachable` (`status` says `unreachable`).
- `.gitattributes` keeps LF line endings so the scripts work from a Windows checkout.

## [1.1.1] - 2026-12-21

### Changed
- TUI: result boxes are sized to their content instead of always filling the screen.
- TUI: menus and host pickers no longer show empty rows below the last item.
- TUI: the header and the backups menu show paths relative to `~`.
- README: screenshots of the terminal UI and the CLI.

## [1.1.0] - 2026-12-21

### Fixed
- `run -- PROGRAM ARG...` with several arguments no longer re-joins and re-splits them:
  every argument is passed literally (quoted for bash, `& 'prog' 'arg'` on Windows), so a
  `|` or `;` inside a quoted argument is never executed. One argument is still a script.
- `--dry-run` never changes anything: `hosts add`, `hosts remove` and `init` now only print
  what they would do (before, `hosts remove --dry-run` removed the host without asking).
- Windows ad-hoc commands: success is decided like `powershell -Command` (native exit code
  or `$?` of the last statement). Caught errors and `-ErrorAction SilentlyContinue` no longer
  make a command report FAILED.
- `init` creates an empty inventory (the example hosts are commented out) instead of four
  fake hosts; commands on an empty inventory say how to add the first host.
- Backups taken in the same second are ordered numerically and independently of the locale,
  so retention, `prune` and `HOST:latest` always act on the right files (also under cron).
- `all`, `linux` and `windows` are rejected as host names; tags with inner spaces are
  rejected instead of being silently merged (spaces around commas are still fine).
- `backup delete HOST` is refused: delete needs a backup id or `HOST:latest`.
- `hosts check` exits with 2 for configuration errors, as documented.
- `backup prune` with nothing to prune says so instead of asking for confirmation.
- `version` and `help` reject unknown options.
- A failed Windows backup no longer prints an empty first line.
- Windows health and service list ignore automatic services that stopped with exit code 0
  (delayed-start updaters), which made healthy servers show as "warning".
- `update check` on RPM systems shows the epoch of the installed version too.
- Docs: Windows Server 2016 has no built-in OpenSSH Server or `tar.exe` (now documented as
  not covered); the guides are installed to `share/doc/hostpilot` and hints point to them.
- Test suite: temporary directories and helper listeners are no longer leaked.
- A new backup never reuses a lower same-second counter (highest existing + 1), so
  retention can no longer delete the backup it has just saved.
- Ctrl-C during a backup removes the partial `.part` archive.
- `backup prune --dry-run` ends with "nothing was deleted" instead of "Prune done".
- `init` creates the data directory given by `HOSTPILOT_DATA_DIR` or `DATA_DIR` in an
  existing `hostpilot.conf` instead of the default one.
- The Windows login hint names the real menu entry
  (Help & settings > Set Windows password for this session).
- CI runs the Windows bootstrap tests with the runner's `pwsh` (they used to be skipped).

### Added
- The interactive menu offers the Windows password (memory only, once per session) when
  Windows hosts are selected, no password is set and `sshpass` is installed.
- Live per-host progress lines on the terminal while hosts run (`[2/5] web01 OK (3.2s)`).
- Interrupted runs (Ctrl-C) are recorded in the run log and audit log (`result=interrupted`).
- Hints for SSH failures (exit 255): login refused, changed host key, or no SSH server,
  with the `ssh -v` command to debug; unreachable hosts say whether the connection was
  refused, timed out or the name did not resolve.
- `history` prints an aligned table; `history --raw` prints the audit lines unchanged.
- Target typos get a suggestion (`-t lab` -> "did you mean tag:lab?").

### Changed
- `--quiet` is meant for cron: hosts that succeeded print nothing; only failed or
  unreachable hosts are shown, followed by the one-line summary.
- The interrupt message says that commands already started on the hosts may still run.
- The menu's host pickers size the address column to the longest address.
- Tables (status, dashboard, hosts list, backup list) size their columns to the content.
- Dry-run summaries say "N would run"; summary counts are colored only when non-zero.
- JSON errors carry the first meaningful error line instead of the last one.
- Messages use singular/plural ("1 host").
- Menu: add-host validates each field as it is entered; the tag picker shows the member
  hosts; lists and dialogs are sized to their content; the run confirmation says whether
  the command runs as root through sudo; result boxes show the log path on its own line;
  whiptail result boxes say how to leave them; "Help & settings" has its own hotkey (h).

## [1.0.0] - 2026-12-20

First public release: a complete rewrite of the original university project
(a `dialog` menu that managed Linux and Windows machines over SSH), keeping the same
features and making them reliable enough for day-to-day use.

### Added
- Scriptable command line interface next to the interactive menu: `status`, `monitor`,
  `logs`, `services`, `update`, `reboot`, `shutdown`, `run`, `backup`, `hosts`, `history`.
- Target expressions: `all`, `linux`, `windows`, `tag:NAME`, host names, addresses and
  comma-separated combinations.
- Parallel execution on many hosts (`PARALLEL`, `-j`) with per-host sections, a summary
  line and meaningful exit codes (0 ok, 1 failure, 2 usage error, 3 nothing reachable).
- `--json` output for `status`, `monitor`, `hosts list` and `backup list`.
- `--dry-run` for every remote action, `--yes` for automation; destructive actions ask for confirmation
  and refuse to run unattended without `--yes`.
- Health dashboard (`status --deep`): CPU, memory, worst disk, uptime, pending reboot and
  failed services for every host.
- Service management (list / status / start / stop / restart) on systemd, SysV and Windows.
- Real updates: apt, dnf, yum, zypper and pacman on Linux; PSWindowsUpdate or the built-in
  Windows Update Agent API on Windows. `--reboot` is opt-in.
- Backups with SHA-256 checksums, metadata, `gzip -t` verification, retention, `verify`,
  `prune`, `delete`, and restore to the original host, another host or a staging directory.
- Run logs per action and an audit log (`hostpilot history`).
- Per-host SSH user, port and tags; `hostpilot init`, `hosts add/remove/check`.
- `make install`, shellcheck and PowerShell syntax checks, unit tests and a Docker based
  integration lab, GitHub Actions CI.

### Fixed (compared to the original project)
- No more hard-coded Windows password: SSH keys by default, optional password through
  `sshpass -e` from an environment variable or a private `secrets` file.
- Host lookups are exact (192.168.56.1 no longer matches .10 or .100).
- Works from any directory and through a symlink.
- Reachability uses a TCP check of the SSH port in parallel instead of slow sequential
  ICMP pings that Windows blocks by default.
- Host key checking is no longer disabled (`accept-new` by default).
- Linux "update" now really upgrades packages and reports failures and pending reboots.
- Windows scripts run through an `-EncodedCommand` bootstrap: `param()` blocks, quotes in
  custom commands and long scripts work, and exit codes are propagated.
- Linux backups no longer depend on a fixed `ubuntu-vg/ubuntu-lv` layout: LVM snapshot when
  possible, plain tar otherwise, streamed over SSH without temporary files.
- Windows backups use the configured paths and always remove their temporary archive.
- Restores report the real result instead of always printing success.
- CPU usage is measured from `/proc/stat`; memory shows *available* memory.
