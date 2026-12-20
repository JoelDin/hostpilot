<#
  hostpilot remote agent - power off (Windows, PowerShell 5.1+)

  Usage:   shutdown.ps1
  Schedules a planned power-off in 5 seconds with shutdown.exe so the SSH command
  returns cleanly (exit code 0) before the connection drops.
  Exit codes: 0 scheduled, 1 failure (e.g. another shutdown is already pending).
#>
param()

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

try {
    # native stderr must not become a terminating error under 'Stop'
    $ErrorActionPreference = 'Continue'
    $out = & shutdown.exe /s /t 5 /d p:0:0 /c 'Shutdown requested by hostpilot' 2>&1
    $rc = $LASTEXITCODE
    $ErrorActionPreference = 'Stop'
    if ($rc -eq 0) {
        Write-Output ('Power-off of {0} scheduled in 5s' -f $env:COMPUTERNAME)
        exit 0
    }
    if ($rc -eq 1190) {
        [Console]::Error.WriteLine('shutdown.ps1: a shutdown/restart is already scheduled on this machine (cancel it with: shutdown /a)')
    } else {
        [Console]::Error.WriteLine(('shutdown.ps1: shutdown.exe failed (exit {0}): {1}' -f $rc, ($out -join ' ')))
    }
    exit 1
} catch {
    [Console]::Error.WriteLine('shutdown.ps1: ' + $_.Exception.Message)
    exit 1
}
