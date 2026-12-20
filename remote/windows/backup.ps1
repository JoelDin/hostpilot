<#
  hostpilot remote agent - backup to a temporary archive (Windows, PowerShell 5.1+)

  Usage:   backup.ps1 -Paths "C:\Users\Administrator\Documents;C:\inetpub"
  Creates a gzip-compressed tar archive with the built-in tar.exe (Windows 10 1803+ /
  Server 2019+) in a uniquely named file under $env:TEMP. Paths are separated by ';'.
  Missing paths are skipped with a warning. Entries are stored relative to the root of
  their drive (Users/Administrator/Documents/...), so the archive can be extracted with
  "tar.exe -xzf ARCHIVE -C C:\" or into a staging folder.
  The LAST line of stdout is always HOSTPILOT_ARCHIVE=<full path> on success; the
  caller downloads that file and deletes it afterwards.
  Files that cannot be read (e.g. locked by a running program) are reported as a warning.
  Exit codes: 0 ok, 1 failure (nothing archived, tar.exe missing or archive not created).
#>
param([string]$Paths = '')

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
try { [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false) } catch { $null = $_ }
try { [System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::InvariantCulture } catch { $null = $_ }

function Exit-WithError {
    param([string]$Message)
    [Console]::Error.WriteLine('backup.ps1: ERROR: ' + $Message)
    exit 1
}

$archive = $null
try {
    $tar = Get-Command -Name tar.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $tar) {
        Exit-WithError 'tar.exe not found (it ships with Windows 10 1803+ and Windows Server 2019+)'
    }

    $requested = @($Paths -split ';' | ForEach-Object { $_.Trim().Trim('"') } | Where-Object { $_ -ne '' })
    if ($requested.Count -eq 0) { Exit-WithError 'no paths given (use -Paths "C:\dir1;C:\dir2")' }

    # tar arguments: one "-C <drive root> <relative path>" group per path
    $tarArgs = @()
    $valid = @()
    $seen = @{}
    foreach ($p in $requested) {
        if ($p -notmatch '^[A-Za-z]:\\') {
            Write-Output ('WARNING: skipping "{0}": not an absolute local path (expected C:\...)' -f $p)
            continue
        }
        if (-not (Test-Path -LiteralPath $p)) {
            Write-Output ('WARNING: skipping "{0}": path not found' -f $p)
            continue
        }
        $full = (Resolve-Path -LiteralPath $p).ProviderPath.TrimEnd('\')
        if ($full.Length -le 2) {
            Write-Output ('WARNING: skipping "{0}": backing up a whole drive is not supported, list folders instead' -f $p)
            continue
        }
        if ($seen.ContainsKey($full.ToLowerInvariant())) { continue }
        $seen[$full.ToLowerInvariant()] = $true
        $drive = $full.Substring(0, 3)
        $rel = $full.Substring(3)
        $tarArgs += @('-C', $drive, $rel)
        $valid += $full
    }
    if ($valid.Count -eq 0) { Exit-WithError ('none of the requested paths exist on {0}; nothing to back up' -f $env:COMPUTERNAME) }

    $drives = @($valid | ForEach-Object { $_.Substring(0, 2).ToUpperInvariant() } | Sort-Object -Unique)
    if ($drives.Count -gt 1) {
        Write-Output ('WARNING: paths span several drives ({0}); entries are stored without drive letters' -f ($drives -join ', '))
    }

    $archive = Join-Path $env:TEMP ('hostpilot-backup-{0}-{1}.tar.gz' -f $env:COMPUTERNAME, [guid]::NewGuid().ToString('N'))
    Write-Output ('Archiving {0} path(s): {1}' -f $valid.Count, ($valid -join '; '))

    # tar.exe writes warnings to stderr: keep them as plain text, not terminating errors.
    $ErrorActionPreference = 'Continue'
    $tarOut = & $tar.Path -czf $archive @tarArgs 2>&1
    $rc = $LASTEXITCODE
    $ErrorActionPreference = 'Stop'
    foreach ($line in @($tarOut)) {
        $text = [string]$line
        if ($text.Trim()) { Write-Output ('tar: ' + $text.Trim()) }
    }

    if (-not (Test-Path -LiteralPath $archive) -or (Get-Item -LiteralPath $archive).Length -eq 0) {
        Remove-Item -LiteralPath $archive -Force -ErrorAction SilentlyContinue
        Exit-WithError ('tar.exe did not create the archive (exit code {0})' -f $rc)
    }
    if ($rc -ne 0) {
        Write-Output ('WARNING: tar.exe reported errors (exit code {0}); some files (usually locked ones) may be missing from the archive' -f $rc)
    }
    $sizeMB = [math]::Round((Get-Item -LiteralPath $archive).Length / 1MB, 2)
    Write-Output ('Archive size: {0} MB' -f $sizeMB)
    Write-Output ('HOSTPILOT_ARCHIVE={0}' -f $archive)
    exit 0
} catch {
    if ($archive -and (Test-Path -LiteralPath $archive)) {
        Remove-Item -LiteralPath $archive -Force -ErrorAction SilentlyContinue
    }
    Exit-WithError $_.Exception.Message
}
