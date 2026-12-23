# Send-PortalReport.ps1 - version 1.1.0
<#
.SYNOPSIS
    Runs a script of this repository and sends what it reported to InfraPortal.

.DESCRIPTION
    Every script here calls this helper when it is run with -Report (in PowerShell
    ISE or from PDQ Deploy). Without -Report nothing is sent. The helper
    1. records the console output (transcript),
    2. runs the script with the same parameters,
    3. posts the output, the exit code and the report files the script named
       to the Script Reports page of InfraPortal, with your Windows logon.

    Without a portal address it warns and only runs the script. A failed upload never
    fails the script: the report is kept in the pending folder and sent with
    the next run.

    The portal address is NOT in this repository (it is public). Set it once per
    computer, either
      [Environment]::SetEnvironmentVariable('INFRAPORTAL_URL', 'http://portal.corp.example', 'Machine')
    or in gab_scripts.settings.psd1 next to this file:
      @{ PortalUrl = 'http://portal.corp.example' }

    The account that runs the script must be in InfraPortal-Users,
    InfraPortal-Admins or InfraPortal-Reporters on the portal server
    (PDQ Deploy as Local System = the computer account).

.PARAMETER ScriptPath
    The script to run.

.PARAMETER Parameters
    Its parameters (the caller's $PSBoundParameters).

.PARAMETER Rest
    Extra positional arguments.

.NOTES
    A script adds a report file with:  $global:PortalReportFiles += @($Path)
    Never add files with passwords, keys or alias maps.
    Windows PowerShell 5.1. Keep this file pure ASCII.
#>
param(
    [string]$ScriptPath,
    [System.Collections.IDictionary]$Parameters,
    [object[]]$Rest,
    # For tests\Test-Send-PortalReport.ps1: only load the functions
    [switch]$FunctionsOnly
)

# Not set here: ErrorActionPreference and StrictMode - the script that runs below
# would inherit them.

$MaxOutputChars = 1500000
$MaxFileBytes   = 4MB

function Get-PortalReportUrl {
    param([string]$Folder)
    $Url = $env:INFRAPORTAL_URL
    if (-not $Url) { $Url = [Environment]::GetEnvironmentVariable('INFRAPORTAL_URL', 'Machine') }
    if (-not $Url) {
        $File = Join-Path $Folder 'gab_scripts.settings.psd1'
        if (Test-Path -LiteralPath $File) {
            try { $Url = (Import-PowerShellDataFile -LiteralPath $File -ErrorAction Stop).PortalUrl }
            catch { Write-Warning "gab_scripts.settings.psd1 not readable: $($_.Exception.Message)" }
        }
    }
    return "$Url".Trim().TrimEnd('/')
}

# "-Name value" list for the report; credentials and secrets are left out
function Format-ReportParameters {
    param([System.Collections.IDictionary]$Table)
    if (-not $Table) { return '' }
    $Out = foreach ($K in $Table.Keys) {
        if ($K -eq 'SendReport') { continue }
        $V = $Table[$K]
        if ($V -is [System.Management.Automation.PSCredential] -or $V -is [Security.SecureString] -or
            $K -match 'pass|secret|token|credential|apikey') { "-$K ***" }
        elseif ($V -is [System.Management.Automation.SwitchParameter]) { if ($V.IsPresent) { "-$K" } else { "-${K}:`$false" } }
        else { "-$K $(@($V) -join ',')" }
    }
    return (@($Out) -join ' ')
}

# The report files as base64, up to $MaxFileBytes in total
function Get-ReportFiles {
    param([object[]]$Path)
    $Total = 0
    $Seen = @{}
    foreach ($P in $Path) {
        if (-not $P -or -not (Test-Path -LiteralPath $P -PathType Leaf)) { continue }
        $Full = (Resolve-Path -LiteralPath $P).ProviderPath
        if ($Seen[$Full]) { continue }
        $Seen[$Full] = $true
        $Length = (Get-Item -LiteralPath $Full).Length
        if ($Total + $Length -gt $MaxFileBytes) {
            Write-Warning "Not sent to the portal (too big): $Full"
            continue
        }
        try {
            $Bytes = [IO.File]::ReadAllBytes($Full)
            $Total += $Bytes.Length
            @{ Name = [IO.Path]::GetFileName($Full); ContentBase64 = [Convert]::ToBase64String($Bytes) }
        } catch { Write-Warning "Not sent to the portal (not readable): $Full" }
    }
}

# Returns 'sent', 'rejected' (the portal will never take it) or 'retry'
function Send-ReportBody {
    param([string]$Url, [string]$Json)
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        $Web = @{}
        # PowerShell 7 only: Windows sign-in to an http:// portal must be allowed explicitly
        if ((Get-Command Invoke-RestMethod).Parameters.ContainsKey('AllowUnencryptedAuthentication')) { $Web.AllowUnencryptedAuthentication = $true }
        $null = Invoke-RestMethod @Web -Uri "$Url/scriptreports/handlers/Ingest.ashx" -Method Post -UseDefaultCredentials `
            -Headers @{ 'X-Portal-Report' = '1' } -ContentType 'application/json; charset=utf-8' `
            -Body ([Text.Encoding]::UTF8.GetBytes($Json)) -TimeoutSec 30 -ErrorAction Stop
        return 'sent'
    } catch {
        $Status = 0
        if ($_.Exception.Response) { $Status = [int]$_.Exception.Response.StatusCode }
        Write-Warning "Report not sent to $Url : $($_.Exception.Message)"
        if ($Status -in 400, 413) { return 'rejected' }
        if ($Status -in 401, 403) { Write-Warning "Is $env:USERNAME on $env:COMPUTERNAME in InfraPortal-Users or InfraPortal-Reporters on the portal server?" }
        return 'retry'
    }
}

function Get-PendingFolder {
    $Base = if ($env:ProgramData) { $env:ProgramData } else { [IO.Path]::GetTempPath() }
    return (Join-Path $Base 'PortalReports')
}

function Save-PendingReport {
    param([string]$Json)
    try {
        $Folder = Get-PendingFolder
        $null = New-Item -ItemType Directory -Path $Folder -Force -ErrorAction Stop
        $File = Join-Path $Folder ('{0:yyyyMMdd_HHmmss}_{1}.json' -f (Get-Date), [guid]::NewGuid().ToString('N').Substring(0, 8))
        [IO.File]::WriteAllText($File, $Json, (New-Object Text.UTF8Encoding($false)))
        Write-Warning "Kept for the next run: $File"
    } catch { Write-Warning "The report could not be kept: $($_.Exception.Message)" }
}

function Send-PendingReports {
    param([string]$Url)
    $Folder = Get-PendingFolder
    if (-not (Test-Path -LiteralPath $Folder)) { return }
    foreach ($F in Get-ChildItem -LiteralPath $Folder -Filter '*.json' -File | Sort-Object Name | Select-Object -First 20) {
        $Result = Send-ReportBody -Url $Url -Json ([IO.File]::ReadAllText($F.FullName))
        if ($Result -eq 'retry') { return }
        Remove-Item -LiteralPath $F.FullName -Force -ErrorAction SilentlyContinue
    }
}

if ($FunctionsOnly) { return }
if (-not $ScriptPath) { Write-Warning 'Send-PortalReport.ps1 is called by the scripts themselves; run the script you want.'; exit 1 }

# -WhatIf of the script must not stop the report itself (it is still passed on)
$WhatIfPreference = $false
$PrParameters = @{}
if ($Parameters) { foreach ($K in $Parameters.Keys) { $PrParameters[$K] = $Parameters[$K] } }
$PrRest = @($Rest | Where-Object { $null -ne $_ })
$PrUrl = Get-PortalReportUrl -Folder $PSScriptRoot
if (-not $PrUrl) { Write-Warning 'No portal address (INFRAPORTAL_URL, or PortalUrl in gab_scripts.settings.psd1): the script runs, nothing is sent.' }
$PrWasActive = $env:PORTAL_REPORT_ACTIVE
$env:PORTAL_REPORT_ACTIVE = '1'
$global:PortalReportFiles = @()
$global:LASTEXITCODE = 0
$PrStarted = (Get-Date).ToUniversalTime()
$PrTranscript = $null
$PrError = $null
$PrFinished = $false
if ($PrUrl) {
    $PrTranscript = Join-Path ([IO.Path]::GetTempPath()) "portal-report-$([guid]::NewGuid().ToString('N')).txt"
    try { $null = Start-Transcript -LiteralPath $PrTranscript -ErrorAction Stop }
    catch { Write-Warning "Console output is not recorded: $($_.Exception.Message)"; $PrTranscript = $null }
}

try {
    if ($PrRest.Count) { & $ScriptPath @PrParameters @PrRest } else { & $ScriptPath @PrParameters }
    $PrExit = [int]$global:LASTEXITCODE
    $PrFinished = $true
} catch {
    $PrError = $_
    $PrExit = 1
    $PrFinished = $true
    throw
} finally {
    $env:PORTAL_REPORT_ACTIVE = $PrWasActive
    if (-not $PrFinished) { $PrExit = 1 }   # stopped with Ctrl+C / Stop
    if ($PrTranscript) { try { $null = Stop-Transcript -ErrorAction Stop } catch { } }
    if ($PrUrl) {
        $PrOutput = ''
        if ($PrTranscript -and (Test-Path -LiteralPath $PrTranscript)) {
            $PrOutput = [IO.File]::ReadAllText($PrTranscript)
            Remove-Item -LiteralPath $PrTranscript -Force -ErrorAction SilentlyContinue
        }
        if ($PrError) { $PrOutput += "`r`nERROR: $($PrError | Out-String)" }
        if (-not $PrFinished) { $PrOutput += "`r`nThe run was stopped before the end." }
        if ($PrOutput.Length -gt $MaxOutputChars) {
            $PrOutput = "[start cut off]`r`n" + $PrOutput.Substring($PrOutput.Length - $MaxOutputChars)
        }
        $PrJson = @{
            Script      = [IO.Path]::GetFileName($ScriptPath)
            Computer    = [Environment]::MachineName
            User        = [Environment]::UserName
            Parameters  = Format-ReportParameters $PrParameters
            StartedUtc  = $PrStarted.ToString('yyyy-MM-ddTHH:mm:ssZ')
            FinishedUtc = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
            ExitCode    = $PrExit
            Output      = [string]$PrOutput
            Files       = @(Get-ReportFiles $global:PortalReportFiles)
        } | ConvertTo-Json -Depth 4 -Compress
        switch (Send-ReportBody -Url $PrUrl -Json $PrJson) {
            'sent'  { Write-Host "Report sent to $PrUrl/scriptreports" -ForegroundColor Gray; Send-PendingReports -Url $PrUrl }
            'retry' { Save-PendingReport -Json $PrJson }
        }
    }
}
exit $PrExit
