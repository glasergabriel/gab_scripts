#Requires -Version 5.1
# Invoke-LocalUpdate.ps1 - version 1.5.1
<#
.SYNOPSIS
    Patches THIS server the way Staged-Reboot.ps1 does, run locally by a
    scheduled task: for servers that are not in the domain (the admin host
    cannot manage them). Update files come from the SCCM distribution point
    over HTTP, or from a folder (local or share) that holds them.

.DESCRIPTION
    Each run (as SYSTEM, from the scheduled task):
      1. Reads this server's build (CurrentBuildNumber.UBR), pending reboot
         (same registry checks as Staged-Reboot.ps1) and the SCCM client
         state (if there is a client).
      2. Reads the expected builds file (expected_builds.csv written by
         Update-ExpectedBuilds.ps1 on the admin host) from -BuildsPath:
         an http(s) URL, a share or a local file.
      3. Decides like Staged-Reboot.ps1 -InstallOnly (the same function):
         install only when the build is BEHIND, no update waits for a
         reboot, and SCCM does not patch it (no client, SCCM error, or SCCM
         lists no missing update).
      4. Install: gets the update files - downloads them from the
         distribution point (http://<dp>/SMS_DP_SMSPKG$/<content id>/...),
         or takes them from a folder (-DistributionPoint C:\Updates or a
         share) -, checks free space, runs DISM /Add-Package /NoRestart,
         deletes the downloaded/copied files (never the files in your
         folder).
      5. Reboots when the install worked or a reboot is pending (not while
         SCCM is installing), with a warning to logged-on users
         (-ShutdownGraceSeconds). Never twice within 12 hours: a reboot
         that does not clear the pending flag is reported, not repeated.
      6. The second task ("... - check after boot") runs 10 min after each
         start and reports the result of the reboot: build before -> after.
    Without -Live nothing is changed (dry run): it shows what it would do
    and checks that every update file can be downloaded (HTTP HEAD).

    Results: <WorkDir>\logs\<time>.log (no server names or IP addresses:
    this server is HOST-xxxxxx, the distribution point DP), history.csv
    (one line per run), Windows Application event log (source
    StagedReboot-Local: 1000 OK, 2000 attention, 3000 failed), and a mail
    with the log when -MailSmtpServer is given. The real names are only in
    <WorkDir>\LOCAL_ONLY_real_names.txt.

.PARAMETER BuildsPath
    expected_builds.csv: http(s) URL, UNC path or local file. Needs the
    columns os, build, kb, files (Update-ExpectedBuilds.ps1 1.7.0+).

.PARAMETER DistributionPoint
    Where the update files are (alias -UpdateFolder):
      * the SCCM distribution point, e.g. http://sccm-dp.corp.example
        (port allowed). The DP must allow anonymous client connections: a
        server outside the domain cannot log on to it.
      * or a folder with the files, e.g. C:\Updates or \\fileserver\updates
        (a path to the .cab/.msu itself means its folder). The file name
        must be the one in the "files" column of expected_builds.csv; it
        may also be in a <content id> subfolder. A local folder is used as
        it is; files on a share are copied first. A share must be readable
        by the computer account (SYSTEM) for the scheduled task.

.PARAMETER Live
    Make changes (install, reboot). Without it: dry run.

.PARAMETER NoReboot
    Install only; never reboot (reboot later by hand).

.PARAMETER AfterBoot
    Only report the result of the last reboot (the "check after boot" task).

.PARAMETER RegisterTask
    Register the two scheduled tasks (weekly run + check after boot) on this
    server, as SYSTEM, with -Live and the other parameters given here.
    -TaskDay / -TaskTime: when the weekly run starts (default Sunday 03:00).
    A run missed because the server was off is NOT made up later (no
    reboot at a random time).

.PARAMETER UnregisterTask
    Remove both scheduled tasks.

.PARAMETER MailSmtpServer
    With -MailTo and -MailFrom: mail the (sanitized) log after each run.
    Optional: the server may not reach a mail relay.

.EXAMPLE
    .\Invoke-LocalUpdate.ps1 -BuildsPath http://sccm-dp.corp.example/staged-reboot/expected_builds.csv -DistributionPoint http://sccm-dp.corp.example
    Dry run: what would happen on this server; checks the downloads.

.EXAMPLE
    .\Invoke-LocalUpdate.ps1 -RegisterTask -BuildsPath http://sccm-dp.corp.example/staged-reboot/expected_builds.csv -DistributionPoint http://sccm-dp.corp.example -TaskDay Sunday -TaskTime 03:00

.NOTES
    -Live and -RegisterTask need administrator rights; a dry run does not.
    Exit code: 0 = OK (or rebooting), 3 = attention,
    1 = failed. Windows PowerShell 5.1. Keep this file pure ASCII.
    The functions between "SHARED" markers are copies of Staged-Reboot.ps1
    (a test checks that they are the same).
#>
[CmdletBinding()]
param(
    [string]$BuildsPath,
    [Alias('UpdateFolder')][string]$DistributionPoint,
    [switch]$Live,
    [switch]$NoReboot,
    [switch]$AfterBoot,
    [string]$WorkDir = 'C:\ProgramData\StagedReboot-Local',
    [ValidateRange(0, 3600)][int]$ShutdownGraceSeconds = 60,
    [ValidateRange(5, 600)][int]$InstallTimeoutMinutes = 120,
    [string]$MailSmtpServer,
    [string[]]$MailTo,
    [string]$MailFrom,
    [switch]$RegisterTask,
    [ValidateSet('Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday', 'Sunday')][string]$TaskDay = 'Sunday',
    [ValidatePattern('^\d{1,2}:\d{2}$')][string]$TaskTime = '03:00',
    [switch]$UnregisterTask,
    [string]$TaskName = 'Staged-Reboot local update',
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
$ProgressPreference    = 'SilentlyContinue'
$ScriptVersion = '1.5.1'
$Stamp   = Get-Date -Format 'yyyy-MM-dd_HHmmss'
$EventSource = 'StagedReboot-Local'
$AdminSids   = @('S-1-5-18', 'S-1-5-32-544')   # SYSTEM, Administrators
$RebootGuardHours = 12

# ==============================================================================
# SHARED with Staged-Reboot.ps1 (keep identical - tests\LocalUpdate.Tests.ps1)
# ==============================================================================
$SccmEvalStates = @{
    0 = 'None'; 1 = 'Available'; 2 = 'Submitted'; 3 = 'Detecting'; 4 = 'PreDownload'; 5 = 'Downloading'
    6 = 'WaitInstall'; 7 = 'Installing'; 8 = 'PendingSoftReboot'; 9 = 'PendingHardReboot'; 10 = 'WaitReboot'
    11 = 'Verifying'; 12 = 'InstallComplete'; 13 = 'Error'; 14 = 'WaitServiceWindow'; 15 = 'WaitUserLogon'
    16 = 'WaitUserLogoff'; 17 = 'WaitJobUserLogon'; 18 = 'WaitUserReconnect'; 19 = 'PendingUserLogoff'
    20 = 'PendingUpdate'; 21 = 'WaitingRetry'; 22 = 'WaitPresModeOff'; 23 = 'WaitForOrchestration'
}

$SccmBusyStates = @(2, 3, 4, 5, 6, 7, 11)

function Get-InnermostMessage {
    param($Exception)
    $E = $Exception
    while ($null -ne $E -and $null -ne $E.InnerException) { $E = $E.InnerException }
    if ($null -eq $E) { return '' }
    return "$($E.Message)".Trim()   # Win32 messages end with CR LF
}

function Format-Time {
    param($Time)
    if ($null -eq $Time) { return 'Unknown' }
    return $Time.ToString('yyyy-MM-dd HH:mm:ss')
}

function Get-BuildKey {
    param([int]$Build, [string]$OsName)
    if ($OsName -and $OsName -ne 'Unknown' -and $OsName -notmatch 'Server') { return "$Build client" }
    return "$Build"
}

function ConvertTo-SccmState {
    param($Updates, $Reboot, [string]$ReadError, [switch]$NoClient)
    if ($NoClient)  { return [PSCustomObject]@{ State = 'NoClient'; Text = 'no SCCM client'; Updates = @() } }
    if ($ReadError) { return [PSCustomObject]@{ State = 'Unknown'; Text = "SCCM client not readable: $ReadError"; Updates = @() } }
    $List = @(foreach ($U in @($Updates)) {
        if ($null -eq $U) { continue }
        $Code = [int]$U.EvaluationState
        $Name = if ("$($U.ArticleID)") { "KB$($U.ArticleID)" } else { "$($U.Name)" }
        $Text = "$Name $(if ($SccmEvalStates.ContainsKey($Code)) { $SccmEvalStates[$Code] } else { "state $Code" })"
        if ($SccmBusyStates -contains $Code -and [int]$U.PercentComplete -gt 0) { $Text += " $([int]$U.PercentComplete)%" }
        if ($Code -eq 13 -and $U.ErrorCode) { $Text += (' 0x{0:X8}' -f [uint32]([int64]$U.ErrorCode -band [int64]4294967295)) }
        [PSCustomObject]@{ Code = $Code; Text = $Text; Title = "$($U.Name)" }
    })
    $State = if (@($List | Where-Object { $SccmBusyStates -contains $_.Code }).Count)  { 'Busy' }
             elseif (@($List | Where-Object { $_.Code -eq 13 }).Count)              { 'Error' }
             else                                                                    { 'Ready' }
    $Text = if ($List.Count -eq 0) { 'SCCM: no missing updates' } else { "SCCM: $(($List | ForEach-Object { $_.Text }) -join ', ')" }
    if ($Reboot -and $Reboot.RebootPending) {
        $Text += " | SCCM reboot pending$(if ($Reboot.IsHardRebootPending) { ' (hard)' })"
        if ($Reboot.RebootDeadline -and ([datetime]$Reboot.RebootDeadline).Year -gt 1970) { $Text += ", deadline $(Format-Time ([datetime]$Reboot.RebootDeadline))" }
    }
    return [PSCustomObject]@{ State = $State; Text = $Text; Updates = $List }
}

function Get-QueuedKb {
    param([string]$Kb, [string]$SccmText)
    if ("$Kb" -notmatch '^KB\d+$' -or -not $SccmText) { return '' }
    $M = [regex]::Match($SccmText, '(?<![A-Za-z0-9])' + $Kb + '(?![0-9])[^,|]*')
    if (-not $M.Success) { return '' }
    $Hit = $M.Value.Trim()
    if ($Hit -match '\b(Error|PendingSoftReboot|PendingHardReboot|WaitReboot|Verifying|InstallComplete)\b') { return '' }
    return $Hit
}

function Get-InstallDecision {
    param($Pre, $Expected, [string]$SccmState, [int]$SccmMissing = -1, [string]$Queued = '')
    $No = { param([string]$Why) [PSCustomObject]@{ Install = $false; Action = $Why } }
    if ($null -eq $Pre)           { return (& $No 'Install skipped (unreachable)') }
    if ($null -eq $Pre.OsUbr)     { return (& $No 'Install skipped (build not readable)') }
    if ($null -eq $Expected)      { return (& $No 'Install skipped (no expected build for this Windows version)') }
    if ($Pre.OsUbr -ge $Expected.Ubr) { return (& $No 'Install not needed (build OK)') }
    # SCCM still has this month's update to install: a pending reboot is something
    # else, and SCCM's own job is not raced with DISM.
    if ($Queued) { return (& $No "Install skipped (SCCM has $Queued - not installed yet)") }
    if ($Pre.NeedsReboot -eq $true -and "$($Pre.PendingReasons)" -match 'RebootPending|RebootRequired|WinSxS') {
        return (& $No 'Install not needed (update waiting for a reboot)')
    }
    switch ($SccmState) {
        'NoClient' { }
        'Error'    { }
        'Ready'    {
            # Nothing listed but the build is behind: the update is not
            # deployed to this server, so SCCM will never install it.
            if ($SccmMissing -ne 0) { return (& $No 'Install skipped (SCCM client patches it)') }
        }
        'Busy'     { return (& $No 'Install skipped (SCCM is installing)') }
        default    { return (& $No 'Install skipped (SCCM state unknown)') }
    }
    if (@($Expected.Files).Count -eq 0) { return (& $No 'Install skipped (no update files from SCCM)') }
    return [PSCustomObject]@{ Install = $true; Action = '' }
}

function ConvertFrom-DismExitCode {
    param([int]$Code)
    $Hex = '0x{0:X8}' -f [uint32]([int64]$Code -band [int64]4294967295)
    switch ($Code) {
        0           { return 'Installed' }
        3010        { return 'Installed (reboot pending)' }
        -2146498530 { return "Install not applicable ($Hex - the update does not fit this server, or a newer one is installed)" }
        -2146498525 { return "Install FAILED ($Hex - needs a newer servicing stack update first)" }
        default     { return "Install FAILED (DISM exit $Hex)" }
    }
}

function Select-DismPackages {
    param([string[]]$Files, [string]$Kb)
    $Names = @($Files | ForEach-Object { [System.IO.Path]::GetFileName($_) })
    $Msu   = @($Names | Where-Object { $_ -match '\.msu$' } | Sort-Object)
    if ($Msu.Count -gt 0) {
        $Main = @($Msu | Where-Object { $Kb -and $_ -match [regex]::Escape($Kb) })
        if ($Main.Count -gt 0) { return @($Main[0]) }
        return $Msu
    }
    return @($Names | Where-Object { $_ -match '\.cab$' } | Sort-Object)
}
# ==============================================================================
# END SHARED
# ==============================================================================

# ------------------------------------------------------------------------------
# Masking: logs and mails carry no server names or IP addresses
# ------------------------------------------------------------------------------
$MaskPairs = New-Object System.Collections.Generic.List[object]

function Add-Mask {
    param([string]$Real, [string]$Alias)
    $R = "$Real".Trim()
    if ($R.Length -lt 3 -or $R -eq $Alias) { return }
    if (-not @($MaskPairs | Where-Object { $_[0] -eq $R }).Count) { $MaskPairs.Add(@($R, $Alias)) }
    if ($R -match '^([^.]+)\.(.+\..+)$' -and $R -notmatch '^\d+\.\d+\.\d+\.\d+$') {
        Add-Mask $Matches[1] $Alias        # short name
        Add-Mask $Matches[2] '<domain>'    # its domain
    }
}

# Pure function (unit-tested): real names -> aliases, IP addresses -> <ip>.
# Version numbers like 10.0.17763.9487 are not IP addresses (octets > 255).
function Protect-Text {
    param([string]$Text, $Pairs)
    if (-not $Text) { return $Text }
    $T = $Text
    foreach ($P in @($Pairs | Sort-Object { $_[0].Length } -Descending)) {
        $T = [regex]::Replace($T, [regex]::Escape($P[0]), $P[1].Replace('$', '$$'), 'IgnoreCase')
    }
    $Octet = '(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)'
    $T = [regex]::Replace($T, "(?<![\d.])$Octet(?:\.$Octet){3}(?![\d.])", '<ip>')
    # IPv6: hex groups with "::" or all 8 groups (so clock times like 13:58:12 stay)
    $T = [regex]::Replace($T, '(?<![\w:.])[0-9a-fA-F:]*::[0-9a-fA-F:]*[0-9a-fA-F](?![\w:])|(?<![\w:])(?:[0-9a-fA-F]{1,4}:){7}[0-9a-fA-F]{1,4}(?![\w:])', '<ip>')
    return $T
}

# Alias of a computer name: HOST-<6 hex of SHA256>. Same name = same alias.
function Get-HostAlias {
    param([string]$Name)
    $Sha = [System.Security.Cryptography.SHA256]::Create()
    try { $H = $Sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($Name.ToUpperInvariant())) } finally { $Sha.Dispose() }
    return 'HOST-' + (($H[0..2] | ForEach-Object { $_.ToString('x2') }) -join '')
}

# ------------------------------------------------------------------------------
# Pure helpers (unit-tested)
# ------------------------------------------------------------------------------

# Path in the "files" column (<package source>\<content id>\<file>) -> the
# URLs that serve it on a distribution point: content library form first
# (.../<id>/sccm?/<file>), then the plain folder form.
function ConvertTo-DpUrls {
    param([string]$Path, [string]$DpBase)
    $Parts = @("$Path" -split '[\\/]' | Where-Object { $_ })
    if ($Parts.Count -lt 2) { return @() }
    $File = $Parts[-1]
    $Id   = $Parts[-2]
    $Base = "$DpBase".TrimEnd('/')
    if ($Base -notmatch '^https?://') { $Base = "http://$Base" }
    return @("$Base/SMS_DP_SMSPKG`$/$Id/sccm?/$File", "$Base/SMS_DP_SMSPKG`$/$Id/$File")
}

# -DistributionPoint value -> Kind (Http | Folder) and Base (URL or folder).
# A path to a .cab/.msu means its folder. Pure function.
function Get-UpdateSource {
    param([string]$Value)
    $V = "$Value".Trim()
    if ($V -match '^https?://') { return [PSCustomObject]@{ Kind = 'Http'; Base = $V.TrimEnd('/') } }
    if ($V -match '^[A-Za-z]:[\\/]|^\\\\|^\.{1,2}[\\/]') {
        $F = if ($V -match '\.(cab|msu)$') { [System.IO.Path]::GetDirectoryName($V) } else { $V.TrimEnd('\', '/') }
        return [PSCustomObject]@{ Kind = 'Folder'; Base = $F }
    }
    return [PSCustomObject]@{ Kind = 'Http'; Base = "http://$($V.TrimEnd('/'))" }
}

# Path in the "files" column -> where the file may be in a folder: directly
# in it, or in its <content id> subfolder. Pure function.
function ConvertTo-FolderPaths {
    param([string]$Path, [string]$Folder)
    $Parts = @("$Path" -split '[\\/]' | Where-Object { $_ })
    if ($Parts.Count -eq 0) { return @() }
    $Out = @(Join-Path $Folder $Parts[-1])
    if ($Parts.Count -ge 2) { $Out += (Join-Path (Join-Path $Folder $Parts[-2]) $Parts[-1]) }
    return $Out
}

# What to do after the install decision. Pure function.
#   Step: Install | Reboot | None ; Why: text for the log
function Get-NextStep {
    param($Decision, [bool]$NeedsReboot, [string]$PendingReasons, [string]$SccmState, [bool]$NoReboot, $LastRebootAt, [datetime]$Now, [int]$GuardHours = 12)
    if ($Decision.Install) { return [PSCustomObject]@{ Step = 'Install'; Why = 'build behind, SCCM does not patch it' } }
    if (-not $NeedsReboot) { return [PSCustomObject]@{ Step = 'None'; Why = $Decision.Action } }
    if ($SccmState -eq 'Busy') { return [PSCustomObject]@{ Step = 'None'; Why = 'reboot pending, but SCCM is installing - not now' } }
    if ($NoReboot) { return [PSCustomObject]@{ Step = 'None'; Why = "reboot pending ($PendingReasons) - -NoReboot" } }
    if ($null -ne $LastRebootAt -and ($Now - [datetime]$LastRebootAt).TotalHours -lt $GuardHours) {
        return [PSCustomObject]@{ Step = 'Guard'; Why = "reboot pending ($PendingReasons) although this script rebooted at $(Format-Time ([datetime]$LastRebootAt)) - not rebooting again within $GuardHours h" }
    }
    return [PSCustomObject]@{ Step = 'Reboot'; Why = "reboot pending ($PendingReasons)" }
}

# ------------------------------------------------------------------------------
# Local reads
# ------------------------------------------------------------------------------
function Get-LocalOsInfo {
    $Cv = Get-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
    $Display = if ($Cv.DisplayVersion) { $Cv.DisplayVersion } else { $Cv.ReleaseId }
    $Name = "$($Cv.ProductName)$(if ($Display) { " ($Display)" })"
    return [PSCustomObject]@{ Build = [int]$Cv.CurrentBuildNumber; Ubr = [int]$Cv.UBR; Version = "10.0.$($Cv.CurrentBuildNumber).$($Cv.UBR)"; Name = $Name }
}

# Only Windows Update makes a reboot pending (1.4.0, as Staged-Reboot.ps1 2.29.0):
# CBS RebootPending or WU RebootRequired. PendingFileRenameOperations is listed
# but alone is no reason to reboot - antivirus, agents and installers set it too.
function ConvertTo-LocalPending {
    param([int]$PfroCount, [bool]$RebootPending, [bool]$RebootRequired)
    $Reasons = New-Object System.Collections.Generic.List[string]
    if ($PfroCount -gt 0) { $Reasons.Add("PendingFileRenameOperations($PfroCount entries)") }
    if ($RebootPending)   { $Reasons.Add('RebootPending') }
    if ($RebootRequired)  { $Reasons.Add('RebootRequired') }
    return [PSCustomObject]@{ NeedsReboot = ($RebootPending -or $RebootRequired); Reasons = ($Reasons -join ', ') }
}

function Get-LocalPendingReboot {
    $Pfro = (Get-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager' -ErrorAction SilentlyContinue).PendingFileRenameOperations
    return (ConvertTo-LocalPending -PfroCount @($Pfro | Where-Object { $_ }).Count `
        -RebootPending (Test-Path -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') `
        -RebootRequired (Test-Path -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired'))
}

function Get-LocalSccmState {
    try { $null = Get-CimInstance -Namespace 'root/ccm' -ClassName 'SMS_Client' -ErrorAction Stop }
    catch {
        if ((Get-InnermostMessage $_.Exception) -match 'Invalid namespace|Invalid class') { return (ConvertTo-SccmState -NoClient) }
        return (ConvertTo-SccmState -ReadError (Get-InnermostMessage $_.Exception))
    }
    try {
        $Updates = @(Get-CimInstance -Namespace 'root/ccm/ClientSDK' -ClassName 'CCM_SoftwareUpdate' -ErrorAction Stop)
        $Reboot  = $null
        try { $Reboot = Invoke-CimMethod -Namespace 'root/ccm/ClientSDK' -ClassName 'CCM_ClientUtilities' -MethodName 'DetermineIfRebootPending' -ErrorAction Stop } catch {}
        return (ConvertTo-SccmState -Updates $Updates -Reboot $Reboot)
    } catch { return (ConvertTo-SccmState -ReadError (Get-InnermostMessage $_.Exception)) }
}

# ------------------------------------------------------------------------------
# Log, state, report
# ------------------------------------------------------------------------------
$LogLines = New-Object System.Collections.Generic.List[string]
$LogFile  = $null

function Write-Log {
    param([string]$Message, [ValidateSet('INFO', 'WARN', 'ERROR', 'DEBUG')][string]$Level = 'INFO')
    $Line = '{0} {1,-5} {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    $Color = switch ($Level) { 'WARN' { 'Yellow' } 'ERROR' { 'Red' } 'DEBUG' { 'Gray' } default { 'White' } }
    Write-Host $Line -ForegroundColor $Color                      # console: real names (local only)
    $Safe = Protect-Text $Line $MaskPairs
    $LogLines.Add($Safe)
    if ($LogFile) { try { Add-Content -LiteralPath $LogFile -Value $Safe -Encoding UTF8 } catch {} }
}

# True when only SYSTEM and Administrators own and may use the folder, and it
# is no link (junction).
function Test-LockedFolder {
    param([string]$Path)
    $Item = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    if (-not $Item -or ($Item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { return $false }
    $Acl = Get-Acl -LiteralPath $Path
    $Sid = [Security.Principal.SecurityIdentifier]
    $Others = @($Acl.GetAccessRules($true, $true, $Sid) | Where-Object { $_.IdentityReference.Value -notin $AdminSids })
    return ($Acl.AreAccessRulesProtected -and $Acl.GetOwner($Sid).Value -in $AdminSids -and $Others.Count -eq 0)
}

function Read-State {
    $F = Join-Path $WorkDir 'state.json'
    if (-not (Test-Path -LiteralPath $F)) { return $null }
    try { return (Get-Content -LiteralPath $F -Raw | ConvertFrom-Json) } catch { return $null }
}

function Save-State {
    param($State)
    $State | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $WorkDir 'state.json') -Encoding ASCII
}

function Complete-Run {
    param([ValidateSet('OK', 'ATTENTION', 'FAILED')][string]$Result, [string]$Summary, [int]$Code, [switch]$Rebooting)
    Write-Log "RESULT: $Result - $Summary" $(switch ($Result) { 'OK' { 'INFO' } 'ATTENTION' { 'WARN' } default { 'ERROR' } })
    $Safe = Protect-Text $Summary $MaskPairs
    $Id = switch ($Result) { 'OK' { 1000 } 'ATTENTION' { 2000 } default { 3000 } }
    try {
        if (-not [System.Diagnostics.EventLog]::SourceExists($EventSource)) { New-EventLog -LogName Application -Source $EventSource }
        Write-EventLog -LogName Application -Source $EventSource -EventId $Id -EntryType $(switch ($Result) { 'OK' { 'Information' } 'ATTENTION' { 'Warning' } default { 'Error' } }) -Message "Invoke-LocalUpdate $ScriptVersion $Mode`: $Result - $Safe"
    } catch { Write-Log "Event log entry not written: $(Get-InnermostMessage $_.Exception)" 'DEBUG' }
    try {
        $Hist = Join-Path $WorkDir 'history.csv'
        [PSCustomObject]@{ Time = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'); Host = $Alias; Mode = $Mode; Build = $script:BuildText; Expected = $script:ExpectedText; Result = $Result; Summary = $Safe } |
            Export-Csv -LiteralPath $Hist -Append -NoTypeInformation -Encoding UTF8
    } catch {}
    if ($MailSmtpServer -and $MailTo -and $MailFrom) {
        try {
            $Subject = "Staged-Reboot LOCAL $Mode $Alias - $Result"
            $Body = "$Result - $Safe`r`n`r`nLog:`r`n$($LogLines -join "`r`n")"
            Send-MailMessage -SmtpServer $MailSmtpServer -To $MailTo -From $MailFrom -Subject $Subject -Body $Body -Port $MailPort -UseSsl:$MailUseSsl -ErrorAction Stop
            Write-Host "Mail sent." -ForegroundColor Gray
        } catch { Write-Host "Mail FAILED: $(Get-InnermostMessage $_.Exception)" -ForegroundColor Yellow }
    }
    if ($Rebooting) {
        & shutdown.exe /r /t $ShutdownGraceSeconds /d p:2:17 /c "Staged-Reboot local update: restart in $ShutdownGraceSeconds s to finish the Windows update." | Out-Null
        if ($LASTEXITCODE -ne 0) {
            Write-Log "shutdown.exe failed (exit $LASTEXITCODE) - NOT rebooted." 'ERROR'
            $Code = 1
        }
    }
    if ($script:Mutex) { try { $script:Mutex.ReleaseMutex() } catch {} }
    exit $Code
}

# ------------------------------------------------------------------------------
# Scheduled tasks
# ------------------------------------------------------------------------------
# Relative paths -> full paths (a scheduled task starts in System32)
foreach ($N in 'BuildsPath', 'DistributionPoint') {
    $V = Get-Variable -Name $N -ValueOnly
    if ($V -and $V -notmatch '^https?://' -and $V -match '^\.{1,2}[\\/]|^[^\\/:]+[\\/]|^[^\\/:]+\.(csv|cab|msu)$' -and (Test-Path -LiteralPath $V)) {
        Set-Variable -Name $N -Value (Resolve-Path -LiteralPath $V).ProviderPath
    }
}

# -MailTo a,b from a scheduled task arrives as one string
$MailTo = @($MailTo | ForEach-Object { "$_" -split '[,;]' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })

# -MailTo given: relay and sender may come from gab_scripts.settings.psd1
$MailPort = 25
$MailUseSsl = $false
if ($MailTo) {
    $shared = @{}
    $globalHelper = Join-Path $PSScriptRoot '..\Common\Get-GlobalSettings.ps1'
    if (Test-Path -LiteralPath $globalHelper) { . $globalHelper; $shared = Add-GlobalSettings $shared }
    if (-not $MailSmtpServer) { $MailSmtpServer = $shared.MailSmtpServer }
    if (-not $MailFrom) { $MailFrom = $shared.MailFrom }
    if ($shared.MailPort) { $MailPort = [int]$shared.MailPort }
    $MailUseSsl = [bool]$shared.MailUseSsl
}

if ($RegisterTask -or $UnregisterTask) {
    $CheckName = "$TaskName - check after boot"
    if ($UnregisterTask) {
        foreach ($N in $TaskName, $CheckName) {
            if (Get-ScheduledTask -TaskName $N -ErrorAction SilentlyContinue) { Unregister-ScheduledTask -TaskName $N -Confirm:$false; Write-Host "Removed task '$N'." }
            else { Write-Host "No task '$N'." -ForegroundColor Gray }
        }
        exit 0
    }
    if (-not $BuildsPath -or -not $DistributionPoint) { Write-Host '-RegisterTask needs -BuildsPath and -DistributionPoint.' -ForegroundColor Red; exit 1 }
    $Common = "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`" -BuildsPath `"$BuildsPath`" -DistributionPoint `"$DistributionPoint`" -WorkDir `"$WorkDir`""
    if ($MailSmtpServer -and $MailTo -and $MailFrom) { $Common += " -MailSmtpServer `"$MailSmtpServer`" -MailTo `"$($MailTo -join ',')`" -MailFrom `"$MailFrom`"" }
    if ($SendReport) { $Common += ' -Report' }
    $RunArgs = "$Common -Live -ShutdownGraceSeconds $ShutdownGraceSeconds$(if ($NoReboot) { ' -NoReboot' })"
    $Principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    $Settings  = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Hours 4) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
    $Weekly = New-ScheduledTaskTrigger -Weekly -DaysOfWeek $TaskDay -At $TaskTime
    $null = Register-ScheduledTask -TaskName $TaskName -Description "Invoke-LocalUpdate.ps1 $ScriptVersion - installs this month's update and reboots when needed." `
        -Action (New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $RunArgs) -Trigger $Weekly -Principal $Principal -Settings $Settings -Force
    $Boot = New-ScheduledTaskTrigger -AtStartup
    $Boot.Delay = 'PT10M'
    $null = Register-ScheduledTask -TaskName $CheckName -Description "Invoke-LocalUpdate.ps1 $ScriptVersion - reports the result of its last reboot (changes nothing)." `
        -Action (New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "$Common -AfterBoot") -Trigger $Boot -Principal $Principal -Settings $Settings -Force
    Write-Host "Registered '$TaskName': every $TaskDay at $TaskTime, as SYSTEM:" -ForegroundColor Green
    Write-Host "  powershell.exe $RunArgs" -ForegroundColor Gray
    Write-Host "Registered '$CheckName': 10 min after each start (report only)." -ForegroundColor Green
    Write-Host "Results: $WorkDir\logs, $WorkDir\history.csv, Application event log source $EventSource." -ForegroundColor Gray
    Write-Host "Run it now (it may reboot!): Start-ScheduledTask -TaskName '$TaskName'" -ForegroundColor Yellow
    exit 0
}

# ------------------------------------------------------------------------------
# Main
# ------------------------------------------------------------------------------
$Mode  = if ($AfterBoot) { 'AFTER-BOOT' } elseif ($Live) { 'LIVE' } else { 'DRYRUN' }
$Alias = Get-HostAlias $env:COMPUTERNAME
Add-Mask $env:COMPUTERNAME $Alias
foreach ($U in $DistributionPoint, $BuildsPath) {
    $H = $null
    if ("$U" -match '^https?://([^/:]+)') { $H = $Matches[1] } elseif ("$U" -match '^\\\\([^\\]+)') { $H = $Matches[1] }
    if ($H) { Add-Mask $H $(if ("$DistributionPoint" -match [regex]::Escape($H)) { 'DP' } else { 'FILESERVER' }) }
}
if ($env:USERDNSDOMAIN) { Add-Mask $env:USERDNSDOMAIN '<domain>' }
if ($env:USERNAME -and $env:USERNAME -notmatch '^(SYSTEM|.*\$)$') { Add-Mask $env:USERNAME 'ACCOUNT' }
if ($env:USERDOMAIN -and $env:USERDOMAIN -ne $env:COMPUTERNAME -and $env:USERDOMAIN -notmatch '^(NT AUTHORITY|WORKGROUP)$') { Add-Mask $env:USERDOMAIN 'DOMAIN' }
$script:BuildText = ''
$script:ExpectedText = ''

# Elevated (the SYSTEM task, -Live): WorkDir is locked to SYSTEM and
# Administrators. Under C:\ProgramData any user can create folders: a folder or
# junction made there in advance would send SYSTEM's writes and deletes
# elsewhere. A folder that is not locked yet is checked for links, then locked.
$Me = [Security.Principal.WindowsIdentity]::GetCurrent()
$IsAdmin = (New-Object Security.Principal.WindowsPrincipal($Me)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if ($IsAdmin -and -not (Test-LockedFolder $WorkDir)) {
    $Link = @(Get-Item -LiteralPath $WorkDir -Force -ErrorAction SilentlyContinue) + @(Get-ChildItem -LiteralPath $WorkDir -Recurse -Force -ErrorAction SilentlyContinue) |
        Where-Object { $_.Attributes -band [IO.FileAttributes]::ReparsePoint } | Select-Object -First 1
    if (-not $Link) {
        $null = New-Item -ItemType Directory -Path $WorkDir -Force
        $null = & icacls.exe $WorkDir /setowner '*S-1-5-32-544' /T /C /L /Q
        $null = & icacls.exe $WorkDir /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' /Q
        if (Get-ChildItem -LiteralPath $WorkDir -Force) { $null = & icacls.exe (Join-Path $WorkDir '*') /reset /T /C /L /Q }
    }
    if ($Link -or -not (Test-LockedFolder $WorkDir)) {
        Write-Host "$WorkDir $(if ($Link) { "contains a link ($($Link.FullName))" } else { 'could not be locked to SYSTEM and Administrators' }) - delete it, then run again. Nothing done." -ForegroundColor Red
        exit 1
    }
}
$null = New-Item -ItemType Directory -Path (Join-Path $WorkDir 'logs') -Force
$LogFile = Join-Path $WorkDir "logs\$Stamp`_$($Mode.ToLower()).log"
Set-Content -LiteralPath (Join-Path $WorkDir 'LOCAL_ONLY_real_names.txt') -Encoding ASCII -Value @(
    'Real names behind the aliases in the logs of this folder. Do not send this file.'
    ($MaskPairs | ForEach-Object { "$($_[1]) = $($_[0])" }))

$script:Mutex = New-Object System.Threading.Mutex($false, 'Global\StagedRebootLocalUpdate')
if (-not $script:Mutex.WaitOne(0)) { Write-Log 'Another run is active on this server - nothing done.' 'WARN'; exit 3 }

Write-Log "Invoke-LocalUpdate $ScriptVersion | Mode: $Mode | host $Alias | as $($Me.Name)"
if (-not $IsAdmin -and $Live) { Complete-Run 'FAILED' '-Live needs administrator rights (run elevated, or as the SYSTEM task)' 1 }

try {
    $Os = Get-LocalOsInfo
    $Pending = Get-LocalPendingReboot
    $Boot = (Get-CimInstance -ClassName Win32_OperatingSystem).LastBootUpTime
    $script:BuildText = $Os.Version
    Write-Log "Windows: $($Os.Name), build $($Os.Version), last boot $(Format-Time $Boot), reboot pending: $($Pending.NeedsReboot)$(if ($Pending.Reasons) { " ($($Pending.Reasons))" })"

    # --- Result of the last reboot by this script ---
    $State = Read-State
    if ($null -ne $State -and $State.RebootAt -and -not $State.Checked) {
        $At = [datetime]$State.RebootAt
        if ($Boot -gt $At.AddSeconds(-5)) {
            $Moved = if ($State.BuildBefore -eq $Os.Version) { 'build unchanged' } else { "build $($State.BuildBefore) -> $($Os.Version)" }
            $Ok = (-not $State.ExpectedUbr -or $Os.Ubr -ge [int]$State.ExpectedUbr) -and -not $Pending.NeedsReboot
            $Text = "rebooted ($($State.Reason)) at $(Format-Time $At), up again at $(Format-Time $Boot): $Moved$(if ($State.ExpectedUbr) { ", expected 10.0.$($Os.Build).$($State.ExpectedUbr)" })$(if ($Pending.NeedsReboot) { ", reboot STILL pending ($($Pending.Reasons))" })"
            Write-Log "After the reboot: $Text" $(if ($Ok) { 'INFO' } else { 'WARN' })
            $State.Checked = $true
            Save-State $State
            if ($AfterBoot) { Complete-Run $(if ($Ok) { 'OK' } else { 'ATTENTION' }) $Text $(if ($Ok) { 0 } else { 3 }) }
        } else {
            Write-Log "The reboot issued at $(Format-Time $At) did not happen (last boot $(Format-Time $Boot))." 'WARN'
            $State.Checked = $true
            Save-State $State
            if ($AfterBoot) { Complete-Run 'ATTENTION' "the reboot issued at $(Format-Time $At) did not happen" 3 }
        }
    }
    if ($AfterBoot) {
        Write-Log 'No reboot by this script to report - nothing to check.' 'DEBUG'
        if ($script:Mutex) { try { $script:Mutex.ReleaseMutex() } catch {} }
        exit 0
    }

    if (-not $BuildsPath -or -not $DistributionPoint) { Complete-Run 'FAILED' '-BuildsPath and -DistributionPoint are needed' 1 }
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

    # --- Expected builds file ---
    $BuildsFile = $BuildsPath
    if ($BuildsPath -match '^https?://') {
        $BuildsFile = Join-Path $WorkDir 'expected_builds.csv'
        try { Invoke-WebRequest -Uri $BuildsPath -OutFile $BuildsFile -UseBasicParsing -TimeoutSec 60 }
        catch { Complete-Run 'FAILED' "expected builds file not downloaded: $(Get-InnermostMessage $_.Exception)" 1 }
    } elseif (-not (Test-Path -LiteralPath $BuildsFile -PathType Leaf)) {
        Complete-Run 'FAILED' "expected builds file not found: $BuildsFile" 1
    }
    $Rows = @(Import-Csv -LiteralPath $BuildsFile)
    $Age = [int]((Get-Date) - (Get-Item -LiteralPath $BuildsFile).LastWriteTime).TotalDays
    $MyKey = Get-BuildKey -Build $Os.Build -OsName $Os.Name
    $Exp = $null
    foreach ($R in $Rows) {
        if ("$($R.build)".Trim() -notmatch '^(?:10\.0\.)?(\d{4,6})\.(\d+)$') { continue }
        $Label = "$($R.os)".Trim()
        if ((Get-BuildKey -Build ([int]$Matches[1]) -OsName $(if ($Label) { $Label } else { 'Server' })) -ne $MyKey) { continue }
        $Exp = [PSCustomObject]@{ Build = [int]$Matches[1]; Ubr = [int]$Matches[2]; Label = $Label; Kb = "$($R.kb)".Trim()
                                  Files = @("$($R.files)" -split '\|' | ForEach-Object { $_.Trim() } | Where-Object { $_ }) }
    }
    # kb goes into a folder name under WorkDir: only KB + digits (the file may come over plain HTTP)
    if ($Exp -and $Exp.Kb -and $Exp.Kb -notmatch '^KB\d{6,8}$') { Complete-Run 'FAILED' "expected builds file: kb '$($Exp.Kb)' is not like KB5012345" 1 }
    if ($Exp) {
        $script:ExpectedText = "10.0.$($Exp.Build).$($Exp.Ubr)"
        Write-Log "Expected: $($Exp.Label) $($Exp.Kb) -> $($script:ExpectedText) or newer; $($Exp.Files.Count) update file(s)"
        if ($Age -gt 35 -and $BuildsPath -notmatch '^https?://') { Write-Log "The expected builds file is $Age days old - it may be last month's." 'WARN' }
    } else {
        Write-Log "The expected builds file has no line for build $MyKey." 'WARN'
    }

    $Sccm = Get-LocalSccmState
    Write-Log "SCCM: $($Sccm.Text) (state $($Sccm.State))"

    $Pre = [PSCustomObject]@{ OsUbr = $Os.Ubr; NeedsReboot = $Pending.NeedsReboot; PendingReasons = $Pending.Reasons }
    $Queued = if ($Exp) { Get-QueuedKb -Kb $Exp.Kb -SccmText $Sccm.Text } else { '' }
    if ($Queued) { Write-Log "SCCM still has this month's update to install ($Queued): a pending reboot is not this update." 'WARN' }
    $Decision = Get-InstallDecision -Pre $Pre -Expected $Exp -SccmState $Sccm.State -SccmMissing @($Sccm.Updates).Count -Queued $Queued
    $LastReboot = if ($null -ne $State -and $State.RebootAt) { [datetime]$State.RebootAt } else { $null }
    $Next = Get-NextStep -Decision $Decision -NeedsReboot ([bool]$Pending.NeedsReboot) -PendingReasons $Pending.Reasons -SccmState $Sccm.State -NoReboot ([bool]$NoReboot) -LastRebootAt $LastReboot -Now (Get-Date) -GuardHours $RebootGuardHours
    Write-Log "Decision: $(if ($Decision.Install) { 'install' } else { $Decision.Action }) -> next step: $($Next.Step) ($($Next.Why))"

    $Behind = $Exp -and $Os.Ubr -lt $Exp.Ubr
    switch ($Next.Step) {
        'None' {
            if ($Behind -and ($Queued -or -not ($Pending.NeedsReboot -and "$($Pending.Reasons)" -match 'RebootPending|RebootRequired'))) {
                Complete-Run 'ATTENTION' "build $($Os.Version) BEHIND $($script:ExpectedText): $($Next.Why)" 3
            }
            Complete-Run 'OK' $Next.Why 0
        }
        'Guard' { Complete-Run 'ATTENTION' $Next.Why 3 }
        'Reboot' {
            if (-not $Live) { Complete-Run 'OK' "DRY RUN: would reboot - $($Next.Why)" 0 }
            Save-State ([PSCustomObject]@{ RebootAt = (Get-Date).AddSeconds($ShutdownGraceSeconds).ToString('o'); Reason = $Next.Why; BuildBefore = $Os.Version; ExpectedUbr = $(if ($Exp) { $Exp.Ubr } else { $null }); Checked = $false })
            Complete-Run 'OK' "rebooting in $ShutdownGraceSeconds s - $($Next.Why)" 0 -Rebooting
        }
    }

    # --- Install ---
    $Names = @(Select-DismPackages -Files $Exp.Files -Kb $Exp.Kb)
    if ($Names.Count -eq 0) { Complete-Run 'ATTENTION' 'no .msu or .cab file among the update files' 3 }
    $Src = Get-UpdateSource $DistributionPoint
    $SrcName = if ($Src.Kind -eq 'Http') { 'on the distribution point' } else { "in the folder $($Src.Base)" }
    $IsShare = $Src.Kind -eq 'Folder' -and $Src.Base -match '^\\\\'
    # DISM finds checkpoint .msu files in the same folder: get every file of the KB
    $Downloads = @(foreach ($F in $Exp.Files) {
        $Leaf = [System.IO.Path]::GetFileName($F)
        if ($Leaf -notmatch '\.(msu|cab)$') { continue }
        $Where = if ($Src.Kind -eq 'Http') { @(ConvertTo-DpUrls -Path $F -DpBase $Src.Base) } else { @(ConvertTo-FolderPaths -Path $F -Folder $Src.Base) }
        [PSCustomObject]@{ Name = $Leaf; Candidates = $Where; Url = ''; Path = ''; Size = [int64]0 }
    })
    foreach ($D in $Downloads) {
        $Errors = @()
        foreach ($U in $D.Candidates) {
            if ($Src.Kind -eq 'Folder') {
                if (Test-Path -LiteralPath $U -PathType Leaf) { $D.Path = $U; $D.Size = [int64](Get-Item -LiteralPath $U).Length; break }
                $Errors += "not in $U"
                continue
            }
            try {
                $Head = Invoke-WebRequest -Uri $U -Method Head -UseBasicParsing -TimeoutSec 60
                $D.Url  = $U
                $D.Size = [int64]("$($Head.Headers['Content-Length'])" -replace '\D', '0')
                break
            } catch { $Errors += "$(Get-InnermostMessage $_.Exception)" }
        }
        if (-not $D.Url -and -not $D.Path) {
            $Hint = if ("$Errors" -match '401|Unauthorized') { ' The distribution point wants a login: allow anonymous client connections on it.' }
                    elseif ($Src.Kind -eq 'Folder' -and -not (Test-Path -LiteralPath $Src.Base)) { " The folder $($Src.Base) is not readable$(if ($IsShare) { ' (the scheduled task reads shares as the computer account)' })." }
                    else { '' }
            Complete-Run 'FAILED' "$($D.Name) not found $SrcName ($($Errors -join ' | ')).$Hint" 1
        }
        Write-Log "Found $($D.Name) $SrcName ($([math]::Round($D.Size / 1MB)) MB): $(if ($D.Url) { $D.Url } else { $D.Path })" 'DEBUG'
    }
    $Total = [int64]($Downloads | Measure-Object -Property Size -Sum).Sum
    $Free  = [int64](Get-CimInstance -ClassName Win32_LogicalDisk -Filter "DeviceID='C:'").FreeSpace
    $Need  = 3 * $Total + 2GB
    if ($Free -lt $Need) { Complete-Run 'FAILED' "not enough free space on C: ($([math]::Round($Free / 1GB, 1)) GB free, needs $([math]::Round($Need / 1GB, 1)) GB)" 1 }
    $What = "$($Exp.Kb) ($($Names -join ', ')), build $($Os.Version) -> $($script:ExpectedText), $([math]::Round($Total / 1MB)) MB"
    if (-not $Live) { Complete-Run 'OK' "DRY RUN: would $(if ($Src.Kind -eq 'Http') { 'download and ' } elseif ($IsShare) { 'copy and ' })install $What, then reboot$(if ($NoReboot) { ' (no: -NoReboot)' }) - all files found $SrcName" 0 }

    $Dir = Join-Path $WorkDir "install\$($Exp.Kb)"
    $null = New-Item -ItemType Directory -Path $Dir -Force
    # A local folder is used as it is; downloads and share copies go to $Dir
    $PkgDir = if ($Src.Kind -eq 'Folder' -and -not $IsShare) { Split-Path -Path $Downloads[0].Path -Parent } else { $Dir }
    foreach ($D in $Downloads) {
        if ($PkgDir -ne $Dir) { continue }
        $Target = Join-Path $Dir $D.Name
        if ((Test-Path -LiteralPath $Target) -and $D.Size -gt 0 -and (Get-Item -LiteralPath $Target).Length -eq $D.Size) { continue }
        Write-Log "$(if ($D.Url) { 'Downloading' } else { 'Copying' }) $($D.Name) ..."
        $Sw = [Diagnostics.Stopwatch]::StartNew()
        try {
            if ($D.Url) { Invoke-WebRequest -Uri $D.Url -OutFile $Target -UseBasicParsing -TimeoutSec 3600 }
            else { Copy-Item -LiteralPath $D.Path -Destination $Target -Force }
        } catch { Complete-Run 'FAILED' "getting $($D.Name) failed: $(Get-InnermostMessage $_.Exception)" 1 }
        $Got = (Get-Item -LiteralPath $Target).Length
        if ($D.Size -gt 0 -and $Got -ne $D.Size) { Complete-Run 'FAILED' "$($D.Name) incomplete ($Got of $($D.Size) bytes)" 1 }
        Write-Log "  $([math]::Round($Got / 1MB)) MB in $([int]$Sw.Elapsed.TotalSeconds) s"
    }
    Write-Log "Installing $What (DISM, no restart) from $(if ($PkgDir -eq $Dir) { 'the downloaded copy' } else { $PkgDir }) ..."
    $DismArgs = @('/Online', '/Add-Package') + @($Names | ForEach-Object { "/PackagePath:`"$(Join-Path $PkgDir $_)`"" }) + @('/Quiet', '/NoRestart', "/LogPath:`"$(Join-Path $Dir 'dism_full.log')`"")
    $P = Start-Process -FilePath "$env:SystemRoot\System32\dism.exe" -ArgumentList $DismArgs -PassThru -NoNewWindow -RedirectStandardOutput (Join-Path $Dir 'dism.txt')
    $null = $P.Handle   # keeps the exit code readable after the process ended
    if (-not $P.WaitForExit($InstallTimeoutMinutes * 60000)) { Complete-Run 'FAILED' "DISM still running after $InstallTimeoutMinutes min (left running; see $Dir\dism.txt)" 1 }
    $Result = ConvertFrom-DismExitCode $P.ExitCode
    $Out = (@(Get-Content -LiteralPath (Join-Path $Dir 'dism.txt') -ErrorAction SilentlyContinue | Where-Object { "$_".Trim() }) | Select-Object -Last 3) -join ' | '
    Write-Log "DISM: $Result$(if ($Out) { " - $Out" })" $(if ($P.ExitCode -in 0, 3010) { 'INFO' } else { 'ERROR' })
    Get-ChildItem -LiteralPath $Dir -File | Where-Object { $_.Extension -in '.msu', '.cab' } | Remove-Item -Force -ErrorAction SilentlyContinue
    if ($P.ExitCode -notin 0, 3010) { Complete-Run 'FAILED' "$($Exp.Kb): $Result" 1 }

    if ($NoReboot) { Complete-Run 'OK' "$($Exp.Kb) $Result - no reboot (-NoReboot); reboot later to finish" 0 }
    Save-State ([PSCustomObject]@{ RebootAt = (Get-Date).AddSeconds($ShutdownGraceSeconds).ToString('o'); Reason = "$($Exp.Kb) installed"; BuildBefore = $Os.Version; ExpectedUbr = $Exp.Ubr; Checked = $false })
    Complete-Run 'OK' "$($Exp.Kb) $Result - rebooting in $ShutdownGraceSeconds s" 0 -Rebooting
} catch {
    Complete-Run 'FAILED' "$(Get-InnermostMessage $_.Exception) (line $($_.InvocationInfo.ScriptLineNumber))" 1
}
