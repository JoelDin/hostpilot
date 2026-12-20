<#
  hostpilot remote agent - system information (Windows, PowerShell 5.1+)

  Usage:   sysinfo.ps1 [-Json]
  Output:  aligned "Key: value" lines, or one JSON object with -Json:
           {"hostname":..,"os":..,"kernel":..,"arch":..,"virtualization":..,"domain":..,
            "uptime_seconds":..,"uptime":..,"last_boot":..,"cpu_model":..,"cores":..,
            "memory_mb":..,"ip_addresses":[..]}
  "kernel" is the full Windows build number (e.g. 10.0.20348.2340).
#>
param([switch]$Json)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
try { [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false) } catch { $null = $_ }
try { [System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::InvariantCulture } catch { $null = $_ }
# Windows PowerShell 5.1 would serialize some arrays as {"value":[..],"Count":n}
try { Remove-TypeData -TypeName System.Array -ErrorAction Stop } catch { $null = $_ }

function Write-KV { param([string]$Key, $Value) Write-Output ('{0,-16} {1}' -f ($Key + ':'), $Value) }
function Format-Uptime {
    param([TimeSpan]$Span)
    if ($Span.Days -gt 0) { return ('{0}d {1}h {2}m' -f $Span.Days, $Span.Hours, $Span.Minutes) }
    if ($Span.Hours -gt 0) { return ('{0}h {1}m' -f $Span.Hours, $Span.Minutes) }
    return ('{0}m' -f $Span.Minutes)
}

try {
    $os = Get-CimInstance -ClassName Win32_OperatingSystem
    $cs = Get-CimInstance -ClassName Win32_ComputerSystem
    $proc = Get-CimInstance -ClassName Win32_Processor | Select-Object -First 1

    $kernel = [string]$os.Version
    try {
        $ubr = (Get-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -Name UBR -ErrorAction Stop).UBR
        if ($null -ne $ubr) { $kernel = '{0}.{1}' -f $os.Version, $ubr }
    } catch { $null = $_ }

    $virt = 'none'
    $model = ('{0} {1}' -f $cs.Manufacturer, $cs.Model).Trim()
    if ($model -match 'VMware|VirtualBox|Virtual Machine|KVM|QEMU|Xen|HVM domU|Parallels|Amazon EC2|Google Compute') {
        $virt = $model
    } elseif ($cs.HypervisorPresent) {
        $virt = 'vm'
    }

    $domain = ''
    if ($cs.PartOfDomain) { $domain = [string]$cs.Domain } else { $domain = 'WORKGROUP: ' + [string]$cs.Workgroup }

    $boot = $os.LastBootUpTime
    $span = (Get-Date) - $boot

    $cpuModel = 'unknown'
    if ($proc -and $proc.Name) { $cpuModel = ($proc.Name -replace '\s+', ' ').Trim() }

    $ips = @()
    try {
        $ips = @(Get-NetIPAddress -ErrorAction Stop |
            Where-Object { $_.IPAddress -notmatch '^(127\.|169\.254\.|::1$|fe80:)' -and $_.AddressState -eq 'Preferred' } |
            Sort-Object -Property AddressFamily, InterfaceIndex |
            ForEach-Object { [string]$_.IPAddress })
    } catch {
        foreach ($nic in @(Get-CimInstance -ClassName Win32_NetworkAdapterConfiguration -Filter 'IPEnabled=True')) {
            foreach ($a in @($nic.IPAddress)) {
                if ($a -and $a -notmatch '^(127\.|169\.254\.|::1$|fe80:)') { $ips += [string]$a }
            }
        }
    }

    $info = [ordered]@{
        hostname       = [string]$env:COMPUTERNAME
        os             = ([string]$os.Caption).Trim()
        kernel         = $kernel
        arch           = [string]$os.OSArchitecture
        virtualization = $virt
        domain         = $domain
        uptime_seconds = [long][math]::Floor($span.TotalSeconds)
        uptime         = (Format-Uptime $span)
        last_boot      = $boot.ToString('yyyy-MM-dd HH:mm:ss')
        cpu_model      = $cpuModel
        cores          = [int]$cs.NumberOfLogicalProcessors
        memory_mb      = [long][math]::Floor([double]$cs.TotalPhysicalMemory / 1MB)
        ip_addresses   = @($ips)
    }

    if ($Json) {
        ConvertTo-Json -InputObject $info -Compress -Depth 5
    } else {
        Write-KV 'Hostname' $info.hostname
        Write-KV 'OS' $info.os
        Write-KV 'Build' ('{0} ({1})' -f $info.kernel, $info.arch)
        Write-KV 'Virtualization' $info.virtualization
        Write-KV 'Domain' $info.domain
        Write-KV 'Uptime' $info.uptime
        Write-KV 'Last boot' $info.last_boot
        Write-KV 'CPU' ('{0} ({1} cores)' -f $info.cpu_model, $info.cores)
        Write-KV 'Memory' ('{0} MB' -f $info.memory_mb)
        if ($ips.Count -gt 0) { Write-KV 'IP addresses' ($ips -join ' ') } else { Write-KV 'IP addresses' 'none' }
    }
    exit 0
} catch {
    [Console]::Error.WriteLine('sysinfo.ps1: ' + $_.Exception.Message)
    exit 1
}
