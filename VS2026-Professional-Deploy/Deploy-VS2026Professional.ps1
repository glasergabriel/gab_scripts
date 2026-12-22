#Requires -Version 5.1
# ====================================================================================
# VISUAL STUDIO 2026 PROFESSIONAL DIRECT ENGINE PAYLOAD INJECTOR + DIAGNOSTICS
# Logs saved to: C:\Windows\Temp\VS_PDQ_Direct_Install.log
# Failure Bundle: C:\Windows\Temp\VS_Diag_<ComputerName>_<Timestamp>.zip
# ====================================================================================
$ScriptVersion = '1.0.0'

$scriptStart = Get-Date
$localSetup = "C:\Program Files (x86)\Microsoft Visual Studio\Installer\setup.exe"
$vswherePath = "C:\Program Files (x86)\Microsoft Visual Studio\Installer\vswhere.exe"
$targetPath = "C:\Program Files\Microsoft Visual Studio\18\Professional"
$layoutPath = "\\vs\VS2026AIO"
$customLog = "C:\Windows\Temp\VS_PDQ_Direct_Install.log"

function Write-Log {
    param ([string]$Message, [string]$Level = "INFO")
    $timestamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    $logLine = "[$timestamp] [$Level] $Message"
    Write-Output $logLine
    $logLine | Out-File -FilePath $customLog -Append -Force
}

# --- 1. ENVIRONMENT & SYSTEM DIAGNOSTICS ---
Write-Log "=== STARTING DIAGNOSTIC PRE-FLIGHT ==="
Write-Log "Computer: $env:COMPUTERNAME | User: $(whoami) | PSVersion: $($PSVersionTable.PSVersion)"
Write-Log "TEMP: $env:TEMP | LOCALAPPDATA: $env:LOCALAPPDATA"

$os = Get-CimInstance Win32_OperatingSystem
Write-Log "OS: $($os.Caption) ($($os.Version)) | Last Boot: $($os.LastBootUpTime)"

# Check Free Disk Space on C:
$driveC = Get-PSDrive C
$freeGB = [Math]::Round($driveC.Free / 1GB, 2)
Write-Log "Free Disk Space on C:\ : $freeGB GB"
if ($freeGB -lt 15) {
    Write-Log "WARNING: Less than 15 GB free on C:\. Upgrade may fail due to insufficient space." "WARN"
}

# Check Pending Reboot
$pendingReboot = $false
if (Test-Path "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending") { $pendingReboot = $true }
if (Test-Path "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired") { $pendingReboot = $true }
$renameOps = (Get-ItemProperty "HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager" -Name PendingFileRenameOperations -ErrorAction SilentlyContinue).PendingFileRenameOperations
if ($renameOps) { $pendingReboot = $true }
Write-Log "Pending Reboot Detected: $pendingReboot"

# --- 2. PRE-UPGRADE VS INSTANCE & PROCESS CHECK ---
if (Test-Path $vswherePath) {
    Write-Log "Capturing existing Visual Studio instances via vswhere..."
    $existingVS = & $vswherePath -all -prerelease -format json | Out-String
    Write-Log "Existing VS Instances:`n$existingVS"
} else {
    Write-Log "vswhere.exe not found (clean install or installer already removed)."
}

# Check for locking processes
$lockProcs = @("setup", "vs_professional", "devenv", "MSBuild", "VBCSCompiler", "ServiceHub.Host.CLR.x64")
$runningLocks = Get-Process -Name $lockProcs -ErrorAction SilentlyContinue
if ($runningLocks) {
    Write-Log "Found running VS/build processes: $($runningLocks.Name -join ', '). Terminating..." "WARN"
    $runningLocks | Stop-Process -Force -ErrorAction SilentlyContinue
}

# --- 3. NETWORK LAYOUT VALIDATION ---
Write-Log "Validating network layout share: $layoutPath"
$requiredFiles = @(
    "$layoutPath\Installer\setup.exe",
    "$layoutPath\Response.json",
    "$layoutPath\ChannelManifest.json"
)
$missing = 0
foreach ($file in $requiredFiles) {
    if (Test-Path $file) {
        $item = Get-Item $file
        Write-Log "OK: $file (Size: $($item.Length) bytes, Modified: $($item.LastWriteTime))"
    } else {
        Write-Log "MISSING: $file" "ERROR"
        $missing++
    }
}
# Stop here: the cleanup below removes the local Visual Studio Installer
if ($missing -gt 0) {
    Write-Log "FATAL ERROR: network layout is incomplete or not reachable. Nothing was removed." "ERROR"
    Exit 1
}

# --- 4. CLEANUP & SEEDING ---
Write-Log "Cleaning up previous installer cache and _Channels..."
Remove-Item -Path (Split-Path $localSetup) -Recurse -Force -ErrorAction SilentlyContinue
Remove-Item -Path "$env:LOCALAPPDATA\Microsoft\VisualStudio\Packages\_Channels" -Recurse -Force -ErrorAction SilentlyContinue

New-Item -Path (Split-Path $localSetup) -ItemType Directory -Force | Out-Null
if (Test-Path "$layoutPath\Installer") {
    Write-Log "Seeding local installer staging cache from network layout share..."
    Copy-Item -Path "$layoutPath\Installer\*" -Destination (Split-Path $localSetup) -Recurse -Force -ErrorAction SilentlyContinue
}

if (-not (Test-Path $localSetup)) {
    Write-Log "FATAL ERROR: Direct engine setup.exe missing at $localSetup." "ERROR"
    Exit 1
}

# --- 5. EXECUTE UPGRADE ---
$arguments = @(
    "install",
    "--in", "`"$layoutPath\Response.json`"",
    "--channelUri", "`"$layoutPath\ChannelManifest.json`"",
    "--installPath", "`"$targetPath`"",
    "--add", "Microsoft.VisualStudio.Workload.Azure",
    "--add", "Microsoft.VisualStudio.Workload.NetWeb",
    "--add", "Microsoft.VisualStudio.Workload.ManagedDesktop",
    "--add", "Microsoft.VisualStudio.Workload.NativeDesktop",
    "--add", "Microsoft.VisualStudio.Workload.VisualStudioExtension",
    "--add", "Microsoft.VisualStudio.Workload.Office",
    "--includeRecommended",
    "--includeOptional",
    "--addProductLang", "en-US",
    "--quiet",
    "--norestart",
    "--noUpdateInstaller",
    "--noWeb"
)

Write-Log "Arguments: $($arguments -join ' ')"
$stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
$process = Start-Process -FilePath $localSetup -ArgumentList $arguments -Wait -PassThru
$stopwatch.Stop()

$duration = [Math]::Round($stopwatch.Elapsed.TotalMinutes, 2)
$exitCode = $process.ExitCode
Write-Log "Execution exited with Code: $exitCode in $duration minutes."

# --- 6. POST-RUN DIAGNOSTICS & LOG BUNDLING ---
if ($exitCode -eq 0 -or $exitCode -eq 3010) {
    Write-Log "SUCCESS: Headless installation/upgrade completed cleanly (Exit Code: $exitCode)."
    Exit $exitCode
} else {
    Write-Log "ERROR: Deployment failed with Exit Code: $exitCode." "ERROR"

    # Gather native dd_*.log files created during this run
    $logSearchPaths = @($env:TEMP, "C:\Windows\Temp") | Select-Object -Unique
    $ddLogs = Get-ChildItem -Path $logSearchPaths -Filter "dd_*.log" -ErrorAction SilentlyContinue |
              Where-Object { $_.LastWriteTime -ge $scriptStart }

    Write-Log "Found $($ddLogs.Count) native Visual Studio log(s) generated during this run."

    # Extract error lines from dd_setup / dd_installer logs into the main log
    foreach ($log in $ddLogs) {
        $errors = Select-String -Path $log.FullName -Pattern "Error|Exception|ReturnCode|Failed" -SimpleMatch:$false | Select-Object -Last 10
        if ($errors) {
            Write-Log "--- Tail of errors in $($log.Name) ---" "ERROR"
            $errors | ForEach-Object { Write-Log $_.Line "ERROR" }
        }
    }

    # Bundle all logs into a single ZIP for easy collection
    $zipPath = "C:\Windows\Temp\VS_Diag_$($env:COMPUTERNAME)_$(Get-Date -Format 'yyyyMMdd_HHmmss').zip"
    $filesToZip = @($customLog) + ($ddLogs | Select-Object -ExpandProperty FullName)
    try {
        Compress-Archive -Path $filesToZip -DestinationPath $zipPath -Force
        Write-Log "Diagnostic bundle created: $zipPath"
    } catch {
        Write-Log "Failed to create diagnostic zip: $($_.Exception.Message)" "WARN"
    }

    Exit $exitCode
}
