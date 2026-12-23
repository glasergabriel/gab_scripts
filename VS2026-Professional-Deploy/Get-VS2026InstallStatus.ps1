#Requires -Version 5.1
#Requires -PSEdition Desktop
#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Shows whether a quiet Visual Studio install is working, finished or stuck.

.DESCRIPTION
    Read-only. Run it in a second window while Deploy-VS2026Professional.ps1
    runs. It takes two samples (processes, CPU time, size of the dd_*.log
    files, free space on C:) and compares them.

    Log sizes are read from the open files: the size and time in a folder
    listing can lag while the installer still has the file open.

.PARAMETER Minutes
    Time between the two samples. 0 = one sample, no verdict.

.PARAMETER Tail
    How many lines of the newest log to show.

.PARAMETER LogPath
    Folders with the dd_*.log files. Default: your TEMP, C:\Windows\Temp and
    the TEMP folder of every user profile.

.EXAMPLE
    .\Get-VS2026InstallStatus.ps1
    .\Get-VS2026InstallStatus.ps1 -Minutes 0
#>
[CmdletBinding()]
param(
    [ValidateRange(0, 120)]
    [int]$Minutes = 5,
    [int]$Tail = 15,
    [string[]]$LogPath = @($env:TEMP, 'C:\Windows\Temp', 'C:\Users\*\AppData\Local\Temp'),
    [Alias('Report')]
    [switch]$SendReport
)

# -Report: send this run to InfraPortal (through Send-PortalReport.ps1)
if ($SendReport -and -not $env:PORTAL_REPORT_ACTIVE -and $MyInvocation.InvocationName -ne '.') {
    $PortalReport = @("$PSScriptRoot\..\Send-PortalReport.ps1", "$PSScriptRoot\Send-PortalReport.ps1") |
        Where-Object { $PSScriptRoot -and (Test-Path -LiteralPath $_) } | Select-Object -First 1
    if ($PortalReport) {
        & $PortalReport -ScriptPath $PSCommandPath -Parameters $PSBoundParameters -Rest $args
        exit $LASTEXITCODE
    }
    Write-Warning '-Report: Send-PortalReport.ps1 is not next to this script or one folder up. Nothing is sent.'
}

$ScriptVersion = '1.1.0'

function Get-OpenFileLength {
    param([string]$Path)
    try {
        $stream = New-Object System.IO.FileStream($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]'ReadWrite, Delete')
        try { return $stream.Length } finally { $stream.Dispose() }
    } catch { return 0 }
}

function Get-Sample {
    # setup and vs_* by name; msiexec is shown but its service also idles without an install
    $processes = @(Get-Process -Name 'setup', 'vs_professional', 'vs_setup*', 'msiexec' -ErrorAction SilentlyContinue)
    $logs = @(Get-ChildItem -Path $LogPath -Filter 'dd_*.log' -File -ErrorAction SilentlyContinue |
              Sort-Object FullName -Unique | Sort-Object CreationTime -Descending)
    $bytes = 0
    foreach ($log in $logs) { $bytes += Get-OpenFileLength $log.FullName }
    $cpu = ($processes | Measure-Object -Property CPU -Sum).Sum
    [pscustomobject]@{
        Time      = Get-Date
        Processes = $processes
        Setup     = @($processes | Where-Object { $_.Name -ne 'msiexec' })
        Cpu       = [Math]::Round([double]$cpu, 1)
        Logs      = $logs
        LogBytes  = $bytes
        FreeGB    = [Math]::Round((Get-PSDrive C).Free / 1GB, 2)
    }
}

function Show-Sample {
    param($Sample)
    Write-Host ''
    Write-Host "=== $($Sample.Time.ToString('yyyy-MM-dd HH:mm:ss')) ==="
    Write-Host "CPU seconds: $($Sample.Cpu) | dd_*.log files: $($Sample.Logs.Count), $($Sample.LogBytes) bytes | Free on C: $($Sample.FreeGB) GB"
    if ($Sample.Processes) {
        $Sample.Processes | Sort-Object StartTime | Format-Table Name, Id, CPU, StartTime -AutoSize | Out-String | Write-Host
    } else {
        Write-Host 'No installer process is running.'
    }
}

Write-Host "Get-VS2026InstallStatus $ScriptVersion on $env:COMPUTERNAME (read-only)"
$first = Get-Sample
Show-Sample $first
$last = $first

if ($Minutes -gt 0) {
    Write-Host "Waiting $Minutes minute(s) for the second sample..."
    Start-Sleep -Seconds ($Minutes * 60)
    $last = Get-Sample
    Show-Sample $last
}

if ($last.Logs.Count -gt 0) {
    Write-Host "--- Newest log: $($last.Logs[0].FullName) ---"
    Get-Content -LiteralPath $last.Logs[0].FullName -Tail $Tail -ErrorAction SilentlyContinue | Write-Host
}

# The installer writes "Exit Code: n" at the end of dd_installer_*.log
$exitText = ''
$installerLog = $last.Logs | Where-Object { $_.Name -like 'dd_installer_*' } | Select-Object -First 1
if ($installerLog) {
    $match = Select-String -LiteralPath $installerLog.FullName -Pattern 'Exit Code: (-?\d+)' | Select-Object -Last 1
    if ($match) { $exitText = "$($match.Matches[0].Groups[1].Value) in $($installerLog.Name)" }
}

Write-Host ''
if ($exitText) { Write-Host "Last installer exit code: $exitText" }
if ($last.Setup.Count -eq 0) {
    Write-Host 'VERDICT: NOT RUNNING - no setup process. Check the exit code above and VS_PDQ_Direct_Install.log.'
} elseif ($Minutes -eq 0) {
    Write-Host 'VERDICT: none, one sample only.'
} else {
    $cpuUsed  = [Math]::Round($last.Cpu - $first.Cpu, 1)
    $logGrown = $last.LogBytes - $first.LogBytes
    $diskUsed = [Math]::Round($first.FreeGB - $last.FreeGB, 2)
    Write-Host "Change in $Minutes minute(s): CPU $cpuUsed s | logs $logGrown bytes | disk used $diskUsed GB"
    if ($logGrown -gt 0 -or [Math]::Abs($diskUsed) -ge 0.05) {
        Write-Host 'VERDICT: WORKING - let it finish.'
    } elseif ([Math]::Abs($cpuUsed) -ge 1) {
        Write-Host 'VERDICT: PROBABLY WORKING - CPU is used, but no log or disk change. Check again.'
    } else {
        Write-Host 'VERDICT: NO ACTIVITY - check again with -Minutes 15. Still nothing: probably stuck, or finished and waiting for a leftover process.'
    }
}
exit 0
