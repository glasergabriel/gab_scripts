<#
.SYNOPSIS
    Read-only audit of a Configuration Manager site server's logs.
.DESCRIPTION
    Run on the site server, elevated. Reports, for the period since -Since:
      1. the site's services,
      2. the main site logs: last write time and number of errors; for a
         missing one, the older files of that name,
      3. the logs with errors, worst first, then any other main log with errors,
         each with its most frequent messages and when each was last written,
      4. inboxes holding many files (a sign that a component is not keeping up),
         with the age of their files and the change since the previous run.
    Reads the site's Logs folder and, when a management point or client is on
    this computer, its CCM logs. Changes nothing on the site; it only saves the
    inbox counts next to itself (Get-SccmLogAudit.previous.json) for the next
    run to compare with.
    Logs in the CMTrace format say what is an error. The other site logs do not,
    so there an "error" is a line with a word such as error or failed: read the
    message before acting on it.
    -Debug (common parameter): mails the report at the end, with names,
    addresses and paths replaced by placeholders
    (..\Common\Protect-DebugText.ps1). Mail settings come from -MailTo / -MailFrom / -SmtpServer or from
    Get-SccmLogAudit.settings.psd1 next to the script (copy the .example file).
.PARAMETER Since
    Start of the period, for example '2026-12-23 14:40'. Default: -Hours ago.
.PARAMETER Hours
    Length of the period when -Since is not given. Default 2.
.PARAMETER Top
    Number of logs shown with their messages. Default 15.
.PARAMETER InboxFiles
    An inbox folder is listed from this many files. Default 100.
.PARAMETER LogPath
    Log folders to read instead of the ones found in the registry.
.EXAMPLE
    .\Get-SccmLogAudit.ps1 -Since '2026-12-23 14:40' -Debug
.NOTES
    Exit codes: 0 = report made, 1 = no log folder found.
#>
[CmdletBinding()]
param(
    [datetime]$Since,
    [int]$Hours = 2,
    [int]$Top = 15,
    [int]$InboxFiles = 100,
    [string[]]$LogPath,
    [string[]]$MailTo,
    [string]$MailFrom,
    [string]$SmtpServer,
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

$ScriptVersion = '1.4.0'
$mailDebug = [bool]$PSBoundParameters['Debug']
$DebugPreference = 'SilentlyContinue'
if (-not $PSBoundParameters.ContainsKey('Since')) { $Since = (Get-Date).AddHours(-$Hours) }
$report = New-Object System.Collections.Generic.List[string]

function Out-Report {
    param([string]$Line)
    $report.Add($Line)
    Write-Output $Line
}

# Mails the report. Says what happened; never throws.
function Send-DebugMail {
    $settings = @{}
    $file = Join-Path $PSScriptRoot 'Get-SccmLogAudit.settings.psd1'
    if (Test-Path -LiteralPath $file) {
        try { $settings = Import-PowerShellDataFile -LiteralPath $file -ErrorAction Stop }
        catch { return "Debug mail: cannot read $file : $($_.Exception.Message)" }
    }
    $globalHelper = Join-Path $PSScriptRoot '..\Common\Get-GlobalSettings.ps1'
    if (Test-Path -LiteralPath $globalHelper) { . $globalHelper; $settings = Add-GlobalSettings $settings }
    $to = if ($MailTo) { $MailTo } else { @($settings.MailTo | Where-Object { $_ }) }
    if (-not $to) { return "Debug mail NOT sent: give -MailTo or set MailTo in $file" }
    $from = if ($MailFrom) { $MailFrom } elseif ($settings.MailFrom) { $settings.MailFrom }
            elseif ($env:USERDNSDOMAIN) { "$($env:USERNAME)@$($env:USERDNSDOMAIN.ToLower())" }
            else { "$($env:USERNAME)@$($env:COMPUTERNAME)" }
    $relay = if ($SmtpServer) { $SmtpServer } elseif ($settings.MailSmtpServer) { $settings.MailSmtpServer } else { 'email' }
    # The mail carries no company data; if that cannot be ensured, nothing is sent
    try {
        $ErrorActionPreference = 'Stop'
        . (Join-Path $PSScriptRoot '..\Common\Protect-DebugText.ps1')
        $known = @{}
        $id = Get-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\SMS\Identification' -ErrorAction SilentlyContinue
        if ($id.'Site Code') { $known[$id.'Site Code'] = 'site' }
        if ($id.'Site Name') { $known[$id.'Site Name'] = 'sitename' }
        if ($id.'Site Server') { $known[$id.'Site Server'] = 'server' }
        $body = Protect-DebugText -Text ($report -join "`r`n") -Known (Get-DebugKnownNames $known)
    } catch {
        return "Debug mail NOT sent: cannot mask the report: $($_.Exception.Message)"
    }
    $mail = @{
        SmtpServer    = $relay
        Port          = if ($settings.MailPort) { [int]$settings.MailPort } else { 25 }
        From          = $from
        To            = $to
        Subject       = "Get-SccmLogAudit $ScriptVersion debug"
        Body          = $body
        Encoding      = [System.Text.Encoding]::UTF8
        ErrorAction   = 'Stop'
        WarningAction = 'SilentlyContinue'
    }
    if ($settings.MailUseSsl) { $mail.UseSsl = $true }
    try {
        Send-MailMessage @mail
        return "Debug mail sent to $($to -join ', ') via $relay"
    } catch {
        return "Debug mail FAILED via $relay : $($_.Exception.Message)"
    }
}

# Errors and warnings of one log since $Since. Handles both log formats; an
# entry can span lines, so lines are collected until the one that dates it.
function Read-LogProblems {
    param([string]$Path)
    $siteEnd = [regex]'\$\$<[^>]*><(\d\d-\d\d-\d{4} \d\d:\d\d:\d\d)'
    $cmEnd   = [regex]'\]LOG\]!><time="(\d\d:\d\d:\d\d)[^"]*" date="(\d{1,2}-\d{1,2}-\d{4})"[^>]*? type="(\d)"'
    $words   = [regex]'(?i)\b(error|errors|failed|fails|failure|cannot|can''t|unable|exception|fatal)\b'
    $fine    = [regex]'(?i)\b0 (errors?|failed|failures?)\b|\b(error|errorcode|failures?) ?[=:] ?0\b|\bsuccess or failure\b'
    $culture = [Globalization.CultureInfo]::InvariantCulture
    $found = New-Object System.Collections.Generic.List[object]
    $buffer = New-Object System.Text.StringBuilder

    $stream = New-Object System.IO.FileStream($Path, 'Open', 'Read', 'ReadWrite, Delete')
    $reader = New-Object System.IO.StreamReader($stream)
    try {
        while ($null -ne ($line = $reader.ReadLine())) {
            $message = $null
            $match = $cmEnd.Match($line)
            if ($match.Success) {
                $message = $buffer.ToString() + $line.Substring(0, $match.Index)
                $message = $message -replace '^.*?<!\[LOG\[', ''
                $stamp = "$($match.Groups[2].Value) $($match.Groups[1].Value)"
                $level = @{ '3' = 'error'; '2' = 'warning' }[$match.Groups[3].Value]
            } else {
                $match = $siteEnd.Match($line)
                if ($match.Success) {
                    $message = $buffer.ToString() + $line.Substring(0, $match.Index)
                    $stamp = $match.Groups[1].Value
                    $level = if ($words.IsMatch($message) -and -not $fine.IsMatch($message)) { 'error' }
                }
            }
            if ($null -eq $message) {
                if ($buffer.Length -gt 4000) { $null = $buffer.Clear() }
                $null = $buffer.Append($line).Append(' ')
                continue
            }
            $null = $buffer.Clear()
            if (-not $level) { continue }
            $time = [datetime]::MinValue
            if (-not [datetime]::TryParseExact($stamp, [string[]]('MM-dd-yyyy HH:mm:ss', 'M-d-yyyy HH:mm:ss'), $culture, 'None', [ref]$time)) { continue }
            if ($time -lt $Since) { continue }
            $found.Add([pscustomobject]@{ Time = $time; Level = $level; Message = $message.Trim() })
        }
    } finally {
        $reader.Dispose()
    }
    return $found.ToArray()
}

# A log's counts and its three most frequent error messages
function Out-LogErrors {
    param($Log)
    $last = ($Log.Errors | Measure-Object -Property Time -Maximum).Maximum
    Out-Report ''
    Out-Report "$(Split-Path -Leaf $Log.Path): $($Log.Count) errors, $($Log.Warnings) warnings, last error $($last.ToString('MM-dd HH:mm:ss'))"
    # Messages that differ only in numbers and ids count as one
    $groups = $Log.Errors | Group-Object -Property { $_.Message -replace '\{?[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}\}?', '#' -replace '\d+', '#' } |
        Sort-Object -Property Count -Descending | Select-Object -First 3
    foreach ($group in $groups) {
        $text = $group.Group[-1].Message
        if ($text.Length -gt 220) { $text = $text.Substring(0, 220) + '...' }
        $seen = ($group.Group | Measure-Object -Property Time -Maximum).Maximum
        Out-Report "  $($group.Count) x (last $($seen.ToString('HH:mm'))) $text"
    }
}

# Every end of the script goes through here
function Complete-Run {
    param([int]$Code)
    if ($mailDebug) { Write-Output (Send-DebugMail) }
    exit $Code
}

Out-Report "Get-SccmLogAudit $ScriptVersion | Computer: $env:COMPUTERNAME | Run as: $([Security.Principal.WindowsIdentity]::GetCurrent().Name)"
Out-Report "Period: $($Since.ToString('MM-dd-yyyy HH:mm')) to $(Get-Date -Format 'MM-dd-yyyy HH:mm')"

$siteDir = (Get-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\SMS\Identification' -ErrorAction SilentlyContinue).'Installation Directory'
if (-not $LogPath) {
    $LogPath = @(
        if ($siteDir) { Join-Path $siteDir 'Logs' }
        $ccm = (Get-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\SMS\Client\Configuration\Client Properties' -ErrorAction SilentlyContinue).'Local SMS Path'
        if ($ccm) { Join-Path $ccm 'Logs' }
    )
}
$folders = @($LogPath | Where-Object { $_ -and (Test-Path -LiteralPath $_) })
if (-not $folders) {
    Out-Report 'ERROR: no log folder found. Run this on the site server, in 64-bit PowerShell, or give -LogPath.'
    Complete-Run 1
}
Out-Report "Log folders: $($folders -join ' ; ')"

Out-Report ''
Out-Report '=== Services ==='
$services = Get-Service -Name 'SMS_*', 'MSSQLSERVER', 'SQLSERVERAGENT', 'W3SVC', 'WsusService', 'CcmExec' -ErrorAction SilentlyContinue |
    Format-Table -Property Name, Status, StartType -AutoSize | Out-String
Out-Report $services.TrimEnd()

# Logs not written since $Since hold nothing from the period
$results = @{}
$files = @($folders | ForEach-Object { Get-ChildItem -LiteralPath $_ -Filter '*.log' -File -ErrorAction SilentlyContinue })
foreach ($file in $files) {
    if ($file.LastWriteTime -lt $Since) { continue }
    try {
        $problems = @(Read-LogProblems -Path $file.FullName)
        if ($problems) { $results[$file.FullName] = $problems }
    } catch {
        Out-Report "Cannot read $($file.FullName): $($_.Exception.GetBaseException().Message)"
    }
}

Out-Report ''
Out-Report '=== Main logs (last write | errors in the period) ==='
$mainLogs = 'smsexec', 'sitecomp', 'hman', 'sitectrl', 'smsdbmon', 'statmgr', 'SMSProv', 'CMUpdate', 'mpcontrol', 'ddm', 'colleval', 'distmgr', 'PkgXferMgr', 'wsyncmgr', 'SmsAdminUI'
foreach ($name in $mainLogs) {
    $file = $files | Where-Object { $_.Name -eq "$name.log" } | Select-Object -First 1
    if (-not $file) {
        $older = $folders | ForEach-Object { Get-ChildItem -LiteralPath $_ -File -ErrorAction SilentlyContinue } |
            Where-Object { $_.Name -like "$name.*" -or $_.Name -like "$name-*" } |
            Sort-Object -Property LastWriteTime -Descending | Select-Object -First 1
        $hint = if ($older) { "; newest of that name: $($older.Name), $($older.LastWriteTime.ToString('MM-dd HH:mm'))" }
        Out-Report ('  {0,-16} not found{1}' -f $name, $hint)
        continue
    }
    $errors = @($results[$file.FullName] | Where-Object { $_.Level -eq 'error' }).Count
    Out-Report ('  {0,-16} {1} | {2}' -f $name, $file.LastWriteTime.ToString('MM-dd HH:mm'), $errors)
}

Out-Report ''
Out-Report "=== Logs with errors, worst $Top ==="
$ranked = @(foreach ($path in $results.Keys) {
        $errors = @($results[$path] | Where-Object { $_.Level -eq 'error' })
        if ($errors) { [pscustomobject]@{ Path = $path; Errors = $errors; Count = $errors.Count; Warnings = $results[$path].Count - $errors.Count } }
    }) | Sort-Object -Property Count -Descending
if (-not $ranked) { Out-Report '  none' }
$shown = @($ranked | Select-Object -First $Top)
$shown += @($ranked | Select-Object -Skip $Top |
    Where-Object { $mainLogs -contains [System.IO.Path]::GetFileNameWithoutExtension($_.Path) })
foreach ($log in $shown) { Out-LogErrors -Log $log }
if (@($ranked).Count -gt $shown.Count) { Out-Report ''; Out-Report "  and $(@($ranked).Count - $shown.Count) more logs with errors (-Top to see them)" }

Out-Report ''
Out-Report "=== Inboxes with $InboxFiles files or more ==="
$inboxes = if ($siteDir) { Join-Path $siteDir 'inboxes' }
if ($inboxes -and (Test-Path -LiteralPath $inboxes)) {
    $stateFile = Join-Path $PSScriptRoot 'Get-SccmLogAudit.previous.json'
    $previous = $null
    if (Test-Path -LiteralPath $stateFile) {
        try { $previous = Get-Content -LiteralPath $stateFile -Raw -ErrorAction Stop | ConvertFrom-Json } catch { $previous = $null }
    }
    if ($previous) { Out-Report "  change is since the run of $($previous.Time)" }

    $all = @(Get-ChildItem -LiteralPath $inboxes -Recurse -File -ErrorAction SilentlyContinue | Group-Object -Property DirectoryName)
    $counts = @{}
    foreach ($folder in $all) { $counts[$folder.Name] = $folder.Count }
    # A folder that was busy last time is shown even when it has emptied since
    $before = @{}
    if ($previous) { foreach ($item in $previous.Folders) { $before[$item.Name] = [int]$item.Count } }

    $busy = @($all | Where-Object { $_.Count -ge $InboxFiles -or $before[$_.Name] -ge $InboxFiles } | Sort-Object -Property Count -Descending)
    $emptied = @($before.Keys | Where-Object { $before[$_] -ge $InboxFiles -and -not $counts.ContainsKey($_) })
    if (-not $busy -and -not $emptied) { Out-Report '  none' }
    foreach ($folder in $busy) {
        $times = $folder.Group | Measure-Object -Property LastWriteTime -Minimum -Maximum
        $change = if ($before.ContainsKey($folder.Name)) { ' | change {0:+#;-#;0}' -f ($folder.Count - $before[$folder.Name]) }
        Out-Report "  $($folder.Count) files$change | oldest $($times.Minimum.ToString('MM-dd HH:mm')), newest $($times.Maximum.ToString('MM-dd HH:mm')) | $($folder.Name)"
    }
    foreach ($name in $emptied) { Out-Report "  0 files | change -$($before[$name]) | $name" }

    $state = @{
        Time    = (Get-Date -Format 'MM-dd-yyyy HH:mm')
        Folders = @($all | Where-Object { $_.Count -ge $InboxFiles } | ForEach-Object { @{ Name = $_.Name; Count = $_.Count } })
    }
    try { $state | ConvertTo-Json -Depth 3 | Set-Content -LiteralPath $stateFile -Encoding UTF8 -ErrorAction Stop }
    catch { Out-Report "  counts not saved for the next run: $($_.Exception.Message)" }
} else {
    Out-Report '  inboxes folder not found'
}
Complete-Run 0
