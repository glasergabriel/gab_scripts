<#
.SYNOPSIS
    Remove-OldProfiles.ps1 1.3.0 - deletes local Windows user profiles that
    have not been used for a given number of days (default 90), and with
    -Cleanup also old temporary files, crash dumps, update downloads and the
    SCCM client cache (ccmcache).

.DESCRIPTION
    Runs on the computer itself, for example as a PDQ Deploy PowerShell step
    (PDQ runs it as SYSTEM or as the deploy user, both are local admins).
    Windows PowerShell 5.1.

    WITHOUT -Delete THE SCRIPT ONLY REPORTS what it would delete.

    How "last used" is found for each profile (the first one that exists):
      1. ProfileList registry key of the profile:
         HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList\<SID>
         LocalProfileLoadTime (logon) and LocalProfileUnloadTime (logoff).
         Windows writes them itself; the newer of the two is used.
         They exist on Windows 10 1903+ / Windows 11 / Server 2019+.
      2. Last write time of NTUSER.DAT in the profile folder (older Windows
         versions, or profiles that never had a logon on a newer version).
    Win32_UserProfile.LastUseTime is NOT used: Windows Update, antivirus and
    backup software touch the profiles and keep that value recent, so old
    profiles would never be found. Fallback 2 has a milder form of the same
    problem: it can make a profile look newer than it is (never older), so
    in doubt a profile is kept, not deleted.

    Never deleted:
      - system profiles (SYSTEM, LOCAL SERVICE, NETWORK SERVICE, service
        accounts): only user SIDs S-1-5-21-* (local and domain) and
        S-1-12-1-* (Entra ID / Azure AD) are considered
      - loaded profiles (user logged on, or a process running as that user)
      - built-in Administrator accounts (RID 500)
      - names that match -ExcludeUser
      - profiles where no last-use time can be found

    Profiles are deleted through Win32_UserProfile. That removes the profile
    folder AND its ProfileList registry key, like "System > Advanced >
    User Profiles > Delete". Deleting only the folder would leave a broken
    profile and the user would get a TEMP profile at the next logon.

    With -Cleanup, files that were neither created nor changed in the last
    7 days are also removed from (after the profiles, so deleted profiles
    are not counted twice):
      - Windows temp            C:\Windows\Temp
      - User temp               <profile>\AppData\Local\Temp of every kept
                                user profile
      - Crash dumps, error      C:\Windows\MEMORY.DMP, Minidump,
        reports                 LiveKernelReports, ProgramData\Microsoft\
                                Windows\WER\ReportArchive|ReportQueue|Temp,
                                <profile>\AppData\Local\CrashDumps
      - Windows Update          C:\Windows\SoftwareDistribution\Download;
        downloads               skipped while a restart is pending
    and, on computers with the Configuration Manager (SCCM) client,
      - SCCM client cache       content in ccmcache not used for 7 days,
                                removed through the client's own cache
                                manager so its records stay right. Content the
                                client is told to keep stays. Skipped while a
                                restart is pending.
    The creation time counts too, so files an installer has just unpacked
    (with old change times) are kept. Junctions and symbolic links are never
    followed. Files in use are skipped and do not change the exit code.
    The folders themselves are kept; empty subfolders older than 7 days go.

.PARAMETER Days
    A profile is deleted when it was last used more than this many days ago.
    Default 90.

.PARAMETER Delete
    Really delete. Without it the script only reports. Applies to the
    profiles and to -Cleanup.

.PARAMETER Cleanup
    Also clean old temporary files, crash dumps and Windows Update
    downloads (see DESCRIPTION). Without -Delete it only reports how much
    space that would free.

.PARAMETER ExcludeUser
    User names that are never deleted. Wildcards allowed. Matched against
    "DOMAIN\user", "user" and the profile folder name. Several names can be
    given as an array or as one comma separated string (PDQ passes the
    parameters as text): -ExcludeUser 'svc_*,localadmin'

.PARAMETER LogPath
    Log file. Default C:\ProgramData\ProfileCleanup\ProfileCleanup.log.
    The same lines go to the console, so they appear in the PDQ output.
    The log is renamed to .old when it is bigger than 5 MB.

.PARAMETER ComputerName
    Run on these remote computers instead of the local one, through
    PowerShell remoting (WinRM), all in parallel. Array or comma separated
    text. The output is printed computer by computer, then a summary.
    Each computer writes its own log (LogPath on that computer); the
    combined output also goes to LogPath on this computer.
    Needs: WinRM enabled on the targets (domain default on servers; on
    clients "winrm quickconfig" or Group Policy) and admin rights there.

.PARAMETER Credential
    Account for the remote computers (Get-Credential). Default: the
    current user.

.EXAMPLE
    .\Remove-OldProfiles.ps1
    Report only: lists every profile and what would happen to it.

.EXAMPLE
    .\Remove-OldProfiles.ps1 -ComputerName PC01,PC02,PC03
    Report only, on three remote computers.

.EXAMPLE
    .\Remove-OldProfiles.ps1 -ComputerName (Get-Content .\pcs.txt) -Days 120 -Delete
    Deletes on every computer listed in pcs.txt (one name per line).

.EXAMPLE
    .\Remove-OldProfiles.ps1 -Days 90 -Delete -ExcludeUser 'svc_*,kiosk'
    Deletes profiles not used for more than 90 days, except svc_* and kiosk.

.EXAMPLE
    .\Remove-OldProfiles.ps1 -Days 90 -Cleanup -Delete
    Deletes old profiles, then cleans temp files, crash dumps and old
    Windows Update downloads.

.NOTES
    PDQ Deploy: new package > PowerShell step > add this .ps1 file.
      Parameters (report first): -Days 90
      Parameters (delete):       -Days 90 -Delete
      Run As: Deploy User or Local System (both work).
    Exit codes:
      0 = done (nothing to delete, report only, or all deleted)
      1 = at least one profile could not be deleted (see the log)
      2 = script error, or -Delete without admin rights
      3 = -ComputerName: at least one computer could not be reached
    With -ComputerName the exit code is the highest of all computers.
    PDQ treats every exit code other than 0 as failed, so a computer with
    a profile that could not be deleted shows up as failed.
    All console text is written with Write-Output, so PDQ shows it.

    Changes:
      1.3.0  -Cleanup: also the SCCM client cache (ccmcache).
      1.2.0  -Cleanup: temp files, crash dumps, Windows Update downloads.
      1.1.0  -ComputerName and -Credential: run on remote computers.
      1.0.1  Console output through Write-Output instead of Write-Host.
      1.0.0  First version.
#>
[CmdletBinding()]
param(
    [ValidateRange(1, 3650)]
    [int]$Days = 90,
    [switch]$Delete,
    [switch]$Cleanup,
    [string[]]$ExcludeUser = @(),
    [string]$LogPath = (Join-Path $env:ProgramData 'ProfileCleanup\ProfileCleanup.log'),
    [string[]]$ComputerName = @(),
    [pscredential]$Credential,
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
$ScriptVersion = '1.4.2'
# -Cleanup: files not created or changed for this many days are removed
$CleanupDays = 7

# ---------------------------------------------------------------------------
# Logging: console (PDQ output) and log file. A local run has no computer
# name in the text (PDQ shows which computer it is); remote mode adds it.
# ---------------------------------------------------------------------------
$LogReady = $false
try {
    $LogDir = Split-Path -Parent $LogPath
    if ($LogDir -and -not (Test-Path -LiteralPath $LogDir)) { New-Item -ItemType Directory -Path $LogDir -Force | Out-Null }
    if ((Test-Path -LiteralPath $LogPath) -and (Get-Item -LiteralPath $LogPath).Length -gt 5MB) {
        Move-Item -LiteralPath $LogPath -Destination "$LogPath.old" -Force
    }
    $LogReady = $true
}
catch { Write-Output "WARN  Log file not available ($LogPath): $($_.Exception.Message)" }

# Console text goes through Write-Output (stdout), which PDQ Deploy captures
# in its output log. Because of that, call Write-Log only at script level,
# never inside a function whose result is assigned to a variable - the text
# would end up in that variable instead of on the console.
function Write-Log {
    param([string]$Message, [ValidateSet('INFO', 'WARN', 'ERROR')][string]$Level = 'INFO')
    $Tag = if ($Level -eq 'INFO') { '' } else { "$Level  " }
    Write-Output "$Tag$Message"
    if ($script:LogReady) {
        $Line = '{0}  {1,-5}  {2}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $Level, $Message
        # UTF8: user names can contain accented letters
        try { Add-Content -LiteralPath $script:LogPath -Value $Line -Encoding UTF8 } catch { }
    }
}

# Reads a FILETIME that Windows stores as two REG_DWORD values (<Name>High
# and <Name>Low). Returns a local DateTime, or $null when it is missing.
function Get-RegFileTime {
    param($Key, [string]$Name)
    $High = $Key.GetValue("${Name}High")
    $Low  = $Key.GetValue("${Name}Low")
    if ($null -eq $High -or $null -eq $Low) { return $null }
    # REG_DWORD comes back as a signed Int32; take the unsigned 32 bits
    $Mask = [int64]4294967295
    $HighU = [int64]$High -band $Mask
    $LowU  = [int64]$Low -band $Mask
    if ($HighU -eq 0 -and $LowU -eq 0) { return $null }
    try { return [DateTime]::FromFileTime(($HighU * 4294967296) + $LowU) } catch { return $null }
}

# Last-use time of one profile, and where it came from.
function Get-ProfileLastUse {
    param([string]$Sid, [string]$LocalPath)
    $Key = $null
    try {
        $Key = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey("SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList\$Sid")
        if ($Key) {
            $Logon  = Get-RegFileTime -Key $Key -Name 'LocalProfileLoadTime'
            $Logoff = Get-RegFileTime -Key $Key -Name 'LocalProfileUnloadTime'
            if ($Logon -or $Logoff) {
                if ($Logoff -and (-not $Logon -or $Logoff -ge $Logon)) { return [pscustomobject]@{ Time = $Logoff; Source = 'logoff' } }
                return [pscustomobject]@{ Time = $Logon; Source = 'logon' }
            }
        }
    }
    catch { }
    finally { if ($Key) { $Key.Close() } }

    if ($LocalPath) {
        try {
            $Hive = Get-Item -LiteralPath (Join-Path $LocalPath 'NTUSER.DAT') -Force -ErrorAction Stop
            return [pscustomobject]@{ Time = $Hive.LastWriteTime; Source = 'NTUSER.DAT' }
        }
        catch { }
    }
    return $null
}

# -ExcludeUser and -ComputerName arrive as text from PDQ: "a,b" or an array
function Split-List {
    param([string[]]$Value)
    $Value | ForEach-Object { "$_" -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ }
}

# "DOMAIN\user" for a SID; the folder name when the account no longer exists
# or no domain controller can be reached.
function Resolve-ProfileName {
    param([string]$Sid, [string]$LocalPath)
    try {
        $Name = (New-Object Security.Principal.SecurityIdentifier($Sid)).Translate([Security.Principal.NTAccount]).Value
        return [pscustomobject]@{ Name = $Name; Short = ($Name -split '\\')[-1] }
    }
    catch {
        if (-not $LocalPath) { return [pscustomobject]@{ Name = $Sid; Short = $Sid } }
        $Leaf = Split-Path -Leaf $LocalPath
        return [pscustomobject]@{ Name = "$Leaf (account not resolved)"; Short = $Leaf }
    }
}

function Get-SystemDriveFreeGB {
    try {
        $Disk = Get-CimInstance -ClassName Win32_LogicalDisk -Filter "DeviceID='$($env:SystemDrive)'"
        return [math]::Round($Disk.FreeSpace / 1GB, 2)
    }
    catch { return $null }
}

function Format-Size {
    param([int64]$Bytes)
    if ($Bytes -ge 1GB) { return '{0:N1} GB' -f ($Bytes / 1GB) }
    if ($Bytes -ge 1MB) { return '{0:N0} MB' -f ($Bytes / 1MB) }
    if ($Bytes -ge 1KB) { return '{0:N0} KB' -f ($Bytes / 1KB) }
    return "$Bytes bytes"
}

# True when Windows waits for a restart to finish installing updates. The
# Windows Update download cache is left alone then.
function Test-RebootPending {
    foreach ($Sub in 'SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired',
                     'SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') {
        if (Test-Path -LiteralPath "HKLM:\$Sub" -ErrorAction SilentlyContinue) { return $true }
    }
    return $false
}

# One result line of a cleanup target
function Write-CleanupLine {
    param([string]$Name, $Result, [string]$Unit, [string]$Kept)
    if (-not $Result.Files) { $Text = 'nothing to clean' }
    elseif (-not $Delete) { $Text = '{0} in {1:N0} {2}' -f (Format-Size $Result.Bytes), $Result.Files, $Unit }
    else {
        $Text = '{0} freed' -f (Format-Size $Result.Freed)
        if ($Result.Locked) { $Text += ", $($Result.Locked) $Kept" }
    }
    $Word = if ($Delete) { 'CLEANED' } else { 'CLEAN' }
    Write-Log ('{0,-8}{1,-30}{2}' -f $Word, $Name, $Text)
}

# True when the path, or any folder above it, is a junction or symbolic link.
function Test-LinkedPath {
    param([string]$Path)
    $D = New-Object IO.DirectoryInfo $Path
    while ($D) {
        $A = $null
        try { $A = [IO.File]::GetAttributes($D.FullName) }
        catch [IO.FileNotFoundException], [IO.DirectoryNotFoundException] { }
        catch { return $true }   # cannot tell, so leave it alone
        if ($null -ne $A -and ($A -band [IO.FileAttributes]::ReparsePoint)) { return $true }
        $D = $D.Parent
    }
    return $false
}

# Finds the files in the given folders (and their subfolders) that were
# neither created nor changed since $Before; a path can also be one file.
# With -Remove they are deleted, then empty subfolders created before
# $Before. Junctions and symbolic links are never followed, so nothing
# outside these folders is touched: a given path that is a link, or sits
# under one, is skipped too. The given folders themselves are kept.
# Files in use are skipped and counted in Locked. Returns counts only.
function Invoke-FolderCleanup {
    param([string[]]$Path, [DateTime]$Before, [switch]$Remove)
    $Res = [pscustomobject]@{ Files = 0; Bytes = [int64]0; Freed = [int64]0; Locked = 0 }
    $Link = [IO.FileAttributes]::ReparsePoint
    $Stack = New-Object 'System.Collections.Generic.Stack[IO.DirectoryInfo]'
    $Folders = New-Object 'System.Collections.Generic.List[IO.DirectoryInfo]'
    $Files = New-Object 'System.Collections.Generic.List[IO.FileInfo]'
    foreach ($P in $Path) {
        if (-not $P) { continue }
        # A user can turn their own Temp or CrashDumps folder (or a parent of
        # it) into a junction to someone else's files.
        if (Test-LinkedPath $P) {
            Write-Log ('{0,-8}{1} is a link or under one - left alone' -f 'SKIP', $P) 'WARN'
            continue
        }
        if ([IO.File]::Exists($P)) { $Files.Add((New-Object IO.FileInfo $P)) }
        elseif ([IO.Directory]::Exists($P)) { $Stack.Push((New-Object IO.DirectoryInfo $P)) }
    }
    while ($Stack.Count) {
        $Dir = $Stack.Pop()
        try { $Items = $Dir.GetFileSystemInfos() } catch { continue }   # access denied, path too long
        foreach ($I in $Items) {
            if ($I.Attributes -band $Link) { continue }
            if ($I -is [IO.DirectoryInfo]) { $Stack.Push($I); $Folders.Add($I) }
            else { $Files.Add($I) }
        }
    }
    foreach ($F in $Files) {
        try {
            if ($F.CreationTime -ge $Before -or $F.LastWriteTime -ge $Before) { continue }
            $Size = $F.Length
        }
        catch { continue }
        $Res.Files++
        $Res.Bytes += $Size
        if (-not $Remove) { continue }
        try {
            if ($F.Attributes -band [IO.FileAttributes]::ReadOnly) { $F.Attributes = [IO.FileAttributes]::Normal }
            $F.Delete()
            $Res.Freed += $Size
        }
        catch { $Res.Locked++ }
    }
    if ($Remove) {
        # Backwards: a folder is listed after its parent, so subfolders that were
        # just removed let the parent go too.
        # DirectoryInfo.Delete() without $true only removes an empty folder.
        for ($i = $Folders.Count - 1; $i -ge 0; $i--) {
            $D = $Folders[$i]
            try { if ($D.CreationTime -lt $Before) { $D.Delete() } } catch { }
        }
    }
    return $Res
}

# Removes the SCCM client cache content not used since $Before through the
# client's cache manager ($Cache). Same counts as Invoke-FolderCleanup; Files
# is the number of cached packages, Locked those that stayed.
function Clear-CcmCache {
    param($Cache, [DateTime]$Before, [switch]$Remove)
    $Res = [pscustomobject]@{ Files = 0; Bytes = [int64]0; Freed = [int64]0; Locked = 0 }
    $Old = @($Cache.GetCacheElements() | Where-Object { $_.LastReferenceTime -lt $Before })
    foreach ($E in $Old) {
        $Res.Files++
        $Res.Bytes += [int64]$E.ContentSize * 1KB
    }
    if (-not $Remove) { return $Res }
    $Tried = @{}
    foreach ($E in $Old) {
        $Tried["$($E.CacheElementId)"] = [int64]$E.ContentSize * 1KB
        try { $Cache.DeleteCacheElement($E.CacheElementId) } catch { }
    }
    # Content marked to be kept is skipped without an error: look what is left
    $Left = @($Cache.GetCacheElements() | ForEach-Object { "$($_.CacheElementId)" })
    foreach ($Id in $Tried.Keys) {
        if ($Left -contains $Id) { $Res.Locked++ } else { $Res.Freed += $Tried[$Id] }
    }
    return $Res
}

# ---------------------------------------------------------------------------
# Start
# ---------------------------------------------------------------------------
$IsAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)

# PDQ passes parameters as text: accept "a,b" as well as an array
$Exclude = @(Split-List $ExcludeUser)

$Cutoff = (Get-Date).AddDays(-$Days)
$Mode = if ($Delete) { 'DELETE' } else { 'REPORT ONLY (add -Delete to delete)' }

# ---------------------------------------------------------------------------
# Remote mode: run this same script on each computer through PowerShell
# remoting (WinRM), all computers in parallel, then print the output
# computer by computer. Nothing is done to the local computer.
# ---------------------------------------------------------------------------
$Computers = @(Split-List $ComputerName | Select-Object -Unique)
if ($Computers.Count) {
    Write-Log "=== Remove-OldProfiles $ScriptVersion - remote, $($Computers.Count) computer(s), mode: $Mode"
    if (-not $PSCommandPath) {
        Write-Log 'Remote mode needs the script saved as a file (run it as .\Remove-OldProfiles.ps1).' 'ERROR'
        exit 2
    }
    $Code = [IO.File]::ReadAllText($PSCommandPath)

    # Same parameters as this run, without the remote ones (no loop). LogPath
    # only when given, so the default is resolved on the remote computer.
    $Params = @{}
    foreach ($Key in $PSBoundParameters.Keys) {
        if ($Key -in 'ComputerName', 'Credential', 'SendReport') { continue }
        $Value = $PSBoundParameters[$Key]
        if ($Value -is [switch]) { $Value = [bool]$Value }
        $Params[$Key] = $Value
    }
    if ($Params.ContainsKey('ExcludeUser')) { $Params['ExcludeUser'] = $Exclude -join ',' }

    # On the remote computer: save the script to a temp file and run it as a
    # script, so its "exit N" comes back as an exit code. Execution policy is
    # bypassed for this one process only (Windows clients default to Restricted).
    $Remote = {
        param($Code, $Params)
        Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass -Force
        $Tmp = Join-Path $env:TEMP ('Remove-OldProfiles_{0}.ps1' -f [guid]::NewGuid().ToString('N'))
        [IO.File]::WriteAllText($Tmp, $Code, (New-Object Text.ASCIIEncoding))
        try {
            $global:LASTEXITCODE = 0
            & $Tmp @Params
            [pscustomobject]@{ RemoveOldProfilesExitCode = $LASTEXITCODE }
        }
        finally { Remove-Item -LiteralPath $Tmp -Force -ErrorAction SilentlyContinue }
    }
    $Invoke = @{ ComputerName = $Computers; ScriptBlock = $Remote; ArgumentList = $Code, $Params; ErrorAction = 'SilentlyContinue'; ErrorVariable = 'RemoteErrors' }
    if ($Credential) { $Invoke['Credential'] = $Credential }
    $RemoteErrors = @()
    $Output = @(Invoke-Command @Invoke)

    # Errors per computer (connection refused, access denied, ...)
    $ConnFailed = @{}
    foreach ($E in $RemoteErrors) {
        $Name = if ($E.TargetObject -is [string]) { $E.TargetObject } elseif ($E.OriginInfo) { $E.OriginInfo.PSComputerName } else { '' }
        # WinRM messages are long: keep the first sentence only
        $Msg = "$($E.Exception.Message)" -replace '^Connecting to remote server \S+ failed with the following error message : ', ''
        $Msg = (($Msg -split '(?<=\.)\s+')[0]).Trim()
        if ($Name) { $ConnFailed[$Name] = $Msg } else { Write-Log "Remote error: $Msg" 'ERROR' }
    }

    $Summary = @()
    foreach ($C in $Computers) {
        Write-Log ''
        Write-Log "##### $C"
        $Exit = $null
        foreach ($L in @($Output | Where-Object { $_.PSComputerName -eq $C })) {
            if ($L.PSObject.Properties['RemoveOldProfilesExitCode']) { $Exit = [int]$L.RemoveOldProfilesExitCode }
            else { Write-Log "$L" }
        }
        if ($ConnFailed.ContainsKey($C)) { Write-Log "Could not run on ${C}: $($ConnFailed[$C])" 'ERROR'; $Exit = 3 }
        elseif ($null -eq $Exit) { Write-Log "No result from $C" 'ERROR'; $Exit = 3 }
        $Text = switch ($Exit) { 0 { 'OK' } 1 { 'some profiles not deleted' } 2 { 'script error / not admin' } default { 'could not run (connection)' } }
        $Summary += [pscustomobject]@{ Computer = $C; ExitCode = $Exit; Result = $Text }
    }

    Write-Log ''
    Write-Log '=== Summary'
    foreach ($S in $Summary) { Write-Log ('{0,-30}{1}  {2}' -f $S.Computer, $S.ExitCode, $S.Result) }
    exit ([int]($Summary | Measure-Object -Property ExitCode -Maximum).Maximum)
}

Write-Log "=== Remove-OldProfiles $ScriptVersion"
Write-Log "Mode: $Mode"
Write-Log "Delete profiles last used before $($Cutoff.ToString('yyyy-MM-dd')) ($Days days)"
if ($Exclude.Count) { Write-Log "Excluded names: $($Exclude -join ', ')" }
if ($Cleanup) { Write-Log "Cleanup: temp files, crash dumps, update downloads, SCCM cache not used for $CleanupDays days" }

if (-not $IsAdmin) {
    if ($Delete) {
        Write-Log 'Not running as administrator - nothing deleted. PDQ: run as Deploy User or Local System.' 'ERROR'
        exit 2
    }
    Write-Log 'Not running as administrator: other users'' NTUSER.DAT may not be readable, so some profiles can show "no last-use time".' 'WARN'
    if ($Cleanup) { Write-Log 'Not running as administrator: other users'' temp folders cannot be read, so the cleanup sizes are too low.' 'WARN' }
}

try { $AllProfiles = @(Get-CimInstance -ClassName Win32_UserProfile) }
catch {
    Write-Log "Cannot read the profile list (Win32_UserProfile): $($_.Exception.Message)" 'ERROR'
    exit 2
}

# ---------------------------------------------------------------------------
# Decide for each profile
# ---------------------------------------------------------------------------
$Now = Get-Date
$Results = foreach ($P in $AllProfiles) {
    $Sid = "$($P.SID)"
    $Path = "$($P.LocalPath)"
    $IsUserSid = $Sid -match '^S-1-5-21-' -or $Sid -match '^S-1-12-1-'

    $Account = Resolve-ProfileName -Sid $Sid -LocalPath $Path
    $R = [pscustomobject]@{
        Profile  = $P
        Name     = $Account.Name
        IsSystem = $false
        Path     = $Path
        LastUse  = $null
        Source   = ''
        AgeDays  = $null
        Action   = 'KEEP'
        Reason   = ''
    }

    if ($P.Special -or -not $IsUserSid) {
        $R.Action = 'SKIP'; $R.Reason = 'system profile'; $R.IsSystem = $true
        $R; continue
    }

    $Last = Get-ProfileLastUse -Sid $Sid -LocalPath $Path
    if ($Last) {
        $R.LastUse = $Last.Time
        $R.Source  = $Last.Source
        $R.AgeDays = [int][math]::Floor(($Now - $Last.Time).TotalDays)
    }

    $Leaf = if ($Path) { Split-Path -Leaf $Path } else { '' }
    $Excluded = $false
    foreach ($Pattern in $Exclude) {
        if ($R.Name -like $Pattern -or $Account.Short -like $Pattern -or ($Leaf -and $Leaf -like $Pattern)) { $Excluded = $true; break }
    }

    if ($P.Loaded) { $R.Action = 'SKIP'; $R.Reason = 'in use (loaded)' }
    elseif ($Sid -match '-500$') { $R.Action = 'SKIP'; $R.Reason = 'built-in Administrator' }
    elseif ($Excluded) { $R.Action = 'SKIP'; $R.Reason = 'excluded' }
    elseif (-not $Last) { $R.Action = 'SKIP'; $R.Reason = 'no last-use time found' }
    elseif ($Last.Time -lt $Cutoff) { $R.Action = 'DELETE' }
    $R
}
$Results = @($Results)

# ---------------------------------------------------------------------------
# Report: one short line per profile, oldest first
# ---------------------------------------------------------------------------
$ToDelete = @($Results | Where-Object Action -eq 'DELETE')
$SystemCount = @($Results | Where-Object IsSystem).Count
$Order = @{ 'DELETE' = 0; 'KEEP' = 1; 'SKIP' = 2 }
Write-Log ''
Write-Log ("{0} user profiles, {1} to delete ({2} system profiles not listed)" -f ($Results.Count - $SystemCount), $ToDelete.Count, $SystemCount)
$Listed = $Results | Where-Object { -not $_.IsSystem } |
    Sort-Object @{ Expression = { $Order[$_.Action] } }, @{ Expression = { if ($_.LastUse) { $_.LastUse } else { [DateTime]::MaxValue } } }
foreach ($R in $Listed) {
    $When = if ($R.LastUse) { "last used $($R.LastUse.ToString('yyyy-MM-dd')) ($($R.AgeDays) days, $($R.Source))" } else { '' }
    $Text = ($When, $R.Reason | Where-Object { $_ }) -join ' - '
    if ($R.Name.Length -le 30) { Write-Log ('{0,-7}{1,-31}{2}' -f $R.Action, $R.Name, $Text) }
    else {
        # Long name: details on an indented second line
        Write-Log ('{0,-7}{1}' -f $R.Action, $R.Name)
        Write-Log ('{0,-38}{1}' -f '', $Text)
    }
}

# ---------------------------------------------------------------------------
# Delete
# ---------------------------------------------------------------------------
$FreeBefore = Get-SystemDriveFreeGB
$Deleted = 0
$Failed = 0
if ($Delete -and $ToDelete.Count) {
    Write-Log ''
    Write-Log '=== Deleting'
    foreach ($R in $ToDelete) {
        # Check again right before deleting: the user may have logged on meanwhile
        try {
            $Fresh = Get-CimInstance -ClassName Win32_UserProfile -Filter "SID='$($R.Profile.SID)'"
            if (-not $Fresh) { Write-Log "GONE    $($R.Name) - already removed"; continue }
            if ($Fresh.Loaded) { Write-Log "SKIP    $($R.Name) - logged on meanwhile" 'WARN'; continue }
        }
        catch { }

        $Watch = [Diagnostics.Stopwatch]::StartNew()
        try {
            Remove-CimInstance -InputObject $R.Profile -ErrorAction Stop
            $Left = $R.Path -and (Test-Path -LiteralPath $R.Path)
            if ($Left) {
                $Failed++
                Write-Log "PARTLY  $($R.Name) - Windows reported it deleted, but the folder is still there: $($R.Path)" 'WARN'
            }
            else {
                $Deleted++
                Write-Log ("DELETED {0} ({1:N0} s)" -f $R.Name, $Watch.Elapsed.TotalSeconds)
            }
        }
        catch {
            $Failed++
            Write-Log "FAILED  $($R.Name) - $($_.Exception.Message)" 'ERROR'
        }
    }
}

# ---------------------------------------------------------------------------
# Cleanup (-Cleanup). After the profiles, so the temp folders of profiles
# deleted above (or that -Delete would delete) are not counted twice.
# Files in use or folders that cannot be read never change the exit code.
# ---------------------------------------------------------------------------
$CleanupFound = [int64]0
$CleanupFreed = [int64]0
if ($Cleanup) {
    $CleanBefore = (Get-Date).AddDays(-$CleanupDays)
    $Kept = @($Results | Where-Object { -not $_.IsSystem -and $_.Action -ne 'DELETE' -and $_.Path })
    $Win = $env:windir
    $Wer = Join-Path $env:ProgramData 'Microsoft\Windows\WER'
    $WuSkip = ''
    if (Test-RebootPending) { $WuSkip = 'restart pending - left alone' }
    $Targets = @(
        [pscustomobject]@{ Name = 'Windows temp'; Skip = ''; Path = @("$Win\Temp") }
        [pscustomobject]@{ Name = "User temp ($($Kept.Count) profiles)"; Skip = ''
                           Path = @($Kept | ForEach-Object { Join-Path $_.Path 'AppData\Local\Temp' }) }
        [pscustomobject]@{ Name = 'Crash dumps, error reports'; Skip = ''
                           Path = @("$Win\MEMORY.DMP", "$Win\Minidump", "$Win\LiveKernelReports",
                                    "$Wer\ReportArchive", "$Wer\ReportQueue", "$Wer\Temp") +
                                  @($Kept | ForEach-Object { Join-Path $_.Path 'AppData\Local\CrashDumps' }) }
        [pscustomobject]@{ Name = 'Windows Update downloads'; Skip = $WuSkip; Path = @("$Win\SoftwareDistribution\Download") }
    )

    Write-Log ''
    Write-Log "=== Cleanup: files not created or changed for $CleanupDays days"
    foreach ($T in $Targets) {
        if ($T.Skip) { Write-Log ('{0,-8}{1,-30}{2}' -f 'SKIP', $T.Name, $T.Skip); continue }
        try { $C = Invoke-FolderCleanup -Path $T.Path -Before $CleanBefore -Remove:$Delete }
        catch { Write-Log ('{0,-8}{1,-30}{2}' -f 'FAILED', $T.Name, $_.Exception.Message) 'WARN'; continue }
        $CleanupFound += $C.Bytes
        $CleanupFreed += $C.Freed
        Write-CleanupLine $T.Name $C 'files' 'files in use (kept)'
    }

    # SCCM client cache, only where the client is installed
    if (Get-Service -Name CcmExec -ErrorAction SilentlyContinue) {
        $Name = 'SCCM cache (ccmcache)'
        try {
            if ($WuSkip) { Write-Log ('{0,-8}{1,-30}{2}' -f 'SKIP', $Name, $WuSkip) }
            else {
                $Cache = (New-Object -ComObject UIResource.UIResourceMgr).GetCacheInfo()
                $C = Clear-CcmCache -Cache $Cache -Before $CleanBefore -Remove:$Delete
                $CleanupFound += $C.Bytes
                $CleanupFreed += $C.Freed
                Write-CleanupLine $Name $C 'packages' 'packages kept by the SCCM client'
            }
        }
        catch { Write-Log ('{0,-8}{1,-30}{2}' -f 'SKIP', $Name, "the SCCM client did not answer: $($_.Exception.Message)") 'WARN' }
    }
}

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------
Write-Log ''
if (-not $Delete) {
    $Text = 'Report only - nothing was deleted.'
    if ($Cleanup) { $Text += " Cleanup would free about $(Format-Size $CleanupFound)." }
    Write-Log $Text
    exit 0
}
if ($ToDelete.Count -eq 0 -and -not $Cleanup) {
    Write-Log 'Nothing to delete.'
    exit 0
}
$Parts = @()
if ($ToDelete.Count) {
    $Text = "Deleted $Deleted of $($ToDelete.Count) profiles"
    if ($Failed) { $Text += ", $Failed failed" }
    $Parts += $Text
}
else { $Parts += 'No profiles to delete' }
if ($Cleanup) { $Parts += "cleanup freed $(Format-Size $CleanupFreed)" }
$FreeAfter = Get-SystemDriveFreeGB
if ($null -ne $FreeBefore -and $null -ne $FreeAfter) {
    $Parts += ("free space on {0} {1:N1} GB -> {2:N1} GB" -f $env:SystemDrive, $FreeBefore, $FreeAfter)
}
Write-Log ($Parts -join ' | ')
if ($Failed) { exit 1 }
exit 0
