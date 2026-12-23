<#
  hostpilot remote agent - service management (Windows, PowerShell 5.1+)

  Usage:   services.ps1 -Action list [-Json]
           services.ps1 -Action status -Name NAME [-Json]
           services.ps1 -Action start|stop|restart -Name NAME
  NAME is the service name (e.g. "Spooler") or its display name ("Print Spooler").
  list shows running services and automatic services that are not running.
  start/stop/restart require an elevated (administrator) session.
  -Json prints one JSON object on one line (same keys as services.sh --json):
    list:   {"manager":"scm","running":N,"failed":N,
             "services":[{"name":"Spooler","state":"running|failed","description":"Print Spooler"}]}
            (running services, and automatic services that stopped with an error as "failed")
    status: {"name":"Spooler","active":"active|inactive|<status>","enabled":"enabled|manual|disabled|unknown",
             "description":"Print Spooler","status":"Running","start_mode":"Auto","manager":"scm"}
  Exit codes: 0 ok, 1 failure / unknown service.
#>
param(
    [string]$Action = 'list',
    [string]$Name = '',
    [switch]$Json
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
try { [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false) } catch { $null = $_ }
try { [System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::InvariantCulture } catch { $null = $_ }

function Write-KV { param([string]$Key, $Value) Write-Output ('{0,-12} {1}' -f ($Key + ':'), $Value) }
function Exit-WithError {
    param([string]$Message)
    [Console]::Error.WriteLine('services.ps1: ' + $Message)
    exit 1
}

function Find-Service {
    param([string]$ServiceName)
    $svc = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
    if (-not $svc) { $svc = Get-Service -DisplayName $ServiceName -ErrorAction SilentlyContinue }
    return @($svc)
}

function Test-Admin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    return (New-Object Security.Principal.WindowsPrincipal($id)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

$Action = $Action.ToLowerInvariant()
if (@('list', 'status', 'start', 'stop', 'restart') -notcontains $Action) {
    Exit-WithError ("unknown action '{0}' (expected list, status, start, stop or restart)" -f $Action)
}
if ($Action -ne 'list') {
    if ([string]::IsNullOrWhiteSpace($Name)) { Exit-WithError ("'{0}' needs -Name" -f $Action) }
    # Get-Service treats * ? [ ] as wildcards: never act on more than the named service.
    if ($Name -match '[\*\?\[\]]') { Exit-WithError ("invalid service name: {0}" -f $Name) }
}

try {
    if ($Action -eq 'list') {
        $all = @(Get-CimInstance -ClassName Win32_Service)
        $running = @($all | Where-Object { $_.State -eq 'Running' } | Sort-Object -Property Name)
        $stoppedAuto = @($all | Where-Object { $_.StartMode -eq 'Auto' -and $_.State -ne 'Running' } |
            Where-Object { -not (Test-Path -Path ('HKLM:\SYSTEM\CurrentControlSet\Services\{0}\TriggerInfo' -f $_.Name)) } |
            Where-Object { $_.ExitCode -ne 0 } |
            Sort-Object -Property Name)
        if ($Json) {
            $list = New-Object System.Collections.Generic.List[object]
            foreach ($s in $stoppedAuto) { $list.Add([ordered]@{ name = [string]$s.Name; state = 'failed'; description = [string]$s.DisplayName }) }
            foreach ($s in $running) { $list.Add([ordered]@{ name = [string]$s.Name; state = 'running'; description = [string]$s.DisplayName }) }
            $out = [ordered]@{ manager = 'scm'; running = $running.Count; failed = $stoppedAuto.Count; services = $list.ToArray() }
            ConvertTo-Json -InputObject $out -Compress -Depth 5
            exit 0
        }
        Write-KV 'Manager' 'Windows Service Control Manager'
        Write-KV 'Running' $running.Count
        Write-KV 'Failed' $stoppedAuto.Count
        if ($stoppedAuto.Count -gt 0) {
            Write-Output ''
            Write-Output 'AUTOMATIC SERVICES NOT RUNNING'
            foreach ($s in $stoppedAuto) { Write-Output ('  {0,-40} {1} (exit code {2})' -f $s.Name, $s.DisplayName, $s.ExitCode) }
        }
        Write-Output ''
        Write-Output 'RUNNING SERVICES'
        foreach ($s in $running) { Write-Output ('  {0,-40} {1}' -f $s.Name, $s.DisplayName) }
        exit 0
    }

    $found = Find-Service $Name
    if ($found.Count -eq 0) { Exit-WithError ("service not found: {0}" -f $Name) }
    if ($found.Count -gt 1) { Exit-WithError ("'{0}' matches more than one service" -f $Name) }
    $svc = $found[0]
    $realName = $svc.Name

    if ($Action -ne 'status') {
        if (-not (Test-Admin)) { Exit-WithError ("'{0}' requires an elevated administrator session" -f $Action) }
        switch ($Action) {
            'start'   { Start-Service -Name $realName }
            'stop'    { Stop-Service -Name $realName -Force }
            'restart' { Restart-Service -Name $realName -Force }
        }
        $target = 'Running'
        if ($Action -eq 'stop') { $target = 'Stopped' }
        try {
            $svc.WaitForStatus($target, (New-TimeSpan -Seconds 30))
        } catch {
            Exit-WithError ("{0} {1}: service did not reach state {2} within 30 seconds" -f $Action, $realName, $target)
        }
        $svc.Refresh()
        Write-KV 'Service' $realName
        Write-KV 'Action' ('{0}: ok' -f $Action)
        Write-KV 'Status' $svc.Status
        exit 0
    }

    $wmi = Get-CimInstance -ClassName Win32_Service -Filter ("Name='{0}'" -f ($realName -replace "'", "\'"))
    if ($Json) {
        $status = [string]$svc.Status
        $active = $status.ToLowerInvariant()
        if ($status -eq 'Running') { $active = 'active' } elseif ($status -eq 'Stopped') { $active = 'inactive' }
        $mode = ''
        if ($wmi) { $mode = [string]$wmi.StartMode }
        $enabled = 'unknown'
        switch ($mode) {
            'Auto'     { $enabled = 'enabled' }
            'Manual'   { $enabled = 'manual' }
            'Disabled' { $enabled = 'disabled' }
            'Boot'     { $enabled = 'enabled' }
            'System'   { $enabled = 'enabled' }
        }
        $out = [ordered]@{
            name        = [string]$realName
            active      = $active
            enabled     = $enabled
            description = [string]$svc.DisplayName
            status      = $status
            start_mode  = $mode
            manager     = 'scm'
        }
        ConvertTo-Json -InputObject $out -Compress -Depth 5
        exit 0
    }
    Write-KV 'Service' $realName
    Write-KV 'Display name' $svc.DisplayName
    Write-KV 'Status' $svc.Status
    if ($wmi) {
        Write-KV 'Start mode' $wmi.StartMode
        Write-KV 'Account' $wmi.StartName
        Write-KV 'PID' $wmi.ProcessId
        Write-KV 'Exit code' $wmi.ExitCode
        Write-KV 'Binary' $wmi.PathName
    }
    $deps = @($svc.ServicesDependedOn | ForEach-Object { $_.Name })
    if ($deps.Count -gt 0) { Write-KV 'Depends on' ($deps -join ', ') }
    exit 0
} catch {
    Exit-WithError $_.Exception.Message
}
