<#
  hostpilot remote agent - recent event log entries (Windows, PowerShell 5.1+)

  Usage:   logs.ps1 [-Lines N] [-ErrorsOnly]
    -Lines N      number of entries to show (default 100, max 10000), newest first,
                  merged from the System and Application logs
    -ErrorsOnly   only Critical (1) and Error (2) entries
  Each entry is printed on one line:
    2024-05-01 12:00:00 [Error] System/Service Control Manager (7000): message...
#>
param(
    [int]$Lines = 100,
    [switch]$ErrorsOnly
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
try { [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false) } catch { $null = $_ }
try { [System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::InvariantCulture } catch { $null = $_ }

$LevelNames = @{ 0 = 'Info'; 1 = 'Critical'; 2 = 'Error'; 3 = 'Warning'; 4 = 'Info'; 5 = 'Verbose' }
$MaxMessage = 400

try {
    if ($Lines -lt 1) { throw "invalid line count: $Lines" }
    if ($Lines -gt 10000) { $Lines = 10000 }

    $events = @()
    foreach ($log in @('System', 'Application')) {
        $filter = @{ LogName = $log }
        if ($ErrorsOnly) { $filter['Level'] = @(1, 2) }
        try {
            $events += @(Get-WinEvent -FilterHashtable $filter -MaxEvents $Lines -ErrorAction Stop)
        } catch {
            # "No events were found that match the specified selection criteria" is not an error.
            if ($_.FullyQualifiedErrorId -notmatch 'NoMatchingEventsFound') { throw }
        }
    }

    $label = 'System + Application event logs'
    if ($ErrorsOnly) { $label += ', errors only' }
    Write-Output ('Source: {0} (last {1} entries)' -f $label, $Lines)
    Write-Output '----'

    if ($events.Count -eq 0) {
        Write-Output 'No matching events.'
        exit 0
    }

    $events | Sort-Object -Property TimeCreated -Descending | Select-Object -First $Lines | ForEach-Object {
        $lvl = 'Info'
        if ($null -ne $_.Level -and $LevelNames.ContainsKey([int]$_.Level)) { $lvl = $LevelNames[[int]$_.Level] }
        $msg = $null
        try { $msg = $_.Message } catch { $null = $_ }
        if ([string]::IsNullOrEmpty($msg)) { $msg = '(no message text; provider resources not available)' }
        $msg = ($msg -replace '\s+', ' ').Trim()
        if ($msg.Length -gt $MaxMessage) { $msg = $msg.Substring(0, $MaxMessage) + '...' }
        Write-Output ('{0} [{1}] {2}/{3} ({4}): {5}' -f $_.TimeCreated.ToString('yyyy-MM-dd HH:mm:ss'), $lvl, $_.LogName, $_.ProviderName, $_.Id, $msg)
    }
    exit 0
} catch {
    [Console]::Error.WriteLine('logs.ps1: ' + $_.Exception.Message)
    exit 1
}
