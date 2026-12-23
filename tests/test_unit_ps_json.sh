#!/usr/bin/env bash
# shellcheck disable=SC2016  # PowerShell code and python expressions in single quotes
# Unit tests: the -Json modes of the Windows remote scripts (logs, services, update), run by
# PowerShell with the Windows cmdlets mocked (Get-WinEvent, Get-CimInstance, Get-Service,
# PSWindowsUpdate). Uses pwsh when installed (GitHub runners have it), else the
# mcr.microsoft.com/powershell docker image when it is already pulled; skipped otherwise.
# This checks the logic and the JSON shape; it cannot prove Windows PowerShell 5.1 quirks.
# shellcheck source=tests/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

PWSH_IMAGE="${PWSH_IMAGE:-mcr.microsoft.com/powershell:latest}"

# The driver: defines the mocks for one scenario, runs the script, prints its output and
# RC=<exit code of the script>.
DRIVER='param([string]$Scenario)
$ErrorActionPreference = "Stop"
$dir = Split-Path -Parent $MyInvocation.MyCommand.Path
function New-FakeEvent($t, $lvl, $log, $prov, $id, $msg) {
    [pscustomobject]@{ TimeCreated = [datetime]::SpecifyKind([datetime]$t, "Utc"); Level = $lvl; LogName = $log; ProviderName = $prov; Id = $id; Message = $msg }
}
function global:Get-WinEvent {
    param($FilterHashtable, $MaxEvents, $ErrorAction)
    $ev = @()
    if ($FilterHashtable.LogName -eq "System") {
        $ev = @(
            (New-FakeEvent "2026-12-23 10:00:00" 2 "System" "Service Control Manager" 7000 "The `"x`" service`r`nfailed to start"),
            (New-FakeEvent "2026-12-23 09:00:00" 4 "System" "Kernel-General" 1 "boot"),
            (New-FakeEvent "2026-12-23 08:00:00" 1 "System" "Kernel-Power" 41 "old crash"))
    } else {
        $ev = @((New-FakeEvent "2026-12-23 09:30:00" 3 "Application" "App" 5 "warn \ back\slash"))
    }
    if ($FilterHashtable.ContainsKey("Level")) { $ev = @($ev | Where-Object { $FilterHashtable.Level -contains $_.Level }) }
    if ($Scenario -eq "logs-none") { $ev = @() }
    $ev | Select-Object -First $MaxEvents
}
function global:Get-CimInstance {
    param($ClassName, $Filter)
    $all = @(
        [pscustomobject]@{ Name = "Spooler"; DisplayName = "Print Spooler"; State = "Running"; StartMode = "Auto"; ExitCode = 0; StartName = "LocalSystem"; ProcessId = 10; PathName = "spoolsv.exe" },
        [pscustomobject]@{ Name = "BadSvc"; DisplayName = "Bad `"quoted`" service"; State = "Stopped"; StartMode = "Auto"; ExitCode = 1067; StartName = "LocalSystem"; ProcessId = 0; PathName = "bad.exe" },
        [pscustomobject]@{ Name = "Updater"; DisplayName = "Delayed updater"; State = "Stopped"; StartMode = "Auto"; ExitCode = 0; StartName = "LocalSystem"; ProcessId = 0; PathName = "u.exe" },
        [pscustomobject]@{ Name = "Manual1"; DisplayName = "Manual one"; State = "Stopped"; StartMode = "Manual"; ExitCode = 0; StartName = "LocalSystem"; ProcessId = 0; PathName = "m.exe" })
    if ($Filter) { $all | Where-Object { $Filter -eq ("Name={1}{0}{1}" -f $_.Name, [char]39) } } else { $all }
}
function global:Get-Service {
    param([string]$Name, [string]$DisplayName, $ErrorAction)
    if ($Name -eq "Spooler" -or $DisplayName -eq "Print Spooler") {
        [pscustomobject]@{ Name = "Spooler"; DisplayName = "Print Spooler"; Status = "Running"; ServicesDependedOn = @() }
    } elseif ($Name -eq "Manual1") {
        [pscustomobject]@{ Name = "Manual1"; DisplayName = "Manual one"; Status = "Stopped"; ServicesDependedOn = @() }
    }
}
function global:Get-Module { param([switch]$ListAvailable, $Name) [pscustomobject]@{ Name = "PSWindowsUpdate" } }
function global:Import-Module { param($Name) }
function global:Get-WindowsUpdate {
    param($ErrorAction)
    if ($Scenario -eq "update-none") { return }
    [pscustomobject]@{ KB = "KB5034441"; MsrcSeverity = "Important"; Title = "2026-12 Cumulative Update `"x`"" }
    [pscustomobject]@{ KB = "KB890830"; MsrcSeverity = ""; Title = "Malicious Software Removal Tool" }
}
switch ($Scenario) {
    "logs"         { & "$dir/logs.ps1" -Lines 3 -Json }
    "logs-errors"  { & "$dir/logs.ps1" -Lines 10 -ErrorsOnly -Json }
    "logs-none"    { & "$dir/logs.ps1" -Lines 10 -Json }
    "logs-text"    { & "$dir/logs.ps1" -Lines 2 }
    "svc-list"     { & "$dir/services.ps1" -Action list -Json }
    "svc-status"   { & "$dir/services.ps1" -Action status -Name "Print Spooler" -Json }
    "svc-manual"   { & "$dir/services.ps1" -Action status -Name Manual1 -Json }
    "svc-missing"  { & "$dir/services.ps1" -Action status -Name Nope -Json }
    "update"       { & "$dir/update.ps1" -Mode check -Json }
    "update-none"  { & "$dir/update.ps1" -Mode check -Json }
    "update-apply" { & "$dir/update.ps1" -Mode apply -Json }
}
"RC=$LASTEXITCODE"
'

SCENARIOS=(logs logs-errors logs-none logs-text svc-list svc-status svc-manual svc-missing update update-none update-apply)

# Runs every scenario once (one container at most) and caches "=== NAME" sections.
PS_RESULTS=''
ps_run_all() {
    local d runner
    d="$(new_tmp)"
    cp "$REPO_DIR"/remote/windows/*.ps1 "$d/"
    printf '%s' "$DRIVER" >"$d/driver.ps1"
    runner='for s in '"${SCENARIOS[*]}"'; do echo "=== $s"; pwsh -NoProfile -NonInteractive -File "$1/driver.ps1" "$s" 2>&1; done'
    if command -v pwsh >/dev/null 2>&1; then
        PS_RESULTS="$(bash -c "$runner" _ "$d" | tr -d '\r')"
    elif command -v docker >/dev/null 2>&1 && docker image inspect "$PWSH_IMAGE" >/dev/null 2>&1; then
        PS_RESULTS="$(tar -cf - -C "$d" . | docker run --rm -i "$PWSH_IMAGE" bash -c 'mkdir -p /w && tar -xf - -C /w && '"$runner" _ /w | tr -d '\r')"
    else
        return 1
    fi
}

# ps_out NAME : output of scenario NAME (without the RC line); ps_rc NAME : its exit code.
_ps_section() { awk -v n="=== $1" '$0 == n { p = 1; next } /^=== / { p = 0 } p' <<<"$PS_RESULTS"; }
ps_out() { _ps_section "$1" | grep -v '^RC='; }
ps_rc() { _ps_section "$1" | sed -n 's/^RC=//p' | tail -n 1; }

# One test function drives everything so PowerShell starts once per scenario, not per test.
test_windows_scripts_json_with_mocks() {
    ps_run_all || skip "no pwsh and no $PWSH_IMAGE image (install PowerShell or docker pull it)"
    local out

    out="$(ps_out logs)"
    assert_eq 0 "$(ps_rc logs)" "logs.ps1 -Json exit code"
    assert_json "$out" "logs.ps1 -Json" && {
        assert_json_true "$out" 'd["source"] == "System + Application event logs" and d["levels"] == "priority" and d["errors_only"] is False'
        assert_json_true "$out" '[e["time"] for e in d["entries"]] == ["2026-12-23T09:00:00Z", "2026-12-23T09:30:00Z", "2026-12-23T10:00:00Z"]' "3 newest, oldest first, UTC"
        assert_json_true "$out" 'd["entries"][2] == {"time": "2026-12-23T10:00:00Z", "level": "error", "unit": "System/Service Control Manager", "message": "The \"x\" service failed to start", "id": 7000, "log": "System"}'
        assert_json_true "$out" 'd["entries"][1]["level"] == "warning" and d["entries"][1]["message"] == "warn \\ back\\slash" and d["entries"][0]["level"] == "info"'
    }
    out="$(ps_out logs-errors)"
    assert_json "$out" "logs.ps1 -ErrorsOnly -Json" && {
        assert_json_true "$out" 'd["errors_only"] is True and [e["level"] for e in d["entries"]] == ["critical", "error"]'
    }
    out="$(ps_out logs-none)"
    assert_json "$out" "logs.ps1 -Json without events" && assert_json_true "$out" 'd["entries"] == []' "no events: an empty list, not null"
    out="$(ps_out logs-text)"
    assert_contains "$out" "Source: System + Application event logs (last 2 entries)" "text mode unchanged"
    assert_contains "$out" "[Error] System/Service Control Manager (7000)"

    out="$(ps_out svc-list)"
    assert_eq 0 "$(ps_rc svc-list)" "services.ps1 list -Json exit code"
    assert_json "$out" "services.ps1 -Action list -Json" && {
        assert_json_true "$out" 'd["manager"] == "scm" and d["running"] == 1 and d["failed"] == 1'
        assert_json_true "$out" 'd["services"] == [{"name": "BadSvc", "state": "failed", "description": "Bad \"quoted\" service"}, {"name": "Spooler", "state": "running", "description": "Print Spooler"}]' \
            "failed (auto, exit code != 0) then running; clean stops are not failures"
    }
    out="$(ps_out svc-status)"
    assert_json "$out" "services.ps1 -Action status -Json" && {
        assert_json_true "$out" 'd == {"name": "Spooler", "active": "active", "enabled": "enabled", "description": "Print Spooler", "status": "Running", "start_mode": "Auto", "manager": "scm"}'
    }
    out="$(ps_out svc-manual)"
    assert_json "$out" && assert_json_true "$out" 'd["active"] == "inactive" and d["enabled"] == "manual"'
    out="$(ps_out svc-missing)"
    assert_eq 1 "$(ps_rc svc-missing)" "unknown service exit code"
    assert_contains "$out" "service not found: Nope"

    out="$(ps_out update)"
    assert_eq 0 "$(ps_rc update)" "update.ps1 check -Json exit code"
    assert_json "$out" "update.ps1 -Mode check -Json" && {
        assert_json_true "$out" 'd["manager"] == "PSWindowsUpdate module" and d["pending"] == 2 and d["security"] == 1 and d["security_known"] is True'
        # reboot_required is real on a Windows runner (COM / registry are not mocked)
        assert_json_true "$out" 'isinstance(d["reboot_required"], bool) and d["warnings"] == [] and d["held_back"] == 0'
        assert_json_true "$out" 'd["packages"][0] == {"name": "2026-12 Cumulative Update \"x\"", "current": "", "available": "KB5034441", "security": True, "kb": "KB5034441", "severity": "Important"}'
        assert_json_true "$out" 'd["packages"][1]["security"] is False'
    }
    out="$(ps_out update-none)"
    assert_json "$out" && assert_json_true "$out" 'd["pending"] == 0 and d["packages"] == []'
    out="$(ps_out update-apply)"
    assert_eq 1 "$(ps_rc update-apply)"
    assert_contains "$out" "-Json is only supported with -Mode check"
}

# Regression (review 2): values embedded in PowerShell '...' strings (run argv, restore
# destination) must survive verbatim, including the typographic quotes ‘ ’ ‚ ‛ that
# PowerShell also treats as string delimiters. Each value is quoted by hostpilot's _ps_quote,
# evaluated by PowerShell, and compared as base64 of its UTF-8 bytes.
test_ps_quoting_round_trips() {
    local d runner out got want i=0 v
    local -a values=("plain" "it's" "x’;Write-Output PWNED;’" "‘a‛b‚c’" "'’‘'" '$(Write-Output PWNED) `n $env:PATH' 'C:\Temp\x [1]*?' "tab	end" "ñ日本")
    d="$(new_tmp)"
    : >"$d/q.ps1"
    for v in "${values[@]}"; do
        printf '[Console]::Out.WriteLine([Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(%s)))\n' \
            "$(NO_COLOR=1 HOSTPILOT_SOURCE_ONLY=1 bash -c 'source "$1" && _ps_quote "$2"' _ "$HOSTPILOT" "$v")" >>"$d/q.ps1"
    done
    # Review 3 (B2): the restore's New-Item must be valid PowerShell (New-Item has no -LiteralPath)
    # and must create a folder whose name has wildcard characters literally.
    # shellcheck disable=SC2016
    printf '%s\n' '$q = Join-Path $PSScriptRoot "dest [1] x"' \
        "$(grep -o "New-Item -ItemType Directory -Force -Path '\$q'" "$REPO_DIR/lib/backup.sh" | sed "s/'\\\$q'/\$q/")|Out-Null" \
        '[Console]::Out.WriteLine("NEWITEM:" + (Test-Path -LiteralPath $q -PathType Container))' >>"$d/q.ps1"
    # PowerShell 5.1 reads a BOM-less script as ANSI: the real bootstrap sends UTF-16
    # (-EncodedCommand); pwsh 7 reads UTF-8, which is what this test runs.
    runner='pwsh -NoProfile -NonInteractive -File "$1/q.ps1" 2>&1'
    if command -v pwsh >/dev/null 2>&1; then
        out="$(bash -c "$runner" _ "$d" | tr -d '\r')"
    elif command -v docker >/dev/null 2>&1 && docker image inspect "$PWSH_IMAGE" >/dev/null 2>&1; then
        out="$(tar -cf - -C "$d" . | docker run --rm -i "$PWSH_IMAGE" bash -c 'mkdir -p /w && tar -xf - -C /w && '"$runner" _ /w | tr -d '\r')"
    else
        skip "no pwsh and no $PWSH_IMAGE image"
    fi
    assert_not_contains "$out" "PWNED" "a value escaped its quotes"
    assert_eq "NEWITEM:True" "$(tail -n 1 <<<"$out")" "restore's New-Item creates a wildcard-named folder"
    out="$(sed '$d' <<<"$out")"
    while IFS= read -r got; do
        want=$(printf '%s' "${values[i]}" | base64 | tr -d '\n')
        assert_eq "$want" "$got" "value $i (${values[i]}) round-trips"
        i=$((i + 1))
    done <<<"$out"
    assert_eq "${#values[@]}" "$i" "one line per value"
}

run_tests
