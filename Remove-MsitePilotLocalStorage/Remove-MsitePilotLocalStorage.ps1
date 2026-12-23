<#
.SYNOPSIS
    Remove-MsitePilotLocalStorage.ps1 1.0.0 - deletes the folder
    <profile>\malam_msitepilot\localstorage from every user profile on the
    computer (default C:\Users\<profilename>\malam_msitepilot\localstorage).

.DESCRIPTION
    Runs on the computer itself, as a PDQ Deploy PowerShell step (SYSTEM or
    the deploy user, local admin). Windows PowerShell 5.1.

    WITHOUT -Delete THE SCRIPT ONLY REPORTS what it would delete.

    Profile folders come from the ProfileList registry (user SIDs only) plus
    every folder directly under C:\Users, so profiles on other drives and
    profiles not registered are both covered. Only the localstorage folder is
    removed; malam_msitepilot itself and the rest of the profile stay.

    A file locked by a running program (user logged on with the app open)
    cannot be deleted: that profile is reported as FAILED and the script exits
    with code 1, so PDQ shows the step as failed for that computer. Run it
    again later, or when the user is logged off.

.PARAMETER Delete
    Really delete. Without it: report only.

.PARAMETER SubPath
    Path below the profile folder. Default: malam_msitepilot\localstorage

.EXAMPLE
    .\Remove-MsitePilotLocalStorage.ps1            # report only
    .\Remove-MsitePilotLocalStorage.ps1 -Delete    # delete
#>
[CmdletBinding()]
param(
    [switch]$Delete,
    [string]$SubPath = 'malam_msitepilot\localstorage',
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

$ErrorActionPreference = 'Stop'

# Guard: SubPath must be a relative path with at least 2 levels, no '..'
if ([System.IO.Path]::IsPathRooted($SubPath) -or $SubPath -match '\.\.' -or ($SubPath.Trim('\') -split '\\').Count -lt 2) {
    Write-Output "Refusing SubPath '$SubPath' (must be relative, no '..', at least 2 levels)."
    exit 2
}

$profiles = @{}

# 1. ProfileList registry (user SIDs only)
$plKey = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList'
Get-ChildItem $plKey -ErrorAction SilentlyContinue | Where-Object { $_.PSChildName -match '^S-1-(5-21|12-1)-' } | ForEach-Object {
    $p = (Get-ItemProperty $_.PSPath -ErrorAction SilentlyContinue).ProfileImagePath
    if ($p) { $profiles[[Environment]::ExpandEnvironmentVariables($p).TrimEnd('\').ToLower()] = $p }
}
# 2. Folders under the Users directory
$usersRoot = Join-Path $env:SystemDrive 'Users'
Get-ChildItem $usersRoot -Directory -Force -ErrorAction SilentlyContinue |
    Where-Object { $_.Name -notin 'Public', 'Default', 'Default User', 'All Users' } |
    ForEach-Object { $profiles[$_.FullName.TrimEnd('\').ToLower()] = $_.FullName }

$found = 0; $deleted = 0; $failed = 0
foreach ($profilePath in ($profiles.Values | Sort-Object)) {
    $target = Join-Path $profilePath $SubPath
    if (-not (Test-Path -LiteralPath $target)) { continue }
    $found++
    if (-not $Delete) {
        Write-Output "WOULD DELETE  $target"
        continue
    }
    try {
        # Do not follow reparse points (junctions) into other places
        $item = Get-Item -LiteralPath $target -Force
        if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
            [System.IO.Directory]::Delete($target)   # removes only the link
        } else {
            Remove-Item -LiteralPath $target -Recurse -Force
        }
        if (Test-Path -LiteralPath $target) { throw 'folder still exists after delete' }
        Write-Output "DELETED       $target"
        $deleted++
    } catch {
        Write-Output "FAILED        $target : $($_.Exception.Message)"
        $failed++
    }
}

Write-Output ("{0}: profiles checked {1}, folder found {2}, deleted {3}, failed {4}{5}" -f
    $env:COMPUTERNAME, $profiles.Count, $found, $deleted, $failed, $(if ($Delete) { '' } else { ' (report only, use -Delete)' }))
if ($failed -gt 0) { exit 1 }
exit 0
