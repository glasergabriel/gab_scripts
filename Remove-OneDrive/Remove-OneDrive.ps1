<#
.SYNOPSIS
    Windows 11 OneDrive uninstaller and blocker (PDQ Deploy ready).
.DESCRIPTION
    Run as SYSTEM or elevated, in 64-bit PowerShell.
    Checks every user profile first and changes nothing if any profile has
    folders redirected into OneDrive or online-only files (override: -Force).
    Never deletes users' OneDrive folders.
.PARAMETER CheckOnly
    Run the safety check only. Changes nothing.
.PARAMETER Force
    Remove OneDrive even if the safety check finds problems.
.NOTES
    Exit codes: 0 = success, 1 = removal incomplete, 2 = blocked by safety check.
#>
[CmdletBinding()]
param([switch]$CheckOnly, [switch]$Force,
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

$ErrorActionPreference = 'SilentlyContinue'
$script:failed = @()
$script:hiveLog = ''
$version = '1.2.0'

Write-Output "Remove-OneDrive $version | PowerShell $($PSVersionTable.PSVersion) | 64-bit process: $([Environment]::Is64BitProcess)"
Write-Output "Computer: $env:COMPUTERNAME | Run as: $([Security.Principal.WindowsIdentity]::GetCurrent().Name) | CheckOnly: $CheckOnly | Force: $Force"

if ([Environment]::Is64BitOperatingSystem -and -not [Environment]::Is64BitProcess) {
    Write-Output 'ERROR: run this in 64-bit PowerShell.'
    exit 1
}
$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
if (-not ([Security.Principal.WindowsPrincipal]$identity).IsInRole('Administrators')) {
    Write-Output 'ERROR: administrator rights are required.'
    exit 1
}

$run = 'Software\Microsoft\Windows\CurrentVersion\Run'

# Local/domain (S-1-5-21) and Entra ID (S-1-12-1) users
$profiles = @(Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList\*' |
    Where-Object { $_.PSChildName -match '^S-1-(5-21|12-1)-[\d-]+$' -and $_.ProfileImagePath -and
                   (Test-Path -LiteralPath $_.ProfileImagePath) } |
    ForEach-Object { [pscustomobject]@{ SID = $_.PSChildName; Path = $_.ProfileImagePath } })

# Runs $Action with the user's registry hive available, loading it if needed.
function Invoke-WithHive {
    param([string]$Name, [string]$DatFile, [scriptblock]$Action)
    $loaded = $false
    if (Test-Path "Registry::HKEY_USERS\$Name") {
        $script:hiveLog = 'hive already loaded'
    } else {
        $out = reg.exe load "HKU\$Name" "$DatFile" 2>&1
        if ($LASTEXITCODE -ne 0) {
            $script:hiveLog = "reg load failed ($LASTEXITCODE): $out"
            return $false
        }
        $script:hiveLog = "hive loaded from $DatFile"
        $loaded = $true
    }
    # Full root name: the Registry:: provider does not understand "HKU"
    try { & $Action "HKEY_USERS\$Name" | Out-Null }
    finally {
        if ($loaded) {
            [gc]::Collect(); [gc]::WaitForPendingFinalizers()
            reg.exe unload "HKU\$Name" 2>&1 | Out-Null
            if ($LASTEXITCODE -ne 0) {
                Start-Sleep -Seconds 2
                reg.exe unload "HKU\$Name" 2>&1 | Out-Null
            }
        }
    }
    return $true
}

# Runs an uninstaller with a time limit so a deployment cannot hang.
function Invoke-Setup {
    param([string]$Path, [string]$Arguments)
    Write-Output "Running: $Path $Arguments"
    $p = Start-Process -FilePath $Path -ArgumentList $Arguments -WindowStyle Hidden -PassThru
    if (-not $p) { Write-Output "WARNING: could not start $Path"; return }
    if (-not $p.WaitForExit(300000)) {
        try { $p.Kill() } catch { }
        Write-Output "WARNING: timed out after 5 minutes: $Path"
    }
}

# =========================================================================
# 1. SAFETY CHECK (all profiles, before anything is changed)
# =========================================================================
$problems = @()
foreach ($u in $profiles) {
    Write-Output "INFO: checking $($u.Path) ($($u.SID))"
    $found = @{ Roots = @(); Folders = @(); Read = $false; Log = @() }
    $ok = Invoke-WithHive $u.SID "$($u.Path)\NTUSER.DAT" {
        param($hive)
        $base = "Registry::$hive\Software\Microsoft"
        $found.Roots = @(Get-ItemProperty "$base\OneDrive\Accounts\*" | ForEach-Object { $_.UserFolder })
        $keyPath = "$base\Windows\CurrentVersion\Explorer\User Shell Folders"
        try { $key = Get-Item $keyPath -ErrorAction Stop }
        catch [System.Management.Automation.ItemNotFoundException] {
            # Profile that never set up Explorer: without the key nothing can be redirected
            $found.Read = $true
            $found.Log += 'no User Shell Folders key, nothing redirected'
            return
        }
        catch {
            $found.Log += "cannot open $keyPath : $($_.Exception.GetType().Name): $($_.Exception.Message)"
            return
        }
        if (-not $key) { $found.Log += "no key returned for $keyPath"; return }
        $found.Read = $true
        $found.Log += "shell folders read: $($key.GetValueNames().Count) values"
        foreach ($name in $key.GetValueNames()) {
            # Unexpanded: expanding here would use SYSTEM's profile, not the user's
            $value = $key.GetValue($name, $null, 'DoNotExpandEnvironmentNames')
            if ($value -match '\\OneDrive( - [^\\]+)?(\\|$)') { $found.Folders += "$name -> $value" }
        }
        $key.Close()
    }
    Write-Output "INFO:   $script:hiveLog"
    $found.Log | ForEach-Object { Write-Output "INFO:   $_" }
    if (-not $ok) { $problems += "$($u.Path): could not load registry hive, cannot verify" }
    elseif (-not $found.Read) { $problems += "$($u.Path): could not read shell folders, cannot verify" }
    foreach ($f in $found.Folders) { $problems += "$($u.Path): redirected folder $f" }

    $roots = @($found.Roots)
    $roots += Get-ChildItem -LiteralPath $u.Path -Directory -Force -Filter 'OneDrive*' | ForEach-Object { $_.FullName }
    foreach ($root in ($roots | Where-Object { $_ -and (Test-Path -LiteralPath $_) } | Sort-Object -Unique)) {
        # 0x400000 = recall on data access, 0x1000 = offline
        $scanErrors = $null
        $files = @(Get-ChildItem -LiteralPath $root -Recurse -File -Force -ErrorVariable scanErrors)
        $cloud = @($files | Where-Object { [int]$_.Attributes -band 0x401000 }).Count
        Write-Output "INFO:   scanned $root : $($files.Count) files, $cloud online-only, $($scanErrors.Count) errors"
        if ($scanErrors) {
            $problems += "$($u.Path): could not scan all of $root ($($scanErrors[0].Exception.Message))"
        }
        if ($cloud) { $problems += "$($u.Path): $cloud online-only file(s) in $root" }
    }
}
if (-not $profiles) { $problems += 'no user profiles found, cannot verify' }
$problems | ForEach-Object { Write-Output "CHECK: $_" }

if ($CheckOnly) {
    if ($problems) { exit 2 }
    Write-Output 'Safety check passed.'
    exit 0
}
if ($problems -and -not $Force) {
    Write-Output 'Nothing was changed. Fix the items above, or rerun with -Force.'
    exit 2
}

# =========================================================================
# 2. STOP PROCESSES
# =========================================================================
Get-Process OneDrive, OneDriveSetup, FileCoAuth, OneDriveStandaloneUpdater | Stop-Process -Force
Start-Sleep -Seconds 3

# =========================================================================
# 3. MACHINE-WIDE UNINSTALL
# =========================================================================
foreach ($dir in "$env:ProgramFiles\Microsoft OneDrive", "${env:ProgramFiles(x86)}\Microsoft OneDrive") {
    if (Test-Path $dir) {
        $setup = Get-ChildItem $dir -Recurse -Filter OneDriveSetup.exe | Select-Object -First 1
        if ($setup) { Invoke-Setup $setup.FullName '/uninstall /allusers' }
        Remove-Item $dir -Recurse -Force
    }
}
foreach ($exe in "$env:SystemRoot\System32\OneDriveSetup.exe", "$env:SystemRoot\SysWOW64\OneDriveSetup.exe") {
    if (Test-Path $exe) { Invoke-Setup $exe '/uninstall' }
}

try {
    Get-AppxPackage -AllUsers -Name '*OneDrive*' | Remove-AppxPackage -AllUsers
    Get-AppxProvisionedPackage -Online | Where-Object { $_.PackageName -like '*OneDrive*' } |
        Remove-AppxProvisionedPackage -Online | Out-Null
} catch {
    Write-Output "WARNING: could not remove AppX packages: $($_.Exception.Message)"
}

# =========================================================================
# 4. PER-USER INSTALLS, AUTOSTART AND UNINSTALL KEYS
# =========================================================================
$cleanHive = {
    param($hive)
    reg.exe delete "$hive\Software\Microsoft\Windows\CurrentVersion\Uninstall\OneDriveSetup.exe" /f 2>&1
    foreach ($key in $run, "${run}Once") {
        foreach ($name in 'OneDrive', 'OneDriveSetup') {
            reg.exe delete "$hive\$key" /v $name /f 2>&1
        }
    }
}

foreach ($u in $profiles) {
    Write-Output "Cleaning profile: $($u.Path)"
    $appDir = "$($u.Path)\AppData\Local\Microsoft\OneDrive"
    if (Test-Path $appDir) {
        $setup = Get-ChildItem $appDir -Recurse -Filter OneDriveSetup.exe | Select-Object -First 1
        if ($setup) { Invoke-Setup $setup.FullName '/uninstall' }
        cmd.exe /c "rd /s /q `"$appDir`"" 2>&1 | Out-Null
    }
    Remove-Item "$($u.Path)\AppData\Roaming\Microsoft\Windows\Start Menu\Programs\OneDrive.lnk" -Force
    if (-not (Invoke-WithHive $u.SID "$($u.Path)\NTUSER.DAT" $cleanHive)) {
        $script:failed += "registry not cleaned for $($u.Path)"
    }
}

# New user profiles
if (-not (Invoke-WithHive 'DefaultUserTemp' "$env:SystemDrive\Users\Default\NTUSER.DAT" $cleanHive)) {
    $script:failed += 'Default user hive not cleaned'
}

# =========================================================================
# 5. MACHINE CLEANUP AND BLOCK POLICY
# =========================================================================
Get-ScheduledTask -TaskName 'OneDrive*' | Unregister-ScheduledTask -Confirm:$false

foreach ($key in 'HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\OneDriveSetup.exe',
                 'HKLM\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\OneDriveSetup.exe') {
    reg.exe delete $key /f 2>&1 | Out-Null
}

reg.exe add 'HKLM\SOFTWARE\Policies\Microsoft\Windows\OneDrive' /v DisableFileSyncNGSC /t REG_DWORD /d 1 /f 2>&1 | Out-Null
if ($LASTEXITCODE -ne 0) { $script:failed += 'block policy not set' }

$clsid = '{018D5C66-4533-4307-9B53-224DE2ED1FE6}'
foreach ($key in "HKCR\CLSID\$clsid", "HKCR\WOW6432Node\CLSID\$clsid") {
    reg.exe add $key /v System.IsPinnedToNameSpaceTree /t REG_DWORD /d 0 /f 2>&1 | Out-Null
}

# =========================================================================
# 6. VERIFY
# =========================================================================
$paths = @("$env:ProgramFiles\Microsoft OneDrive\OneDrive.exe",
           "${env:ProgramFiles(x86)}\Microsoft OneDrive\OneDrive.exe")
$paths += $profiles | ForEach-Object { "$($_.Path)\AppData\Local\Microsoft\OneDrive\OneDrive.exe" }
$paths | Where-Object { Test-Path $_ } | ForEach-Object { $script:failed += "still present: $_" }

if ($script:failed) {
    $script:failed | ForEach-Object { Write-Output "FAILED: $_" }
    exit 1
}
Write-Output 'OneDrive removed and blocked.'
exit 0
