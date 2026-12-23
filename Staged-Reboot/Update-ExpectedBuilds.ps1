#Requires -Version 5.1
# Update-ExpectedBuilds.ps1 - version 1.12.0

<#
.SYNOPSIS
    Writes expected_builds.csv for Staged-Reboot.ps1 from SCCM.

.DESCRIPTION
    For each Windows Server version (2016, 2019, 2022, 2025) and, since
    1.11.0, each Windows 11 version (23H2, 24H2, 25H2 - workstations) the
    script:
      1. Asks the SCCM SMS Provider for the newest DEPLOYED cumulative update
         for that version (Preview, Dynamic and .NET updates are skipped).
      2. Asks SCCM which computers report that update as installed.
      3. Reads the real build (CurrentBuildNumber.UBR) from up to -SampleSize
         of those computers over the remote registry (or PowerShell
         remoting when the registry is disabled) - the same way
         Staged-Reboot.ps1 reads it after a reboot.
      4. Writes the most common build per version to -OutputPath.
      5. Finds the update's files (.cab / .msu) in the source folder of the
         SCCM deployment package that holds it, and writes their paths to
         the "files" column. Staged-Reboot.ps1 -InstallOnly installs them
         on servers that SCCM does not patch. A version whose files are not
         found still gets its build - only the install is not possible.

    Where the build comes from, first match wins (SCCM itself stores no
    build numbers; no internet access is needed for any of them):
      a. The update title, when it ends with the build, e.g. (26100.33822).
      b. The update file (since 1.10.0): the version of Package_for_RollupFix
         in its update.mum (expand.exe, no elevation). A combined update
         (servicing stack + cumulative update) holds the cumulative update
         as an inner .cab named after the KB: that one is unpacked to the
         temp folder (a few hundred MB, removed afterwards) and read.
         This works on Patch Tuesday, before any server has the update.
      c. Steps 2-3: servers that SCCM reports as having it installed.

    Not confirmed yet: when neither the title, the update file (not
    downloaded, or no access to the package source) nor a server gives the
    build. Then the version's line in the current file (last month's
    build, KB and files) is KEPT, with a yellow
    "NOT CONFIRMED YET" line and exit code 3: servers below that build still
    show BEHIND, servers that already have the new update show OK. Run the
    script again once a server of that version has the new update.
    A version with no line in the current file is left OUT (Staged-Reboot.ps1
    reports those servers as NO BASELINE).

    The previous file is kept as <OutputPath>.bak.
    Output is console only (no log file). Computer names are shown only
    with -Verbose.

    Exit codes:
      0  File written, every version that has a deployed update was confirmed
      1  Nothing confirmed - file not changed
      2  SCCM could not be queried - file not changed
      3  File written, but at least one version is not confirmed: its line was
         kept from the previous file, or it is missing (see the yellow lines)

.PARAMETER SiteServer
    SCCM server that hosts the SMS Provider (usually the primary site server).
    When left out: SiteServer from Staged-Reboot.settings.psd1 next to this
    script.

.PARAMETER SiteCode
    Three-character site code. Found automatically when left out.

.PARAMETER OutputPath
    File to write. Default: ExpectedBuildsPath from Staged-Reboot.settings.psd1,
    else expected_builds.csv next to this script - the file Staged-Reboot.ps1
    in the same folder reads without -ExpectedBuildsPath (1.11.1; before,
    a fixed C:\Scripts\stage-reboot\expected_builds.csv).

.PARAMETER SampleSize
    How many reference servers to read per Windows version (1-10, default 3).
    The build most of them report wins; ties go to the LOWER build.

.PARAMETER MaxCandidates
    How many SCCM-compliant servers to try per version before giving up
    (default 20). Servers are tried in random order.

.PARAMETER NoWrite
    Show the result only, do not change the file.

.PARAMETER IncludeNotDeployed
    Also use cumulative updates that have no SCCM deployment (newest
    non-expired one per version). Still needs servers that SCCM reports as
    having it installed.

.EXAMPLE
    .\Update-ExpectedBuilds.ps1 -SiteServer sccm01 -NoWrite
    Shows what would be written.

.EXAMPLE
    .\Update-ExpectedBuilds.ps1 -NoWrite
    The same, with SiteServer from Staged-Reboot.settings.psd1.

.EXAMPLE
    .\Update-ExpectedBuilds.ps1 -SiteServer sccm01
    Writes expected_builds.csv next to the script

.EXAMPLE
    .\Update-ExpectedBuilds.ps1 -SiteServer sccm01 -Verbose
    Also shows which reference servers were read.

.NOTES
    Version 1.12.0. Windows PowerShell 5.1.
    The "files" column also needs read access to the deployment package
    source share (the paths are checked with Test-Path).
    Needs: read access to the SCCM SMS Provider (WMI/DCOM to SiteServer),
    and the same access to servers that Staged-Reboot.ps1 needs: remote
    registry (TCP 445), or PowerShell remoting (WinRM, TCP 5985) when the
    Remote Registry service is disabled. Run it as the same admin account.
    Windows Server 2012 R2 and older are not covered.
    Windows 11 lines (os label without "Server", e.g. "Windows 11 24H2") are
    read from SCCM like the server lines (1.11.0): x64 cumulative updates
    only (ARM64 and Hotpatch updates are skipped). Server 2025 and Windows 11
    24H2 share build 26100 but get their own update, matched by the title.
    A client line in the current file is replaced when SCCM gives a line for
    that Windows version, else kept as it is (e.g. Windows 10, by hand).
#>
[CmdletBinding()]
param(
    [string]$SiteServer,   # default: SiteServer in Staged-Reboot.settings.psd1

    [ValidatePattern('^[A-Za-z0-9]{3}$')]
    [string]$SiteCode,

    [string]$OutputPath,   # default: ExpectedBuildsPath in the settings file, else expected_builds.csv next to the script

    [ValidateRange(1, 10)]
    [int]$SampleSize = 3,

    [ValidateRange(1, 200)]
    [int]$MaxCandidates = 20,

    [switch]$NoWrite,

    [switch]$IncludeNotDeployed,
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


$ErrorActionPreference = 'Continue'

# Windows versions covered. Pattern is matched against the SCCM update title.
# Server 2022 and 2025 CUs are also titled "Microsoft server operating system version 21H2 / 24H2".
# Windows 11 (1.11.0): labels without "Server" are client lines for Staged-Reboot.ps1;
# Windows 11 24H2 shares build 26100 with Server 2025, so updates are matched by title, not build.
$OsMap = @(
    [PSCustomObject]@{ Os = 'Windows Server 2016'; Build = 14393; Pattern = 'Windows Server 2016' }
    [PSCustomObject]@{ Os = 'Windows Server 2019'; Build = 17763; Pattern = 'Windows Server 2019' }
    [PSCustomObject]@{ Os = 'Windows Server 2022'; Build = 20348; Pattern = 'Windows Server 2022|server operating system,? version 21H2' }
    [PSCustomObject]@{ Os = 'Windows Server 2025'; Build = 26100; Pattern = 'Windows Server 2025|server operating system,? version 24H2' }
    [PSCustomObject]@{ Os = 'Windows 11 23H2'; Build = 22631; Pattern = 'Windows 11,? version 23H2' }
    [PSCustomObject]@{ Os = 'Windows 11 24H2'; Build = 26100; Pattern = 'Windows 11,? version 24H2' }
    [PSCustomObject]@{ Os = 'Windows 11 25H2'; Build = 26200; Pattern = 'Windows 11,? version 25H2' }
)

# The $OsMap entry an update title belongs to, or $null when the title is not
# a cumulative update we use (Preview, .NET, Dynamic, ARM64 and Hotpatch skipped).
function Get-TitleOs {
    param([string]$Title)
    if ($Title -notmatch 'Cumulative Update' -or $Title -match 'Preview|\.NET|Dynamic|arm64|Hotpatch') { return $null }
    foreach ($O in $OsMap) { if ($Title -match $O.Pattern) { return $O } }
    return $null
}

# Most common value; on a tie the lowest one (fail-safe: never pick a build
# that only a minority of reference servers have).
function Select-CommonUbr {
    param([int[]]$Ubr)
    $Top = $Ubr | Group-Object |
        Sort-Object @{ Expression = 'Count'; Descending = $true }, @{ Expression = { [int]$_.Name }; Descending = $false } |
        Select-Object -First 1
    return [int]$Top.Name
}

# A version whose newest update's build cannot be confirmed yet keeps its
# server line from the current file (instead of being left out, which drops
# the baseline every Patch Tuesday until a server has the new update).
# Returns $null when the file has no line for that Windows build (e.g. 20348),
# else the line to write (os = this version's label, build without "10.0.")
# and SameKb = the line is already for $Kb (confirmed by an earlier run).
# Pure function.
function Get-KeptRow {
    param([object[]]$Rows, [string]$Os, [int]$Build, [string]$Kb)
    $IsClient = $Os -notmatch 'Server'
    foreach ($R in @($Rows)) {
        if ($null -eq $R) { continue }
        if (("$($R.os)" -notmatch 'Server') -ne $IsClient) { continue }   # Server 2025 and Windows 11 24H2 share build 26100
        if ("$($R.build)".Trim() -notmatch '^(?:10\.0\.)?(\d{4,6})\.(\d+)$' -or [int]$Matches[1] -ne $Build) { continue }
        $B = "$($Matches[1]).$($Matches[2])"
        $K = "$($R.kb)".Trim()
        return [PSCustomObject]@{
            Row    = [PSCustomObject]@{ os = $Os; build = $B; kb = $K; released = "$($R.released)".Trim(); files = "$($R.files)" }
            SameKb = [bool]($K -and $K -eq $Kb)
        }
    }
    return $null
}

# Quick TCP 445 check so an offline server does not stall the remote registry call.
function Test-Smb {
    param([string]$Name, [int]$TimeoutMs = 1500)
    $Client = New-Object Net.Sockets.TcpClient
    try {
        $Async = $Client.BeginConnect($Name, 445, $null, $null)
        return ($Async.AsyncWaitHandle.WaitOne($TimeoutMs) -and $Client.Connected)
    } catch { return $false } finally { $Client.Close() }
}

# Reads CurrentBuildNumber and UBR over the remote registry, or through
# PowerShell remoting (WinRM) when the Remote Registry service is disabled.
# $null on failure.
function Get-RemoteBuild {
    param([string]$Name)
    $Hklm = $null; $Key = $null
    try {
        $Hklm = [Microsoft.Win32.RegistryKey]::OpenRemoteBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, $Name)
        $Key  = $Hklm.OpenSubKey('SOFTWARE\Microsoft\Windows NT\CurrentVersion')
        if ($Key) { return [PSCustomObject]@{ Build = [int]$Key.GetValue('CurrentBuildNumber'); Ubr = [int]$Key.GetValue('UBR') } }
    } catch {
        Write-Verbose "  $Name : registry read failed: $("$($_.Exception.Message)".Trim())"
    } finally {
        if ($Key)  { $Key.Close() }
        if ($Hklm) { $Hklm.Close() }
    }
    try {
        $Opt = New-PSSessionOption -OpenTimeout 15000 -OperationTimeout 30000 -NoMachineProfile
        $R = Invoke-Command -ComputerName $Name -SessionOption $Opt -ErrorAction Stop -ScriptBlock {
            $Cv = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
            [PSCustomObject]@{ Build = "$($Cv.CurrentBuildNumber)"; Ubr = "$($Cv.UBR)" }
        }
        if ($R.Build -notmatch '^\d+$' -or $R.Ubr -notmatch '^\d+$') { throw "unusable values '$($R.Build)' / '$($R.Ubr)'" }
        Write-Verbose "  $Name : read through PowerShell remoting"
        return [PSCustomObject]@{ Build = [int]$R.Build; Ubr = [int]$R.Ubr }
    } catch {
        Write-Verbose "  $Name : PowerShell remoting failed: $("$($_.Exception.Message)".Trim())"
        return $null
    }
}

$ScopeCache = @{}   # namespace -> connected scope: one connection per run, not per query
function Invoke-Wql {
    param([string]$Namespace, [string]$Query)
    # The SMS Provider returns localized properties (LocalizedDisplayName) in the
    # language named by the "LocaleID" context value - not the WMI connection
    # locale. Without it a server with Hebrew regional settings gets Hebrew
    # titles. Get-WmiObject cannot pass a context, so use the .NET searcher.
    # MS\409 = English (United States).
    $Scope = $ScopeCache[$Namespace]
    if (-not $Scope) {
        $Scope = New-Object Management.ManagementScope("\\$SiteServer\$Namespace")
        $Scope.Connect()
        $ScopeCache[$Namespace] = $Scope
    }
    $Context = New-Object Management.ManagementNamedValueCollection
    $Context.Add('LocaleID', 'MS\409')
    $Options = New-Object Management.EnumerationOptions
    $Options.Context = $Context
    $Searcher = New-Object Management.ManagementObjectSearcher($Scope, (New-Object Management.ObjectQuery($Query)), $Options)
    try { foreach ($Item in $Searcher.Get()) { $Item } } finally { $Searcher.Dispose() }
}

# Files of an update (CI_ID) in the source folders of the deployment packages
# that hold it: <package source>\<ContentUniqueID>\<file name>. Only .cab and
# .msu (.psf express files cannot be installed with DISM). Never throws.
# Returns Paths (existing files) and Notes (why something is missing).
function Get-UpdateFiles {
    param([string]$Namespace, [int]$CiId)
    $Paths = New-Object System.Collections.Generic.List[string]
    $Notes = New-Object System.Collections.Generic.List[string]
    try {
        $Links = @(Invoke-Wql $Namespace "SELECT ContentID, ContentUniqueID FROM SMS_CIToContent WHERE CI_ID = $CiId")
        if ($Links.Count -eq 0) { $Notes.Add('SCCM lists no content for this update') }
        foreach ($Link in $Links) {
            $Names = @(Invoke-Wql $Namespace "SELECT FileName FROM SMS_CIContentFiles WHERE ContentID = $($Link.ContentID)" |
                ForEach-Object { [string]$_.FileName } | Where-Object { $_ -match '\.(cab|msu)$' })
            if ($Names.Count -eq 0) { continue }
            $Packages = @(Invoke-Wql $Namespace "SELECT PackageID FROM SMS_PackageToContent WHERE ContentID = $($Link.ContentID)")
            if ($Packages.Count -eq 0) { $Notes.Add("$($Names -join ', '): in no deployment package (not downloaded)"); continue }
            $Found = $false
            foreach ($P in $Packages) {
                $Source = [string](@(Invoke-Wql $Namespace "SELECT PkgSourcePath FROM SMS_SoftwareUpdatesPackage WHERE PackageID = '$($P.PackageID)'") | Select-Object -First 1).PkgSourcePath
                if (-not $Source) { continue }
                $Dir = Join-Path $Source ([string]$Link.ContentUniqueID)
                $Here = @($Names | ForEach-Object { Join-Path $Dir $_ } | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf })
                if ($Here.Count -eq $Names.Count) { foreach ($H in $Here) { $Paths.Add($H) }; $Found = $true; break }
                $Notes.Add("package $($P.PackageID): $Dir has $($Here.Count) of $($Names.Count) file(s) (no access, or not downloaded)")
            }
            if (-not $Found -and $Notes.Count -eq 0) { $Notes.Add('no package source path readable') }
        }
    } catch {
        $Notes.Add("SCCM content query failed: $($_.Exception.Message)")
    }
    return [PSCustomObject]@{ Paths = @($Paths | Select-Object -Unique); Notes = @($Notes) }
}

# ---------------------------------------------------------------------------
# Build from the update file itself (no server needs to have the update yet).
# A cumulative update .cab holds update.mum; its assemblyIdentity is
# Package_for_RollupFix, version <build>.<UBR>.x.y (e.g. 14393.9784.1.1).
# A combined update (servicing stack + cumulative update, Server 2022 and
# newer, also every .msu) has no such update.mum at the top: the cumulative
# update is a .cab inside it, named after the KB (next to SSU-<build>.cab).
# That inner .cab is unpacked to the temp folder and read the same way.
# expand.exe only - no DISM, so no elevation is needed.
# ---------------------------------------------------------------------------

# File names inside a .cab/.msu (expand.exe -D). Never throws.
function Get-CabFileNames {
    param([string]$Path)
    $Prefix = "${Path}: ".ToLowerInvariant()
    $Names = @()
    try {
        foreach ($Line in @(& expand.exe -D $Path 2>$null)) {
            $L = "$Line"
            if ($L.ToLowerInvariant().StartsWith($Prefix)) { $Names += $L.Substring($Prefix.Length).Trim() }
        }
    } catch { }
    return $Names
}

# Unpacks one file (top level) of a .cab/.msu into $Dest. Returns its path or $null.
function Expand-CabFile {
    param([string]$Cab, [string]$Name, [string]$Dest)
    try { $null = & expand.exe "-F:$Name" $Cab $Dest 2>&1 } catch { return $null }
    $F = Join-Path $Dest $Name
    if (Test-Path -LiteralPath $F -PathType Leaf) { return $F }
    return $null
}

# Name and version of the package an update.mum describes, or $null.
function Get-MumIdentity {
    param([string]$Path)
    try {
        $X = New-Object Xml.XmlDocument
        $X.XmlResolver = $null
        $X.Load($Path)
        $Id = @($X.DocumentElement.ChildNodes | Where-Object { $_.LocalName -eq 'assemblyIdentity' }) | Select-Object -First 1
        if (-not $Id) { return $null }
        return [PSCustomObject]@{ Name = [string]$Id.GetAttribute('name'); Version = [string]$Id.GetAttribute('version') }
    } catch { return $null }
}

# The update files worth reading for the build: the KB's own .cab, then its
# .msu (never the servicing stack, metadata or express files). Pure function.
function Select-BuildFiles {
    param([string[]]$Paths, [string]$Kb)
    $Num  = "$Kb" -replace '^(?i)KB', ''
    $Mine = @($Paths | Where-Object { $_ -and (Split-Path -Path $_ -Leaf) -match "(?i)kb$Num(\D|$)" -and (Split-Path -Path $_ -Leaf) -notmatch '(?i)^SSU-|baseless|express' })
    return @(@($Mine | Where-Object { $_ -match '(?i)\.cab$' }) + @($Mine | Where-Object { $_ -match '(?i)\.msu$' }))
}

# UBR the update file installs for Windows build $Build, read from the file.
# Returns Ubr (0 = not found) and Note (the package version, or why not).
# Never throws; the temp folder is always removed.
function Get-PackageBuild {
    param([string]$Path, [string]$Kb, [int]$Build, [int]$Depth = 0)
    $Tmp = Join-Path ([IO.Path]::GetTempPath()) ('ueb-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    try {
        $null = New-Item -ItemType Directory -Path $Tmp -Force -ErrorAction Stop
        $Mum = Expand-CabFile -Cab $Path -Name 'update.mum' -Dest $Tmp
        $Id  = if ($Mum) { Get-MumIdentity $Mum } else { $null }
        if ($Id -and $Id.Name -eq 'Package_for_RollupFix') {
            if ($Id.Version -match '^(\d+)\.(\d+)\.' -and [int]$Matches[1] -eq $Build) {
                return [PSCustomObject]@{ Ubr = [int]$Matches[2]; Note = "Package_for_RollupFix $($Id.Version)" }
            }
            return [PSCustomObject]@{ Ubr = 0; Note = "Package_for_RollupFix $($Id.Version) is not build $Build" }
        }
        $Top = if ($Id) { "$($Id.Name) $($Id.Version)".Trim() } else { 'no update.mum' }
        if ($Depth -ge 1) { return [PSCustomObject]@{ Ubr = 0; Note = "no Package_for_RollupFix ($Top)" } }
        $Num   = "$Kb" -replace '^(?i)KB', ''
        $Inner = @(Get-CabFileNames $Path | Where-Object { $_ -match "(?i)kb$Num(\D|$)" -and $_ -match '(?i)\.cab$' -and $_ -notmatch '(?i)^SSU-|WSUSSCAN' }) | Select-Object -First 1
        if (-not $Inner) { return [PSCustomObject]@{ Ubr = 0; Note = "no Package_for_RollupFix ($Top) and no $Kb .cab inside" } }
        Write-Host "    $(Split-Path -Path $Path -Leaf) is a combined update - unpacking $Inner to read its build (can take a minute)..."
        $InnerPath = Expand-CabFile -Cab $Path -Name $Inner -Dest $Tmp
        if (-not $InnerPath) { return [PSCustomObject]@{ Ubr = 0; Note = "$Inner could not be unpacked (space in $([IO.Path]::GetTempPath())?)" } }
        $R = Get-PackageBuild -Path $InnerPath -Kb $Kb -Build $Build -Depth ($Depth + 1)
        if ($R.Ubr -gt 0) { $R.Note = "$($R.Note) in $Inner" }
        return $R
    } catch {
        return [PSCustomObject]@{ Ubr = 0; Note = "could not be read: $($_.Exception.Message)" }
    } finally {
        if (Test-Path -LiteralPath $Tmp) { Remove-Item -LiteralPath $Tmp -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

# Dot-sourced (for testing the functions): stop here.
if ($MyInvocation.InvocationName -eq '.') { return }

# Local settings file (not in git): SiteServer when -SiteServer is left out,
# ExpectedBuildsPath when -OutputPath is left out
$SettingsPath = Join-Path $PSScriptRoot 'Staged-Reboot.settings.psd1'
$Settings     = @{}
if (Test-Path -LiteralPath $SettingsPath -PathType Leaf) {
    try { $Settings = Import-PowerShellDataFile -LiteralPath $SettingsPath -ErrorAction Stop }
    catch { Write-Host "ERROR: settings file $SettingsPath could not be read: $($_.Exception.Message)" -ForegroundColor Red; exit 2 }
}
$globalHelper = Join-Path $PSScriptRoot '..\Common\Get-GlobalSettings.ps1'
if (Test-Path -LiteralPath $globalHelper) { . $globalHelper; $Settings = Add-GlobalSettings $Settings }
if (-not $SiteServer) {
    $SiteServer = [string]$Settings.SiteServer
    if (-not $SiteServer) {
        Write-Host "ERROR: no SCCM site server - give -SiteServer, or add SiteServer = '<sccm server>' to $SettingsPath" -ForegroundColor Red
        exit 2
    }
    Write-Host "SCCM site server from the settings file: $SiteServer"
}
if (-not $OutputPath -and $Settings.ExpectedBuildsPath) {
    $OutputPath = [string]$Settings.ExpectedBuildsPath
    Write-Host "Output file from the settings file: $OutputPath"
}
if (-not $OutputPath) {
    $OutputPath = Join-Path $PSScriptRoot 'expected_builds.csv'
    Write-Host "Output file: $OutputPath (next to the script, where Staged-Reboot.ps1 reads it)"
}

# ---------------------------------------------------------------------------
# 1. Connect to SCCM and get the deployed cumulative updates
# ---------------------------------------------------------------------------
try {
    if (-not $SiteCode) {
        $Loc = Get-WmiObject -ComputerName $SiteServer -Namespace 'root\sms' -Class SMS_ProviderLocation -ErrorAction Stop |
            Where-Object { $_.ProviderForLocalSite } | Select-Object -First 1
        if (-not $Loc) { throw 'No SMS Provider for the local site found on that server. Pass -SiteCode.' }
        $SiteCode = $Loc.SiteCode
    }
    $Ns = "root\sms\site_$SiteCode"
    Write-Host "SCCM site $SiteCode - reading cumulative updates..."
    # All CUs, deployed or not, so the output can say WHY a version has no build.
    $Cols  = 'CI_ID, ArticleID, LocalizedDisplayName, DatePosted, IsDeployed, IsExpired'
    $AllCu = @(Invoke-Wql $Ns "SELECT $Cols FROM SMS_SoftwareUpdate WHERE LocalizedDisplayName LIKE '%Cumulative Update%'")
    if ($AllCu.Count -eq 0) {
        # The title filter found nothing. Read every update and filter here instead,
        # and say what SCCM returned, so the cause is visible.
        Write-Host "  The title query returned nothing - reading all software updates instead (can take a minute)..." -ForegroundColor Yellow
        $Every = @(Invoke-Wql $Ns "SELECT $Cols FROM SMS_SoftwareUpdate")
        $NoTitle = @($Every | Where-Object { -not $_.LocalizedDisplayName }).Count
        Write-Host "  SCCM returned $($Every.Count) software updates in total, $NoTitle of them without a title."
        if ($Every.Count -eq 0) {
            Write-Host "  This account sees NO software updates in SCCM. Check its SCCM security role and scopes (account: $env:USERDOMAIN\$env:USERNAME)." -ForegroundColor Yellow
        } else {
            Write-Host "  Newest titles SCCM returned:"
            $Every | Sort-Object { $_.DatePosted } -Descending | Select-Object -First 5 |
                ForEach-Object { Write-Host "    KB$($_.ArticleID)  $($_.LocalizedDisplayName)" }
            if (@($Every | Where-Object { $_.LocalizedDisplayName -match '[^\x00-\x7F]' }).Count -gt 0) {
                Write-Host "  SCCM returned titles in another language although English was asked for (LocaleID MS\409)." -ForegroundColor Yellow
            }
        }
        $AllCu = @($Every | Where-Object { $_.LocalizedDisplayName -like '*Cumulative Update*' })
    }
} catch {
    Write-Host "ERROR: SCCM query failed: $($_.Exception.Message)" -ForegroundColor Red
    Write-Host "Nothing was changed."
    exit 2
}

# ---------------------------------------------------------------------------
# 2. Per Windows version: newest deployed CU -> compliant servers -> real build
# ---------------------------------------------------------------------------
$ServerCu = @($AllCu | Where-Object { $null -ne (Get-TitleOs $_.LocalizedDisplayName) })
Write-Host ("  SCCM has {0} 'Cumulative Update' titles; {1} are Windows Server 2016-2025 or Windows 11 x64 ({2} deployed, not expired)." -f
    $AllCu.Count, $ServerCu.Count, @($ServerCu | Where-Object { $_.IsDeployed -and -not $_.IsExpired }).Count)
if ($ServerCu.Count -eq 0 -and $AllCu.Count -gt 0) {
    # Title format not recognised - show some titles so the pattern can be fixed.
    Write-Host "  No title matched a Windows version. Newest 'Cumulative Update' titles in SCCM:" -ForegroundColor Yellow
    $AllCu | Sort-Object { $_.DatePosted } -Descending | Select-Object -First 10 |
        ForEach-Object { Write-Host "    $($_.LocalizedDisplayName)" }
}

$Rows      = @()
$Missing   = @()
$Unproven  = @()   # versions whose line was kept from the current file
$Confirmed = 0
# The current file: a version whose new build cannot be confirmed yet keeps its line from it.
$Previous = @()
if (Test-Path -LiteralPath $OutputPath -PathType Leaf) {
    try { $Previous = @(Import-Csv -LiteralPath $OutputPath -ErrorAction Stop) }
    catch { Write-Host "  The current file $OutputPath could not be read ($($_.Exception.Message)) - no line can be kept from it." -ForegroundColor Yellow }
}
# Not confirmed: keep the version's line from the current file, else leave it out.
function Add-Unconfirmed {
    param($O, [string]$Kb)
    $K = Get-KeptRow -Rows $script:Previous -Os $O.Os -Build $O.Build -Kb $Kb
    if (-not $K) { $script:Missing += $O.Os; return }
    $script:Rows += $K.Row
    $Was = if ($K.Row.kb) { $K.Row.kb } else { 'no KB' }
    if ($K.SameKb) {
        Write-Host ("  {0}: line kept from the current file - 10.0.{1} ({2}), confirmed by an earlier run" -f $O.Os, $K.Row.build, $Kb) -ForegroundColor Green
        $script:Confirmed++
    } else {
        Write-Host ("  {0}: line KEPT from the current file - 10.0.{1} ({2}), not {3} yet" -f $O.Os, $K.Row.build, $Was, $Kb) -ForegroundColor Yellow
        $script:Unproven += "$($O.Os) (still $($K.Row.build) $Was - run again once a server has $Kb)"
    }
}
foreach ($O in $OsMap) {
    # WMI datetime strings sort correctly as text.
    $ForOs = @($ServerCu | Where-Object { (Get-TitleOs $_.LocalizedDisplayName).Os -eq $O.Os -and -not $_.IsExpired } |
        Sort-Object { $_.DatePosted } -Descending)
    $Cu = if ($IncludeNotDeployed) { $ForOs | Select-Object -First 1 } else { $ForOs | Where-Object { $_.IsDeployed } | Select-Object -First 1 }
    if (-not $Cu) {
        if ($ForOs.Count -eq 0) {
            Write-Host "  $($O.Os): no cumulative update for this version in SCCM - not in the file"
        } else {
            Write-Host ("  {0}: {1} cumulative updates in SCCM but none DEPLOYED (newest: KB{2}) - not in the file. Use -IncludeNotDeployed if you deploy them another way." -f
                $O.Os, $ForOs.Count, $ForOs[0].ArticleID) -ForegroundColor Yellow
        }
        continue
    }
    $Kb     = "KB$($Cu.ArticleID)"
    $Posted = ([Management.ManagementDateTimeConverter]::ToDateTime($Cu.DatePosted)).ToString('yyyy-MM-dd')
    Write-Verbose "  $($O.Os): $($Cu.LocalizedDisplayName)"

    # Update files for Staged-Reboot.ps1 -InstallOnly (servers SCCM does not patch)
    $Content = Get-UpdateFiles -Namespace $Ns -CiId ([int]$Cu.CI_ID)
    $Files   = ($Content.Paths -join '|')
    if ($Content.Paths.Count -gt 0) {
        Write-Host ("  {0}: {1} - {2} file(s) for -InstallOnly: {3}" -f $O.Os, $Kb, $Content.Paths.Count, (($Content.Paths | ForEach-Object { Split-Path -Path $_ -Leaf }) -join ', '))
        foreach ($P in $Content.Paths) { Write-Verbose "    $P" }
    } else {
        Write-Host ("  {0}: {1} - no update files found for -InstallOnly: {2}" -f $O.Os, $Kb, ($(if ($Content.Notes.Count) { $Content.Notes -join '; ' } else { 'unknown reason' }))) -ForegroundColor Yellow
    }

    # Newer catalog titles end with the build, e.g. "... (KB5131080) (26100.33822)".
    # When it is there and belongs to this version, use it - no server reads needed.
    if ($Cu.LocalizedDisplayName -match '\((\d{4,6})\.(\d+)\)\s*$' -and [int]$Matches[1] -eq $O.Build) {
        $Ubr = [int]$Matches[2]
        Write-Host ("  {0}: {1} ({2}) -> 10.0.{3}.{4}  (build from the update title)" -f $O.Os, $Kb, $Posted, $O.Build, $Ubr) -ForegroundColor Green
        $Rows += [PSCustomObject]@{ os = $O.Os; build = "$($O.Build).$Ubr"; kb = $Kb; released = $Posted; files = $Files }
        $Confirmed++
        continue
    }

    # Else the build from the update file itself: known on Patch Tuesday,
    # before any server has installed the update.
    $FromFile = $null
    foreach ($P in (Select-BuildFiles -Paths $Content.Paths -Kb $Kb)) {
        $R = Get-PackageBuild -Path $P -Kb $Kb -Build $O.Build
        if ($R.Ubr -gt 0) { $FromFile = $R; break }
        Write-Host ("  {0}: {1} - no build in {2}: {3}" -f $O.Os, $Kb, (Split-Path -Path $P -Leaf), $R.Note) -ForegroundColor Yellow
    }
    if ($FromFile) {
        Write-Host ("  {0}: {1} ({2}) -> 10.0.{3}.{4}  (build from the update file: {5})" -f $O.Os, $Kb, $Posted, $O.Build, $FromFile.Ubr, $FromFile.Note) -ForegroundColor Green
        $Rows += [PSCustomObject]@{ os = $O.Os; build = "$($O.Build).$($FromFile.Ubr)"; kb = $Kb; released = $Posted; files = $Files }
        $Confirmed++
        continue
    }

    # Last resort: computers that report this update as installed (Status 3).
    try {
        $Clients = @(Invoke-Wql $Ns ("SELECT SMS_R_System.Name, SMS_R_System.ResourceNames FROM SMS_R_System " +
            "INNER JOIN SMS_UpdateComplianceStatus ON SMS_UpdateComplianceStatus.MachineID = SMS_R_System.ResourceID " +
            "WHERE SMS_UpdateComplianceStatus.CI_ID = $($Cu.CI_ID) AND SMS_UpdateComplianceStatus.Status = 3"))
    } catch {
        Write-Host "  $($O.Os): $Kb - SCCM compliance query failed ($($_.Exception.Message)) - new build not confirmed" -ForegroundColor Yellow
        Add-Unconfirmed $O $Kb
        continue
    }
    $Names = @($Clients | ForEach-Object {
            $R = if ($_.SMS_R_System) { $_.SMS_R_System } else { $_ }   # joined queries nest the class
            if ($R.ResourceNames) { @($R.ResourceNames)[0] } else { $R.Name }
        } | Where-Object { $_ } | Select-Object -Unique)
    if ($Names.Count -gt 0) { $Names = @($Names | Get-Random -Count ([Math]::Min($MaxCandidates, $Names.Count))) }

    $Ubrs = @()
    foreach ($N in $Names) {
        if ($Ubrs.Count -ge $SampleSize) { break }
        if (-not (Test-Smb $N)) { Write-Verbose "  $N : port 445 not reachable"; continue }
        $B = Get-RemoteBuild $N
        if ($null -eq $B) { continue }
        if ($B.Build -ne $O.Build -or $B.Ubr -le 0) { Write-Verbose "  $N : reports $($B.Build).$($B.Ubr), not $($O.Os) - ignored"; continue }
        Write-Verbose "  $N : $($B.Build).$($B.Ubr)"
        $Ubrs += $B.Ubr
    }

    if ($Ubrs.Count -eq 0) {
        Write-Host "  $($O.Os): $Kb ($Posted) - $($Names.Count) servers have it in SCCM, none readable - new build not confirmed" -ForegroundColor Yellow
        Add-Unconfirmed $O $Kb
        continue
    }
    $Ubr   = Select-CommonUbr $Ubrs
    $Agree = @($Ubrs | Where-Object { $_ -eq $Ubr }).Count
    $Color = if ($Agree -eq $Ubrs.Count) { 'Green' } else { 'Yellow' }
    Write-Host ("  {0}: {1} ({2}) -> 10.0.{3}.{4}  ({5} of {6} reference servers agree; seen: {7})" -f
        $O.Os, $Kb, $Posted, $O.Build, $Ubr, $Agree, $Ubrs.Count, (($Ubrs | Sort-Object -Unique) -join ', ')) -ForegroundColor $Color
    $Rows += [PSCustomObject]@{ os = $O.Os; build = "$($O.Build).$Ubr"; kb = $Kb; released = $Posted; files = $Files }
    $Confirmed++
}

# ---------------------------------------------------------------------------
# 3. Write the file (os,build are what Staged-Reboot.ps1 reads; kb,released are
#    for people; files - paths separated by | - for Staged-Reboot.ps1 -InstallOnly)
# ---------------------------------------------------------------------------
if ($Confirmed -eq 0) {
    Write-Host "No build confirmed - $OutputPath not changed." -ForegroundColor Red
    exit 1
}
# Client rows (os label without "Server") of the current file: replaced when
# this run has a client line for the same Windows build, else kept as they
# are (a hand-added line, e.g. Windows 10, survives).
$Kept = @()
if (Test-Path -LiteralPath $OutputPath) {
    $ClientBuilds = @($Rows | Where-Object { "$($_.os)" -notmatch 'Server' } | ForEach-Object { ("$($_.build)" -split '\.')[0] })
    foreach ($K in @(Import-Csv -LiteralPath $OutputPath | Where-Object { "$($_.os)".Trim() -and "$($_.os)" -notmatch 'Server' })) {
        $KBuild = ("$($K.build)".Trim() -replace '^10\.0\.', '' -split '\.')[0]
        if ($ClientBuilds -contains $KBuild) { Write-Host "  $($K.os): $($K.build) - client line of the current file replaced by the line from SCCM"; continue }
        $Kept += $K
        Write-Host "  $($K.os): $($K.build) - client line kept from the current file (no Windows 11 update for it in SCCM)"
    }
}
# files is quoted: a share path may contain a comma
$Lines = @('os,build,kb,released,files') + @(@($Rows) + $Kept | ForEach-Object { "$($_.os),$($_.build),$($_.kb),$($_.released),`"$("$($_.files)".Replace('"', ''))`"" })

if ($NoWrite) {
    Write-Host "`n-NoWrite: $OutputPath not changed. It would contain:"
    $Lines | ForEach-Object { Write-Host "  $_" }
} else {
    $Dir = Split-Path -Parent $OutputPath
    if ($Dir -and -not (Test-Path -LiteralPath $Dir)) { New-Item -ItemType Directory -Force -Path $Dir | Out-Null }
    $Backup = ''
    if (Test-Path -LiteralPath $OutputPath) {
        Copy-Item -LiteralPath $OutputPath -Destination "$OutputPath.bak" -Force
        $Backup = " Previous file: $OutputPath.bak"
    }
    [IO.File]::WriteAllLines($OutputPath, [string[]]$Lines, (New-Object Text.ASCIIEncoding))
    $KeptNote = if ($Unproven.Count -gt 0) { ", $($Unproven.Count) of them kept from the previous file" } else { '' }
    Write-Host "`nWrote $OutputPath ($($Rows.Count) versions$KeptNote).$Backup"
}

if ($Unproven.Count -gt 0) {
    Write-Host "NOT CONFIRMED YET: $($Unproven -join '; ')." -ForegroundColor Yellow
    Write-Host "  Until then these versions are checked against the older build: a server below it shows BEHIND, one that already has the new update shows OK." -ForegroundColor Yellow
}
if ($Missing.Count -gt 0) {
    Write-Host "MISSING: $($Missing -join ', ') - servers of these versions will show NO BASELINE in Staged-Reboot.ps1." -ForegroundColor Yellow
}
if ($Unproven.Count -gt 0 -or $Missing.Count -gt 0) { exit 3 }
exit 0
