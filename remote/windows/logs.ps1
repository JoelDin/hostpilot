<#
  hostpilot remote agent - recent event log entries (Windows, PowerShell 5.1+)

  Usage:   logs.ps1 [-Lines N] [-ErrorsOnly] [-Json]
    -Lines N      number of entries to show (default 100, max 10000), newest first,
                  merged from the System and Application logs
    -ErrorsOnly   only Critical (1) and Error (2) entries
    -Json         one JSON object on one line (same keys as logs.sh --json), entries OLDEST
                  first, time in UTC:
                  {"source":"System + Application event logs","levels":"priority","errors_only":false,
                   "entries":[{"time":"2026-12-23T10:00:00Z","level":"error","unit":"System/Service Control Manager",
                               "message":"...","id":7000,"log":"System"}]}
                  level: critical, error, warning, info, debug (Verbose)
  Each entry is printed on one line:
    2024-05-01 12:00:00 [Error] System/Service Control Manager (7000): message...
#>
param(
    [int]$Lines = 100,
    [switch]$ErrorsOnly,
    [switch]$Json
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
try { [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false) } catch { $null = $_ }
try { [System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::InvariantCulture } catch { $null = $_ }

$LevelNames = @{ 0 = 'Info'; 1 = 'Critical'; 2 = 'Error'; 3 = 'Warning'; 4 = 'Info'; 5 = 'Verbose' }
$JsonLevels = @{ 0 = 'info'; 1 = 'critical'; 2 = 'error'; 3 = 'warning'; 4 = 'info'; 5 = 'debug' }
$MaxMessage = 400

function Get-EventText {
    param($Event)
    $msg = $null
    try { $msg = $Event.Message } catch { $null = $_ }
    if ([string]::IsNullOrEmpty($msg)) { $msg = '(no message text; provider resources not available)' }
    $msg = ($msg -replace '\s+', ' ').Trim()
    if ($msg.Length -gt $MaxMessage) { $msg = $msg.Substring(0, $MaxMessage) + '...' }
    return $msg
}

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

    if ($Json) {
        # List[object].ToArray(): a plain object[] (an array wrapped in a PSObject is
        # serialized as {"value":[..],"Count":N} by ConvertTo-Json on PowerShell 5.1)
        $entries = New-Object System.Collections.Generic.List[object]
        $newest = @($events | Sort-Object -Property TimeCreated -Descending | Select-Object -First $Lines)
        [array]::Reverse($newest)
        foreach ($e in $newest) {
            $lvl = 'info'
            if ($null -ne $e.Level -and $JsonLevels.ContainsKey([int]$e.Level)) { $lvl = $JsonLevels[[int]$e.Level] }
            $t = ''
            if ($null -ne $e.TimeCreated) { $t = $e.TimeCreated.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ') }
            $entries.Add([ordered]@{
                time    = $t
                level   = $lvl
                unit    = ('{0}/{1}' -f $e.LogName, $e.ProviderName)
                message = (Get-EventText $e)
                id      = [int]$e.Id
                log     = [string]$e.LogName
            })
        }
        $out = [ordered]@{
            source      = 'System + Application event logs'
            levels      = 'priority'
            errors_only = [bool]$ErrorsOnly
            entries     = $entries.ToArray()
        }
        ConvertTo-Json -InputObject $out -Compress -Depth 5
        exit 0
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
        $msg = Get-EventText $_
        Write-Output ('{0} [{1}] {2}/{3} ({4}): {5}' -f $_.TimeCreated.ToString('yyyy-MM-dd HH:mm:ss'), $lvl, $_.LogName, $_.ProviderName, $_.Id, $msg)
    }
    exit 0
} catch {
    [Console]::Error.WriteLine('logs.ps1: ' + $_.Exception.Message)
    exit 1
}
