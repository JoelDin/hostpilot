<#
  hostpilot remote agent - Windows Update (Windows, PowerShell 5.1+)

  Usage:   update.ps1 -Mode check [-Json] | -Mode apply
    check  search for applicable software updates and list them (installs nothing)
           -Json: one JSON object on one line (same keys as update.sh check --json):
           {"manager":"Windows Update Agent API","pending":N,"security":N,"security_known":true,
            "held_back":0,"reboot_required":false,"reboot_reason":"","warnings":[],
            "packages":[{"name":"<update title>","current":"","available":"KB5034441","security":true,
                         "kb":"KB5034441","severity":"Important"}]}
    apply  download and install every applicable update; NEVER reboots
  Uses the PSWindowsUpdate module when it is installed, otherwise the built-in Windows
  Update Agent COM API (Microsoft.Update.Session), available on every Windows Server
  2016+/Windows 10+ without extra modules.
  The Windows Update API refuses to download/install from some remote (network logon)
  sessions with E_ACCESSDENIED; in that case the installation is re-run automatically
  as a one-shot scheduled task under the SYSTEM account and its output is relayed.
  Always reports whether a reboot is required.
  Exit codes: 0 ok, 1 failure.
#>
param([string]$Mode = '', [switch]$Json)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
try { [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false) } catch { $null = $_ }
try { [System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::InvariantCulture } catch { $null = $_ }

function Write-KV { param([string]$Key, $Value) Write-Output ('{0,-17} {1}' -f ($Key + ':'), $Value) }
function Exit-WithError {
    param([string]$Message)
    [Console]::Error.WriteLine('update.ps1: ' + $Message)
    exit 1
}

$Mode = $Mode.ToLowerInvariant()
if (@('check', 'apply') -notcontains $Mode) { Exit-WithError "expected -Mode check or -Mode apply" }
if ($Json -and $Mode -ne 'check') { Exit-WithError "-Json is only supported with -Mode check" }

# Install worker. Runs in-process or, as fallback, as a SYSTEM scheduled task.
# It writes progress lines to the pipeline and (optionally) to a log file and always ends
# with HOSTPILOT_WU_RESULT=<code> where code is: 0 nothing to do, 2 succeeded,
# 3 succeeded with errors, 4 failed, 5 aborted, 99 exception.
$WorkerCode = @'
param([string]$LogFile = '')
$ErrorActionPreference = 'Stop'
function Out-Line {
    param([string]$Text)
    Write-Output $Text
    if ($LogFile) { Add-Content -Path $LogFile -Value $Text -Encoding UTF8 }
}
$code = 99
try {
    $session = New-Object -ComObject Microsoft.Update.Session
    $session.ClientApplicationID = 'hostpilot'
    $searcher = $session.CreateUpdateSearcher()
    Out-Line 'Searching for applicable updates...'
    $result = $searcher.Search("IsInstalled=0 and Type='Software' and IsHidden=0")
    $toInstall = New-Object -ComObject Microsoft.Update.UpdateColl
    foreach ($u in $result.Updates) {
        if ($u.InstallationBehavior.CanRequestUserInput) {
            Out-Line ('  skipping (needs user input): {0}' -f $u.Title)
            continue
        }
        if (-not $u.EulaAccepted) { $u.AcceptEula() }
        [void]$toInstall.Add($u)
    }
    if ($toInstall.Count -eq 0) {
        Out-Line 'No updates to install.'
        $code = 0
    } else {
        Out-Line ('Downloading {0} update(s)...' -f $toInstall.Count)
        $downloader = $session.CreateUpdateDownloader()
        $downloader.Updates = $toInstall
        [void]$downloader.Download()
        $ready = New-Object -ComObject Microsoft.Update.UpdateColl
        foreach ($u in $toInstall) { if ($u.IsDownloaded) { [void]$ready.Add($u) } }
        if ($ready.Count -eq 0) { throw 'no update could be downloaded' }
        Out-Line ('Installing {0} update(s)...' -f $ready.Count)
        $installer = $session.CreateUpdateInstaller()
        $installer.Updates = $ready
        $res = $installer.Install()
        $names = @{ 0 = 'not started'; 1 = 'in progress'; 2 = 'succeeded'; 3 = 'succeeded with errors'; 4 = 'failed'; 5 = 'aborted' }
        for ($i = 0; $i -lt $ready.Count; $i++) {
            $r = $res.GetUpdateResult($i).ResultCode
            Out-Line ('  [{0}] {1}' -f $names[[int]$r], $ready.Item($i).Title)
        }
        Out-Line ('RebootRequired: {0}' -f $res.RebootRequired)
        $code = [int]$res.ResultCode
    }
} catch {
    Out-Line ('ERROR: {0} (0x{1:X8})' -f $_.Exception.Message, $_.Exception.HResult)
    $code = 99
}
Out-Line ('HOSTPILOT_WU_RESULT={0}' -f $code)
'@

function Test-RebootRequired {
    try {
        if ((New-Object -ComObject Microsoft.Update.SystemInfo).RebootRequired) { return $true }
    } catch { $null = $_ }
    if (Test-Path -Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired') { return $true }
    if (Test-Path -Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') { return $true }
    return $false
}

function Write-RebootLine {
    if (Test-RebootRequired) { Write-KV 'Reboot required' 'yes (hostpilot never reboots automatically)' }
    else { Write-KV 'Reboot required' 'no' }
}

function Test-Admin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    return (New-Object Security.Principal.WindowsPrincipal($id)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-ResultCode {
    param([string[]]$Lines)
    $code = 99
    foreach ($l in $Lines) { if ($l -match '^HOSTPILOT_WU_RESULT=(\d+)') { $code = [int]$Matches[1] } }
    return $code
}

# Runs the worker as SYSTEM through a temporary scheduled task; returns its output lines.
function Invoke-WorkerAsSystem {
    $id = [guid]::NewGuid().ToString('N')
    $dir = Join-Path $env:SystemRoot 'Temp'
    $script = Join-Path $dir ('hostpilot-wu-{0}.ps1' -f $id)
    $log = Join-Path $dir ('hostpilot-wu-{0}.log' -f $id)
    $taskName = 'hostpilot-wu-' + $id
    try {
        Set-Content -Path $script -Value $WorkerCode -Encoding UTF8
        $arg = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}" -LogFile "{1}"' -f $script, $log
        $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $arg
        $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
        $settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Hours 4) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
        [void](Register-ScheduledTask -TaskName $taskName -Action $action -Principal $principal -Settings $settings -Force)
        Start-ScheduledTask -TaskName $taskName
        $deadline = (Get-Date).AddHours(4)
        $done = $false
        while (-not $done -and (Get-Date) -lt $deadline) {
            Start-Sleep -Seconds 5
            if ((Test-Path -Path $log) -and (Select-String -Path $log -Pattern '^HOSTPILOT_WU_RESULT=' -Quiet)) { $done = $true; break }
            $state = (Get-ScheduledTask -TaskName $taskName).State
            if ($state -ne 'Running' -and $state -ne 'Queued') {
                Start-Sleep -Seconds 2
                $done = $true
            }
        }
        if (Test-Path -Path $log) { return @(Get-Content -Path $log) }
        return @('ERROR: the SYSTEM update task produced no output', 'HOSTPILOT_WU_RESULT=99')
    } finally {
        try { Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue } catch { $null = $_ }
        Remove-Item -Path $script, $log -Force -ErrorAction SilentlyContinue
    }
}

try {
    $hasPSWU = $null -ne (Get-Module -ListAvailable -Name PSWindowsUpdate | Select-Object -First 1)

    # ------------------------------------------------------------------ check
    if ($Mode -eq 'check') {
        $items = @()
        $source = ''
        if ($hasPSWU) {
            try {
                Import-Module PSWindowsUpdate
                $source = 'PSWindowsUpdate module'
                foreach ($u in @(Get-WindowsUpdate -ErrorAction Stop)) {
                    $kb = ''
                    if ($u.KB) { $kb = [string]$u.KB }
                    $items += [pscustomobject]@{ KB = $kb; Severity = [string]$u.MsrcSeverity; Title = [string]$u.Title }
                }
            } catch {
                $items = @()
                $source = ''
            }
        }
        if (-not $source) {
            $source = 'Windows Update Agent API'
            $session = New-Object -ComObject Microsoft.Update.Session
            $session.ClientApplicationID = 'hostpilot'
            $result = $session.CreateUpdateSearcher().Search("IsInstalled=0 and Type='Software' and IsHidden=0")
            foreach ($u in $result.Updates) {
                $kb = ''
                if ($u.KBArticleIDs.Count -gt 0) { $kb = 'KB' + $u.KBArticleIDs.Item(0) }
                $items += [pscustomobject]@{ KB = $kb; Severity = [string]$u.MsrcSeverity; Title = [string]$u.Title }
            }
        }
        $security = @($items | Where-Object { $_.Severity }).Count
        if ($Json) {
            $reboot = Test-RebootRequired
            $reason = ''
            if ($reboot) { $reason = 'Windows reports a pending reboot' }
            $pk = New-Object System.Collections.Generic.List[object]
            foreach ($i in $items) {
                $pk.Add([ordered]@{
                    name      = [string]$i.Title
                    current   = ''
                    available = [string]$i.KB
                    security  = [bool]$i.Severity
                    kb        = [string]$i.KB
                    severity  = [string]$i.Severity
                })
            }
            $out = [ordered]@{
                manager         = $source
                pending         = $items.Count
                security        = $security
                security_known  = $true
                held_back       = 0
                reboot_required = [bool]$reboot
                reboot_reason   = $reason
                warnings        = @()
                packages        = $pk.ToArray()
            }
            ConvertTo-Json -InputObject $out -Compress -Depth 5
            exit 0
        }
        Write-KV 'Update source' $source
        Write-KV 'Pending updates' $items.Count
        Write-KV 'Security updates' $security
        Write-RebootLine
        if ($items.Count -gt 0) {
            Write-Output ''
            foreach ($i in $items) {
                $sev = ''
                if ($i.Severity) { $sev = '[' + $i.Severity + '] ' }
                Write-Output ('  {0,-10} {1}{2}' -f $i.KB, $sev, $i.Title)
            }
        }
        exit 0
    }

    # ------------------------------------------------------------------ apply
    if (-not (Test-Admin)) { Exit-WithError "'apply' requires an elevated administrator session" }

    Write-Output 'Applying Windows updates (no automatic reboot)...'
    $code = 99
    if ($hasPSWU) {
        try {
            Import-Module PSWindowsUpdate
            Write-Output 'Using PSWindowsUpdate module'
            $results = @(Install-WindowsUpdate -AcceptAll -IgnoreReboot -Confirm:$false -ErrorAction Stop)
            $failed = 0
            foreach ($r in $results) {
                Write-Output ('  [{0}] {1} {2}' -f $r.Result, $r.KB, $r.Title)
                if ([string]$r.Result -match 'Fail') { $failed++ }
            }
            if ($results.Count -eq 0) { $code = 0 } elseif ($failed -gt 0) { $code = 3 } else { $code = 2 }
        } catch {
            Write-Output ('PSWindowsUpdate failed: {0}; falling back to the Windows Update Agent API' -f $_.Exception.Message)
        }
    }
    if ($code -eq 99) {
        $lines = @(& ([ScriptBlock]::Create($WorkerCode)))
        $code = Get-ResultCode $lines
        $denied = @($lines | Where-Object { $_ -match '0x80070005|E_ACCESSDENIED|Access is denied' }).Count -gt 0
        if ($code -eq 99 -and $denied) {
            foreach ($l in $lines) { if ($l -notmatch '^HOSTPILOT_WU_RESULT=') { Write-Output $l } }
            Write-Output 'Windows Update refused this remote session (access denied); retrying as a SYSTEM scheduled task...'
            $lines = Invoke-WorkerAsSystem
            $code = Get-ResultCode $lines
        }
        foreach ($l in $lines) { if ($l -notmatch '^HOSTPILOT_WU_RESULT=') { Write-Output $l } }
    }

    Write-Output ''
    $ok = ($code -eq 0 -or $code -eq 2)
    switch ($code) {
        0 { Write-KV 'Result' 'system is up to date' }
        2 { Write-KV 'Result' 'updates installed successfully' }
        3 { Write-KV 'Result' 'FAILED (some updates could not be installed)' }
        4 { Write-KV 'Result' 'FAILED (installation failed)' }
        5 { Write-KV 'Result' 'FAILED (installation aborted)' }
        default { Write-KV 'Result' 'FAILED (see errors above)' }
    }
    Write-RebootLine
    if ($ok) { exit 0 }
    exit 1
} catch {
    Exit-WithError $_.Exception.Message
}
