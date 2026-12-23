#Requires -Version 5.1
# Get-SccmClientStatus.ps1 - version 1.3.0

<#
.SYNOPSIS
    Read-only check of the SCCM client on computers whose updates fail.

.DESCRIPTION
    Changes nothing. For each computer (from a waves CSV or -ComputerName):

    On the computer (Invoke-Command over WinRM, as you):
      SCCM client version and management point; the services ccmexec,
      wuauserv, bits, dosvc and TrustedInstaller; when the last software
      update scan finished; the WSUS server from policy; free space on C:;
      CBS RebootPending; every update the SCCM client lists, with its state
      and error code; the last 3 error lines of UpdatesHandler.log,
      WUAHandler.log, UpdatesDeployment.log, DataTransferService.log,
      CAS.log and CBS.log.

    On the SCCM site server (WMI, like Update-ExpectedBuilds.ps1):
      in SCCM and active, client version, the client health check result,
      the last policy request and, with -Kb, that update's status with its
      last error code and enforcement state as text ("Failed to download
      update (14)"), one entry per Windows version that has a status
      ("Win11 24H2: ..."; x64 updates only, ARM64 and Hotpatch skipped).

    With -Kb also the update's content (1.2.0): whether SCCM has it, which
    deployment package holds it, whether its folder (the content id, e.g.
    259905ae-...) is in the package source with files in it, and its state
    on each distribution point ("Install failed (3)"). Content that is not
    on a client's distribution point is what "Failed to download update
    (14)" and CAS.log "failed to download update (<content id>)" mean.

    Writes sccm_client_check.csv, sccm_site_check.csv and (with -Kb)
    sccm_content_check.csv to -OutputDir, prints short tables and shows
    them in Out-GridView. The files hold real computer and server names:
    check them before you send them anywhere.

.PARAMETER CsvPath
    A waves CSV of Staged-Reboot.ps1 (column servername). Lines whose name
    starts with # are skipped.

.PARAMETER ComputerName
    Computers to check, instead of or as well as -CsvPath.

.PARAMETER Kb
    KB number ("5143579" or "KB5143579") whose SCCM status to read for each
    computer. Without it the site check reads only client health.

.PARAMETER SiteServer
    SCCM site server. Default: SiteServer from Staged-Reboot.settings.psd1
    next to this script. Without one the site check is skipped.

.PARAMETER SiteCode
    SCCM site code. Default: read from the SMS Provider.

.PARAMETER OutputDir
    Folder for the CSV files. Default: the folder of this script.

.PARAMETER NoGridView
    Do not open Out-GridView.

.EXAMPLE
    .\Get-SccmClientStatus.ps1 -CsvPath .\workstation_waves.csv -Kb 5143579

.EXAMPLE
    .\Get-SccmClientStatus.ps1 -ComputerName pc-01, pc-02

.NOTES
    Version 1.3.0. Windows PowerShell 5.1. Needs local admin on the
    computers (WinRM) and read access to the SCCM SMS Provider.
    Exit codes: 0 = done (computers that did not answer are warnings and
    rows of the CSV), 2 = no computers, a bad CSV or a bad -Kb.
#>
[CmdletBinding()]
param(
    [string]$CsvPath,
    [string[]]$ComputerName,
    [string]$Kb,
    [string]$SiteServer,
    [string]$SiteCode,
    [string]$OutputDir,
    [switch]$NoGridView,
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


# "<![LOG[msg]LOG]!><time="09:30:12.345-120" date="12-20-2026" ..." -> "12-20-2026 09:30:12 msg".
# Any other line is returned as it is.
function ConvertFrom-CmLogLine {
    param([string]$Line)
    if ($Line -match '<!\[LOG\[(.*?)\]LOG\]!><time="(\d+:\d+:\d+)[^"]*" date="([\d-]+)"') {
        return "$($Matches[3]) $($Matches[2]) $($Matches[1])"
    }
    return $Line
}

# The last $Count error lines of a log, joined with " || " (a 0x00000000
# result and a "DTSFlag is 0x8..." line are not errors). '(no log)' when the
# file is not there.
function Get-LogErrors {
    param([string]$Path, [int]$Count = 3)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return '(no log)' }
    $Hits = @(Get-Content -LiteralPath $Path -Tail 3000 -ErrorAction SilentlyContinue |
        Where-Object { $_ -match 'error|fail|0x8[0-9A-Fa-f]{7}' -and $_ -notmatch '0x00000000|DTSFlag' } |
        Select-Object -Last $Count)
    return (@($Hits | ForEach-Object { ConvertFrom-CmLogLine $_ }) -join ' || ')
}

# An error code as 8 hex digits (0x80010002), also when WMI gives it as a
# negative Int32. '' for none.
function Format-HexCode {
    param($Code)
    if ($null -eq $Code -or "$Code" -eq '') { return '' }
    $N = [int64]$Code
    if ($N -lt 0) { $N += 4294967296 }
    return ('0x{0:X8}' -f $N)
}

# One update of the SCCM client: "KB5143579 Error 0x80010002" (the code only when not 0).
function Format-ClientUpdate {
    param([string]$ArticleID, [int]$State, $ErrorCode)
    $Names = 'None', 'Available', 'Submitted', 'Detecting', 'PreDownload', 'Downloading', 'WaitInstall', 'Installing',
             'PendingSoftReboot', 'PendingHardReboot', 'WaitReboot', 'Verifying', 'InstallComplete', 'Error',
             'WaitServiceWindow', 'WaitUserLogon', 'WaitUserLogoff', 'WaitJobUserLogon', 'WaitUserReconnect',
             'PendingUserLogoff', 'PendingUpdate', 'WaitingRetry', 'WaitPresModeOff', 'WaitForOrchestration'
    $Name = "State$State"
    if ($State -ge 0 -and $State -lt $Names.Count) { $Name = $Names[$State] }
    $Text = "KB$ArticleID $Name"
    if ($ErrorCode -and [int64]$ErrorCode -ne 0) { $Text += ' ' + (Format-HexCode $ErrorCode) }
    return $Text
}

# A WMI date of the SMS Provider (20261220093000.000000+000) as local
# "yyyy-MM-dd HH:mm". '' when empty or not a date.
function ConvertFrom-DmtfDate {
    param([string]$Value)
    if (-not $Value) { return '' }
    try { return ([Management.ManagementDateTimeConverter]::ToDateTime($Value)).ToString('yyyy-MM-dd HH:mm') }
    catch { return '' }
}

# The update enforcement state the client last reported to SCCM
# (LastEnforcementMessageID, state message topic 301) as text. '' for none.
function Format-EnforcementMessage {
    param($Id)
    if ($null -eq $Id -or "$Id" -eq '' -or [int]$Id -eq 0) { return '' }
    $Text = @{
        1 = 'Enforcement started'; 2 = 'Waiting for content'; 3 = 'Waiting for another installation'
        4 = 'Waiting for maintenance window'; 5 = 'Restart required before installing'; 6 = 'General failure'
        7 = 'Pending installation'; 8 = 'Installing update'; 9 = 'Pending system restart'
        10 = 'Successfully installed update'; 11 = 'Failed to install update'; 12 = 'Downloading update'
        13 = 'Downloaded update'; 14 = 'Failed to download update'
    }
    if ($Text.ContainsKey([int]$Id)) { return "$($Text[[int]$Id]) ($Id)" }
    return "enforcement message $Id"
}

# Short Windows version of an update title: "Win11 24H2", "Server 24H2";
# any other title is returned as it is.
function Get-CiLabel {
    param([string]$Title)
    if ($Title -match 'Windows 11,? version (\w+)') { return "Win11 $($Matches[1])" }
    if ($Title -match 'Windows 10,? version (\w+)') { return "Win10 $($Matches[1])" }
    if ($Title -match 'server operating system,? version (\w+)') { return "Server $($Matches[1])" }
    if ($Title -match 'Windows Server (\d{4})') { return "Server $($Matches[1])" }
    return $Title
}

# KB status of one computer from one part per update (Label, Text; an empty
# Text = no status): only the parts with a status, "Label: Text; ...".
# 'no status' when none has one, '' when there is no update.
function Join-KbStatus {
    param([object[]]$Parts)
    $All = @($Parts | Where-Object { $_ })
    if ($All.Count -eq 0) { return '' }
    $With = @($All | Where-Object { $_.Text })
    if ($With.Count -eq 0) { return 'no status' }
    return (@($With | ForEach-Object { "$($_.Label): $($_.Text)" }) -join '; ')
}

# Runs ON the computer (sent with Invoke-Command). Reads only; never throws.
function Get-LocalSccmStatus {
    function Get-Cim {
        param([string]$Namespace, [string]$Class, [string]$Filter)
        try {
            if ($Filter) { return @(Get-CimInstance -Namespace $Namespace -ClassName $Class -Filter $Filter -ErrorAction Stop) }
            return @(Get-CimInstance -Namespace $Namespace -ClassName $Class -ErrorAction Stop)
        } catch { return @() }
    }
    $Logs     = Join-Path $env:windir 'CCM\Logs'
    $Updates  = @(Get-Cim 'root\ccm\clientsdk' 'CCM_SoftwareUpdate')
    $Scan     = @(Get-Cim 'root\ccm\scanagent' 'CCM_ScanUpdateSourceHistory') | Sort-Object LastCompletionTime -Descending | Select-Object -First 1
    $Client   = @(Get-Cim 'root\ccm' 'SMS_Client') | Select-Object -First 1
    $Mp       = @(Get-Cim 'root\ccm' 'SMS_Authority') | Select-Object -First 1
    $Disk     = @(Get-Cim 'root\cimv2' 'Win32_LogicalDisk' "DeviceID='C:'") | Select-Object -First 1
    $Wu       = Get-ItemProperty -Path 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate' -ErrorAction SilentlyContinue
    $Services = foreach ($Name in 'ccmexec', 'wuauserv', 'bits', 'dosvc', 'TrustedInstaller') {
        $S = Get-Service -Name $Name -ErrorAction SilentlyContinue
        if ($S) { "$Name=$($S.Status)" } else { "$Name=missing" }
    }
    $LastScan = ''
    if ($Scan -and $Scan.LastCompletionTime) { $LastScan = ([datetime]$Scan.LastCompletionTime).ToString('yyyy-MM-dd HH:mm') }
    $FreeGB = ''
    if ($Disk) { $FreeGB = [math]::Round($Disk.FreeSpace / 1GB, 1) }
    $UpdateText = @($Updates | ForEach-Object { Format-ClientUpdate $_.ArticleID ([int]$_.EvaluationState) $_.ErrorCode }) -join ', '
    if ($Client -and $Updates.Count -eq 0) { $UpdateText = 'no missing updates' }
    [pscustomobject]@{
        Computer          = $env:COMPUTERNAME
        ClientVersion     = $Client.ClientVersion
        ManagementPoint   = $Mp.CurrentManagementPoint
        Services          = $Services -join ' '
        LastScan          = $LastScan
        WsusServer        = $Wu.WUServer
        FreeGB            = $FreeGB
        CbsRebootPending  = Test-Path -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending'
        Updates           = $UpdateText
        UpdatesHandler    = Get-LogErrors (Join-Path $Logs 'UpdatesHandler.log')
        WUAHandler        = Get-LogErrors (Join-Path $Logs 'WUAHandler.log')
        UpdatesDeployment = Get-LogErrors (Join-Path $Logs 'UpdatesDeployment.log')
        Download          = Get-LogErrors (Join-Path $Logs 'DataTransferService.log')
        CAS               = Get-LogErrors (Join-Path $Logs 'CAS.log')
        CBS               = Get-LogErrors (Join-Path $env:windir 'Logs\CBS\CBS.log')
        Note              = ''
    }
}

# The script block sent to the computers: the helpers above plus the call.
function New-RemoteBlock {
    $Text = foreach ($F in 'ConvertFrom-CmLogLine', 'Get-LogErrors', 'Format-HexCode', 'Format-ClientUpdate', 'Get-LocalSccmStatus') {
        "function $F {`r`n$((Get-Item -LiteralPath "function:$F").Definition)`r`n}"
    }
    return [scriptblock]::Create(((@($Text) + 'Get-LocalSccmStatus') -join "`r`n"))
}

# State of a package on a distribution point (SMS_PackageStatusDistPointsSummarizer.State) as text.
function Format-DpState {
    param($State)
    $Names = 'Installed', 'Install pending', 'Install retrying', 'Install failed', 'Removal pending', 'Removal retrying', 'Removal failed', 'Content updating', 'Content monitoring'
    if ($null -ne $State -and "$State" -match '^\d+$' -and [int]$State -lt $Names.Count) { return "$($Names[[int]$State]) ($State)" }
    return "state $State"
}

# Server name of a distribution point from its NAL path
# (["Display=\\DP01.corp\"]MSWNET:["SMS_SITE=PS1"]\\DP01.corp\ -> DP01.corp).
function Get-NalServer {
    param([string]$NalPath)
    if ($NalPath -match '\\\\([A-Za-z0-9._-]+)') { return $Matches[1] }
    return $NalPath
}

# Content of the -Kb updates: which deployment package holds it, whether its
# folder is in the package source, and its state on each distribution point.
# One row per distribution point, else one row per update content with a Note.
# $Query: { param($Namespace, $Query) ... } returning SMS Provider objects.
function Get-ContentStatus {
    param([scriptblock]$Query, [string]$Ns, [object[]]$Ci)
    foreach ($I in @($Ci)) {
        $Base = [ordered]@{
            Update             = (Get-CiLabel $I.LocalizedDisplayName)
            Kb                 = "KB$($I.ArticleID)"
            ContentProvisioned = $(if ($I.IsContentProvisioned) { 'yes' } else { 'no' })
            ContentId          = ''
            Package            = ''
            SourceFolder       = ''
            DistributionPoint  = ''
            State              = ''
            LastCopied         = ''
            Note               = ''
        }
        $Contents = @(& $Query $Ns "SELECT ContentID, ContentUniqueID FROM SMS_CIToContent WHERE CI_ID = $([int]$I.CI_ID)")
        if ($Contents.Count -eq 0) {
            $Row = [pscustomobject]$Base; $Row.Note = 'no content in SCCM for this update (not downloaded)'; $Row; continue
        }
        foreach ($C in $Contents) {
            $Packages = @(& $Query $Ns "SELECT PackageID FROM SMS_PackageToContent WHERE ContentID = $([int]$C.ContentID)")
            if ($Packages.Count -eq 0) {
                $Row = [pscustomobject]$Base; $Row.ContentId = "$($C.ContentUniqueID)"
                $Row.Note = 'content in no deployment package: download the update into a package and distribute it'
                $Row; continue
            }
            foreach ($Pk in $Packages) {
                $Id = "$($Pk.PackageID)"
                if ($Id -notmatch '^[A-Za-z0-9]{8}$') {
                    $Row = [pscustomobject]$Base; $Row.ContentId = "$($C.ContentUniqueID)"; $Row.Note = "'$Id' is not a package id - skipped"; $Row; continue
                }
                $P = @(& $Query $Ns "SELECT PackageID, Name, PkgSourcePath FROM SMS_SoftwareUpdatesPackage WHERE PackageID = '$Id'") | Select-Object -First 1
                $PackageText = $Id
                $Folder = ''
                if ($P) {
                    $PackageText = "$($P.Name) ($Id)"
                    if ($P.PkgSourcePath -and $C.ContentUniqueID) {
                        $Path = Join-Path "$($P.PkgSourcePath)" "$($C.ContentUniqueID)"
                        try {
                            if (Test-Path -LiteralPath $Path -PathType Container) {
                                $Files = @(Get-ChildItem -LiteralPath $Path -File -Recurse -ErrorAction Stop).Count
                                $Folder = $(if ($Files -gt 0) { "ok ($Files file(s))" } else { 'empty' })
                            } else { $Folder = 'missing' }
                        } catch { $Folder = "not readable: $($_.Exception.Message)" }
                    }
                }
                $Dps = @(& $Query $Ns "SELECT ServerNALPath, State, LastCopied FROM SMS_PackageStatusDistPointsSummarizer WHERE PackageID = '$Id'")
                if ($Dps.Count -eq 0) {
                    $Row = [pscustomobject]$Base; $Row.ContentId = "$($C.ContentUniqueID)"; $Row.Package = $PackageText; $Row.SourceFolder = $Folder
                    $Row.Note = 'package on no distribution point: distribute it'
                    $Row; continue
                }
                foreach ($D in $Dps) {
                    $Row = [pscustomobject]$Base
                    $Row.ContentId         = "$($C.ContentUniqueID)"
                    $Row.Package           = $PackageText
                    $Row.SourceFolder      = $Folder
                    $Row.DistributionPoint = Get-NalServer "$($D.ServerNALPath)"
                    $Row.State             = Format-DpState $D.State
                    $Row.LastCopied        = ConvertFrom-DmtfDate $D.LastCopied
                    if ("$($D.State)" -ne '0') { $Row.Note = 'content not on this distribution point yet: clients that use it cannot download the update' }
                    $Row
                }
            }
        }
    }
}

# Client health and the -Kb status of each computer, from the SMS Provider,
# and (1.2.0) the -Kb content check: { Computers = rows; Content = rows }.
function Get-SiteSccmStatus {
    param([string]$SiteServer, [string]$SiteCode, [string[]]$Computers, [string]$Kb)
    $Scopes = @{}
    # Like Update-ExpectedBuilds.ps1: English titles (LocaleID MS\409), whatever the server's language.
    $Wql = {
        param([string]$Namespace, [string]$Query)
        $Scope = $Scopes[$Namespace]
        if (-not $Scope) {
            $Scope = New-Object Management.ManagementScope("\\$SiteServer\$Namespace")
            $Scope.Connect()
            $Scopes[$Namespace] = $Scope
        }
        $Context = New-Object Management.ManagementNamedValueCollection
        $Context.Add('LocaleID', 'MS\409')
        $Options = New-Object Management.EnumerationOptions
        $Options.Context = $Context
        $Searcher = New-Object Management.ManagementObjectSearcher($Scope, (New-Object Management.ObjectQuery($Query)), $Options)
        try { foreach ($Item in $Searcher.Get()) { $Item } } finally { $Searcher.Dispose() }
    }
    if (-not $SiteCode) {
        $Loc = @(& $Wql 'root\sms' 'SELECT * FROM SMS_ProviderLocation') | Where-Object { $_.ProviderForLocalSite } | Select-Object -First 1
        if (-not $Loc) { throw "no SMS Provider for the local site on $SiteServer - pass -SiteCode" }
        $SiteCode = $Loc.SiteCode
    }
    $Ns = "root\sms\site_$SiteCode"
    $Ci = @()
    if ($Kb) {
        $Ci = @(& $Wql $Ns "SELECT CI_ID, ArticleID, LocalizedDisplayName, IsContentProvisioned FROM SMS_SoftwareUpdate WHERE ArticleID = '$Kb'" |
            Where-Object { $_.LocalizedDisplayName -match 'x64' -and $_.LocalizedDisplayName -notmatch 'arm64|Hotpatch' })
        if ($Ci.Count -eq 0) { Write-Warning "KB$Kb`: no x64 update with that number in SCCM" }
    }
    $Content = @()
    if ($Ci.Count -gt 0) {
        try { $Content = @(Get-ContentStatus -Query $Wql -Ns $Ns -Ci $Ci) }
        catch { Write-Warning "content check failed: $($_.Exception.Message)" }
    }
    $Health = @{ 1 = 'Not yet evaluated'; 2 = 'Not applicable'; 3 = 'Evaluation failed'; 4 = 'Remediation failed'; 5 = 'Dependency failed'; 6 = 'Remediated'; 7 = 'Passed' }
    $Status = 'Unknown', 'Not required', 'Required (missing)', 'Installed'
    $Rows = foreach ($C in $Computers) {
        $Short = ($C -split '\.')[0]
        $R = $null; $HealthText = ''; $LastEval = ''; $LastPolicy = ''; $KbText = ''; $Note = ''
        try {
            $R = @(& $Wql $Ns "SELECT ResourceID, Active, Client, ClientVersion FROM SMS_R_System WHERE Name = '$Short'") | Select-Object -First 1
            if (-not $R) { $Note = 'not in SCCM' }
            else {
                $H = @(& $Wql $Ns "SELECT * FROM SMS_G_System_CH_ClientSummary WHERE ResourceID = $($R.ResourceID)") | Select-Object -First 1
                if ($H) {
                    $HealthText = "$($H.LastHealthEvaluationResult)"
                    if ($Health.ContainsKey([int]$H.LastHealthEvaluationResult)) { $HealthText = $Health[[int]$H.LastHealthEvaluationResult] }
                    $LastEval   = ConvertFrom-DmtfDate $H.LastHealthEvaluation
                    $LastPolicy = ConvertFrom-DmtfDate $H.LastPolicyRequest
                }
                $Parts = foreach ($I in $Ci) {
                    $U = @(& $Wql $Ns "SELECT * FROM SMS_UpdateComplianceStatus WHERE CI_ID = $($I.CI_ID) AND MachineID = $($R.ResourceID)") | Select-Object -First 1
                    $Text = ''
                    if ($U) {
                        $Text = 'Unknown'
                        if ([int]$U.Status -ge 0 -and [int]$U.Status -lt $Status.Count) { $Text = $Status[[int]$U.Status] }
                        if ($U.LastErrorCode -and [int64]$U.LastErrorCode -ne 0) { $Text += ' ' + (Format-HexCode $U.LastErrorCode) }
                        $Message = Format-EnforcementMessage $U.LastEnforcementMessageID
                        if ($Message) { $Text += ", $Message" }
                        $Checked = ConvertFrom-DmtfDate $U.LastStatusCheckTime
                        if ($Checked) { $Text += ", checked $Checked" }
                    }
                    [pscustomobject]@{ Label = (Get-CiLabel $I.LocalizedDisplayName); Text = $Text }
                }
                $KbText = Join-KbStatus @($Parts)
            }
        } catch { $Note = "SCCM query failed: $($_.Exception.Message)" }
        [pscustomobject]@{
            Computer          = $Short
            InSccm            = [bool]$R
            Active            = $R.Active
            ClientVersion     = $R.ClientVersion
            ClientHealth      = $HealthText
            LastHealthEval    = $LastEval
            LastPolicyRequest = $LastPolicy
            KbStatus          = $KbText
            Note              = $Note
        }
    }
    return [pscustomobject]@{ Computers = @($Rows); Content = @($Content) }
}

# Dot-sourced (for testing the functions): stop here.
if ($MyInvocation.InvocationName -eq '.') { return }

$Here = Split-Path -Parent $MyInvocation.MyCommand.Path
if (-not $OutputDir) { $OutputDir = $Here }

$Kb = ("$Kb" -replace '^\s*KB', '').Trim()
if ($Kb -and $Kb -notmatch '^\d{6,8}$') { Write-Host "ERROR: -Kb '$Kb' is not a KB number (e.g. 5143579)." -ForegroundColor Red; exit 2 }

$Names = @()
if ($ComputerName) { $Names += @($ComputerName) }
if ($CsvPath) {
    if (-not (Test-Path -LiteralPath $CsvPath -PathType Leaf)) { Write-Host "ERROR: CSV $CsvPath not found." -ForegroundColor Red; exit 2 }
    $Rows = @(Import-Csv -LiteralPath $CsvPath)
    if ($Rows.Count -gt 0 -and @($Rows[0].PSObject.Properties.Name) -notcontains 'servername') {
        Write-Host "ERROR: $CsvPath has no column servername (the waves CSV of Staged-Reboot.ps1)." -ForegroundColor Red; exit 2
    }
    $Names += @($Rows | ForEach-Object { "$($_.servername)".Trim() } | Where-Object { $_ -and $_ -notmatch '^#' })
}
$Names = @($Names | Where-Object { $_ } | Sort-Object -Unique)
$Bad = @($Names | Where-Object { $_ -notmatch '^[A-Za-z0-9._-]+$' })
foreach ($B in $Bad) { Write-Warning "skipped '$B': not a computer name" }
$Names = @($Names | Where-Object { $Bad -notcontains $_ })
if ($Names.Count -eq 0) { Write-Host 'ERROR: no computers - give -CsvPath <waves CSV> or -ComputerName.' -ForegroundColor Red; exit 2 }

if (-not $SiteServer) {
    $SettingsPath = Join-Path $Here 'Staged-Reboot.settings.psd1'
    $Settings = @{}
    if (Test-Path -LiteralPath $SettingsPath -PathType Leaf) {
        try { $Settings = Import-PowerShellDataFile -LiteralPath $SettingsPath -ErrorAction Stop }
        catch { Write-Warning "settings file $SettingsPath could not be read: $($_.Exception.Message)" }
    }
    $globalHelper = Join-Path $Here '..\Common\Get-GlobalSettings.ps1'
    if (Test-Path -LiteralPath $globalHelper) { . $globalHelper; $Settings = Add-GlobalSettings $Settings }
    $SiteServer = [string]$Settings.SiteServer
}

# 1. On each computer
Write-Host "Checking the SCCM client on $($Names.Count) computer(s)..."
$Failed = $null
# Same columns on every row (Export-Csv takes them from the first row)
$Columns = 'Computer', 'ClientVersion', 'ManagementPoint', 'Services', 'LastScan', 'WsusServer', 'FreeGB', 'CbsRebootPending', 'Updates',
           'UpdatesHandler', 'WUAHandler', 'UpdatesDeployment', 'Download', 'CAS', 'CBS', 'Note'
$Client = @(Invoke-Command -ComputerName $Names -ScriptBlock (New-RemoteBlock) -ErrorAction SilentlyContinue -ErrorVariable Failed |
    Select-Object -Property $Columns)
foreach ($F in @($Failed)) { if ($F) { Write-Warning $F.Exception.Message } }
$Answered = @($Client | ForEach-Object { "$($_.Computer)".ToUpper() })
$Answers  = $Client.Count
foreach ($N in $Names) {
    if ($Answered -notcontains ($N -split '\.')[0].ToUpper()) {
        $Client += [pscustomobject]@{ Computer = $N; Note = 'no answer over WinRM (see the warnings)' } | Select-Object -Property $Columns
    }
}
Write-Host "$Answers of $($Names.Count) computer(s) answered."

# 2. On the SCCM site server
$Site = @()
$Content = @()
if ($SiteServer) {
    Write-Host "Reading SCCM on $SiteServer..."
    try {
        $SiteResult = Get-SiteSccmStatus -SiteServer $SiteServer -SiteCode $SiteCode -Computers $Names -Kb $Kb
        $Site    = @($SiteResult.Computers)
        $Content = @($SiteResult.Content)
    } catch { Write-Warning "SCCM site check failed: $($_.Exception.Message)" }
} else {
    Write-Warning 'No SCCM site server (-SiteServer, or SiteServer in Staged-Reboot.settings.psd1): site check skipped.'
}

# 3. Files, a short table, the grids
if (-not (Test-Path -LiteralPath $OutputDir)) { $null = New-Item -ItemType Directory -Path $OutputDir -Force }
$ClientCsv = Join-Path $OutputDir 'sccm_client_check.csv'
$SiteCsv   = Join-Path $OutputDir 'sccm_site_check.csv'
$ContentCsv = Join-Path $OutputDir 'sccm_content_check.csv'
$Client = @($Client | Sort-Object Computer)
$Client | Export-Csv -LiteralPath $ClientCsv -NoTypeInformation -Encoding UTF8
Write-Host "Written: $ClientCsv"
if ($Site.Count -gt 0) {
    $Site | Export-Csv -LiteralPath $SiteCsv -NoTypeInformation -Encoding UTF8
    Write-Host "Written: $SiteCsv"
}
if ($Content.Count -gt 0) {
    $Content | Export-Csv -LiteralPath $ContentCsv -NoTypeInformation -Encoding UTF8
    Write-Host "Written: $ContentCsv"
}
$Client | Format-Table Computer, ClientVersion, LastScan, FreeGB, Updates, Note -AutoSize | Out-String -Width 300 | Write-Host
if ($Site.Count -gt 0) { $Site | Format-Table Computer, InSccm, Active, ClientHealth, LastPolicyRequest, KbStatus, Note -AutoSize | Out-String -Width 300 | Write-Host }
if ($Content.Count -gt 0) {
    Write-Host "Content of KB$Kb (deployment package, source folder, distribution points):"
    $Content | Format-Table Update, Package, SourceFolder, DistributionPoint, State, LastCopied, Note -AutoSize | Out-String -Width 300 | Write-Host
    $Problems = @($Content | Where-Object { $_.Note })
    if ($Problems.Count -gt 0) { Write-Host "$($Problems.Count) content problem(s) - see Note. Clients fail with 'Failed to download update (14)' until the content is on their distribution point." -ForegroundColor Yellow }
}
Write-Host 'The CSV files hold real computer and server names: check them before you send them anywhere.' -ForegroundColor Yellow
if (-not $NoGridView) {
    try {
        $Client | Out-GridView -Title 'SCCM client - on each computer'
        if ($Site.Count -gt 0) { $Site | Out-GridView -Title 'SCCM site - client health and update status' }
        if ($Content.Count -gt 0) { $Content | Out-GridView -Title "SCCM content of KB$Kb - package and distribution points" }
    } catch { Write-Warning "Out-GridView not available: $($_.Exception.Message)" }
}
exit 0
