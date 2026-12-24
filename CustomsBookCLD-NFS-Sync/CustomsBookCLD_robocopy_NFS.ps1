<#
.SYNOPSIS
    Robocopy CustomsBookCLD dumps to TrueNAS NFS and write a PRTG XML result.

.DESCRIPTION
    Consolidates the former CustomsBookCLD_robocopy_NFS.ps1 (two copies that only
    differed by NFS server IP) and Get-PRTGStatus.ps1 into one script.

    Default mode : mount NFS -> robocopy -> unmount -> parse log -> check source
                   freshness -> write PRTG XML.
    -ReportOnly  : skip mount/robocopy; just parse the existing log, check source
                   freshness and rewrite the PRTG XML (old Get-PRTGStatus.ps1).

    Status = worst of all targets; each target also gets its own channel.
    Status codes (channel "Status Code"): 0 = OK, 1 = Warning, 2 = Critical.

.PARAMETER NfsServerIP
    One or more NFS servers. Each is copied to in turn (same export path, same
    drive letter, own log file: NfsCopyLog_<ip>.txt).

.NOTES
    SourcePath, NfsServerIP and NfsExportPath come from the parameters or from
    CustomsBookCLD_robocopy_NFS.settings.psd1 next to the script (not in git; copy
    CustomsBookCLD_robocopy_NFS.settings.example.psd1). A parameter wins.
#>
[CmdletBinding()]
param(
    [string]$SourcePath,
    [string[]]$NfsServerIP,
    [string]$NfsExportPath,
    [string]$NfsDriveLetter = "N:",
    [string]$LogDir         = "C:\Logs",
    [string]$PrtgXmlPath    = "C:\Logs\PRTGResult.xml",
    [int]   $SourceMaxAgeHours = 24,
    [switch]$ReportOnly,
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

# Server names and addresses stay out of the (public) script
$SettingsFile = Join-Path $PSScriptRoot 'CustomsBookCLD_robocopy_NFS.settings.psd1'
$SettingsError = $null
if (Test-Path -LiteralPath $SettingsFile) {
    try {
        $Settings = Import-PowerShellDataFile -LiteralPath $SettingsFile
        if (-not $SourcePath)    { $SourcePath    = $Settings.SourcePath }
        if (-not $NfsServerIP)   { $NfsServerIP   = $Settings.NfsServerIP }
        if (-not $NfsExportPath) { $NfsExportPath = $Settings.NfsExportPath }
    } catch { $SettingsError = "Cannot read ${SettingsFile}: $($_.Exception.Message)" }
}
if (-not $SettingsError -and -not ($SourcePath -and $NfsServerIP -and $NfsExportPath)) {
    $SettingsError = "SourcePath, NfsServerIP or NfsExportPath is not set. Create $SettingsFile (see the .example file)."
}
if ($SettingsError) {
    # Tell PRTG too, so the sensor does not keep showing the last good result
    $XmlDir = Split-Path $PrtgXmlPath -Parent
    if ($XmlDir -and !(Test-Path $XmlDir)) { New-Item -ItemType Directory -Path $XmlDir -Force | Out-Null }
    "<prtg><error>1</error><text>$([System.Security.SecurityElement]::Escape($SettingsError))</text></prtg>" |
        Set-Content -Path $PrtgXmlPath -Force
    Write-Error $SettingsError
    exit 1
}

if (!(Test-Path $LogDir)) { New-Item -ItemType Directory -Path $LogDir -Force | Out-Null }
Write-Host "Starting $(if ($ReportOnly) {'report-only'} else {'backup'}) process at $(Get-Date)..." -ForegroundColor Cyan

function Get-TargetLog([string]$IP) { Join-Path $LogDir ("NfsCopyLog_{0}.txt" -f $IP) }

function Invoke-Target {
    param([string]$IP)
    $LogFile = Get-TargetLog $IP
    $r = [pscustomobject]@{ IP = $IP; Status = 2; Message = ""; Copied = 0; Skipped = 0; Failed = 0; Speed = 0.0 }
    $r.Message = if ($ReportOnly) { "Robocopy log not found." } else { "Robocopy did not complete." }

    # --- NFS MOUNT & ROBOCOPY (skipped with -ReportOnly) ---
    if (-not $ReportOnly) {
        if (Test-Path $NfsDriveLetter) {
            Write-Host "[$IP] Leftover mount on $NfsDriveLetter. Cleaning up..." -ForegroundColor Yellow
            & umount.exe $NfsDriveLetter 2>$null
            Start-Sleep -Seconds 2
        }
        Write-Host "[$IP] Mounting NFS export to $NfsDriveLetter..." -ForegroundColor Yellow
        & mount.exe -o anon nolock sec=sys "$($IP):$($NfsExportPath)" $NfsDriveLetter
        Start-Sleep -Seconds 2

        if (Test-Path $NfsDriveLetter) {
            Write-Host "[$IP] Mounted. Starting Robocopy..." -ForegroundColor Green
            # /COPY:DT : DATA + TIMESTAMPS only (avoids Access Denied on attributes).
            # /FFT     : 2-second timestamp tolerance for TrueNAS.
            $RoboArgs = @($SourcePath, $NfsDriveLetter,
                "/E", "/ZB", "/COPY:DT", "/FFT", "/MT:8", "/R:3", "/W:5", "/LOG:$LogFile", "/TEE")
            $Process = Start-Process robocopy -ArgumentList $RoboArgs -NoNewWindow -Wait -PassThru
            & umount.exe $NfsDriveLetter

            if ($Process.ExitCode -lt 8) { $r.Status = 0; $r.Message = "OK: sync completed. Exit code: $($Process.ExitCode)." }
            else                         { $r.Status = 2; $r.Message = "CRITICAL: Robocopy failed with exit code $($Process.ExitCode)." }
        } else {
            $r.Status = 2; $r.Message = "CRITICAL: Failed to mount NFS export to $NfsDriveLetter."
        }
        Write-Host "[$IP] $($r.Message)" -ForegroundColor $(if ($r.Status -eq 0) {'Green'} else {'Red'})
    }

    # --- ANALYZE ROBOCOPY LOG ---
    if (Test-Path $LogFile) {
        $LogContent = Get-Content -Path $LogFile -Tail 30
        foreach ($line in $LogContent) {
            if ($line -match 'Files\s*:\s+(?<Total>\d+)\s+(?<Copied>\d+)\s+(?<Skipped>\d+)\s+(?<Mismatch>\d+)\s+(?<Failed>\d+)') {
                $r.Copied = [int]$Matches['Copied']; $r.Skipped = [int]$Matches['Skipped']; $r.Failed = [int]$Matches['Failed']
            }
            if ($line -match 'Speed\s*:\s+(?<Value>[\d\.,]+)\s+MegaBytes/min') {
                $r.Speed = [double](($Matches['Value'] -replace '[\.,](?=\d{3})', '') -replace ',', '.')
            }
        }
        if ($r.Failed -gt 0) {
            $r.Status = 2; $r.Message = "CRITICAL: $($r.Failed) file(s) failed to copy."
        } elseif (($ReportOnly -or $r.Status -eq 0) -and ($LogContent -like "*ERROR*")) {
            $r.Status = 1; $r.Message = "WARNING: Error or retry encountered during copy."
        } elseif ($ReportOnly) {
            $r.Status = 0; $r.Message = "OK: last sync completed successfully."
        }
    }
    $r
}

$Results = @(foreach ($ip in $NfsServerIP) { Invoke-Target -IP $ip })

$Status        = ($Results | Measure-Object Status -Maximum).Maximum
$StatusMessage = ($Results | ForEach-Object { "[$($_.IP)] $($_.Message)" }) -join " "
$Copied  = ($Results | Measure-Object Copied  -Sum).Sum
$Skipped = ($Results | Measure-Object Skipped -Sum).Sum
$Failed  = ($Results | Measure-Object Failed  -Sum).Sum
$SpeedMB = ($Results | Measure-Object Speed   -Average).Average

# --- SOURCE UPDATE CHECK & TIMESTAMPS ---
$SourceUpdatedValue = 1
$HoursSinceUpdate   = 999
$SourceStatusMsg    = "Source path not found or empty."
$SourceFileDate     = "N/A"

if (Test-Path $SourcePath) {
    $NewestFile = Get-ChildItem -Path $SourcePath -File | Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if ($NewestFile) {
        $LastModified     = $NewestFile.LastWriteTime
        $SourceFileDate   = $LastModified.ToString("yyyy-MM-dd HH:mm:ss")
        $HoursSinceUpdate = [math]::Round(((Get-Date) - $LastModified).TotalHours, 1)
        if ($HoursSinceUpdate -le $SourceMaxAgeHours) {
            $SourceUpdatedValue = 0
            $SourceStatusMsg = "OK: $($NewestFile.Name) updated $HoursSinceUpdate hours ago on $SourceFileDate."
        } else {
            $SourceStatusMsg = "WARNING: No backups found in the last $SourceMaxAgeHours h! Newest file is $SourceFileDate ($HoursSinceUpdate hours old)."
        }
    }
}

$EndTime       = Get-Date
$EndTimeStr    = $EndTime.ToString("yyyy-MM-dd HH:mm:ss")
$UnixTimestamp = [DateTimeOffset]::new($EndTime).ToUnixTimeSeconds()
$Inv           = [Globalization.CultureInfo]::InvariantCulture
$HoursStr      = $HoursSinceUpdate.ToString($Inv)
$SpeedStr      = ([double]$SpeedMB).ToString($Inv)
$Esc           = { param($s) [System.Security.SecurityElement]::Escape([string]$s) }

$TargetChannels = ($Results | ForEach-Object {
@"
  <result>
    <channel>Status $($_.IP)</channel>
    <value>$($_.Status)</value>
    <text>$(& $Esc $_.Message)</text>
    <LimitMaxError>1</LimitMaxError>
    <LimitMode>1</LimitMode>
  </result>
"@
}) -join "`r`n"

# --- PRTG XML RESULT ---
$XmlOutput = @"
<prtg>
  <text>$(& $Esc "Last Sync Run: $EndTimeStr | Source File Date: $SourceFileDate | $StatusMessage")</text>
  <result>
    <channel>Status Code</channel>
    <value>$Status</value>
    <text>$(& $Esc $StatusMessage)</text>
  </result>
$TargetChannels
  <result>
    <channel>Failed Files</channel>
    <value>$Failed</value>
    <LimitMaxError>0</LimitMaxError>
    <LimitMode>1</LimitMode>
  </result>
  <result>
    <channel>Source Updated (Daily)</channel>
    <value>$SourceUpdatedValue</value>
    <text>$(& $Esc $SourceStatusMsg)</text>
    <LimitMaxError>0</LimitMaxError>
    <LimitMode>1</LimitMode>
  </result>
  <result>
    <channel>Hours Since Source Update</channel>
    <value>$HoursStr</value>
    <Float>1</Float>
    <unit>Hours</unit>
    <LimitMaxError>$SourceMaxAgeHours</LimitMaxError>
    <LimitMode>1</LimitMode>
  </result>
  <result>
    <channel>Last Sync Run</channel>
    <value>$UnixTimestamp</value>
    <Unit>TimeSeconds</Unit>
    <LimitMaxError>5400</LimitMaxError>
    <LimitMode>1</LimitMode>
  </result>
  <result>
    <channel>Copied Files</channel>
    <value>$Copied</value>
  </result>
  <result>
    <channel>Skipped Files</channel>
    <value>$Skipped</value>
  </result>
  <result>
    <channel>Transfer Speed</channel>
    <value>$SpeedStr</value>
    <Float>1</Float>
    <unit>MB/min</unit>
  </result>
</prtg>
"@

$XmlOutput | Set-Content -Path $PrtgXmlPath -Force
Write-Host "PRTG XML metrics updated at $PrtgXmlPath." -ForegroundColor Green
$global:PortalReportFiles += @($NfsServerIP | ForEach-Object { Get-TargetLog $_ })
exit 0
