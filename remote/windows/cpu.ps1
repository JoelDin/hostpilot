<#
  hostpilot remote agent - CPU usage (Windows, PowerShell 5.1+)

  Usage:   cpu.ps1 [-Json]
  Output:  aligned "Key: value" lines, or one JSON object with -Json:
           {"usage_percent":12.3,"load_1":null,"load_5":null,"load_15":null,"cores":4,"model":"..."}
  Usage is measured from two raw performance counter samples taken ~1 second apart
  (Win32_PerfRawData_PerfOS_Processor), which works on every display language
  (Get-Counter counter paths are localized and break on non-English systems).
#>
param([switch]$Json)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
try { [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false) } catch { $null = $_ }
try { [System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::InvariantCulture } catch { $null = $_ }

function Write-KV { param([string]$Key, $Value) Write-Output ('{0,-16} {1}' -f ($Key + ':'), $Value) }

function Get-CpuUsage {
    # Average of every logical processor: 100 * (1 - idle_delta / time_delta)
    $a = @(Get-CimInstance -ClassName Win32_PerfRawData_PerfOS_Processor | Where-Object { $_.Name -ne '_Total' })
    Start-Sleep -Seconds 1
    $b = @(Get-CimInstance -ClassName Win32_PerfRawData_PerfOS_Processor | Where-Object { $_.Name -ne '_Total' })
    if ($a.Count -eq 0 -or $b.Count -eq 0) { throw 'no processor performance data' }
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
    if ($n -eq 0) { throw 'no matching processor samples' }
    $usage = 100.0 * (1.0 - ($idle / ($dt * $n)))
    if ($usage -lt 0) { $usage = 0.0 }
    if ($usage -gt 100) { $usage = 100.0 }
    return $usage
}

try {
    try {
        $usage = Get-CpuUsage
    } catch {
        # Fallback: LoadPercentage is averaged by WMI over the last second.
        $usage = [double](Get-CimInstance -ClassName Win32_Processor | Measure-Object -Property LoadPercentage -Average).Average
    }
    $usage = [math]::Round($usage, 1)

    $cs = Get-CimInstance -ClassName Win32_ComputerSystem
    $cores = [int]$cs.NumberOfLogicalProcessors
    $proc = Get-CimInstance -ClassName Win32_Processor | Select-Object -First 1
    $model = 'unknown'
    if ($proc -and $proc.Name) { $model = ($proc.Name -replace '\s+', ' ').Trim() }

    if ($Json) {
        [ordered]@{
            usage_percent = $usage
            load_1        = $null
            load_5        = $null
            load_15       = $null
            cores         = $cores
            model         = $model
        } | ConvertTo-Json -Compress -Depth 5
    } else {
        Write-KV 'CPU usage' ('{0}%' -f $usage)
        Write-KV 'Cores' $cores
        Write-KV 'Model' $model
    }
    exit 0
} catch {
    [Console]::Error.WriteLine('cpu.ps1: ' + $_.Exception.Message)
    exit 1
}
