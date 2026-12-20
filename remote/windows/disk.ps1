<#
  hostpilot remote agent - local fixed disk usage (Windows, PowerShell 5.1+)

  Usage:   disk.ps1 [-Json]
  Output:  an aligned table, or one JSON object with -Json:
           {"filesystems":[{"mount":"C:","fs":"NTFS","device":"System","size_gb":..,
             "used_gb":..,"avail_gb":..,"used_percent":..}, ...]}
  Only local fixed disks (DriveType 3) are reported.
#>
param([switch]$Json)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
try { [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false) } catch { $null = $_ }
try { [System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::InvariantCulture } catch { $null = $_ }
# Windows PowerShell 5.1 would serialize some arrays as {"value":[..],"Count":n}
try { Remove-TypeData -TypeName System.Array -ErrorAction Stop } catch { $null = $_ }

try {
    $list = @()
    foreach ($d in @(Get-CimInstance -ClassName Win32_LogicalDisk -Filter 'DriveType=3')) {
        $size = [double]$d.Size
        $free = [double]$d.FreeSpace
        if ($size -le 0) { continue }
        $used = $size - $free
        $label = ''
        if ($d.VolumeName) { $label = [string]$d.VolumeName }
        $fs = 'unknown'
        if ($d.FileSystem) { $fs = [string]$d.FileSystem }
        $list += [pscustomobject][ordered]@{
            mount        = [string]$d.DeviceID
            fs           = $fs
            device       = $label
            size_gb      = [math]::Round($size / 1GB, 2)
            used_gb      = [math]::Round($used / 1GB, 2)
            avail_gb     = [math]::Round($free / 1GB, 2)
            used_percent = [math]::Round(100.0 * $used / $size, 1)
        }
    }
    if ($list.Count -eq 0) { throw 'no local fixed disks found' }

    if ($Json) {
        # ConvertTo-Json -InputObject keeps a one-element list as an array.
        $body = ConvertTo-Json -InputObject @($list) -Compress -Depth 5
        '{"filesystems":' + $body + '}'
    } else {
        Write-Output ('{0,-6} {1,-8} {2,10} {3,10} {4,10} {5,6}  {6}' -f 'Mount', 'Type', 'Size', 'Used', 'Avail', 'Use%', 'Label')
        foreach ($f in $list) {
            Write-Output ('{0,-6} {1,-8} {2,7:F2} GB {3,7:F2} GB {4,7:F2} GB {5,5:F1}%  {6}' -f $f.mount, $f.fs, $f.size_gb, $f.used_gb, $f.avail_gb, $f.used_percent, $f.device)
        }
    }
    exit 0
} catch {
    [Console]::Error.WriteLine('disk.ps1: ' + $_.Exception.Message)
    exit 1
}
