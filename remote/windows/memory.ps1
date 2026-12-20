<#
  hostpilot remote agent - memory usage (Windows, PowerShell 5.1+)

  Usage:   memory.ps1 [-Json]
  Output:  aligned "Key: value" lines, or one JSON object with -Json:
           {"total_mb":..,"used_mb":..,"available_mb":..,"used_percent":..,
            "swap_total_mb":..,"swap_used_mb":..,"swap_used_percent":..}
  "available" is Win32_OperatingSystem.FreePhysicalMemory (free + standby list, i.e.
  what Task Manager calls "Available"). swap_* describe the page file(s).
#>
param([switch]$Json)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
try { [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false) } catch { $null = $_ }
try { [System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::InvariantCulture } catch { $null = $_ }

function Write-KV { param([string]$Key, $Value) Write-Output ('{0,-16} {1}' -f ($Key + ':'), $Value) }
function Format-MB {
    param([double]$MB)
    if ($MB -ge 1024) { return ('{0:N1} GB' -f ($MB / 1024)) }
    return ('{0:N0} MB' -f $MB)
}

try {
    $os = Get-CimInstance -ClassName Win32_OperatingSystem
    $totalMB = [math]::Floor([double]$os.TotalVisibleMemorySize / 1024)
    $availMB = [math]::Floor([double]$os.FreePhysicalMemory / 1024)
    $usedMB = $totalMB - $availMB
    $usedPct = 0.0
    if ($totalMB -gt 0) { $usedPct = [math]::Round(100.0 * $usedMB / $totalMB, 1) }

    $swapTotal = 0
    $swapUsed = 0
    foreach ($pf in @(Get-CimInstance -ClassName Win32_PageFileUsage -ErrorAction SilentlyContinue)) {
        $swapTotal += [int]$pf.AllocatedBaseSize
        $swapUsed += [int]$pf.CurrentUsage
    }
    $swapPct = 0.0
    if ($swapTotal -gt 0) { $swapPct = [math]::Round(100.0 * $swapUsed / $swapTotal, 1) }

    if ($Json) {
        [ordered]@{
            total_mb          = [long]$totalMB
            used_mb           = [long]$usedMB
            available_mb      = [long]$availMB
            used_percent      = $usedPct
            swap_total_mb     = [long]$swapTotal
            swap_used_mb      = [long]$swapUsed
            swap_used_percent = $swapPct
        } | ConvertTo-Json -Compress -Depth 5
    } else {
        Write-KV 'Total' (Format-MB $totalMB)
        Write-KV 'Used' ('{0} ({1}%)' -f (Format-MB $usedMB), $usedPct)
        Write-KV 'Available' (Format-MB $availMB)
        if ($swapTotal -gt 0) {
            Write-KV 'Page file total' (Format-MB $swapTotal)
            Write-KV 'Page file used' ('{0} ({1}%)' -f (Format-MB $swapUsed), $swapPct)
        } else {
            Write-KV 'Page file' 'none'
        }
    }
    exit 0
} catch {
    [Console]::Error.WriteLine('memory.ps1: ' + $_.Exception.Message)
    exit 1
}
