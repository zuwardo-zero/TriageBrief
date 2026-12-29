# TriageBrief: offline, read only computer triage for Windows.
#
# Run it, choose a symptom, and get plain language findings with a health
# score and a short list of next steps. By default every check only reads
# system state. The report is redacted so it can be shared with a helpdesk,
# a forum, or an AI assistant.
#
# Works with Windows PowerShell 5.1 and PowerShell 7 or newer.
# Run from an elevated prompt for the full picture.
#
[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [ValidateSet('menu', 'slow', 'network', 'disk', 'boot', 'mystery', 'full', 'snapshot', 'diff', 'history')]
    [string]$Mode = 'menu',

    [Parameter(Position = 1)]
    [string]$Name,

    [switch]$Fix,
    [switch]$Report,
    [string]$ReportPath,
    [switch]$Ascii,
    [switch]$NoColor
)

$script:DotSourced = ($MyInvocation.InvocationName -eq '.')
$script:Version = '1.1.0'
if ($env:TRIAGE_HOME) {
    $script:TriageHome = $env:TRIAGE_HOME
} elseif ($env:USERPROFILE) {
    $script:TriageHome = Join-Path $env:USERPROFILE '.triage'
} else {
    $script:TriageHome = Join-Path $HOME '.triage'
}
$script:Findings = New-Object System.Collections.ArrayList
$script:Changes = New-Object System.Collections.ArrayList
$script:WarnCount = 0
$script:FailCount = 0
$script:Score = 100
$script:IsAdmin = $false
$script:IsInteractive = $false
$script:Os = $null

# ==========================================================================
# Output helpers
# ==========================================================================
if ($Ascii) {
    $script:SymOk = '[OK]'
    $script:SymWarn = '[WARN]'
    $script:SymBad = '[FAIL]'
    $script:SymInfo = '[INFO]'
} else {
    $script:SymOk = [char]::ConvertFromUtf32(0x2705)
    $script:SymWarn = [char]::ConvertFromUtf32(0x26A0) + [char]::ConvertFromUtf32(0xFE0F)
    $script:SymBad = [char]::ConvertFromUtf32(0x274C)
    $script:SymInfo = [char]::ConvertFromUtf32(0x2139) + [char]::ConvertFromUtf32(0xFE0F)
}

function Write-Doc {
    param(
        [string]$Text,
        [string]$Color = 'White'
    )
    if ($NoColor -or -not $Color) {
        Write-Host $Text
        return
    }
    Write-Host $Text -ForegroundColor $Color
}

function Write-Hr {
    Write-Doc ('=' * 56) 'DarkGray'
}

function Write-Dim {
    param([string]$Text)
    Write-Doc $Text 'DarkGray'
}

function ConvertTo-HumanKb {
    param([double]$Kb)
    if ($Kb -ge 1048576) {
        '{0:N1} GiB' -f ($Kb / 1048576)
    } elseif ($Kb -ge 1024) {
        '{0:N0} MiB' -f ($Kb / 1024)
    } else {
        '{0:N0} KiB' -f $Kb
    }
}

function Get-Verdict {
    param([int]$Score)
    if ($Score -ge 90) {
        'healthy'
    } elseif ($Score -ge 75) {
        'mostly healthy, a few things worth a look'
    } elseif ($Score -ge 50) {
        'needs attention'
    } else {
        'needs significant attention'
    }
}

# ==========================================================================
# Findings
# ==========================================================================
function Add-Finding {
    param(
        [ValidateSet('ok', 'info', 'warn', 'fail')]
        [string]$Sev,
        [string]$Cat,
        [string]$Title,
        [string]$Detail = '',
        [string]$Fix = '',
        [string]$Action = ''
    )
    [void]$script:Findings.Add([pscustomobject]@{
        Sev    = $Sev
        Cat    = $Cat
        Title  = $Title
        Detail = $Detail
        Fix    = $Fix
        Action = $Action
    })
    switch ($Sev) {
        'warn' {
            $script:WarnCount++
            $sym = $script:SymWarn
            $color = 'Yellow'
        }
        'fail' {
            $script:FailCount++
            $sym = $script:SymBad
            $color = 'Red'
        }
        'ok' {
            $sym = $script:SymOk
            $color = 'Green'
        }
        default {
            $sym = $script:SymInfo
            $color = 'Cyan'
        }
    }
    Write-Doc " $sym $Title" $color
    if ($Detail) {
        Write-Dim "      $Detail"
    }
    if (($Sev -eq 'warn' -or $Sev -eq 'fail') -and $Fix) {
        Write-Doc "      Try: $Fix" 'White'
    }
}

# ==========================================================================
# Basics
# ==========================================================================
function Get-Disks {
    $disks = @()
    $vols = Get-Volume -ErrorAction SilentlyContinue | Where-Object { $_.DriveLetter -and $_.Size -gt 0 }
    if ($vols) {
        $disks = @($vols | ForEach-Object {
            [pscustomobject]@{
                Mount = "$($_.DriveLetter):"
                Size  = $_.Size
                Free  = $_.SizeRemaining
            }
        })
    } else {
        $disks = @(Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3' -ErrorAction SilentlyContinue | ForEach-Object {
            [pscustomobject]@{
                Mount = $_.DeviceID
                Size  = $_.Size
                Free  = $_.FreeSpace
            }
        })
    }
    return $disks
}

function Test-DiskSpace {
    $disks = Get-Disks
    if (-not $disks -or $disks.Count -eq 0) {
        Add-Finding info 'Basics' 'Disk space: could not measure'
        return
    }
    $hadIssue = $false
    foreach ($d in $disks) {
        if ($d.Size -le 0) { continue }
        $usedPct = [math]::Round(100 * ($d.Size - $d.Free) / $d.Size)
        if ($usedPct -ge 95) {
            $hadIssue = $true
            Add-Finding fail 'Basics' "Disk $($d.Mount) is $usedPct% full" `
                'A nearly full disk causes slowness, crashes and failed updates. This alone can explain a lot.' `
                "Get-ChildItem $($d.Mount)\ -Recurse -ErrorAction SilentlyContinue | Sort-Object Length -Descending | Select-Object -First 15 FullName,@{n='MB';e={[math]::Round(`$_.Length/1MB)}}"
        } elseif ($usedPct -ge 80) {
            $hadIssue = $true
            Add-Finding warn 'Basics' "Disk $($d.Mount) is $usedPct% full" `
                'Getting tight. Past 90% things start misbehaving.' `
                "Get-ChildItem $($d.Mount)\ -Recurse -ErrorAction SilentlyContinue | Sort-Object Length -Descending | Select-Object -First 15 FullName"
        }
    }
    if (-not $hadIssue) {
        $biggest = $disks | Sort-Object { 100 * ($_.Size - $_.Free) / $_.Size } -Descending | Select-Object -First 1
        $pct = [math]::Round(100 * ($biggest.Size - $biggest.Free) / $biggest.Size)
        Add-Finding ok 'Basics' 'Disk space: roomy' "fullest: $($biggest.Mount) at $pct%"
    }
}

function Test-NetworkCore {
    $route = Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue |
             Sort-Object RouteMetric | Select-Object -First 1
    if (-not $route) {
        Add-Finding fail 'Basics' 'No default route, so the machine is offline' `
            'No gateway is configured. WiFi may be down, the cable out, or DHCP did not answer.' `
            'ipconfig /renew'
        return
    }
    $gw = $route.NextHop
    $pings = @(Test-Connection -ComputerName $gw -Count 3 -ErrorAction SilentlyContinue)
    $times = @()
    foreach ($p in $pings) {
        $statusProp = $p.PSObject.Properties['StatusCode']
        if ($statusProp -and $p.StatusCode -ne 0) { continue }
        if ($null -ne $p.ResponseTime) {
            $times += [double]$p.ResponseTime
        } elseif ($null -ne $p.Latency) {
            $times += [double]$p.Latency
        }
    }
    if ($times.Count -gt 0) {
        $avg = ($times | Measure-Object -Average).Average
        if ($avg -gt 100) {
            Add-Finding warn 'Basics' "Gateway $gw answers slowly ($([math]::Round($avg)) ms)" `
                'A local gateway should answer in 1 to 5 ms. High numbers mean WiFi trouble or a congested switch.'
        } else {
            Add-Finding ok 'Basics' "Network path: gateway answers ($([math]::Round($avg)) ms)"
        }
    } else {
        Add-Finding warn 'Basics' "Gateway $gw does not answer pings" `
            'There is a route but the gateway is not replying. Replug the cable, reconnect WiFi, or reboot the router.'
    }
}

function Test-ClockSync {
    $svc = Get-Service W32Time -ErrorAction SilentlyContinue
    if (-not $svc) { return }
    $out = & w32tm /query /status 2>$null
    if ($LASTEXITCODE -eq 0 -and $out) {
        $syncLine = $out | Where-Object { $_ -match 'Sync Time' } | Select-Object -First 1
        if ($syncLine) {
            Add-Finding ok 'Basics' "Clock: $($syncLine.Trim())"
        } else {
            Add-Finding info 'Basics' 'Clock: time service running (sync status not reported)'
        }
    } else {
        Add-Finding info 'Basics' 'Clock: time service present but not answering'
    }
}

function Test-PendingReboot {
    $pending = @()
    if (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired') {
        $pending += 'Windows Update'
    }
    if (Test-Path 'HKLM:\SOFTWARE\Microsoft\Component Based Servicing\RebootRequired') {
        $pending += 'component servicing'
    }
    $pfr = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager' -Name PendingFileRenameOperations -ErrorAction SilentlyContinue).PendingFileRenameOperations
    if ($pfr) { $pending += 'file renames' }
    if ($pending.Count -gt 0) {
        Add-Finding warn 'Basics' 'This machine is waiting for a reboot' `
            "Pending: $($pending -join ', '). Weirdness that survives everything else is often this." `
            'Restart-Computer'
    } else {
        Add-Finding ok 'Basics' 'No reboot pending'
    }
}

function Test-ResourceExhaustion {
    $oom = @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-Resource-Exhaustion-Detector'; StartTime = (Get-Date).AddDays(-1) } -MaxEvents 10 -ErrorAction SilentlyContinue)
    if ($oom.Count -gt 0) {
        Add-Finding warn 'Basics' "Windows reported memory exhaustion $($oom.Count)x in the last day" `
            'RAM ran dry and Windows started trimming. An app that closed itself is often this.' `
            'Get-Process | Sort-Object WS -Descending | Select-Object -First 10 Name,WS'
    } else {
        Add-Finding ok 'Basics' 'No memory exhaustion events'
    }
}

# ==========================================================================
# Performance
# ==========================================================================
function Test-CpuLoad {
    $cpu = @(Get-CimInstance Win32_Processor -ErrorAction SilentlyContinue)
    if (-not $cpu) { return }
    $avg = ($cpu | Measure-Object -Property LoadPercentage -Average).Average
    if ($null -eq $avg) { return }
    $cores = ($cpu | Measure-Object -Property NumberOfLogicalProcessors -Sum).Sum
    if (-not $cores) { $cores = 1 }
    $avg = [math]::Round($avg)
    if ($avg -ge 85) {
        Add-Finding warn 'Performance' "CPU at $avg%: the queue is backed up" `
            'Sustained high CPU means work is waiting. top offenders are named below.' `
            'Get-Process | Sort-Object CPU -Descending | Select-Object -First 10 Name,CPU'
    } else {
        Add-Finding ok 'Performance' "CPU calm ($avg% on $cores logical cores)"
    }
}

function Test-Memory {
    if (-not $script:Os) {
        Add-Finding info 'Performance' 'Memory: could not measure'
        return
    }
    $totalKb = [double]$script:Os.TotalVisibleMemorySize
    if ($totalKb -le 0) {
        Add-Finding info 'Performance' 'Memory: could not measure'
        return
    }
    $availKb = $null
    $perf = Get-CimInstance Win32_PerfRawData_PerfOS_Memory -ErrorAction SilentlyContinue
    if ($perf -and $null -ne $perf.AvailableMBytes) {
        $availKb = [double]$perf.AvailableMBytes * 1024
    }
    if ($null -eq $availKb) {
        $availKb = [double]$script:Os.FreePhysicalMemory
    }
    $usedPct = [math]::Round(100 * ($totalKb - $availKb) / $totalKb)
    if ($usedPct -lt 0) { $usedPct = 0 }
    $top3 = (Get-Process | Sort-Object WS -Descending | Select-Object -First 3 |
             ForEach-Object { "{0} ({1:N0} MB)" -f $_.Name, ($_.WorkingSet64 / 1MB) }) -join ', '
    if ($usedPct -ge 90) {
        Add-Finding fail 'Performance' "Memory nearly exhausted ($usedPct% used)" `
            "Top consumers: $top3" `
            'Get-Process | Sort-Object WS -Descending | Select-Object -First 10 Name,WS'
    } elseif ($usedPct -ge 75) {
        Add-Finding warn 'Performance' "Memory running hot ($usedPct% used)" `
            "Top consumers: $top3" `
            'Get-Process | Sort-Object WS -Descending | Select-Object -First 10 Name,WS'
    } else {
        Add-Finding ok 'Performance' "Memory comfortable ($usedPct% of $(ConvertTo-HumanKb $totalKb))"
    }
    $pf = Get-CimInstance Win32_PageFileUsage -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($pf -and $pf.AllocatedBaseSize -gt 0) {
        $pfPct = [math]::Round(100 * $pf.CurrentUsage / $pf.AllocatedBaseSize)
        if ($pfPct -ge 60) {
            Add-Finding warn 'Performance' "Pagefile $pfPct% used ($($pf.CurrentUsage) of $($pf.AllocatedBaseSize) MB)" `
                'Heavy paging means the machine is short on RAM, which makes everything slow.'
        }
    }
}

function Test-StartupBloat {
    $startup = @(Get-CimInstance Win32_StartupCommand -ErrorAction SilentlyContinue)
    if ($startup.Count -gt 0) {
        $names = ($startup | Select-Object -First 5 | ForEach-Object { $_.Name }) -join ', '
        Add-Finding info 'Performance' "$($startup.Count) programs launch at startup" `
            "$names. More is not worse by itself. This is where slow boots usually start." `
            'Get-CimInstance Win32_StartupCommand | Select-Object Name,Command,Location'
    }
}

# ==========================================================================
# Disk
# ==========================================================================
function Test-DiskHealth {
    $pd = @(Get-PhysicalDisk -ErrorAction SilentlyContinue)
    if (-not $pd -or $pd.Count -eq 0) {
        Add-Finding info 'Disk' 'Disk health: skipped' 'Get-PhysicalDisk is not available on this system.'
        return
    }
    $bad = @($pd | Where-Object { $_.HealthStatus -ne 'Healthy' })
    if ($bad.Count -gt 0) {
        Add-Finding fail 'Disk' "$($bad.Count) physical disk(s) report problems: $(($bad | ForEach-Object { $_.FriendlyName }) -join ', ')" `
            'A failing disk. Back up first, then replace it.'
    } else {
        Add-Finding ok 'Disk' 'Physical disks report healthy'
    }
}

function Test-DiskIoErrors {
    $io = @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; Level = 1, 2; StartTime = (Get-Date).AddDays(-1) } -MaxEvents 400 -ErrorAction SilentlyContinue |
            Where-Object { $_.ProviderName -match '^(disk|stornvme|volmgr|Ntfs|volsnap)' })
    if ($io.Count -gt 0) {
        Add-Finding fail 'Disk' "$($io.Count) disk related errors in the event log (last day)" `
            'Cable, disk or controller failing. Back up now, then investigate.' `
            "Get-WinEvent -FilterHashtable @{LogName='System'; Level=1,2; StartTime=(Get-Date).AddDays(-1)} | Where-Object ProviderName -match 'disk|stornvme|volmgr' | Select-Object -First 10"
    }
}

# ==========================================================================
# Network
# ==========================================================================
function Test-DnsResolve {
    try {
        $null = [System.Net.Dns]::GetHostAddresses('example.com')
        Add-Finding ok 'Network' 'DNS: names resolve'
        return
    } catch {
        $null = $null
    }
    $route = Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $route) {
        Add-Finding warn 'Network' 'Names do not resolve and there is no default route' `
            'There is no path to the network. Fix connectivity first, then check DNS.'
        return
    }
    $reachable = $false
    foreach ($probeHost in @('1.1.1.1', '8.8.8.8')) {
        if (Test-Connection -ComputerName $probeHost -Count 1 -Quiet -ErrorAction SilentlyContinue) {
            $reachable = $true
            break
        }
    }
    if ($reachable) {
        Add-Finding fail 'Network' 'DNS is not resolving names' `
            'The internet answers by IP but name lookups fail. Flushing the resolver cache or switching DNS servers usually clears it.' `
            'Clear-DnsClientCache' 'flush_dns'
    } else {
        Add-Finding fail 'Network' 'DNS is not resolving names' `
            'Name lookups fail and the public IP probe did not answer either. Check the router, VPN, or DNS settings first.' `
            'Clear-DnsClientCache' 'flush_dns'
    }
}

function Test-AdapterErrors {
    $stats = Get-NetAdapterStatistics -ErrorAction SilentlyContinue
    if (-not $stats) { return }
    $bad = @($stats | Where-Object { $_.ReceivedPacketErrors -gt 0 -or $_.OutboundPacketErrors -gt 0 })
    if ($bad.Count -gt 0) {
        $details = ($bad | ForEach-Object { "$($_.Name)(rx:$($_.ReceivedPacketErrors) tx:$($_.OutboundPacketErrors))" }) -join ' '
        Add-Finding warn 'Network' "Interface errors: $details" `
            'Climbing counters mean a bad cable, flaky driver or duplex mismatch, not a config problem.' `
            'Get-NetAdapterStatistics | Format-List Name,ReceivedPacketErrors,OutboundPacketErrors'
    }
}

function Test-Firewall {
    $profs = @(Get-NetFirewallProfile -ErrorAction SilentlyContinue)
    if (-not $profs -or $profs.Count -eq 0) { return }
    $off = @($profs | Where-Object { -not $_.Enabled })
    if ($off.Count -gt 0) {
        Add-Finding info 'Security' "Firewall disabled for: $(($off | ForEach-Object { $_.Name }) -join ', ')" `
            'Fine behind a router you trust. Worth enabling otherwise.' `
            'Set-NetFirewallProfile -Profile Domain,Public,Private -Enabled True'
    } else {
        Add-Finding ok 'Security' 'Firewall: active on all profiles'
    }
}

# ==========================================================================
# Boot and services
# ==========================================================================
function Test-AutoServices {
    $dead = @(Get-CimInstance Win32_Service -ErrorAction SilentlyContinue |
              Where-Object { $_.StartMode -eq 'Auto' -and $_.State -ne 'Running' -and -not $_.DelayedAutoStart })
    if ($dead.Count -gt 0) {
        $first = $dead[0].Name
        $names = ($dead | Select-Object -First 4 | ForEach-Object { $_.Name }) -join ', '
        Add-Finding warn 'Boot and services' "$($dead.Count) auto start service(s) not running: $names" `
            'Windows was told to start these and they did not start (or they died). Restart the ones you recognize.' `
            "Restart-Service -Name '$first' -Force"
    } else {
        Add-Finding ok 'Boot and services' 'Services: all auto start services running'
    }
}

function Test-BootTime {
    if (-not $script:Os -or -not $script:Os.LastBootUpTime) { return }
    $up = (Get-Date) - $script:Os.LastBootUpTime
    Add-Finding info 'Boot and services' "Last boot: $($script:Os.LastBootUpTime) (uptime $($up.Days)d $($up.Hours)h)" `
        'To see what slows the boot: Task Manager, Startup apps tab.'
}

function Test-PendingUpdates {
    $job = Start-Job -ScriptBlock {
        (New-Object -ComObject Microsoft.Update.Session).CreateUpdateSearcher().Search('IsInstalled=0 and IsHidden=0').Updates.Count
    }
    try {
        if (Wait-Job $job -Timeout 45) {
            $n = Receive-Job $job
            if ($n -and $n -gt 0) {
                Add-Finding info 'Updates' "$n update(s) waiting to install" `
                    'Not urgent by itself. Updates fix bugs you may be hitting.' `
                    'Settings > Windows Update > Install now'
            } else {
                Add-Finding ok 'Updates' 'Windows Update: nothing pending'
            }
        } else {
            Add-Finding info 'Updates' 'Updates: check timed out' 'Windows Update search is slow today. Check manually in Settings.'
        }
    } finally {
        Stop-Job $job -ErrorAction SilentlyContinue
        Remove-Job $job -Force -ErrorAction SilentlyContinue
    }
}

# ==========================================================================
# Logs and security
# ==========================================================================
function Test-LogErrors {
    $ev = @(Get-WinEvent -FilterHashtable @{ LogName = 'System', 'Application'; Level = 1, 2; StartTime = (Get-Date).AddDays(-3) } -MaxEvents 400 -ErrorAction SilentlyContinue)
    if ($ev.Count -eq 0) {
        Add-Finding ok 'Logs' 'No error level events in the last 3 days'
        return
    }
    $top = $ev | Group-Object ProviderName | Sort-Object Count -Descending | Select-Object -First 3
    $summary = ($top | ForEach-Object { "$($_.Count)x $($_.Name)" }) -join ' | '
    Add-Finding warn 'Logs' "$($ev.Count) error level events in the last 3 days" `
        "Loudest: $summary" `
        "Get-WinEvent -FilterHashtable @{LogName='System'; Level=1,2; StartTime=(Get-Date).AddDays(-3)} -MaxEvents 20 | Format-List TimeCreated,ProviderName,Message"
}

function Test-Defender {
    $mp = Get-MpComputerStatus -ErrorAction SilentlyContinue
    if (-not $mp) {
        Add-Finding info 'Security' 'Defender status: skipped' 'Get-MpComputerStatus is not available (third party AV or server SKU).'
        return
    }
    if (-not $mp.RealTimeProtectionEnabled) {
        Add-Finding warn 'Security' 'Defender real time protection is off' `
            'Intentional? Fine. Not intentional? Turn it back on.' `
            'Set-MpPreference -DisableRealtimeMonitoring $false'
    } elseif ($mp.AntivirusSignatureAge -gt 7) {
        Add-Finding warn 'Security' "Defender signatures are $($mp.AntivirusSignatureAge) days old" `
            'Stale signatures leave you open to everything new. An update usually unsticks it.' `
            'Update-MpSignature'
    } else {
        Add-Finding ok 'Security' 'Defender: real time protection on, signatures fresh'
    }
}

function Test-FailedLogons {
    if (-not $script:IsAdmin) { return }
    $events = @(Get-WinEvent -FilterHashtable @{ LogName = 'Security'; Id = 4625; StartTime = (Get-Date).AddDays(-1) } -MaxEvents 200 -ErrorAction SilentlyContinue)
    $n = $events.Count
    if ($n -ge 50) {
        Add-Finding warn 'Security' "$n failed logons in the last day" `
            'Someone is guessing passwords. Make sure RDP is not exposed to the internet.' `
            "Get-WinEvent -FilterHashtable @{LogName='Security'; Id=4625; StartTime=(Get-Date).AddDays(-1)} -MaxEvents 10 | Format-List TimeCreated,Message"
    } elseif ($n -gt 0) {
        Add-Finding info 'Security' "$n failed logons in the last day" 'Background noise unless it spikes.'
    }
}

# ==========================================================================
# Check bundles by symptom
# ==========================================================================
function Invoke-Tier0 {
    Test-DiskSpace
    Test-NetworkCore
    Test-ClockSync
    Test-PendingReboot
    Test-ResourceExhaustion
}

function Invoke-Slow {
    Test-CpuLoad
    Test-Memory
    Test-StartupBloat
}

function Invoke-Network {
    Test-DnsResolve
    Test-AdapterErrors
    Test-Firewall
}

function Invoke-Disk {
    Test-DiskHealth
    Test-DiskIoErrors
}

function Invoke-Boot {
    Test-AutoServices
    Test-BootTime
    Test-PendingUpdates
}

function Invoke-Logs {
    Test-LogErrors
}

function Invoke-Security {
    Test-Defender
    Test-FailedLogons
}

function Invoke-ChecksFor {
    param([string]$SelectedMode)
    switch ($SelectedMode) {
        'slow' {
            Invoke-Tier0
            Invoke-Slow
            Test-DiskIoErrors
            Invoke-Logs
        }
        'network' {
            Invoke-Tier0
            Invoke-Network
        }
        'disk' {
            Test-DiskSpace
            Invoke-Disk
            Invoke-Logs
        }
        'boot' {
            Invoke-Tier0
            Invoke-Boot
            Invoke-Logs
        }
        default {
            Invoke-Tier0
            Invoke-Slow
            Invoke-Disk
            Invoke-Network
            Invoke-Boot
            Invoke-Logs
            Invoke-Security
        }
    }
}

# ==========================================================================
# Recent changes
# ==========================================================================
function Show-RecentChanges {
    $lines = @()
    if ($script:Os -and $script:Os.LastBootUpTime) {
        $up = (Get-Date) - $script:Os.LastBootUpTime
        $lines += "Last boot: $($script:Os.LastBootUpTime) (uptime $($up.Days)d $($up.Hours)h)"
    }
    $cutoff = (Get-Date).AddDays(-7).ToString('yyyyMMdd')
    $uninst = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
              'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*',
              'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*'
    $apps = @(Get-ItemProperty $uninst -ErrorAction SilentlyContinue |
              Where-Object { $_.DisplayName -and $_.InstallDate -and $_.InstallDate -ge $cutoff } |
              Select-Object -ExpandProperty DisplayName -Unique | Select-Object -First 10)
    if ($apps.Count -gt 0) {
        $lines += "New programs (7d): $($apps -join ', ')"
    }
    if ($lines.Count -gt 0) {
        Write-Doc "Recent changes (the 'it worked yesterday' file):" 'White'
        foreach ($l in $lines) {
            Write-Doc "  * $l"
            [void]$script:Changes.Add($l)
        }
        Write-Host ''
    }
}

# ==========================================================================
# Safe actions and suggested commands
# ==========================================================================
function Invoke-SafeAction {
    param([string]$ActionId)
    switch ($ActionId) {
        'flush_dns' {
            try {
                Clear-DnsClientCache -ErrorAction Stop
                Write-Dim '     DNS client cache cleared.'
            } catch {
                try {
                    & ipconfig.exe /flushdns | ForEach-Object { Write-Host "     $_" }
                } catch {
                    Write-Doc "     could not flush the DNS cache: $_" 'Yellow'
                }
            }
        }
        default {
            Write-Doc "     unknown action: $ActionId" 'Yellow'
        }
    }
}

function Invoke-Fixes {
    $safe = @($script:Findings | Where-Object { ($_.Sev -eq 'warn' -or $_.Sev -eq 'fail') -and $_.Fix -and $_.Action })
    if ($safe.Count -gt 0) {
        Write-Hr
        Write-Doc 'Safe actions (TriageBrief asks before each one):' 'White'
        foreach ($f in $safe) {
            Write-Host " $($f.Title)"
            Write-Doc "   run: $($f.Fix)" 'White'
            if ($script:IsInteractive) {
                $ans = Read-Host '   Run it now? [y/N]'
            } else {
                $ans = 'n'
            }
            if ($ans -match '^(y|yes)$') {
                Write-Host '   running...'
                Invoke-SafeAction $f.Action
            } else {
                Write-Doc '   skipped' 'DarkGray'
            }
        }
    }
    $manual = @($script:Findings | Where-Object { ($_.Sev -eq 'warn' -or $_.Sev -eq 'fail') -and $_.Fix -and -not $_.Action } |
                Sort-Object Title -Unique | Select-Object -First 5)
    if ($manual.Count -gt 0) {
        if ($safe.Count -gt 0) { Write-Host '' }
        Write-Doc 'Suggested commands (run these yourself when ready):' 'White'
        foreach ($f in $manual) {
            Write-Host "  * $($f.Title)"
            Write-Dim "    $($f.Fix)"
        }
    }
}

# ==========================================================================
# Snapshot and diff
# ==========================================================================
function Get-SnapshotLines {
    $lines = @()
    $lines += 'meta::format=2'
    $lines += "meta::snapshot_date=$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')"
    $lines += "meta::hostname=$env:COMPUTERNAME"
    if ($script:Os) {
        $lines += "meta::os=$($script:Os.Caption)"
        $lines += "meta::kernel=$($script:Os.BuildNumber)"
        if ($script:Os.LastBootUpTime) {
            $up = (Get-Date) - $script:Os.LastBootUpTime
            $lines += "meta::uptime_days=$($up.Days)"
        }
    }
    $uninst = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
              'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*',
              'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*'
    $lines += @(Get-ItemProperty $uninst -ErrorAction SilentlyContinue |
        Where-Object DisplayName |
        Sort-Object DisplayName -Unique |
        ForEach-Object { "package::$($_.DisplayName) $($_.DisplayVersion)" })
    $lines += @(Get-Service -ErrorAction SilentlyContinue | Where-Object { $_.Status -eq 'Running' } |
        ForEach-Object { "service::$($_.Name)" })
    $lines += @(Get-Service -ErrorAction SilentlyContinue | Where-Object { $_.StartType -eq 'Automatic' } |
        ForEach-Object { "enabled::$($_.Name)" })
    $lines += @(Get-Disks | ForEach-Object { "disk::$($_.Mount) $([math]::Round($_.Size / 1GB))GB" })
    $lines += @(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
        Where-Object { $_.IPAddress -notlike '169.254.*' -and $_.IPAddress -ne '127.0.0.1' } |
        ForEach-Object { "net::$($_.InterfaceAlias) $($_.IPAddress)" })
    $lines += @(Get-NetTCPConnection -State Listen -ErrorAction SilentlyContinue |
        ForEach-Object { "port::tcp $($_.LocalAddress):$($_.LocalPort)" } | Sort-Object -Unique)
    $lines += @(Get-NetUDPEndpoint -ErrorAction SilentlyContinue |
        ForEach-Object { "port::udp $($_.LocalAddress):$($_.LocalPort)" } | Sort-Object -Unique)
    try {
        $lines += @(Get-LocalUser -ErrorAction Stop | Where-Object { $_.Enabled } |
            ForEach-Object { "user::$($_.Name)" })
    } catch {
        $lines += @((([ADSI]'WinNT://.').Children | Where-Object { $_.Class -eq 'User' }) |
            ForEach-Object { "user::$($_.Name)" })
    }
    return $lines
}

function Invoke-Snapshot {
    if (-not (Test-Path $script:TriageHome)) {
        New-Item -ItemType Directory -Path $script:TriageHome -Force -ErrorAction SilentlyContinue | Out-Null
    }
    $safeName = if ($Name) { $Name -replace '[^A-Za-z0-9._-]', '_' } else { Get-Date -Format 'yyyyMMdd-HHmm' }
    $file = Join-Path $script:TriageHome "snapshot-$safeName.txt"
    try {
        Get-SnapshotLines | Sort-Object -Unique | Out-File -FilePath $file -Encoding UTF8 -ErrorAction Stop
    } catch {
        Write-Doc "Could not write snapshot to ${file}: $_" 'Red'
        exit 3
    }
    Write-Host ''
    Write-Doc "Snapshot saved: $file" 'White'
    Write-Host 'When things go sideways later, run:'
    Write-Doc "  .\triage.ps1 diff $safeName" 'White'
    Write-Host 'TriageBrief will show what changed.'
}

function Format-ChangeGroups {
    param(
        [string[]]$Lines,
        [string]$Sign
    )
    $map = @{}
    foreach ($l in $Lines) {
        $i = $l.IndexOf('::')
        if ($i -lt 0) { continue }
        $k = $l.Substring(0, $i)
        $v = $l.Substring($i + 2)
        if ($k -eq 'meta' -and ($v -like 'snapshot_date*' -or $v -eq 'format=2')) { continue }
        switch ($k) {
            'meta' { $fk = 'system info' }
            'package' { $fk = 'packages' }
            'service' { $fk = 'running services' }
            'enabled' { $fk = 'auto start services' }
            'disk' { $fk = 'disks' }
            'net' { $fk = 'network' }
            'port' { $fk = 'listening ports' }
            'user' { $fk = 'user accounts' }
            default { $fk = $k }
        }
        if (-not $map.ContainsKey($fk)) {
            $map[$fk] = New-Object System.Collections.ArrayList
        }
        if (-not $map[$fk].Contains($v)) {
            [void]$map[$fk].Add($v)
        }
    }
    foreach ($k in ($map.Keys | Sort-Object)) {
        Write-Doc ("  $Sign {0,-18} {1}" -f $k, ($map[$k] -join ', '))
    }
}

function Invoke-Diff {
    if (-not (Test-Path $script:TriageHome)) {
        Write-Host "No snapshot found in $($script:TriageHome). Take one first: .\triage.ps1 snapshot"
        exit 64
    }
    if ($Name) {
        $safeName = $Name -replace '[^A-Za-z0-9._-]', '_'
        $old = Join-Path $script:TriageHome "snapshot-$safeName.txt"
    } else {
        $old = Get-ChildItem (Join-Path $script:TriageHome 'snapshot-*.txt') -ErrorAction SilentlyContinue |
               Sort-Object LastWriteTime -Descending | Select-Object -First 1 -ExpandProperty FullName
    }
    if (-not $old -or -not (Test-Path $old)) {
        Write-Host "No snapshot found in $($script:TriageHome). Take one first: .\triage.ps1 snapshot"
        exit 64
    }
    $oldLines = @(Get-Content $old -ErrorAction SilentlyContinue)
    $newLines = @(Get-SnapshotLines | Sort-Object -Unique)
    $cmp = @(Compare-Object $oldLines $newLines -ErrorAction SilentlyContinue)
    $added = @($cmp | Where-Object { $_.SideIndicator -eq '=>' } | ForEach-Object { $_.InputObject } |
               Where-Object { $_ -notlike 'meta::snapshot_date*' -and $_ -ne 'meta::format=2' })
    $removed = @($cmp | Where-Object { $_.SideIndicator -eq '<=' } | ForEach-Object { $_.InputObject } |
                 Where-Object { $_ -notlike 'meta::snapshot_date*' -and $_ -ne 'meta::format=2' })
    $whenLine = ($oldLines | Where-Object { $_ -like 'meta::snapshot_date*' } | Select-Object -First 1)
    Write-Host ''
    Write-Doc "Comparing against: $(Split-Path $old -Leaf) $($whenLine -replace 'meta::snapshot_date=', '')" 'White'
    if ($added.Count -eq 0 -and $removed.Count -eq 0) {
        Write-Host 'Nothing changed since that snapshot. Whatever is wrong, it is not new. Look elsewhere.'
    } else {
        Write-Doc 'What changed:' 'White'
        if ($added.Count) { Format-ChangeGroups -Lines $added -Sign '+' }
        if ($removed.Count) { Format-ChangeGroups -Lines $removed -Sign '-' }
    }
}

# ==========================================================================
# History
# ==========================================================================
function Get-HistoryLogPath {
    Join-Path $script:TriageHome 'history.log'
}

function Save-History {
    $log = Get-HistoryLogPath
    if (-not (Test-Path $script:TriageHome)) {
        New-Item -ItemType Directory -Path $script:TriageHome -Force -ErrorAction SilentlyContinue | Out-Null
    }
    $epoch = [int][double]([DateTime]::UtcNow - (Get-Date '1970-01-01Z')).TotalSeconds
    $line = "$epoch|$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')|$Mode|$($script:Score)|$($script:WarnCount)|$($script:FailCount)"
    Add-Content -Path $log -Value $line -Encoding UTF8 -ErrorAction SilentlyContinue
}

function Get-LastHistoryForMode {
    param([string]$SelectedMode)
    $log = Get-HistoryLogPath
    if (-not (Test-Path $log)) { return $null }
    $sameModeRows = @(Get-Content $log -ErrorAction SilentlyContinue | Where-Object {
        $p = $_ -split '\|'
        $p.Count -ge 6 -and $p[2] -eq $SelectedMode
    })
    if ($sameModeRows.Count -eq 0) { return $null }
    return $sameModeRows[-1]
}

function Show-History {
    $log = Get-HistoryLogPath
    if (-not (Test-Path $log)) {
        Write-Host 'No checkup history yet. Run a checkup first.'
        return
    }
    Write-Doc 'Past checkups:' 'White'
    Get-Content $log | Select-Object -Last 15 | ForEach-Object {
        $p = $_ -split '\|'
        if ($p.Count -ge 6) {
            Write-Host ('  {0,-20} {1,-8} {2,3}/100  ({3} warn, {4} fail)' -f $p[1], $p[2], $p[3], $p[4], $p[5])
        }
    }
}

# ==========================================================================
# Report and redaction
# ==========================================================================
function ConvertTo-Redacted {
    param([string]$Text)
    $un = $env:USERNAME
    if ($un -and $un.Length -ge 3 -and $un -ne 'Administrator') {
        $Text = $Text -replace ('\b' + [regex]::Escape($un) + '\b'), 'you'
    }
    $Text = $Text -replace '[A-Za-z]:\\Users\\[^\\\s]+', 'C:\Users\you'
    $Text = $Text -replace '/home/[^/\s]+', '/home/you'
    $Text = $Text -replace '/root/[^/\s]+', '/root/you'
    $Text = $Text -replace '\b127\.0\.0\.1\b', '__LOCALHOST__'
    $Text = $Text -replace '\b([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}\b', 'xx:xx:xx:xx:xx:xx'
    $Text = $Text -replace '\b([0-9A-Fa-f]{1,4}:){7}[0-9A-Fa-f]{1,4}\b', '[ipv6]'
    $Text = $Text -replace '([0-9A-Fa-f]{1,4}:)+:[0-9A-Fa-f:]*', '[ipv6]'
    $Text = $Text -replace '::[0-9A-Fa-f:]*[0-9A-Fa-f][0-9A-Fa-f:]*', '[ipv6]'
    $Text = $Text -replace '\b(\d{1,3}\.){3}\d{1,3}\b', 'x.x.x.x'
    $Text = $Text -replace '__LOCALHOST__', '127.0.0.1'
    $hn = $env:COMPUTERNAME
    if ($hn) {
        $Text = $Text -replace ('\b' + [regex]::Escape($hn) + '\b'), 'your machine'
    }
    return $Text
}

function Write-Report {
    param([string]$Path)
    if (-not $Path) { $Path = "triage-report-$(Get-Date -Format 'yyyyMMdd-HHmmss').md" }
    if (Test-Path -LiteralPath $Path -PathType Container) {
        Write-Host ''
        Write-Doc "Report path is a directory: $Path" 'Red'
        return $false
    }
    $out = New-Object System.Collections.ArrayList
    $verdict = Get-Verdict $script:Score

    $osText = 'Windows'
    if ($script:Os -and $script:Os.Caption) {
        $osText = "$($script:Os.Caption) (build $($script:Os.BuildNumber))"
    } elseif ([System.Environment]::OSVersion) {
        $osText = [System.Environment]::OSVersion.VersionString
    }
    $sessionText = if ($env:SESSIONNAME) { $env:SESSIONNAME } else { 'unknown' }
    $coresText = '1'
    try {
        $c = (Get-CimInstance Win32_Processor -ErrorAction Stop | Measure-Object -Property NumberOfLogicalProcessors -Sum).Sum
        if ($c) { $coresText = "$c" }
    } catch {
        $coresText = '1'
    }
    $ramText = 'unknown'
    if ($script:Os -and $script:Os.TotalVisibleMemorySize) {
        $ramText = ConvertTo-HumanKb ([double]$script:Os.TotalVisibleMemorySize)
    }
    $privText = if ($script:IsAdmin) { 'administrator' } else { 'standard user' }

    [void]$out.Add('# TriageBrief report')
    [void]$out.Add('')
    [void]$out.Add("_Generated $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') | mode: $Mode | TriageBrief v$($script:Version)_")
    [void]$out.Add('')
    [void]$out.Add("**Health score: $($script:Score)/100** ($verdict)")
    [void]$out.Add('')
    [void]$out.Add("Found **$($script:FailCount)** failure(s) and **$($script:WarnCount)** warning(s).")
    [void]$out.Add('')
    [void]$out.Add('## System')
    [void]$out.Add('')
    [void]$out.Add("- OS: $osText")
    [void]$out.Add("- Session: $sessionText")
    [void]$out.Add("- Hardware: $coresText logical cores, $ramText RAM")
    [void]$out.Add("- Privilege: $privText")
    [void]$out.Add('')

    $rank = {
        switch ($_.Sev) {
            'fail' { 3 }
            'warn' { 2 }
            default { 1 }
        }
    }
    $top = @($script:Findings | Where-Object { $_.Sev -eq 'fail' -or $_.Sev -eq 'warn' } |
        Sort-Object @{ Expression = $rank }, @{ Expression = { if ($_.Fix) { 1 } else { 0 } } } -Descending |
        Select-Object -First 3)
    [void]$out.Add('## Top things to try')
    [void]$out.Add('')
    if ($top.Count -eq 0) {
        [void]$out.Add('Nothing urgent. No failures or warnings were found.')
        [void]$out.Add('')
    } else {
        $i = 0
        foreach ($f in $top) {
            $i++
            [void]$out.Add("$i. **$($f.Title)**")
            if ($f.Detail) { [void]$out.Add("   - $($f.Detail)") }
            if ($f.Fix) { [void]$out.Add("   - Try: ``$($f.Fix)``") }
            [void]$out.Add('')
        }
    }

    [void]$out.Add('## Findings')
    [void]$out.Add('')
    $grouped = [ordered]@{}
    foreach ($f in $script:Findings) {
        if (-not $grouped.Contains($f.Cat)) {
            $grouped[$f.Cat] = New-Object System.Collections.ArrayList
        }
        [void]$grouped[$f.Cat].Add($f)
    }
    foreach ($cat in $grouped.Keys) {
        [void]$out.Add("### $cat")
        [void]$out.Add('')
        foreach ($f in $grouped[$cat]) {
            $label = switch ($f.Sev) {
                'fail' { 'FAIL' }
                'warn' { 'WARN' }
                'ok' { 'OK' }
                default { 'INFO' }
            }
            $line = "- **$label** **$($f.Title)**"
            if ($f.Detail) { $line = "${line}: $($f.Detail)" }
            [void]$out.Add($line)
        }
        [void]$out.Add('')
    }

    if ($script:Changes.Count -gt 0) {
        [void]$out.Add('## Recent changes')
        [void]$out.Add('')
        foreach ($c in $script:Changes) { [void]$out.Add("- $c") }
        [void]$out.Add('')
    }

    [void]$out.Add('---')
    [void]$out.Add('_Scoring: each FAIL costs 15 points and each WARN costs 5 points._')
    [void]$out.Add('_Redaction masks the local username, hostname, IPv4 and IPv6 addresses, MAC addresses and home directory paths. Review the report before posting it publicly._')

    $redacted = ConvertTo-Redacted ($out -join [Environment]::NewLine)
    $tmp = [System.IO.Path]::GetTempFileName()
    try {
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        [System.IO.File]::WriteAllText($tmp, $redacted, $utf8NoBom)
        Move-Item -Path $tmp -Destination $Path -Force -ErrorAction Stop
    } catch {
        Remove-Item -Path $tmp -Force -ErrorAction SilentlyContinue
        Write-Host ''
        Write-Doc "Could not write the report to ${Path}: $_" 'Red'
        return $false
    }
    Write-Host ''
    Write-Doc "Report written: $Path" 'White'
    Write-Host '(Common identifiers are masked. Review it before posting publicly.)'
    return $true
}

# ==========================================================================
# Menus and flow
# ==========================================================================
function Show-Menu {
    Write-Hr
    Write-Doc 'TriageBrief: what is bothering the machine today?' 'White'
    Write-Host '  1) It is slow'
    Write-Host '  2) Network trouble'
    Write-Host '  3) Disk or storage worries'
    Write-Host '  4) Boot, startup, or services acting up'
    Write-Host '  5) Something is broken and I have no idea what'
    Write-Host '  6) Full checkup'
    Write-Host '  7) Save a snapshot (baseline for a later diff)'
    Write-Host '  8) Compare against a snapshot'
    Write-Host '  9) Past checkups'
    Write-Host '  0) Exit'
    $choice = Read-Host 'Pick a number'
    switch ($choice) {
        '1' { $script:Mode = 'slow' }
        '2' { $script:Mode = 'network' }
        '3' { $script:Mode = 'disk' }
        '4' { $script:Mode = 'boot' }
        '5' { $script:Mode = 'mystery' }
        '6' { $script:Mode = 'full' }
        '7' {
            $n = Read-Host 'Name this snapshot (blank = date and time)'
            $script:Name = $n
            Invoke-Snapshot
            exit 0
        }
        '8' { Invoke-Diff; exit 0 }
        '9' { Show-History; exit 0 }
        default { Write-Host 'Another time, then.'; exit 0 }
    }
}

function Invoke-MainRun {
    Write-Host ''
    Write-Doc ("TriageBrief v$($script:Version) | mode: $Mode") 'White'
    Write-Dim 'Read only checks. Nothing is changed without your consent.'
    Write-Host ''
    Show-RecentChanges
    Invoke-ChecksFor $Mode
    $script:Score = 100 - ($script:WarnCount * 5) - ($script:FailCount * 15)
    if ($script:Score -lt 0) { $script:Score = 0 }
    if ($Fix) { Invoke-Fixes }
}

function Start-WrapUp {
    Write-Hr
    $prev = Get-LastHistoryForMode $Mode
    Write-Doc "TriageBrief verdict: $($script:Score)/100 ($(Get-Verdict $script:Score))" 'White'
    if ($prev) {
        $p = $prev -split '\|'
        if ($p.Count -ge 6 -and $p[3] -ne "$($script:Score)") {
            if ([int]$p[3] -lt $script:Score) {
                Write-Host "Last $Mode checkup ($($p[1])) scored $($p[3]). You are up to $($script:Score)."
            } else {
                Write-Host "Last $Mode checkup ($($p[1])) scored $($p[3]). Now $($script:Score). The findings above say where."
            }
        }
    }
    Save-History
    if ($Report) {
        if (-not (Write-Report $ReportPath)) { exit 3 }
    } elseif ($script:IsInteractive) {
        $ans = Read-Host 'Save a redacted, shareable report? [y/N]'
        if ($ans -match '^(y|yes)$') {
            if (-not (Write-Report '')) { exit 3 }
        }
    }
    if ($script:FailCount -gt 0) { exit 2 }
    if ($script:WarnCount -gt 0) { exit 1 }
    exit 0
}

# ==========================================================================
# Entry
# ==========================================================================
function Initialize-Runtime {
    if (-not (Test-Path $script:TriageHome)) {
        New-Item -ItemType Directory -Path $script:TriageHome -Force -ErrorAction SilentlyContinue | Out-Null
    }
    try {
        $principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
        $script:IsAdmin = $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch {
        $script:IsAdmin = $false
    }
    try {
        $script:IsInteractive = [Environment]::UserInteractive -and -not [Console]::IsInputRedirected
    } catch {
        $script:IsInteractive = [Environment]::UserInteractive
    }
    try {
        $script:Os = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop
    } catch {
        $script:Os = $null
    }
}

if (-not $script:DotSourced) {
    Initialize-Runtime
    if ($Mode -eq 'menu') {
        if ($script:IsInteractive) {
            Show-Menu
        } else {
            $Mode = 'full'
        }
    }
    switch ($Mode) {
        'snapshot' { Invoke-Snapshot; exit 0 }
        'diff' { Invoke-Diff; exit 0 }
        'history' { Show-History; exit 0 }
        default {
            Invoke-MainRun
            Start-WrapUp
        }
    }
}
