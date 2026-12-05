<#
.SYNOPSIS
    Remove-OldProfiles.ps1 1.0.1 - deletes local Windows user profiles that
    have not been used for a given number of days (default 90).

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

.PARAMETER Days
    A profile is deleted when it was last used more than this many days ago.
    Default 90.

.PARAMETER Delete
    Really delete. Without it the script only reports.

.PARAMETER ExcludeUser
    User names that are never deleted. Wildcards allowed. Matched against
    "DOMAIN\user", "user" and the profile folder name. Several names can be
    given as an array or as one comma separated string (PDQ passes the
    parameters as text): -ExcludeUser 'svc_*,localadmin'

.PARAMETER LogPath
    Log file. Default C:\ProgramData\ProfileCleanup\ProfileCleanup.log.
    The same lines go to the console, so they appear in the PDQ output.
    The log is renamed to .old when it is bigger than 5 MB.

.EXAMPLE
    .\Remove-OldProfiles.ps1
    Report only: lists every profile and what would happen to it.

.EXAMPLE
    .\Remove-OldProfiles.ps1 -Days 90 -Delete -ExcludeUser 'svc_*,kiosk'
    Deletes profiles not used for more than 90 days, except svc_* and kiosk.

.NOTES
    PDQ Deploy: new package > PowerShell step > add this .ps1 file.
      Parameters (report first): -Days 90
      Parameters (delete):       -Days 90 -Delete
      Run As: Deploy User or Local System (both work).
    Exit codes:
      0 = done (nothing to delete, report only, or all deleted)
      1 = at least one profile could not be deleted (see the log)
      2 = script error, or -Delete without admin rights
    PDQ treats every exit code other than 0 as failed, so a computer with
    a profile that could not be deleted shows up as failed.
    All console text is written with Write-Output, so PDQ shows it.

    Changes:
      1.0.1  Console output through Write-Output instead of Write-Host.
      1.0.0  First version.
#>
[CmdletBinding()]
param(
    [ValidateRange(1, 3650)]
    [int]$Days = 90,
    [switch]$Delete,
    [string[]]$ExcludeUser = @(),
    [string]$LogPath = (Join-Path $env:ProgramData 'ProfileCleanup\ProfileCleanup.log')
)

$ErrorActionPreference = 'Stop'
$ScriptVersion = '1.0.1'

# ---------------------------------------------------------------------------
# Logging: console (PDQ output) and log file. No computer name in the text,
# PDQ already shows which computer the output belongs to.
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

# "DOMAIN\user" for a SID; the folder name when the account no longer exists
# or no domain controller can be reached.
function Resolve-ProfileName {
    param([string]$Sid, [string]$LocalPath)
    try { return (New-Object Security.Principal.SecurityIdentifier($Sid)).Translate([Security.Principal.NTAccount]).Value }
    catch {
        if ($LocalPath) { return "$(Split-Path -Leaf $LocalPath) (account not resolved)" }
        return $Sid
    }
}

function Get-SystemDriveFreeGB {
    try {
        $Disk = Get-CimInstance -ClassName Win32_LogicalDisk -Filter "DeviceID='$($env:SystemDrive)'"
        return [math]::Round($Disk.FreeSpace / 1GB, 2)
    }
    catch { return $null }
}

# ---------------------------------------------------------------------------
# Start
# ---------------------------------------------------------------------------
$IsAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)

# PDQ passes parameters as text: accept "a,b" as well as an array
$Exclude = @($ExcludeUser | ForEach-Object { "$_" -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })

$Cutoff = (Get-Date).AddDays(-$Days)
$Mode = if ($Delete) { 'DELETE' } else { 'REPORT ONLY (add -Delete to delete)' }

Write-Log "=== Remove-OldProfiles $ScriptVersion"
Write-Log "Mode: $Mode"
Write-Log "Delete profiles last used before $($Cutoff.ToString('yyyy-MM-dd')) ($Days days)"
if ($Exclude.Count) { Write-Log "Excluded names: $($Exclude -join ', ')" }

if (-not $IsAdmin) {
    if ($Delete) {
        Write-Log 'Not running as administrator - nothing deleted. PDQ: run as Deploy User or Local System.' 'ERROR'
        exit 2
    }
    Write-Log 'Not running as administrator: other users'' NTUSER.DAT may not be readable, so some profiles can show "no last-use time".' 'WARN'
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

    $R = [pscustomobject]@{
        Profile  = $P
        Name     = $Sid
        Path     = $Path
        LastUse  = $null
        Source   = ''
        AgeDays  = $null
        Action   = 'KEEP'
        Reason   = ''
    }

    if ($P.Special -or -not $IsUserSid) {
        $R.Action = 'SKIP'; $R.Reason = 'system profile'
        $R.Name = Resolve-ProfileName -Sid $Sid -LocalPath $Path
        $R; continue
    }

    $R.Name = Resolve-ProfileName -Sid $Sid -LocalPath $Path
    $Last = Get-ProfileLastUse -Sid $Sid -LocalPath $Path
    if ($Last) {
        $R.LastUse = $Last.Time
        $R.Source  = $Last.Source
        $R.AgeDays = [int][math]::Floor(($Now - $Last.Time).TotalDays)
    }

    $ShortName = ($R.Name -split '\\')[-1] -replace ' \(account not resolved\)$', ''
    $Leaf = if ($Path) { Split-Path -Leaf $Path } else { '' }
    $Excluded = $false
    foreach ($Pattern in $Exclude) {
        if ($R.Name -like $Pattern -or $ShortName -like $Pattern -or ($Leaf -and $Leaf -like $Pattern)) { $Excluded = $true; break }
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
$SystemCount = @($Results | Where-Object Reason -eq 'system profile').Count
$Order = @{ 'DELETE' = 0; 'KEEP' = 1; 'SKIP' = 2 }
Write-Log ''
Write-Log ("{0} user profiles, {1} to delete ({2} system profiles not listed)" -f ($Results.Count - $SystemCount), $ToDelete.Count, $SystemCount)
$Listed = $Results | Where-Object Reason -ne 'system profile' |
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

if (-not $Delete) {
    Write-Log ''
    Write-Log 'Report only - nothing was deleted.'
    exit 0
}
if ($ToDelete.Count -eq 0) {
    Write-Log ''
    Write-Log 'Nothing to delete.'
    exit 0
}

# ---------------------------------------------------------------------------
# Delete
# ---------------------------------------------------------------------------
Write-Log ''
Write-Log '=== Deleting'
$FreeBefore = Get-SystemDriveFreeGB
$Deleted = 0
$Failed = 0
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

$FreeAfter = Get-SystemDriveFreeGB
Write-Log ''
$Summary = "Deleted $Deleted of $($ToDelete.Count)"
if ($Failed) { $Summary += ", $Failed failed" }
if ($null -ne $FreeBefore -and $null -ne $FreeAfter) {
    $Summary += (" | free space on {0} {1:N1} GB -> {2:N1} GB" -f $env:SystemDrive, $FreeBefore, $FreeAfter)
}
Write-Log $Summary
if ($Failed) { exit 1 }
exit 0
