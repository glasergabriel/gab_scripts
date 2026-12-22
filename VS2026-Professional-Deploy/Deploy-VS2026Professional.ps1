#Requires -Version 5.1
#Requires -PSEdition Desktop
#Requires -RunAsAdministrator
# ====================================================================================
# VISUAL STUDIO 2026 PROFESSIONAL DIRECT ENGINE PAYLOAD INJECTOR + DIAGNOSTICS
# Logs saved to: C:\Windows\Temp\VS_PDQ_Direct_Install.log
# Failure Bundle: C:\Windows\Temp\VS_Diag_<ComputerName>_<Timestamp>.zip
# ====================================================================================
<#
.SYNOPSIS
    Installs or updates Visual Studio 2026 Professional from a network layout.

.DESCRIPTION
    No instance at -InstallPath: copies the Visual Studio Installer from the
    layout and runs setup.exe install.
    Instance already there: runs "update" and then "modify" (workloads) with
    the layout's vs_professional.exe.
    Made for computers without internet: --noWeb, and the root certificates
    from <LayoutPath>\certificates are imported into Local Machine\Root when
    they are missing.

.PARAMETER LayoutPath
    The network layout.

.PARAMETER InstallPath
    Where Visual Studio is (to be) installed.

.PARAMETER MinFreeGB
    Warn when C: has less free space than this.

.PARAMETER CheckOnly
    Pre-flight checks only: nothing is stopped, removed or installed.

.EXAMPLE
    .\Deploy-VS2026Professional.ps1 -CheckOnly
    .\Deploy-VS2026Professional.ps1
#>
[CmdletBinding()]
param(
    [string]$LayoutPath = '\\vs\VS2026AIO',
    [string]$InstallPath = 'C:\Program Files\Microsoft Visual Studio\18\Professional',
    [int]$MinFreeGB = 15,
    [switch]$CheckOnly
)

$ScriptVersion = '1.2.0'

$scriptStart   = Get-Date
$installerDir  = 'C:\Program Files (x86)\Microsoft Visual Studio\Installer'
$localSetup    = Join-Path $installerDir 'setup.exe'
$vswherePath   = Join-Path $installerDir 'vswhere.exe'
$bootstrapper  = Join-Path $LayoutPath 'vs_professional.exe'
$customLog     = 'C:\Windows\Temp\VS_PDQ_Direct_Install.log'
$successCodes  = @(0, 3010, 1641)
$instancesText = ''

$workloads = @(
    'Microsoft.VisualStudio.Workload.Azure',
    'Microsoft.VisualStudio.Workload.NetWeb',
    'Microsoft.VisualStudio.Workload.ManagedDesktop',
    'Microsoft.VisualStudio.Workload.NativeDesktop',
    'Microsoft.VisualStudio.Workload.VisualStudioExtension',
    'Microsoft.VisualStudio.Workload.Office'
)

function Write-Log {
    param ([string]$Message, [string]$Level = 'INFO')
    $timestamp = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    $logLine = "[$timestamp] [$Level] $Message"
    Write-Output $logLine
    $logLine | Out-File -FilePath $customLog -Append -Force
}

function Get-ExitText {
    param([int]$Code)
    switch ($Code) {
        0       { 'success' }
        1001    { 'the Visual Studio Installer is already running' }
        1003    { 'Visual Studio is in use' }
        1618    { 'another installation is running' }
        1641    { 'success, a restart was started' }
        3010    { 'success, restart needed' }
        5003    { 'the bootstrapper could not download the installer' }
        5007    { 'the computer does not meet the requirements' }
        8006    { 'Visual Studio processes are running' }
        default { 'failed, see the dd_*.log files' }
    }
}

# Runs one installer command and sets $script:exitCode
function Invoke-Installer {
    param([string]$FilePath, [string[]]$Arguments)
    Write-Log "Running: $FilePath $($Arguments -join ' ')"
    $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
    $process = Start-Process -FilePath $FilePath -ArgumentList $Arguments -Wait -PassThru
    $stopwatch.Stop()
    $script:exitCode = $process.ExitCode
    $minutes = [Math]::Round($stopwatch.Elapsed.TotalMinutes, 2)
    Write-Log "Exit code $($script:exitCode) ($(Get-ExitText $script:exitCode)) after $minutes minutes."
}

# Zips the script log, the vswhere output and the dd_*.log files of this run
function Save-DiagnosticBundle {
    $stamp = Get-Date -Format 'yyyyMMdd_HHmmss'
    $stage = "C:\Windows\Temp\VS_Diag_$($env:COMPUTERNAME)_$stamp"
    try {
        New-Item -ItemType Directory -Path $stage -Force | Out-Null
        $logPaths = @($env:TEMP, 'C:\Windows\Temp') | Select-Object -Unique
        $ddLogs = @(Get-ChildItem -Path $logPaths -Filter 'dd_*.log' -File -ErrorAction SilentlyContinue |
                    Where-Object { $_.LastWriteTime -ge $scriptStart })
        Write-Log "Found $($ddLogs.Count) Visual Studio log(s) from this run."
        foreach ($log in $ddLogs) {
            $found = Select-String -Path $log.FullName -Pattern 'Error|Exception|ReturnCode|Failed' | Select-Object -Last 10
            if ($found) {
                Write-Log "--- Last error lines in $($log.Name) ---" 'ERROR'
                $found | ForEach-Object { Write-Log $_.Line 'ERROR' }
            }
        }
        # Copies, so a log that is still open cannot break the zip
        $ddLogs | Copy-Item -Destination $stage -Force -ErrorAction SilentlyContinue
        $instancesText | Out-File -FilePath (Join-Path $stage 'vswhere.json')
        Copy-Item -Path $customLog -Destination $stage -Force
        Compress-Archive -Path "$stage\*" -DestinationPath "$stage.zip" -Force -ErrorAction Stop
        Remove-Item -Path $stage -Recurse -Force -ErrorAction SilentlyContinue
        Write-Log "Diagnostic bundle: $stage.zip"
    } catch {
        Write-Log "Could not create the diagnostic bundle: $($_.Exception.Message)" 'WARN'
    }
}

# Any unexpected error: log it, bundle the logs, fail the PDQ step
trap {
    Write-Log "Unexpected error at line $($_.InvocationInfo.ScriptLineNumber): $($_.Exception.Message)" 'ERROR'
    Save-DiagnosticBundle
    exit 1
}

# --- 1. ENVIRONMENT & SYSTEM DIAGNOSTICS ---
Write-Log "=== Deploy-VS2026Professional $ScriptVersion ==="
Write-Log "Computer: $env:COMPUTERNAME | User: $(whoami) | PSVersion: $($PSVersionTable.PSVersion)"

$os = Get-CimInstance Win32_OperatingSystem
Write-Log "OS: $($os.Caption) ($($os.Version)) | Last Boot: $($os.LastBootUpTime)"

$freeGB = [Math]::Round((Get-PSDrive C).Free / 1GB, 2)
Write-Log "Free disk space on C: $freeGB GB"
if ($freeGB -lt $MinFreeGB) {
    Write-Log "Less than $MinFreeGB GB free on C:. The installation may fail." 'WARN'
}

$pendingReboot = (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') -or
                 (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired') -or
                 [bool](Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager' -Name PendingFileRenameOperations -ErrorAction SilentlyContinue).PendingFileRenameOperations
Write-Log "Pending reboot: $pendingReboot"

# --- 2. EXISTING INSTANCE ---
$installed = Test-Path (Join-Path $InstallPath 'Common7\IDE\devenv.exe')
if (Test-Path $vswherePath) {
    $instancesText = & $vswherePath -all -prerelease -format json | Out-String
    Write-Log "Existing Visual Studio instances:`n$instancesText"
    $parsed = $instancesText | ConvertFrom-Json
    foreach ($instance in $parsed) {
        if ($instance.installationPath -eq $InstallPath) { $installed = $true }
    }
} else {
    Write-Log 'vswhere.exe not found (clean computer, or the installer was removed).'
}
if ($installed) { $action = 'update' } else { $action = 'install' }
Write-Log "Planned action: $action ($InstallPath)"

# --- 3. NETWORK LAYOUT VALIDATION (before anything is changed) ---
if ($installed) {
    $requiredFiles = @($bootstrapper)
} else {
    $requiredFiles = @(
        (Join-Path $LayoutPath 'Installer\setup.exe'),
        (Join-Path $LayoutPath 'Response.json'),
        (Join-Path $LayoutPath 'ChannelManifest.json')
    )
}
$missing = 0
foreach ($file in $requiredFiles) {
    if (Test-Path $file) {
        $item = Get-Item $file
        Write-Log "OK: $file (Size: $($item.Length) bytes, Modified: $($item.LastWriteTime))"
    } else {
        Write-Log "MISSING: $file" 'ERROR'
        $missing++
    }
}
if ($missing -gt 0) {
    Write-Log 'The network layout is incomplete or not reachable. Nothing was changed.' 'ERROR'
    exit 1
}
# --- 3b. ROOT CERTIFICATES (no internet: Windows cannot fetch them itself) ---
$certNames = @(
    'manifestRootCertificate.cer',
    'manifestCounterSignRootCertificate.cer',
    'vs_installer_opc.RootCertificate.cer'
)
foreach ($name in $certNames) {
    $certFile = Join-Path $LayoutPath "certificates\$name"
    if (-not (Test-Path $certFile)) {
        Write-Log "Certificate file not in the layout: $certFile" 'WARN'
        continue
    }
    $cert = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2 $certFile
    if (Test-Path "Cert:\LocalMachine\Root\$($cert.Thumbprint)") {
        Write-Log "OK: root certificate present ($name)"
    } elseif ($CheckOnly) {
        Write-Log "Root certificate missing, a real run imports it: $name ($($cert.Subject))" 'WARN'
    } else {
        Write-Log "Importing root certificate: $name ($($cert.Subject))"
        $output = & certutil.exe -addstore -f Root $certFile | Out-String
        if ($LASTEXITCODE -ne 0) {
            Write-Log "certutil failed with exit code $($LASTEXITCODE): $output" 'WARN'
        }
    }
}

if ($CheckOnly) {
    Write-Log 'CheckOnly: nothing was changed.'
    exit 0
}

# --- 4. STOP RUNNING VS PROCESSES ---
# Only processes that run from a Visual Studio folder, so another product's
# setup.exe is left alone
$names = @('setup', 'vs_professional', 'devenv', 'MSBuild', 'VBCSCompiler', 'ServiceHub.Host.CLR.x64')
$running = Get-Process -Name $names -ErrorAction SilentlyContinue |
           Where-Object { $_.Name -eq 'vs_professional' -or $_.Path -like '*\Microsoft Visual Studio\*' }
if ($running) {
    Write-Log "Stopping: $($running.Name -join ', ')" 'WARN'
    $running | Stop-Process -Force -ErrorAction SilentlyContinue
}

# --- 5. INSTALL OR UPDATE ---
$quiet = @('--quiet', '--norestart', '--noWeb')

if ($installed) {
    $path = "`"$InstallPath`""
    Invoke-Installer $bootstrapper (@('update', '--installPath', $path, '--wait') + $quiet)
    if ($successCodes -contains $exitCode) {
        $updateCode = $exitCode
        $arguments = @('modify', '--installPath', $path, '--wait')
        foreach ($w in $workloads) { $arguments += @('--add', $w) }
        $arguments += @('--includeRecommended', '--includeOptional', '--addProductLang', 'en-US') + $quiet
        Invoke-Installer $bootstrapper $arguments
        # Keep "restart needed" from the update step
        if ($exitCode -eq 0) { $exitCode = $updateCode }
    }
} else {
    # Replace the local installer with the layout's; the old one is put back if the copy fails
    $backupDir = "$installerDir.bak"
    Remove-Item -Path $backupDir -Recurse -Force -ErrorAction SilentlyContinue
    if (Test-Path $installerDir) { Move-Item -Path $installerDir -Destination $backupDir -ErrorAction Stop }
    try {
        New-Item -Path $installerDir -ItemType Directory -Force | Out-Null
        Copy-Item -Path (Join-Path $LayoutPath 'Installer\*') -Destination $installerDir -Recurse -Force -ErrorAction Stop
    } catch {
        Remove-Item -Path $installerDir -Recurse -Force -ErrorAction SilentlyContinue
        if (Test-Path $backupDir) { Move-Item -Path $backupDir -Destination $installerDir }
        throw
    }
    Remove-Item -Path $backupDir -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item -Path "$env:LOCALAPPDATA\Microsoft\VisualStudio\Packages\_Channels" -Recurse -Force -ErrorAction SilentlyContinue

    $arguments = @(
        'install',
        '--in', "`"$LayoutPath\Response.json`"",
        '--channelUri', "`"$LayoutPath\ChannelManifest.json`"",
        '--installPath', "`"$InstallPath`""
    )
    foreach ($w in $workloads) { $arguments += @('--add', $w) }
    $arguments += @('--includeRecommended', '--includeOptional', '--addProductLang', 'en-US', '--noUpdateInstaller') + $quiet
    Invoke-Installer $localSetup $arguments
}

# --- 6. RESULT ---
if ($successCodes -contains $exitCode) {
    Write-Log "SUCCESS: $action finished (exit code $exitCode)."
} else {
    Write-Log "FAILED: $action ended with exit code $exitCode ($(Get-ExitText $exitCode))." 'ERROR'
    Save-DiagnosticBundle
}
exit $exitCode
