<#
.SYNOPSIS
    Doc — the house call for your computer.              (Windows edition)

.DESCRIPTION
    A friendly troubleshooter. Run it, tell it what's wrong, get plain-English
    answers and a short list of things to try. Read-only by default; the only
    commands Doc ever runs for you are the safe ones, and only if you approve.

    Doc never changes anything without asking, and never automates anything
    destructive. Suggested-but-risky fixes are printed for you to run yourself.
    Exit codes: 0 healthy - 1 warnings only - 2 at least one failure.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\doc.ps1            # interactive menu
    powershell -File .\doc.ps1 full                               # every test
    powershell -File .\doc.ps1 slow                               # "it's slow" workup
    powershell -File .\doc.ps1 snapshot before                    # save a baseline
    powershell -File .\doc.ps1 diff                               # what changed?
    powershell -File .\doc.ps1 full -Fix -Report                  # offer safe fixes + report

.NOTES
    Compatible with Windows PowerShell 5.1 and PowerShell 7+.
    Run from an elevated prompt for the full picture (event logs, SMART, Defender).
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [ValidateSet('menu','slow','network','disk','boot','mystery','full','snapshot','diff','history')]
    [string]$Mode = 'menu',

    [Parameter(Position = 1)]
    [string]$Name,

    [switch]$Fix,
    [switch]$Report,
    [string]$ReportPath,
    [switch]$Yes,
    [switch]$Ascii,
    [switch]$NoColor
)

$ErrorActionPreference = 'SilentlyContinue'
$script:Version      = '1.0.0'
$script:DocHome      = Join-Path $env:USERPROFILE '.doc'
$script:Findings     = New-Object System.Collections.ArrayList
$script:Changes      = New-Object System.Collections.ArrayList
$script:WarnCount    = 0
$script:FailCount    = 0
$script:Score        = 100
$script:IsAdmin      = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
$script:IsInteractive = [Environment]::UserInteractive
$script:Os           = Get-CimInstance Win32_OperatingSystem

if (-not (Test-Path $script:DocHome)) { New-Item -ItemType Directory -Path $script:DocHome -Force | Out-Null }

# --------------------------------------------------------------------------
#  Pretty bits
# --------------------------------------------------------------------------
if ($Ascii) {
    $script:SymOk = '[OK]'; $script:SymWarn = '[!!]'; $script:SymBad = '[XX]'; $script:SymInfo = '[..]'
} else {
    $script:SymOk   = [char]::ConvertFromUtf32(0x2705)
    $script:SymWarn = [char]::ConvertFromUtf32(0x26A0) + [char]::ConvertFromUtf32(0xFE0F)
    $script:SymBad  = [char]::ConvertFromUtf32(0x274C)
    $script:SymInfo = [char]::ConvertFromUtf32(0x2139) + [char]::ConvertFromUtf32(0xFE0F)
}

function Write-Doc([string]$Text, [string]$Color = 'White', [bool]$Bold = $false) {
    if ($NoColor -or -not $Color) { Write-Host $Text; return }
    Write-Host $Text -ForegroundColor $Color
}
function Write-Hr { Write-Doc ('-' * 56) 'DarkGray' }
function Write-Dim([string]$Text) { Write-Doc $Text 'DarkGray' }

function ConvertTo-MbHuman([double]$Kb) {
    if ($Kb -ge 1048576) { '{0:N1} GiB' -f ($Kb / 1048576) }
    elseif ($Kb -ge 1024) { '{0:N0} MiB' -f ($Kb / 1024) }
    else { '{0:N0} KiB' -f $Kb }
}

# --------------------------------------------------------------------------
#  Findings
# --------------------------------------------------------------------------
function Add-Finding {
    param(
        [ValidateSet('ok','info','warn','fail')][string]$Sev,
        [string]$Cat,
        [string]$Title,
        [string]$Detail = '',
        [string]$Fix = '',
        [ValidateSet('low','high')][string]$Risk = 'high'
    )
    [void]$script:Findings.Add([pscustomobject]@{
        Sev = $Sev; Cat = $Cat; Title = $Title; Detail = $Detail; Fix = $Fix; Risk = $Risk
    })
    switch ($Sev) {
        'warn' { $script:WarnCount++; $sym = $script:SymWarn; $color = 'Yellow' }
        'fail' { $script:FailCount++; $sym = $script:SymBad;  $color = 'Red' }
        'ok'   { $sym = $script:SymOk;   $color = 'Green' }
        default{ $sym = $script:SymInfo; $color = 'Cyan' }
    }
    Write-Doc " $sym $Title" $color
    if ($Detail) { Write-Dim "      $Detail" }
    if (($Sev -eq 'warn' -or $Sev -eq 'fail') -and $Fix) {
        Write-Doc "      > Try: $Fix" 'White'
    }
}

# --------------------------------------------------------------------------
#  Tier 0 — the dumb stuff first ("are you sure it's plugged in?")
# --------------------------------------------------------------------------
function Get-Disks {
    $disks = @()
    $vols = Get-Volume -ErrorAction SilentlyContinue | Where-Object { $_.DriveLetter -and $_.Size -gt 0 }
    if ($vols) {
        $disks = @($vols | ForEach-Object {
            [pscustomobject]@{ Mount = "$($_.DriveLetter):"; Size = $_.Size; Free = $_.SizeRemaining }
        })
    } else {
        $disks = @(Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3' | ForEach-Object {
            [pscustomobject]@{ Mount = $_.DeviceID; Size = $_.Size; Free = $_.FreeSpace }
        })
    }
    return $disks
}

function Test-DiskSpace {
    $disks = Get-Disks
    if (-not $disks -or $disks.Count -eq 0) {
        Add-Finding info 'Dumb stuff' 'Disk space - could not measure'
        return
    }
    $hadIssue = $false
    foreach ($d in $disks) {
        if ($d.Size -le 0) { continue }
        $usedPct = [math]::Round(100 * ($d.Size - $d.Free) / $d.Size)
        if ($usedPct -ge 95) {
            $hadIssue = $true
            Add-Finding fail 'Dumb stuff' "Disk $($d.Mount) is $usedPct% full" `
                'A nearly full disk causes slowness, crashes and failed updates - this alone can explain a lot.' `
                "Get-ChildItem $($d.Mount)\ -Recurse -ErrorAction SilentlyContinue | Sort Length -Descending | Select-Object -First 15 FullName,@{n='MB';e={[math]::Round(`$_.Length/1MB)}}" 'high'
        } elseif ($usedPct -ge 80) {
            $hadIssue = $true
            Add-Finding warn 'Dumb stuff' "Disk $($d.Mount) is $usedPct% full" `
                'Getting tight. Past 90%, things start misbehaving.' `
                "Get-ChildItem $($d.Mount)\ -Recurse -ErrorAction SilentlyContinue | Sort Length -Descending | Select-Object -First 15 FullName" 'high'
        }
    }
    if (-not $hadIssue) {
        $biggest = $disks | Sort-Object { 100 * ($_.Size - $_.Free) / $_.Size } -Descending | Select-Object -First 1
        $pct = [math]::Round(100 * ($biggest.Size - $biggest.Free) / $biggest.Size)
        Add-Finding ok 'Dumb stuff' 'Disk space - roomy' "fullest: $($biggest.Mount) $pct%"
    }
}

function Test-NetworkCore {
    $route = Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue |
             Sort-Object RouteMetric | Select-Object -First 1
    if (-not $route) {
        Add-Finding fail 'Dumb stuff' 'No default route - the machine thinks it is offline' `
            'No gateway configured. Wi-Fi down, cable out, or DHCP did not answer.' `
            'ipconfig /release ; ipconfig /renew' 'low'
        return
    }
    $gw = $route.NextHop
    $pings = @(Test-Connection -ComputerName $gw -Count 3 -ErrorAction SilentlyContinue)
    if ($pings.Count -gt 0) {
        $avg = ($pings | Measure-Object -Property ResponseTime -Average).Average
        if ($avg -gt 100) {
            Add-Finding warn 'Dumb stuff' "Gateway $gw answers slowly ($([math]::Round($avg)) ms)" `
                'A LAN gateway should answer in 1-5 ms. High numbers mean Wi-Fi trouble or a congested switch.'
        } else {
            Add-Finding ok 'Dumb stuff' "Network path - gateway answers ($([math]::Round($avg)) ms)"
        }
    } else {
        Add-Finding warn 'Dumb stuff' "Gateway $gw does not answer pings" `
            'You have a route but the gateway is not replying. Replug the cable, forget/rejoin the Wi-Fi, or reboot the router.'
    }
}

function Test-ClockSync {
    $svc = Get-Service W32Time -ErrorAction SilentlyContinue
    if (-not $svc) { return }
    $out = & w32tm /query /status 2>$null
    if ($LASTEXITCODE -eq 0 -and $out) {
        $syncLine = $out | Where-Object { $_ -match 'Sync Time' } | Select-Object -First 1
        if ($syncLine) {
            Add-Finding ok 'Dumb stuff' "Clock - $($syncLine.Trim())"
        } else {
            Add-Finding info 'Dumb stuff' 'Clock - time service running (sync status not reported)'
        }
    } else {
        Add-Finding info 'Dumb stuff' 'Clock - time service present but not answering'
    }
}

function Test-PendingReboot {
    $pending = @()
    if (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired') { $pending += 'Windows Update' }
    if (Test-Path 'HKLM:\SOFTWARE\Microsoft\Component Based Servicing\RebootRequired')         { $pending += 'component servicing' }
    $pfr = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager' -Name PendingFileRenameOperations -ErrorAction SilentlyContinue).PendingFileRenameOperations
    if ($pfr) { $pending += 'file renames' }
    if ($pending.Count -gt 0) {
        Add-Finding warn 'Dumb stuff' 'This machine is waiting for a reboot' `
            "Pending: $($pending -join ', '). Weirdness that survives everything else is often this." `
            'Restart-Computer' 'high'
    } else {
        Add-Finding ok 'Dumb stuff' 'No reboot pending'
    }
}

function Test-ResourceExhaustion {
    $oom = @(Get-WinEvent -FilterHashtable @{ LogName='System'; ProviderName='Microsoft-Windows-Resource-Exhaustion-Detector'; StartTime=(Get-Date).AddDays(-1) } -MaxEvents 10 -ErrorAction SilentlyContinue)
    if ($oom.Count -gt 0) {
        Add-Finding warn 'Dumb stuff' "Windows reported memory exhaustion $($oom.Count)x in the last day" `
            'RAM ran dry and Windows started trimming. "The app just closed itself" is often this.' `
            'Get-Process | Sort-Object WS -Descending | Select-Object -First 10 Name,WS' 'low'
    } else {
        Add-Finding ok 'Dumb stuff' 'No memory-exhaustion events'
    }
}

# --------------------------------------------------------------------------
#  Performance
# --------------------------------------------------------------------------
function Test-CpuLoad {
    $avg = (Get-CimInstance Win32_Processor | Measure-Object -Property LoadPercentage -Average).Average
    if (-not $avg) { return }
    $cores = (Get-CimInstance Win32_Processor | Measure-Object -Property NumberOfLogicalProcessors -Sum).Sum
    if (-not $cores) { $cores = 1 }
    if ($avg -ge 85) {
        Add-Finding warn 'Performance' "CPU at $avg% - the queue is backed up" `
            'Sustained high CPU means work is waiting. Top offenders are named below.' `
            'Get-Process | Sort-Object CPU -Descending | Select-Object -First 10 Name,CPU' 'low'
    } else {
        Add-Finding ok 'Performance' "CPU - calm ($avg% on $cores logical cores)"
    }
}

function Test-Memory {
    $totalKb = $script:Os.TotalVisibleMemorySize
    $freeKb  = $script:Os.FreePhysicalMemory
    if (-not $totalKb -or $totalKb -le 0) {
        Add-Finding info 'Performance' 'Memory - could not measure'
        return
    }
    $usedPct = [math]::Round(100 * ($totalKb - $freeKb) / $totalKb)
    $top3 = (Get-Process | Sort-Object WS -Descending | Select-Object -First 3 |
             ForEach-Object { "{0} ({1:N0} MB)" -f $_.Name, ($_.WorkingSet64 / 1MB) }) -join ', '
    if ($usedPct -ge 90) {
        Add-Finding fail 'Performance' "Memory nearly exhausted ($usedPct% used)" `
            "Top consumers: $top3" `
            'Get-Process | Sort-Object WS -Descending | Select-Object -First 10 Name,WS' 'high'
    } elseif ($usedPct -ge 75) {
        Add-Finding warn 'Performance' "Memory running hot ($usedPct% used)" `
            "Top consumers: $top3" `
            'Get-Process | Sort-Object WS -Descending | Select-Object -First 10 Name,WS' 'low'
    } else {
        Add-Finding ok 'Performance' "Memory - comfortable ($usedPct% of $(ConvertTo-MbHuman $totalKb))"
    }
    $pf = Get-CimInstance Win32_PageFileUsage -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($pf -and $pf.AllocatedBaseSize -gt 0) {
        $pfPct = [math]::Round(100 * $pf.CurrentUsage / $pf.AllocatedBaseSize)
        if ($pfPct -ge 60) {
            Add-Finding warn 'Performance' "Pagefile $pfPct% used ($($pf.CurrentUsage) of $($pf.AllocatedBaseSize) MB)" `
                'Heavy paging means the machine is juggling RAM like hot potatoes - a classic "everything is slow" cause.'
        }
    }
}

function Test-StartupBloat {
    $startup = @(Get-CimInstance Win32_StartupCommand -ErrorAction SilentlyContinue)
    if ($startup.Count -gt 0) {
        $names = ($startup | Select-Object -First 5 | ForEach-Object { $_.Name }) -join ', '
        Add-Finding info 'Performance' "$($startup.Count) programs launch at startup" `
            "$names. More is not worse by itself - but this is where slow boots usually start." `
            'Get-CimInstance Win32_StartupCommand | Select-Object Name,Command,Location' 'high'
    }
}

# --------------------------------------------------------------------------
#  Disk
# --------------------------------------------------------------------------
function Test-DiskHealth {
    $pd = Get-PhysicalDisk -ErrorAction SilentlyContinue
    if (-not $pd -or $pd.Count -eq 0) {
        Add-Finding info 'Disk' 'Disk health - skipped' 'Get-PhysicalDisk not available on this system'
        return
    }
    $bad = @($pd | Where-Object { $_.HealthStatus -ne 'Healthy' })
    if ($bad.Count -gt 0) {
        Add-Finding fail 'Disk' "$($bad.Count) physical disk(s) report problems: $(($bad | ForEach-Object FriendlyName) -join ', ')" `
            'A failing disk. Back up first, then replace. Do not pass go.'
    } else {
        Add-Finding ok 'Disk' 'Physical disks report healthy'
    }
}

function Test-DiskIoErrors {
    $io = @(Get-WinEvent -FilterHashtable @{ LogName='System'; Level=1,2; StartTime=(Get-Date).AddDays(-1) } -MaxEvents 400 -ErrorAction SilentlyContinue |
            Where-Object { $_.ProviderName -match '^(disk|stornvme|volmgr|Ntfs|volsnap)' })
    if ($io.Count -gt 0) {
        Add-Finding fail 'Disk' "$($io.Count) disk-related errors in the event log (last day)" `
            'Cable, disk or controller failing. Back up now, then investigate.' `
            "Get-WinEvent -FilterHashtable @{LogName='System';Level=1,2;StartTime=(Get-Date).AddDays(-1)} | Where-Object ProviderName -match 'disk|stornvme|volmgr' | Select-Object -First 10" 'high'
    }
}

# --------------------------------------------------------------------------
#  Network
# --------------------------------------------------------------------------
function Test-DnsResolve {
    $internet = (Test-Connection -ComputerName '1.1.1.1' -Count 2 -Quiet) -or (Test-Connection -ComputerName '8.8.8.8' -Count 2 -Quiet)
    if (-not $internet) {
        Add-Finding warn 'Network' 'No route to the internet (1.1.1.1 and 8.8.8.8 unreachable)' `
            'Could be intentional. If not: router first, then DNS, then the cable.'
        return
    }
    try {
        $null = [System.Net.Dns]::GetHostAddresses('example.com')
        Add-Finding ok 'Network' 'DNS - names resolve'
    } catch {
        Add-Finding fail 'Network' 'DNS is not resolving names' `
            'The network is up but name lookups fail. Flushing DNS or switching resolvers usually clears it.' `
            'Clear-DnsClientCache ; ipconfig /all' 'low'
    }
}

function Test-AdapterErrors {
    $stats = Get-NetAdapterStatistics -ErrorAction SilentlyContinue
    if (-not $stats) { return }
    $bad = @($stats | Where-Object { $_.ReceivedPacketErrors -gt 0 -or $_.OutboundPacketErrors -gt 0 })
    if ($bad.Count -gt 0) {
        $details = ($bad | ForEach-Object { "$($_.Name)(rx:$($_.ReceivedPacketErrors) tx:$($_.OutboundPacketErrors))" }) -join ' '
        Add-Finding warn 'Network' "Interface errors: $details" `
            'Climbing counters mean bad cable, flaky driver or duplex mismatch - not a config problem.' `
            'Get-NetAdapterStatistics | Format-List Name,ReceivedPacketErrors,OutboundPacketErrors' 'high'
    }
}

function Test-Firewall {
    $profs = Get-NetFirewallProfile -ErrorAction SilentlyContinue
    if (-not $profs) { return }
    $off = @($profs | Where-Object { -not $_.Enabled })
    if ($off.Count -gt 0) {
        Add-Finding info 'Security' "Firewall disabled for: $(($off | ForEach-Object { $_.Name }) -join ', ')" `
            'Fine behind a router you trust; worth enabling otherwise.' `
            'Set-NetFirewallProfile -Profile Domain,Public,Private -Enabled True' 'low'
    } else {
        Add-Finding ok 'Security' 'Firewall - active on all profiles'
    }
}

# --------------------------------------------------------------------------
#  Boot & services
# --------------------------------------------------------------------------
function Test-AutoServices {
    $dead = @(Get-CimInstance Win32_Service -ErrorAction SilentlyContinue |
              Where-Object { $_.StartMode -eq 'Auto' -and $_.State -ne 'Running' -and -not $_.DelayedAutoStart })
    if ($dead.Count -gt 0) {
        $names = ($dead | Select-Object -First 4 | ForEach-Object { $_.Name }) -join ', '
        Add-Finding warn 'Boot & services' "$($dead.Count) auto-start service(s) not running: $names" `
            'Windows was told to start these and did not (or they died). Restart the ones you recognize.' `
            "Restart-Service -Name '<name>' -Force" 'low'
    } else {
        Add-Finding ok 'Boot & services' 'Services - all auto-start services running'
    }
}

function Test-BootTime {
    if (-not $script:Os.LastBootUpTime) { return }
    $up = (Get-Date) - $script:Os.LastBootUpTime
    Add-Finding info 'Boot & services' "Last boot: $($script:Os.LastBootUpTime) (uptime $($up.Days)d $($up.Hours)h)" `
        'Curious what slows the boot? Task Manager > Startup apps tab.'
}

function Test-PendingUpdates {
    $job = Start-Job -ScriptBlock {
        (New-Object -ComObject Microsoft.Update.Session).CreateUpdateSearcher().Search('IsInstalled=0 and IsHidden=0').Updates.Count
    }
    if (Wait-Job $job -Timeout 45) {
        $n = Receive-Job $job
        if ($n -and $n -gt 0) {
            Add-Finding info 'Updates' "$n update(s) waiting to install" `
                'Not urgent by itself, but updates fix bugs you may be hitting. Cheap insurance.' `
                'Settings > Windows Update > Install now' 'high'
        } else {
            Add-Finding ok 'Updates' 'Windows Update - nothing pending'
        }
    } else {
        Add-Finding info 'Updates' 'Updates - check timed out' 'Windows Update search is slow today; check manually in Settings.'
    }
    Stop-Job $job -ErrorAction SilentlyContinue
    Remove-Job $job -Force -ErrorAction SilentlyContinue
}

# --------------------------------------------------------------------------
#  Logs & security
# --------------------------------------------------------------------------
function Test-LogErrors {
    $ev = @(Get-WinEvent -FilterHashtable @{ LogName='System','Application'; Level=1,2; StartTime=(Get-Date).AddDays(-3) } -MaxEvents 400 -ErrorAction SilentlyContinue)
    if ($ev.Count -eq 0) {
        Add-Finding ok 'Logs' 'No error-level events in the last 3 days'
        return
    }
    $top = $ev | Group-Object ProviderName | Sort-Object Count -Descending | Select-Object -First 3
    $summary = ($top | ForEach-Object { "$($_.Count)x $($_.Name)" }) -join ' | '
    Add-Finding warn 'Logs' "$($ev.Count) error-level events in the last 3 days" `
        "Loudest: $summary" `
        "Get-WinEvent -FilterHashtable @{LogName='System';Level=1,2;StartTime=(Get-Date).AddDays(-3)} -MaxEvents 20 | Format-List TimeCreated,ProviderName,Message" 'low'
}

function Test-Defender {
    $mp = Get-MpComputerStatus -ErrorAction SilentlyContinue
    if (-not $mp) {
        Add-Finding info 'Security' 'Defender status - skipped' 'Get-MpComputerStatus not available (third-party AV or server SKU)'
        return
    }
    if (-not $mp.RealTimeProtectionEnabled) {
        Add-Finding warn 'Security' 'Defender real-time protection is OFF' `
            'Intentional? Fine. Not intentional? Turn it back on.' `
            'Set-MpPreference -DisableRealtimeMonitoring $false' 'low'
    } elseif ($mp.AntivirusSignatureAge -gt 7) {
        Add-Finding warn 'Security' "Defender signatures are $($mp.AntivirusSignatureAge) days old" `
            'Stale signatures leave you open to everything new. An update usually unsticks it.' `
            'Update-MpSignature' 'low'
    } else {
        Add-Finding ok 'Security' 'Defender - real-time protection on, signatures fresh'
    }
}

function Test-FailedLogons {
    if (-not $script:IsAdmin) { return }
    $n = @(Get-WinEvent -FilterHashtable @{ LogName='Security'; Id=4625; StartTime=(Get-Date).AddDays(-1) } -MaxEvents 200 -ErrorAction SilentlyContinue).Count
    if ($n -ge 50) {
        Add-Finding warn 'Security' "$n failed logons in the last day" `
            'Someone is guessing passwords. Make sure RDP is not exposed to the internet.' `
            "Get-WinEvent -FilterHashtable @{LogName='Security';Id=4625;StartTime=(Get-Date).AddDays(-1)} -MaxEvents 10 | Format-List TimeCreated,Message" 'high'
    } elseif ($n -gt 0) {
        Add-Finding info 'Security' "$n failed logons in the last day" 'Background noise unless it spikes.'
    }
}

# --------------------------------------------------------------------------
#  Bundles per symptom
# --------------------------------------------------------------------------
function Invoke-Tier0 {
    Test-DiskSpace; Test-NetworkCore; Test-ClockSync; Test-PendingReboot; Test-ResourceExhaustion
}
function Invoke-Slow     { Test-CpuLoad; Test-Memory; Test-StartupBloat }
function Invoke-Network  { Test-DnsResolve; Test-AdapterErrors; Test-Firewall }
function Invoke-Disk     { Test-DiskHealth; Test-DiskIoErrors }
function Invoke-Boot     { Test-AutoServices; Test-BootTime; Test-PendingUpdates }
function Invoke-Logs     { Test-LogErrors }
function Invoke-Security { Test-Defender; Test-FailedLogons }

function Invoke-ChecksFor([string]$m) {
    switch ($m) {
        'slow'    { Invoke-Tier0; Invoke-Slow; Test-DiskIoErrors; Invoke-Logs }
        'network' { Invoke-Tier0; Invoke-Network }
        'disk'    { Test-DiskSpace; Invoke-Disk; Invoke-Logs }
        'boot'    { Invoke-Tier0; Invoke-Boot; Invoke-Logs }
        default   { Invoke-Tier0; Invoke-Slow; Invoke-Disk; Invoke-Network; Invoke-Boot; Invoke-Logs; Invoke-Security }
    }
}

# --------------------------------------------------------------------------
#  Recent changes - the "it worked yesterday" radar
# --------------------------------------------------------------------------
function Show-RecentChanges {
    $lines = @()
    if ($script:Os.LastBootUpTime) {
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
    if ($apps.Count -gt 0) { $lines += "New programs (7d): $($apps -join ', ')" }

    if ($lines.Count -gt 0) {
        Write-Doc "What changed lately (the 'it worked yesterday' file):" 'White' $true
        foreach ($l in $lines) {
            Write-Doc "  * $l"
            [void]$script:Changes.Add($l)
        }
        Write-Host ''
    }
}

# --------------------------------------------------------------------------
#  Medicine cabinet - safe fixes only, always with a prompt
# --------------------------------------------------------------------------
function Invoke-Fixes {
    $safe = @($script:Findings | Where-Object { ($_.Sev -eq 'warn' -or $_.Sev -eq 'fail') -and $_.Fix -and $_.Risk -eq 'low' })
    if ($safe.Count -gt 0) {
        Write-Hr
        Write-Doc "Doc's medicine cabinet (safe fixes - Doc asks before each one):" 'White' $true
        foreach ($f in $safe) {
            Write-Host " $($f.Title)"
            Write-Doc "   fix: $($f.Fix)" 'White' $true
            if ($Yes) { $ans = 'y' }
            elseif ($script:IsInteractive) { $ans = Read-Host '   Run it? [y/N]' }
            else { $ans = 'n' }
            if ($ans -match '^(y|yes)$') {
                Write-Host '   running...'
                try { Invoke-Expression $f.Fix 2>&1 | Select-Object -First 6 | ForEach-Object { Write-Host "     $_" } }
                catch { Write-Doc "     did not work: $_" 'Yellow' }
            } else {
                Write-Doc '   skipped' 'DarkGray'
            }
        }
    }
    $risky = @($script:Findings | Where-Object { ($_.Sev -eq 'warn' -or $_.Sev -eq 'fail') -and $_.Fix -and $_.Risk -ne 'low' } |
               Sort-Object Title -Unique | Select-Object -First 5)
    if ($risky.Count -gt 0) {
        if ($safe.Count -gt 0) { Write-Host '' }
        Write-Doc "Bigger guns (Doc won't run these - read first, run yourself as admin):" 'White' $true
        foreach ($f in $risky) {
            Write-Host "  * $($f.Title)"
            Write-Doc "    $($f.Fix)" 'DarkGray'
        }
    }
}

# --------------------------------------------------------------------------
#  Snapshot & diff - "what changed?"
# --------------------------------------------------------------------------
function Get-SnapshotLines {
    $lines = @()
    $lines += "meta::snapshot_date=$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')"
    $lines += "meta::hostname=$env:COMPUTERNAME"
    $lines += "meta::os=$($script:Os.Caption)"
    $lines += "meta::kernel=$($script:Os.BuildNumber)"
    $up = (Get-Date) - $script:Os.LastBootUpTime
    $lines += "meta::uptime_days=$($up.Days)"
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
    $lines += @(Get-Disks | ForEach-Object { "disk::$($_.Mount) $([math]::Round($_.Size/1GB))/$([math]::Round($_.Free/1GB))GB" })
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
    $name = if ($Name) { $Name } else { Get-Date -Format 'yyyyMMdd-HHmm' }
    $file = Join-Path $script:DocHome "snapshot-$name.txt"
    Get-SnapshotLines | Sort-Object -Unique | Out-File -FilePath $file -Encoding utf8
    Write-Host ''
    Write-Doc "Snapshot saved: $file" 'White' $true
    Write-Host  'When things go sideways later, run:'
    Write-Doc  "  .\doc.ps1 diff $name" 'White' $true
    Write-Host  '...and Doc will tell you exactly what changed.'
}

function Format-ChangeGroups([string[]]$Lines, [string]$Sign) {
    $map = @{}
    foreach ($l in $Lines) {
        $i = $l.IndexOf('::')
        if ($i -lt 0) { continue }
        $k = $l.Substring(0, $i); $v = $l.Substring($i + 2)
        if ($k -eq 'meta' -and $v -like 'snapshot_date*') { continue }
        $fk = switch ($k) {
            'meta'    { 'system info' }
            'package' { 'packages' }
            'service' { 'running services' }
            'enabled' { 'auto-start services' }
            'disk'    { 'disks' }
            'net'     { 'network' }
            'port'    { 'listening ports' }
            'user'    { 'user accounts' }
            default   { $k }
        }
        if (-not $map.ContainsKey($fk)) { $map[$fk] = New-Object System.Collections.ArrayList }
        [void]$map[$fk].Add($v)
    }
    foreach ($k in $map.Keys) {
        Write-Doc ("  $sign {0,-18} {1}" -f $k, ($map[$k] -join ', '))
    }
}

function Invoke-Diff {
    $old = if ($Name) { Join-Path $script:DocHome "snapshot-$Name.txt" }
           else { Get-ChildItem (Join-Path $script:DocHome 'snapshot-*.txt') -ErrorAction SilentlyContinue |
                  Sort-Object LastWriteTime -Descending | Select-Object -First 1 -ExpandProperty FullName }
    if (-not $old -or -not (Test-Path $old)) {
        Write-Host "No snapshot found in $($script:DocHome) - take one first: .\doc.ps1 snapshot"
        exit 64
    }
    $oldLines = @(Get-Content $old -ErrorAction SilentlyContinue)
    $newLines = @(Get-SnapshotLines | Sort-Object -Unique)
    $cmp = @(Compare-Object $oldLines $newLines -ErrorAction SilentlyContinue)
    $added   = @($cmp | Where-Object { $_.SideIndicator -eq '=>' } | ForEach-Object { $_.InputObject } | Where-Object { $_ -notlike 'meta::snapshot_date*' })
    $removed = @($cmp | Where-Object { $_.SideIndicator -eq '<=' } | ForEach-Object { $_.InputObject } | Where-Object { $_ -notlike 'meta::snapshot_date*' })
    $whenLine = ($oldLines | Where-Object { $_ -like 'meta::snapshot_date*' } | Select-Object -First 1)
    Write-Host ''
    Write-Doc "Comparing against: $(Split-Path $old -Leaf) $($whenLine -replace 'meta::snapshot_date=','')" 'White' $true
    if ($added.Count -eq 0 -and $removed.Count -eq 0) {
        Write-Host "Nothing changed since that snapshot. Whatever's wrong, it isn't new - look elsewhere."
    } else {
        Write-Doc 'What changed:' 'White' $true
        if ($added.Count)   { Format-ChangeGroups $added '+' }
        if ($removed.Count) { Format-ChangeGroups $removed '-' }
    }
}

# --------------------------------------------------------------------------
#  History
# --------------------------------------------------------------------------
function Save-History {
    $epoch = [int][double]([DateTime]::UtcNow - (Get-Date '1970-01-01Z')).TotalSeconds
    $line = "$epoch|$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')|$Mode|$($script:Score)|$($script:WarnCount)|$($script:FailCount)"
    Add-Content -Path (Join-Path $script:DocHome 'history.log') -Value $line -Encoding UTF8
}

function Show-History {
    $log = Join-Path $script:DocHome 'history.log'
    if (-not (Test-Path $log)) { Write-Host 'No checkup history yet - run a checkup first.'; return }
    Write-Doc 'Past checkups:' 'White' $true
    Get-Content $log | Select-Object -Last 15 | ForEach-Object {
        $p = $_ -split '\|'
        if ($p.Count -ge 6) {
            Write-Host ('  {0,-20} {1,-8} {2,3}/100  ({3} warn, {4} fail)' -f $p[1], $p[2], $p[3], $p[4], $p[5])
        }
    }
}

# --------------------------------------------------------------------------
#  Verdict, redaction & report
# --------------------------------------------------------------------------
function Get-Verdict([int]$s) {
    if ($s -ge 90) { 'healthy as a horse - keep doing whatever you are doing' }
    elseif ($s -ge 75) { 'pretty good - a few things worth a look' }
    elseif ($s -ge 50) { 'your machine is complaining - worth some real attention' }
    else { 'ouch - let us get this one sorted out together' }
}

function ConvertTo-Redacted([string]$Text) {
    $un = $env:USERNAME
    if ($un -and $un.Length -ge 3 -and $un -ne 'Administrator') {
        $Text = $Text -replace ('\b' + [regex]::Escape($un) + '\b'), 'you'
    }
    $Text = $Text -replace 'C:\\Users\\[^\\\s]+', 'C:\Users\you'
    $Text = $Text -replace '\b127\.0\.0\.1\b', '__LOCALHOST__'
    $Text = $Text -replace '\b\d{1,3}\.\d{1,3}\.\d{1,3}\.\d{1,3}\b', 'x.x.x.x'
    $Text = $Text -replace '\b([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}\b', 'xx:xx:xx:xx:xx:xx'
    $Text = $Text -replace '__LOCALHOST__', '127.0.0.1'
    $hn = $env:COMPUTERNAME
    if ($hn) { $Text = $Text -replace ('\b' + [regex]::Escape($hn) + '\b'), 'your-machine' }
    return $Text
}

function Write-Report([string]$Path) {
    $rank = { switch ($_.Sev) { 'fail' { 3 } 'warn' { 2 } default { 1 } } }
    $top = @($script:Findings | Where-Object { $_.Sev -ne 'ok' } |
        Sort-Object @{ e = $rank }, @{ e = { if ($_.Fix) { 1 } else { 0 } } } -Descending |
        Select-Object -First 3)

    $out = New-Object System.Collections.ArrayList
    [void]$out.Add("# Doc's checkup report")
    [void]$out.Add('')
    [void]$out.Add("_Generated $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') | mode: $Mode | Doc v$($script:Version)_")
    [void]$out.Add('')
    [void]$out.Add("**Health score: $($script:Score)/100** - $(Get-Verdict $script:Score)")
    [void]$out.Add('')
    [void]$out.Add("Found **$($script:FailCount)** failure(s) and **$($script:WarnCount)** warning(s).")
    [void]$out.Add('')
    [void]$out.Add('## Top things to try')
    [void]$out.Add('')
    $i = 0
    foreach ($f in $top) {
        $i++
        [void]$out.Add("$i. **$($f.Title)**")
        if ($f.Detail) { [void]$out.Add("   - $($f.Detail)") }
        if ($f.Fix)    { [void]$out.Add("   - Try: ``$($f.Fix)`` (risk: $($f.Risk))") }
        [void]$out.Add('')
    }
    [void]$out.Add('## All findings')
    [void]$out.Add('')
    foreach ($f in $script:Findings) {
        $s = switch ($f.Sev) { 'fail' { $script:SymBad } 'warn' { $script:SymWarn } 'ok' { $script:SymOk } default { $script:SymInfo } }
        $detail = if ($f.Detail) { " - $($f.Detail)" } else { '' }
        [void]$out.Add("- $s **$($f.Title)**$detail")
    }
    [void]$out.Add('')
    if ($script:Changes.Count -gt 0) {
        [void]$out.Add('## What changed lately')
        [void]$out.Add('')
        foreach ($c in $script:Changes) { [void]$out.Add($c) }
        [void]$out.Add('')
    }
    [void]$out.Add('---')
    [void]$out.Add('_Scoring: each X costs 15 points, each ! costs 5. 100 is a clean bill of health._')
    [void]$out.Add('_Redacted: hostnames, IPs, MAC addresses and usernames are masked - safe to share._')

    $redacted = ConvertTo-Redacted ($out -join [Environment]::NewLine)
    $redacted | Out-File -FilePath $Path -Encoding utf8
    Write-Host ''
    Write-Doc "Report written: $Path" 'White' $true
    Write-Host  '(redacted - hostnames, IPs, MACs and usernames masked; safe to share)'
}

# --------------------------------------------------------------------------
#  Menus & flow
# --------------------------------------------------------------------------
function Show-Menu {
    Write-Hr
    Write-Doc "Hi, I'm Doc. What's bothering the machine today?" 'White' $true
    Write-Host "  1) It's slow"
    Write-Host '  2) Network trouble'
    Write-Host '  3) Disk / storage worries'
    Write-Host '  4) Boot, startup, or services acting up'
    Write-Host "  5) Something's broken - I have no idea what"
    Write-Host '  6) Full checkup (every test I know)'
    Write-Host "  7) Save a snapshot  (baseline for later 'what changed?')"
    Write-Host '  8) Compare against a snapshot'
    Write-Host '  9) Past checkups'
    Write-Host '  0) Never mind'
    $choice = Read-Host 'Pick a number'
    switch ($choice) {
        '1' { $script:Mode = 'slow' }
        '2' { $script:Mode = 'network' }
        '3' { $script:Mode = 'disk' }
        '4' { $script:Mode = 'boot' }
        '5' { $script:Mode = 'full' }
        '6' { $script:Mode = 'full' }
        '7' { $n = Read-Host 'Name this snapshot (blank = date/time)'; $script:Name = $n; Invoke-Snapshot; exit 0 }
        '8' { Invoke-Diff; exit 0 }
        '9' { Show-History; exit 0 }
        default { Write-Host 'Another time, then.'; exit 0 }
    }
}

function Invoke-MainRun {
    Write-Host ''
    Write-Doc ([char]::ConvertFromUtf32(0x1FA7A) + " Doc v$($script:Version) - on the case (mode: $Mode).") 'White' $true
    Write-Dim 'Everything here is read-only; nothing changes without your say-so.'
    Write-Host ''
    Show-RecentChanges
    Invoke-ChecksFor $Mode
    $script:Score = 100 - $script:WarnCount * 5 - $script:FailCount * 15
    if ($script:Score -lt 0) { $script:Score = 0 }
    if ($Fix) { Invoke-Fixes }
}

function Start-WrapUp {
    Write-Hr
    $log = Join-Path $script:DocHome 'history.log'
    $prev = $null
    if (Test-Path $log) { $prev = @(Get-Content $log)[-1] }
    Write-Doc "Doc's verdict: $($script:Score)/100 - $(Get-Verdict $script:Score)" 'White' $true
    if ($prev) {
        $p = $prev -split '\|'
        if ($p.Count -ge 6 -and $p[3] -ne "$($script:Score)") {
            if ([int]$p[3] -lt $script:Score) {
                Write-Host "Last checkup ($($p[1])) scored $($p[3]) - you're up to $($script:Score). That's progress."
            } else {
                Write-Host "Last checkup ($($p[1])) scored $($p[3]) - now $($script:Score). Went the other way; the findings above say where."
            }
        }
    }
    Save-History
    if ($Report) {
        $path = if ($ReportPath) { $ReportPath } else { "doc-report-$(Get-Date -Format 'yyyyMMdd-HHmmss').md" }
        Write-Report $path
    } elseif ($script:IsInteractive -and -not $Yes) {
        $ans = Read-Host 'Save a redacted, shareable report? [y/N]'
        if ($ans -match '^(y|yes)$') {
            Write-Report "doc-report-$(Get-Date -Format 'yyyyMMdd-HHmmss').md"
        }
    }
    if ($script:FailCount -gt 0) { exit 2 }
    if ($script:WarnCount -gt 0) { exit 1 }
    exit 0
}

# --------------------------------------------------------------------------
#  Entry
# --------------------------------------------------------------------------
if ($Mode -eq 'menu') {
    if ($script:IsInteractive) { Show-Menu } else { $Mode = 'full' }
}

switch ($Mode) {
    'snapshot' { Invoke-Snapshot; exit 0 }
    'diff'     { Invoke-Diff; exit 0 }
    'history'  { Show-History; exit 0 }
    default    { Invoke-MainRun; Start-WrapUp }
}
