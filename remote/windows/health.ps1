<#
  hostpilot remote agent - one-shot health summary (Windows, PowerShell 5.1+)

  Usage:   health.ps1 [-Json]
  Output:  aligned "Key: value" lines, or one JSON object with -Json (same keys as Linux):
           {"hostname":..,"os":..,"status":"ok|warning","warnings":[..],"cpu_percent":..,
            "mem_percent":..,"disk_percent":..,"disk_mount":..,"load_1":null,"uptime_seconds":..,
            "uptime":..,"reboot_required":true|false,"reboot_reason":..,
            "failed_services":N,"failed_units":[..]}
  Pending reboot: CBS RebootPending, WindowsUpdate RebootRequired, PendingFileRenameOperations.
  Failed services: automatic-start services that are not running. Ignored: trigger-start
  services (they legitimately stop when idle) and services that stopped cleanly with exit
  code 0 (e.g. delayed-start updaters such as sppsvc, MapsBroker, edgeupdate, gupdate).
#>
param([switch]$Json)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
try { [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false) } catch { $null = $_ }
try { [System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::InvariantCulture } catch { $null = $_ }
# Windows PowerShell 5.1 would serialize some arrays as {"value":[..],"Count":n}
try { Remove-TypeData -TypeName System.Array -ErrorAction Stop } catch { $null = $_ }

$WarnCpu = 90
$WarnMem = 90
$WarnDisk = 90

function Write-KV { param([string]$Key, $Value) Write-Output ('{0,-16} {1}' -f ($Key + ':'), $Value) }
function Format-Uptime {
    param([TimeSpan]$Span)
    if ($Span.Days -gt 0) { return ('{0}d {1}h {2}m' -f $Span.Days, $Span.Hours, $Span.Minutes) }
    if ($Span.Hours -gt 0) { return ('{0}h {1}m' -f $Span.Hours, $Span.Minutes) }
    return ('{0}m' -f $Span.Minutes)
}

function Get-CpuUsage {
    try {
        $a = @(Get-CimInstance -ClassName Win32_PerfRawData_PerfOS_Processor | Where-Object { $_.Name -ne '_Total' })
        Start-Sleep -Seconds 1
        $b = @(Get-CimInstance -ClassName Win32_PerfRawData_PerfOS_Processor | Where-Object { $_.Name -ne '_Total' })
        $dt = [double]$b[0].Timestamp_Sys100NS - [double]$a[0].Timestamp_Sys100NS
        if ($dt -le 0) { return 0.0 }
        $idle = 0.0
        $n = 0
        foreach ($cpu in $b) {
            $prev = $a | Where-Object { $_.Name -eq $cpu.Name } | Select-Object -First 1
            if ($null -eq $prev) { continue }
            $idle += [double]$cpu.PercentProcessorTime - [double]$prev.PercentProcessorTime
            $n++
        }
        if ($n -eq 0) { throw 'no samples' }
        $u = 100.0 * (1.0 - ($idle / ($dt * $n)))
        if ($u -lt 0) { $u = 0.0 }
        if ($u -gt 100) { $u = 100.0 }
        return $u
    } catch {
        return [double](Get-CimInstance -ClassName Win32_Processor | Measure-Object -Property LoadPercentage -Average).Average
    }
}

try {
    $os = Get-CimInstance -ClassName Win32_OperatingSystem

    $cpu = [math]::Round((Get-CpuUsage), 1)

    $mem = 0.0
    if ([double]$os.TotalVisibleMemorySize -gt 0) {
        $mem = [math]::Round(100.0 * (1.0 - [double]$os.FreePhysicalMemory / [double]$os.TotalVisibleMemorySize), 1)
    }

    $disk = 0.0
    $diskMount = 'C:'
    foreach ($d in @(Get-CimInstance -ClassName Win32_LogicalDisk -Filter 'DriveType=3')) {
        if ([double]$d.Size -le 0) { continue }
        $p = [math]::Round(100.0 * ([double]$d.Size - [double]$d.FreeSpace) / [double]$d.Size, 1)
        if ($p -gt $disk) { $disk = $p; $diskMount = [string]$d.DeviceID }
    }

    $span = (Get-Date) - $os.LastBootUpTime

    # --- pending reboot ---
    $reasons = @()
    if (Test-Path -Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') {
        $reasons += 'Component Based Servicing'
    }
    if (Test-Path -Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired') {
        $reasons += 'Windows Update'
    }
    try {
        $pfro = (Get-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager' -Name PendingFileRenameOperations -ErrorAction Stop).PendingFileRenameOperations
        if ($pfro) { $reasons += 'pending file rename operations' }
    } catch { $null = $_ }
    $reboot = ($reasons.Count -gt 0)

    # --- failed services ---
    $failedUnits = @()
    foreach ($s in @(Get-CimInstance -ClassName Win32_Service -Filter "StartMode='Auto' AND State<>'Running'")) {
        if (Test-Path -Path ('HKLM:\SYSTEM\CurrentControlSet\Services\{0}\TriggerInfo' -f $s.Name)) { continue }
        if ($s.ExitCode -eq 0) { continue }   # stopped normally, not a failure
        $failedUnits += [string]$s.Name
    }

    $warnings = @()
    if ($cpu -ge $WarnCpu) { $warnings += ('cpu {0}%' -f $cpu) }
    if ($mem -ge $WarnMem) { $warnings += ('memory {0}%' -f $mem) }
    if ($disk -ge $WarnDisk) { $warnings += ('disk {0}% on {1}' -f $disk, $diskMount) }
    if ($reboot) { $warnings += 'reboot required' }
    if ($failedUnits.Count -gt 0) { $warnings += ('{0} failed service(s)' -f $failedUnits.Count) }
    $status = 'ok'
    if ($warnings.Count -gt 0) { $status = 'warning' }

    $info = [ordered]@{
        hostname        = [string]$env:COMPUTERNAME
        os              = ([string]$os.Caption).Trim()
        status          = $status
        warnings        = @($warnings)
        cpu_percent     = $cpu
        mem_percent     = $mem
        disk_percent    = $disk
        disk_mount      = $diskMount
        load_1          = $null
        uptime_seconds  = [long][math]::Floor($span.TotalSeconds)
        uptime          = (Format-Uptime $span)
        reboot_required = $reboot
        reboot_reason   = ($reasons -join ', ')
        failed_services = $failedUnits.Count
        failed_units    = @($failedUnits)
    }

    if ($Json) {
        ConvertTo-Json -InputObject $info -Compress -Depth 5
    } else {
        Write-KV 'Hostname' $info.hostname
        Write-KV 'OS' $info.os
        if ($status -eq 'ok') { Write-KV 'Status' 'OK' } else { Write-KV 'Status' ('WARNING ({0})' -f ($warnings -join ', ')) }
        Write-KV 'CPU' ('{0}%' -f $cpu)
        Write-KV 'Memory' ('{0}%' -f $mem)
        Write-KV 'Disk (worst)' ('{0}% on {1}' -f $disk, $diskMount)
        Write-KV 'Uptime' $info.uptime
        if ($reboot) { Write-KV 'Reboot required' ('yes - {0}' -f $info.reboot_reason) } else { Write-KV 'Reboot required' 'no' }
        if ($failedUnits.Count -gt 0) {
            Write-KV 'Failed services' ('{0} ({1})' -f $failedUnits.Count, ($failedUnits -join ' '))
        } else {
            Write-KV 'Failed services' '0'
        }
    }
    exit 0
} catch {
    [Console]::Error.WriteLine('health.ps1: ' + $_.Exception.Message)
    exit 1
}
