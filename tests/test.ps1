# Test suite for TriageBrief on Windows PowerShell 5.1 and PowerShell 7.
# Run pwsh with tests/test.ps1 from the repository root.
$ErrorActionPreference = 'Stop'

$root = Split-Path $PSScriptRoot -Parent
$scriptPath = Join-Path $root 'triage.ps1'
$passed = 0
$failed = 0

function Add-Pass {
    $script:passed++
}

function Add-Fail {
    param([string]$Message)
    $script:failed++
    Write-Host "FAIL: $Message"
}

function Assert-Equal {
    param([string]$Desc, [string]$Got, [string]$Want)
    if ($Got -eq $Want) {
        Add-Pass
    } else {
        Add-Fail "$Desc (got [$Got], want [$Want])"
    }
}

function Assert-True {
    param([string]$Desc, [bool]$Condition)
    if ($Condition) {
        Add-Pass
    } else {
        Add-Fail $Desc
    }
}

function Assert-NotMatch {
    param([string]$Desc, [string]$Text, [string]$Pattern)
    if ($Text -match $Pattern) {
        Add-Fail "$Desc (matched $Pattern)"
    } else {
        Add-Pass
    }
}

# ==========================================================================
# Syntax check
# ==========================================================================
$tokens = $null
$errors = $null
[System.Management.Automation.Language.Parser]::ParseFile($scriptPath, [ref]$tokens, [ref]$errors) | Out-Null
Assert-Equal "triage.ps1 parses without errors" "$($errors.Count)" "0"

# ==========================================================================
# Dot sourcing must not run the tool or create state
# ==========================================================================
$env:TRIAGE_HOME = Join-Path ([System.IO.Path]::GetTempPath()) ("triage-test-" + [guid]::NewGuid().ToString('N'))
$tempHome = $env:TRIAGE_HOME
. $scriptPath
Assert-True "dot sourcing does not create state" (-not (Test-Path $tempHome))

# ==========================================================================
# Pure helpers
# ==========================================================================
Assert-Equal "human KiB" (ConvertTo-HumanKb 512) '512 KiB'
Assert-Equal "human MiB" (ConvertTo-HumanKb 2048) '2 MiB'
Assert-True "human GiB" ((ConvertTo-HumanKb 2097152) -match '^2[.,]0 GiB$')

Assert-Equal "verdict 95" (Get-Verdict 95) 'healthy'
Assert-Equal "verdict 80" (Get-Verdict 80) 'mostly healthy, a few things worth a look'
Assert-Equal "verdict 60" (Get-Verdict 60) 'needs attention'
Assert-Equal "verdict 10" (Get-Verdict 10) 'needs significant attention'

# ==========================================================================
# Redaction
# ==========================================================================
$env:USERNAME = 'alice'
$env:COMPUTERNAME = 'thinkpad'
$sample = 'alice thinkpad.local 192.168.1.5 fe80::1aa:2b3:4c5d:6e7f 2001:db8:85a3:0:0:8a2e:370:7334 ::1 AA:BB:CC:DD:EE:FF C:\Users\alice\docs /home/alice/x /root/y 12:34:56'
$redacted = ConvertTo-Redacted $sample
foreach ($secret in @('alice', 'thinkpad', '192.168.1.5', 'fe80::', '2001:db8', '::1', 'AA:BB:CC:DD:EE:FF', 'C:\Users\alice', '/home/alice', '/root/y ')) {
    Assert-NotMatch "redaction removes $secret" $redacted ([regex]::Escape($secret))
}
Assert-True "redaction rewrites root home path" ($redacted -match '/root/you')
Assert-True "redaction keeps timestamps" ($redacted -match '12:34:56')
Assert-True "redaction restores localhost" ((ConvertTo-Redacted '127.0.0.1') -eq '127.0.0.1')

# ==========================================================================
# Style checks
# ==========================================================================
$sourceText = Get-Content -Raw $scriptPath
Assert-NotMatch "no em or en dashes" $sourceText '[\u2013\u2014]'

$badComments = @()
foreach ($line in (Get-Content $scriptPath)) {
    if ($line -match '^\s*#.*[-;]') {
        $badComments += $line
    }
}
Assert-Equal "comments have no dashes or semicolons" "$($badComments.Count)" "0"

# ==========================================================================
# Advisory checks for constructs that break Windows PowerShell 5.1
# ==========================================================================
Assert-NotMatch "no null coalescing operator" $sourceText '\?\?'
Assert-NotMatch "no ternary operator" $sourceText '\s\?\s[^:]+:'
Assert-NotMatch "no pipeline chain operators" $sourceText '(\&\&|\|\|)'

# ==========================================================================
# Report generation
# ==========================================================================
$reportPath = Join-Path ([System.IO.Path]::GetTempPath()) ("triage-report-" + [guid]::NewGuid().ToString('N') + '.md')
$script:Findings.Clear()
[void]$script:Findings.Add([pscustomobject]@{ Sev = 'fail'; Cat = 'Disk'; Title = 'Disk is full'; Detail = 'alice test detail'; Fix = 'du -xh /'; Action = '' })
[void]$script:Findings.Add([pscustomobject]@{ Sev = 'warn'; Cat = 'Network'; Title = 'DNS failure'; Detail = 'names do not resolve'; Fix = 'Clear-DnsClientCache'; Action = 'flush_dns' })
[void]$script:Findings.Add([pscustomobject]@{ Sev = 'ok'; Cat = 'Basics'; Title = 'Disk space: roomy'; Detail = 'fine'; Fix = ''; Action = '' })
$script:WarnCount = 1
$script:FailCount = 1
$script:Score = 80
$reportOk = Write-Report -Path $reportPath
Assert-True "report returns true and writes a file" ([bool]$reportOk -and (Test-Path $reportPath))
if (Test-Path $reportPath) {
    $content = Get-Content -Raw $reportPath
    Assert-True "report has title" ($content -match '# TriageBrief report')
    Assert-True "report has grouped findings" ($content -match '### Disk' -and $content -match '### Network' -and $content -match '### Basics')
    Assert-True "report has top items" ($content -match '## Top things to try')
    Assert-True "report has system section" ($content -match '## System')
    Assert-True "report has scoring note" ($content -match 'each FAIL costs 15 points')
    Assert-True "report redacts username" (-not ($content -match 'alice'))
    Assert-True "report redacts hostname" (-not ($content -match 'thinkpad'))
}
$rejectDir = Write-Report -Path $root
Assert-True "report rejects a directory path" ($rejectDir -eq $false)
Remove-Item $reportPath -Force -ErrorAction SilentlyContinue

# ==========================================================================
Remove-Item -Recurse -Force $tempHome -ErrorAction SilentlyContinue
Remove-Item Env:TRIAGE_HOME -ErrorAction SilentlyContinue

Write-Host ''
Write-Host "$passed passed, $failed failed"
if ($failed -gt 0) {
    exit 1
}
exit 0
