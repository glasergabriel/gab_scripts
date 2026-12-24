<#
.SYNOPSIS
    Reads the current SSRS scale-out configuration. Changes nothing.

.DESCRIPTION
    Collects everything the SSRS-ScaleOut-F5 runbook needs before a change:

    Per SSRS node (locally, or remotely with -ComputerName over WinRM):
      - SSRS version, service account, service state, catalog server and database (from WMI)
      - RSReportServer.config: InstallationID, MachineKey (hash only, never the keys),
        Hostname, UrlRoot, ReportServerUrl, authentication types, Extended Protection,
        URL reservations, read-only flag, existing backups
      - BackConnectionHostNames and DisableLoopbackCheck registry values

    From the catalog database (Windows authentication, read-only queries):
      - Server properties (SessionTimeout, SessionAccessTimeout, CleanupCycleMinutes, ...)
      - Scale-out members (dbo.Keys, without key material)
      - Executions per node and status counts for the last N days, long renders
      - Sessions that failed in the SSRS logs (rsExecutionNotFound), looked up in ExecutionLog3:
        how long each one was idle before the error (K15)
      - Report-side problems (K16): failed runs per report, the dataset and SQL error behind them (from the
        SSRS logs), broken data source references, failed subscriptions, recently changed reports, slow reports
      - ReportServerTempDB file sizes, growth settings and space per table

    Kerberos: SPNs registered for the VIP name and for the SSRS service account.

    Writes a .txt report (for reading) and a .json file (complete data). Both are
    anonymized by default: server names, IP addresses, domains, accounts, AD paths
    (distinguished names), URL hosts, GUIDs and report paths are replaced with tokens
    such as NODE1, SQLHOST1, VIP1, DOMAIN1, ACCOUNT1, DN1, IP1, GUID1, REPORT1. The same
    value always gets the same token. A separate ...-MAP-PRIVATE.csv lists which token is
    which real value: keep that file, share only the report. No keys or passwords are
    collected at all.

    Windows PowerShell 5.1. Read-only: no Set-*, no UPDATE, no registry or file writes
    except the two report files.

.PARAMETER ComputerName
    SSRS nodes to read. Default: this computer. Remote nodes need WinRM and admin rights.

.PARAMETER SqlInstance
    SQL Server instance that hosts the catalog. Default: read from the first node's WMI.

.PARAMETER ReportServerDb
    Catalog database name. Default: read from WMI, else ReportServer.

.PARAMETER VipFqdn
    DNS name of the F5 VIP, for the DNS and SPN checks.

.PARAMETER ServiceAccount
    SSRS service account (DOMAIN\name). Default: read from the first node's WMI.

.PARAMETER Days
    How many days of ExecutionLog3, SSRS log files and Windows events to read. Default 7.

.PARAMETER ConfigPath
    Full path of RSReportServer.config on the nodes, if WMI cannot supply it and SSRS is
    not in the default folder.

.PARAMETER ListenerName
    AG listener the catalog is reached through (for example AN_AG_PRD_HADR). Default: the catalog
    server name read from WMI, without a tcp: prefix. Used by the Kerberos checks (K1-K10).

.PARAMETER SqlServiceAccount
    Account the SQL Server engine runs as (DOMAIN\name). Optional: lists its SPNs.

.PARAMETER SqlPort
    TCP port of the listener, for the MSSQLSvc SPN names. Default 1433.

.PARAMETER MailTo
    Send the report by mail to these addresses when the run ends: the text report as the body and the
    .json as an attachment. The private MAP file is never sent. Without -MailTo nothing is mailed.

.PARAMETER MailFrom
    Sender address. Default: <user>@<DNS domain of the logged-on user>.

.PARAMETER SmtpServer
    SMTP relay for -MailTo (port 25, no authentication). Default: email.

.PARAMETER PersistenceRequests
    K5, F5 sticky sessions, tested from this machine without F5 access: this many requests to the VIP in one
    web session, plus 5 requests each in a fresh session. Reads the BIGipServer persistence cookie and decodes
    the pool member it points to. URL: https://<VipFqdn>/ReportServer, or UrlRoot from the node config.
    0 skips the test. Default 10.

.PARAMETER SkipSql
    Do not connect to SQL Server (no catalog access needed). The SQL-based checks show CHECK; the
    Kerberos ticket check K11 on the SSRS nodes still works and gives an answer without SQL.

.PARAMETER ShowNames
    Do not anonymize. For use inside your organization only.

.PARAMETER OutputFolder
    Where to write the report files. Default: the current folder.

.EXAMPLE
    .\Get-SsrsNlbConfig.ps1 -ComputerName SSRS01,SSRS02 -VipFqdn reports.contoso.com
#>
[CmdletBinding()]
param(
    [string[]]$ComputerName = @($env:COMPUTERNAME),
    [string]$SqlInstance,
    [string]$ReportServerDb,
    [string]$VipFqdn,
    [string]$ServiceAccount,
    [int]$Days = 7,
    [string]$ListenerName,
    [string]$SqlServiceAccount,
    [int]$SqlPort = 1433,
    [string]$ConfigPath,
    [switch]$SkipSql,
    [int]$PersistenceRequests = 10,
    [string[]]$MailTo,
    [string]$MailFrom,
    [string]$SmtpServer = 'email',
    [switch]$ShowNames,
    [string]$OutputFolder = (Get-Location).Path,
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
$ScriptVersion = '1.12.1'
$script:SqlDown = [bool]$SkipSql

# ---------------------------------------------------------------------------
# Per-node collection. Runs on the node itself and returns JSON, so nested data
# survives remoting intact.
# ---------------------------------------------------------------------------
$collectNode = {
    param([string]$ConfigOverride, [int]$Port = 1433, [int]$Days = 7)
    $ErrorActionPreference = 'Stop'
    $r = [ordered]@{ Computer = $env:COMPUTERNAME; Errors = @() }

    # --- WMI: instance, version, catalog, service account ---
    $configPath = $null
    try {
        $root = 'root\Microsoft\SqlServer\ReportServer'
        $instNs = Get-CimInstance -Namespace $root -ClassName __NAMESPACE |
            Where-Object { $_.Name -like 'RS_*' } | Select-Object -First 1
        if (-not $instNs) { throw "No RS_* namespace under $root" }
        $verNs = Get-CimInstance -Namespace "$root\$($instNs.Name)" -ClassName __NAMESPACE |
            Where-Object { $_.Name -like 'v*' } | Sort-Object Name -Descending | Select-Object -First 1
        $baseNs = "$root\$($instNs.Name)\$($verNs.Name)"

        $inst = Get-CimInstance -Namespace $baseNs -ClassName MSReportServer_Instance | Select-Object -First 1
        $set  = Get-CimInstance -Namespace "$baseNs\Admin" -ClassName MSReportServer_ConfigurationSetting | Select-Object -First 1

        $r.WmiNamespace     = $baseNs
        $r.InstanceName     = $set.InstanceName
        $r.Edition          = $inst.EditionName
        $r.Version          = $inst.Version
        $r.DatabaseServer   = $set.DatabaseServerName
        $r.DatabaseName     = $set.DatabaseName
        $r.ServiceAccount   = $set.WindowsServiceIdentityActual
        $r.IsInitialized    = $set.IsInitialized
        $r.IsSharePointMode = $set.IsSharePointIntegrated
        $configPath         = $set.PathName
    } catch {
        $r.Errors += "WMI: $($_.Exception.Message)"
    }

    if ($ConfigOverride) { $configPath = $ConfigOverride }
    if (-not $configPath) {
        $configPath = 'C:\Program Files\Microsoft SQL Server Reporting Services\SSRS\ReportServer\RSReportServer.config'
    }
    $r.ConfigPath = $configPath

    # --- Windows service ---
    try {
        $svc = Get-CimInstance -ClassName Win32_Service -Filter "Name='SQLServerReportingServices'"
        if ($svc) {
            $r.Service = [ordered]@{ State = $svc.State; StartMode = $svc.StartMode; StartName = $svc.StartName }
        } else {
            $r.Errors += 'Service SQLServerReportingServices not found'
        }
    } catch { $r.Errors += "Service: $($_.Exception.Message)" }

    # --- RSReportServer.config ---
    try {
        if (-not (Test-Path -LiteralPath $configPath)) { throw "Not found: $configPath" }
        $x = New-Object System.Xml.XmlDocument
        $x.Load($configPath)
        $text = { param($xpath) $n = $x.SelectSingleNode($xpath); if ($n) { $n.InnerText } else { $null } }

        $file = Get-Item -LiteralPath $configPath
        $c = [ordered]@{
            LastWriteTime        = $file.LastWriteTime.ToString('yyyy-MM-dd HH:mm:ss')
            ReadOnly             = $file.IsReadOnly
            InstallationID       = & $text '/Configuration/InstallationID'
            Hostname             = & $text '//Service/Hostname'
            UrlRoot              = & $text '//UrlRoot'
            ReportServerUrl      = & $text '//ReportServerUrl'
            AuthenticationTypes  = @($x.SelectNodes('//Authentication/AuthenticationTypes/*') | ForEach-Object { $_.Name })
            ExtendedProtectionLevel    = & $text '//Authentication/RSWindowsExtendedProtectionLevel'
            ExtendedProtectionScenario = & $text '//Authentication/RSWindowsExtendedProtectionScenario'
            EnableAuthPersistence      = & $text '//Authentication/EnableAuthPersistence'
            # Case-insensitive: hand-edited configs sometimes spell it DataBaseQueryTimeout and XPath is case-sensitive.
            DatabaseQueryTimeout       = (@($x.SelectNodes("//*[translate(local-name(),'ABCDEFGHIJKLMNOPQRSTUVWXYZ','abcdefghijklmnopqrstuvwxyz')='databasequerytimeout']") | ForEach-Object { $_.InnerText.Trim() }) | Select-Object -First 1)
            DatabaseQueryTimeoutPath   = (@($x.SelectNodes("//*[translate(local-name(),'ABCDEFGHIJKLMNOPQRSTUVWXYZ','abcdefghijklmnopqrstuvwxyz')='databasequerytimeout']") | ForEach-Object { $p = $_; $s = $_.Name; while ($p.ParentNode -and $p.ParentNode.NodeType -eq 'Element') { $p = $p.ParentNode; $s = "$($p.Name)/$s" }; $s }) | Select-Object -First 1)
        }

        # MachineKey: never output the keys, only a short hash to compare nodes.
        $mk = $x.SelectSingleNode('/Configuration/MachineKey')
        if ($mk) {
            $raw = '{0}|{1}|{2}|{3}' -f $mk.GetAttribute('ValidationKey'), $mk.GetAttribute('DecryptionKey'),
                                        $mk.GetAttribute('Validation'), $mk.GetAttribute('Decryption')
            $sha = [System.Security.Cryptography.SHA256]::Create()
            try { $hash = ([BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($raw))) -replace '-', '').Substring(0, 16) }
            finally { $sha.Dispose() }
            $c.MachineKey = [ordered]@{
                Present             = $true
                Hash                = $hash
                Validation          = $mk.GetAttribute('Validation')
                Decryption          = $mk.GetAttribute('Decryption')
                ValidationKeyLength = $mk.GetAttribute('ValidationKey').Length
                DecryptionKeyLength = $mk.GetAttribute('DecryptionKey').Length
            }
        } else {
            $c.MachineKey = [ordered]@{ Present = $false }
        }

        $c.UrlReservations = @(
            foreach ($app in $x.SelectNodes('//URLReservations/Application')) {
                $appName = $app.SelectSingleNode('Name')
                foreach ($u in $app.SelectNodes('URLs/URL')) {
                    $us = $u.SelectSingleNode('UrlString'); $ac = $u.SelectSingleNode('AccountName')
                    [ordered]@{
                        Application = if ($appName) { $appName.InnerText } else { $null }
                        Url         = if ($us) { $us.InnerText } else { $null }
                        Account     = if ($ac) { $ac.InnerText } else { $null }
                    }
                }
            }
        )

        $c.Backups = @(Get-ChildItem -LiteralPath (Split-Path -Parent $configPath) -Filter 'RSReportServer.config*.bak' -ErrorAction SilentlyContinue |
            ForEach-Object { $_.Name })
        $r.Config = $c
    } catch { $r.Errors += "Config: $($_.Exception.Message)" }

    # --- SSRS logs of the last $Days days: everything that helps explain rsExecutionNotFound ---
    #     Counts per category and per hour, the startup settings SSRS logs ("Initializing X to ..."),
    #     CleanBatch runs with the sessions they removed, and the latest matching lines (item paths masked).
    #     Noise (missing items of auto-refresh reports, orphan schedules) is counted but not listed.
    try {
        $logDir = Join-Path (Split-Path -Parent (Split-Path -Parent $configPath)) 'LogFiles'
        if (Test-Path -LiteralPath $logDir) {
            $since = (Get-Date).AddDays(-$Days)
            $files = @(Get-ChildItem -LiteralPath $logDir -Filter '*.log' -File | Where-Object { $_.LastWriteTime -ge $since } | Sort-Object LastWriteTime)
            $cats = [ordered]@{
                ExecutionNotFound = 'rsExecutionNotFound|ExecutionNotFoundException'
                SessionNotOwner   = '(?i)does not belong to'
                SessionInvalid    = '(?i)rsInvalidSession|SessionNotFound|session (has )?expired|Invalid or Expired Session'
                StorageException  = 'ReportServerStorageException'
                Error5023         = '\b5023\b'
                SqlTimeout        = '(?i)Timeout expired|Execution Timeout'
                SqlError          = '(?i)SqlException|transport-level error|network-related|Login failed|deadlock'
                CleanupTimeout    = '(?i)CleanExpiredSessions.*(timeout|timed out)|(timeout|timed out).*CleanExpiredSessions'
                AccessDenied      = 'rsAccessDenied'
                ServiceStart      = '(?i)Reporting Services starting'
            }
            $noiseRx = [regex]'(?i)rsItemNotFound|ItemNotFoundException|rsScheduleNotFound|rsSubscriptionNotFound|ScheduleNotFound'
            $setRx   = [regex]"Initializing (\w+) to (?:default value of )?'([^']*)'"
            $cleanRx = [regex]'(?i)Cleaned \d+ batch records, \d+ policies, (\d+) sessions'
            $tsRx    = [regex]'!(\d\d)/(\d\d)/(\d{4})-(\d\d):\d\d:\d\d::'
            $tsFullRx = [regex]'!(\d\d)/(\d\d)/(\d{4})-(\d\d:\d\d:\d\d)::'
            # Session id in the three lines one failure writes (owner check, invalid/expired, ExecutionNotFound)
            $sidRx   = [regex]'(?i)(?:Invalid or Expired Session: |Session |report execution )([a-z0-9]{24})\b'
            $histRx  = [regex]'(?i)Session|Timeout|Cleanup'
            # K16: report-side errors. Thread = appdomain!thread; the report a thread works on comes from an earlier
            #      line of that thread (Call to X(/path), RenderForNewSession('/path'), Report='/path', ... to report /path).
            $thrRx   = [regex]'^\w+!([^!]+![0-9a-fA-F]+)!'
            $itemRx  = [regex]"(?i)\(\s*'?(?<p>/[^'()\r\n]+?)'?\s*\)|Report='(?<p>/[^']+)'|to report '?(?<p>/[^',\r\n]+)"
            $repErrRx = [regex]'(?i)Query execution failed for dataset|Cannot read the next data row|exception has occurred in data set|Cannot create a connection to data source|error has occurred during report processing|Report processing has been aborted|rsErrorExecutingCommand|rsErrorOpeningConnection|rsInvalidDataSourceReference|rsDataSourceNotFound|rsInvalidDataSourceCredentialSetting|rsInvalidReportParameter|rsReportParameter\w*Error|rsRuntimeErrorInExpression|rsErrorReadingDataSource|rsDataSetExecutionError|severe error occurred|full-text search condition|Cannot open database|Invalid object name|Invalid column name|Could not find stored procedure|Failure sending mail|Error sending email|rsDeliveryError'
            $exTypeRx = [regex]'(?:[A-Za-z_]+\.)+[A-Za-z_]*Exception:'
            $dsetRx  = [regex]"(?i)data ?set '([^']+)'"
            $dsrcRx  = [regex]"(?i)data source '([^']+)'"
            $rsCodeRx = [regex]'\b(rs[A-Z][A-Za-z]+)\b'
            $inv     = [Globalization.CultureInfo]::InvariantCulture
            $catRx   = [ordered]@{}; foreach ($k in $cats.Keys) { $catRx[$k] = [regex]$cats[$k] }
            $anyRx   = [regex]((@($cats.Values) + @($noiseRx.ToString(), 'Initializing \w+ to', 'Cleaned \d+ batch records')) -join '|')
            $mask    = { param($s) $s = $s -replace "'/[^']*'", "'<item>'" -replace '\(/[^)]*\)', '(<item>)' -replace '!(\d\d)/(\d\d)/(\d{4})-(\d\d:\d\d:\d\d)::', '!$3-$1-$2 $4 |';   # 13:38:21:: would read as an IPv6 address when anonymized
                                     if ($s.Length -gt 400) { $s.Substring(0, 400) + '...' } else { $s } }
            $hourOf  = { param($s) $m = $tsRx.Match($s); if ($m.Success) { '{0}-{1}-{2} {3}:00' -f $m.Groups[3].Value, $m.Groups[1].Value, $m.Groups[2].Value, $m.Groups[4].Value } else { $null } }
            $timeOf  = { param($s) $m = $tsFullRx.Match($s); if ($m.Success) { '{0}-{1}-{2} {3}' -f $m.Groups[3].Value, $m.Groups[1].Value, $m.Groups[2].Value, $m.Groups[4].Value } else { $null } }
            $count = [ordered]@{}; foreach ($k in $cats.Keys) { $count[$k] = 0 }
            $count.Noise = 0; $count.CleanupRuns = 0; $count.SessionsCleaned = 0
            $hours = @{}; $recent = New-Object System.Collections.Generic.List[object]; $settings = [ordered]@{}
            $settingsAt = [ordered]@{}; $setHist = New-Object System.Collections.Generic.List[object]
            $failed = @{}
            $thrItem = @{}; $openInc = @{}; $repAgg = @{}; $repN = @{ N = 0 }
            $whatRank = @{ 'Processing aborted' = 0; 'Expression' = 1; 'Parameter' = 1; 'Delivery' = 1; 'Data source' = 2; 'Connection failed' = 3; 'Reading rows failed' = 3; 'Query failed' = 3 }
            # One failure writes several lines on one thread within a second or two: they are merged into one incident.
            $flushInc = { param($inc)
                $key = "$($inc.ItemPath)|$($inc.Source)|$($inc.What)|$($inc.Dataset)|$($inc.Error)"
                if (-not $repAgg.ContainsKey($key)) { $repAgg[$key] = [ordered]@{ ItemPath = $inc.ItemPath; Source = $inc.Source; What = $inc.What; Dataset = $inc.Dataset; DataSource = $inc.DataSource; Codes = $inc.Codes; Error = $inc.Error; Hits = 0; First = $inc.Time; Last = $inc.Time } }
                $a = $repAgg[$key]; $a.Hits++; $repN.N++
                if ($inc.Time -lt $a.First) { $a.First = $inc.Time }
                if ($inc.Time -gt $a.Last) { $a.Last = $inc.Time }
                if (-not $a.DataSource -and $inc.DataSource) { $a.DataSource = $inc.DataSource }
            }
            $bump = { param($h, $k, $v) if (-not $h) { return }; if (-not $hours.ContainsKey($h)) { $hours[$h] = @{} }; $hours[$h][$k] = [int]$hours[$h][$k] + $v }
            foreach ($f in $files) {
                $fs = New-Object IO.FileStream($f.FullName, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
                $rd = New-Object IO.StreamReader($fs)
                $p1 = ''; $p2 = ''; $lastTs = ''
                try {
                    while ($null -ne ($line = $rd.ReadLine())) {
                        if ($line.IndexOf('::') -gt 0) { $lastTs = $line }
                        # K16: remember which report each thread is working on
                        if ($line.IndexOf('(/') -gt 0 -or $line.IndexOf("('/") -gt 0 -or $line.IndexOf("( '/") -gt 0 -or $line.IndexOf("Report='/") -gt 0 -or $line.IndexOf('to report ') -gt 0) {
                            $im = $itemRx.Match($line)
                            if ($im.Success) { $tm = $thrRx.Match($line); if ($tm.Success) { $thrItem[$tm.Groups[1].Value] = @($im.Groups['p'].Value.Trim(), (& $timeOf $line)) } }
                        }
                        # K16: report-side errors (dataset, data source, parameter, expression, delivery)
                        if (($line.IndexOf(':: e ERROR') -gt 0 -or $line.IndexOf(':: w WARN') -gt 0) -and $repErrRx.IsMatch($line)) {
                            $tm = $thrRx.Match($line); $tk = if ($tm.Success) { $tm.Groups[1].Value } else { '?' }
                            $et = & $timeOf $line
                            if ($et) {
                                $etD = [datetime]::ParseExact($et, 'yyyy-MM-dd HH:mm:ss', $inv)
                                # innermost exception with a message: the type and the text up to the next exception or ';'
                                $errT = $null; $errM = $null
                                $xs = @($exTypeRx.Matches($line))
                                for ($xi = 0; $xi -lt $xs.Count; $xi++) {
                                    $st1 = $xs[$xi].Index + $xs[$xi].Length
                                    $en1 = if ($xi + 1 -lt $xs.Count) { $xs[$xi + 1].Index } else { $line.Length }
                                    $msg = $line.Substring($st1, $en1 - $st1)
                                    $sc = $msg.IndexOf(';'); if ($sc -ge 0) { $msg = $msg.Substring(0, $sc) }
                                    $msg = ($msg -replace '--->', '' -replace '\[AbnormalTermination:\w+\]', '').Trim(' ', ',', '.', "`t")
                                    if ($msg) { $errT = ($xs[$xi].Value.TrimEnd(':') -split '\.')[-1]; $errM = $msg }
                                }
                                if (-not $errM) { $mm = [regex]::Match($line, '(?i)(?:ERROR|WARN):\s*(.+)$'); if ($mm.Success) { $errM = $mm.Groups[1].Value.Trim() } }
                                $errM = (& $mask ([string]$errM)) -replace '\b[a-z0-9]{24}\b', '<session>'
                                if ($errM.Length -gt 220) { $errM = $errM.Substring(0, 220) + '...' }
                                $what = if ($line -match '(?i)Query execution failed') { 'Query failed' }
                                        elseif ($line -match '(?i)Cannot read the next data row') { 'Reading rows failed' }
                                        elseif ($line -match '(?i)Cannot create a connection|rsErrorOpeningConnection') { 'Connection failed' }
                                        elseif ($line -match '(?i)rsDataSourceNotFound|rsInvalidDataSource|data source') { 'Data source' }
                                        elseif ($line -match '(?i)parameter') { 'Parameter' }
                                        elseif ($line -match '(?i)rsRuntimeErrorInExpression|expression') { 'Expression' }
                                        elseif ($line -match '(?i)mail|deliver|file share') { 'Delivery' }
                                        else { 'Processing aborted' }
                                $dm = $dsetRx.Match($line); $sm2 = $dsrcRx.Match($line)
                                $codes = @($rsCodeRx.Matches($line) | ForEach-Object { $_.Groups[1].Value } | Select-Object -Unique)
                                $errText = if ($errT) { "$errT`: $errM" } else { $errM }
                                $rank = if (-not $errT) { 0 } elseif ($errT -match '^(ProcessingAbortedException|ReportProcessingException)$') { 1 } else { 2 }
                                $inc = $openInc[$tk]
                                if ($inc -and [math]::Abs(($etD - $inc.TimeD).TotalSeconds) -le 5) {
                                    if (-not $inc.Dataset -and $dm.Success) { $inc.Dataset = $dm.Groups[1].Value }
                                    if (-not $inc.DataSource -and $sm2.Success) { $inc.DataSource = $sm2.Groups[1].Value }
                                    if ($whatRank[$what] -gt $whatRank[$inc.What]) { $inc.What = $what }
                                    if ($rank -gt $inc.Rank) { $inc.Error = $errText; $inc.Rank = $rank }
                                    $inc.Codes = @(@([string]$inc.Codes -split ',') + $codes | Where-Object { $_ } | Select-Object -Unique) -join ','
                                    $inc.TimeD = $etD
                                } else {
                                    if ($inc) { & $flushInc $inc }
                                    $item = $null
                                    if ($thrItem.ContainsKey($tk) -and $thrItem[$tk][1]) {
                                        $itD = [datetime]::ParseExact($thrItem[$tk][1], 'yyyy-MM-dd HH:mm:ss', $inv)
                                        if (($etD - $itD).TotalSeconds -le 1800) { $item = $thrItem[$tk][0] }
                                    }
                                    $openInc[$tk] = @{ Time = $et; TimeD = $etD; ItemPath = $item; Source = $(if ($tk -like 'WindowsService*') { 'Subscription' } else { 'Interactive' })
                                                       What = $what; Dataset = $(if ($dm.Success) { $dm.Groups[1].Value } else { $null }); DataSource = $(if ($sm2.Success) { $sm2.Groups[1].Value } else { $null })
                                                       Codes = ($codes -join ','); Error = $errText; Rank = $rank }
                                }
                            }
                        }
                        if ($anyRx.IsMatch($line)) {
                            $hr = & $hourOf $lastTs
                            $m = $setRx.Match($line)
                            if ($m.Success) {
                                $sn = $m.Groups[1].Value; $sv = $m.Groups[2].Value; $st0 = & $timeOf $lastTs
                                # History of the session/timeout settings: when a value was first seen and when it changed
                                if ($histRx.IsMatch($sn) -and (-not $settings.Contains($sn) -or $settings[$sn] -ne $sv)) {
                                    $setHist.Add([ordered]@{ Time = $st0; Name = $sn; Value = $sv; Previous = $(if ($settings.Contains($sn)) { $settings[$sn] } else { $null }); File = $f.Name })
                                }
                                $settings[$sn] = $sv; $settingsAt[$sn] = $st0
                            }
                            $m = $cleanRx.Match($line)
                            if ($m.Success) { $count.CleanupRuns++; $n = [int]$m.Groups[1].Value; $count.SessionsCleaned += $n; & $bump $hr 'SessionsCleaned' $n }
                            elseif ($noiseRx.IsMatch($line)) { $count.Noise++ }
                            else {
                                $hits = @(foreach ($k in $catRx.Keys) { if ($catRx[$k].IsMatch($line)) { $k } })
                                if ($hits.Count) {
                                    foreach ($k in $hits) { $count[$k]++; & $bump $hr $k 1 }
                                    $sm = $sidRx.Match($line)
                                    if ($sm.Success -and ($hits -contains 'SessionInvalid' -or $hits -contains 'SessionNotOwner' -or $hits -contains 'ExecutionNotFound')) {
                                        $sid = $sm.Groups[1].Value.ToLower(); $et = & $timeOf $lastTs
                                        $kind = if ($hits -contains 'SessionNotOwner') { 'NotOwner' } elseif ($hits -contains 'SessionInvalid') { 'Invalid' } else { 'NotFound' }
                                        if (-not $failed.ContainsKey($sid)) { $failed[$sid] = [ordered]@{ SessionId = $sid; Kind = $kind; FirstError = $et; LastError = $et; Errors = 0 } }
                                        $fe = $failed[$sid]
                                        if ($kind -ne 'NotFound' -and $fe.Kind -ne 'NotOwner') { $fe.Kind = $kind }
                                        if ($et -and (-not $fe.FirstError -or $et -lt $fe.FirstError)) { $fe.FirstError = $et }
                                        if ($et -and $et -gt $fe.LastError) { $fe.LastError = $et }
                                        # one failure writes up to three lines: count the ExecutionNotFound line only
                                        if ($hits -contains 'ExecutionNotFound') { $fe.Errors++ }
                                    }
                                    $row = [ordered]@{ File = $f.Name; Hour = $hr; Category = ($hits -join ','); Line = (& $mask $line.Trim()) }
                                    if ($hits -contains 'ExecutionNotFound' -or $hits -contains 'SessionNotOwner') { $row.Before = @(@($p1, $p2) | Where-Object { $_ } | ForEach-Object { & $mask $_.Trim() }) }
                                    $recent.Add($row)
                                    if ($recent.Count -gt 60) { $recent.RemoveAt(0) }
                                }
                            }
                        }
                        $p1 = $p2; $p2 = $line
                    }
                } finally { $rd.Dispose() }
            }
            foreach ($inc in @($openInc.Values)) { & $flushInc $inc }
            # Built before the [ordered] literal: an [ordered] inside a pipeline inside one fails in 5.1 ("Argument types do not match")
            $hourRows = @(foreach ($h in @($hours.Keys | Sort-Object)) { $o = New-Object System.Collections.Specialized.OrderedDictionary; $o.Add('Hour', $h); foreach ($k in @($hours[$h].Keys)) { $o.Add([string]$k, $hours[$h][$k]) }; $o })
            $r.LogScan = [ordered]@{
                Days                         = $Days
                Files                        = $files.Count
                FileNames                    = @($files | ForEach-Object { "$($_.Name) ($([math]::Round($_.Length / 1MB, 1)) MB, $($_.LastWriteTime.ToString('yyyy-MM-dd HH:mm')))" })
                OldestFileWritten            = if ($files.Count) { $files[0].LastWriteTime.ToString('yyyy-MM-dd HH:mm:ss') } else { $null }
                ExecutionNotFound            = $count.ExecutionNotFound
                Error5023                    = $count.Error5023
                CleanExpiredSessionsTimeouts = $count.CleanupTimeout
                SqlTimeouts                  = $count.SqlTimeout
                Counts                       = $count
                Settings                     = $settings
                SettingsAt                   = $settingsAt
                SettingHistory               = $setHist.ToArray()
                FailedSessionsTotal          = $failed.Count
                FailedSessions               = @($failed.Values | Sort-Object { $_.LastError } -Descending | Select-Object -First 300)
                ReportErrorsTotal            = $repN.N
                ReportErrors                 = @($repAgg.Values | Sort-Object @{ Expression = { $_.Hits }; Descending = $true }, @{ Expression = { $_.Last }; Descending = $true } | Select-Object -First 100)
                Hours                        = $hourRows
                Recent                       = $recent.ToArray()   # not @($recent): 5.1 fails on a List of ordered dictionaries
            }
        } else {
            $r.Errors += 'LogScan: LogFiles folder not found next to the config'
        }
    } catch { $r.Errors += "LogScan: $($_.Exception.Message)" }

    # --- Windows events of the last $Days days: SSRS errors/warnings and service starts/stops ---
    try {
        $since = (Get-Date).AddDays(-$Days)
        $ev = @()
        try {
            $ev += @(Get-WinEvent -FilterHashtable @{ LogName = 'Application'; StartTime = $since; Level = 1, 2, 3 } -MaxEvents 5000 -ErrorAction Stop |
                Where-Object { $_.ProviderName -match '(?i)report|SSRS' -or ($_.ProviderName -match '(?i)\.NET Runtime|ASP\.NET|Application Error' -and $_.Message -match '(?i)ReportingServices|RSHostingService|ReportServer|RSPortal') })
        } catch { if ($_.Exception.Message -notmatch '(?i)no events') { $r.Errors += "Events Application: $($_.Exception.Message)" } }
        try {
            $ev += @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; StartTime = $since; ProviderName = 'Service Control Manager'; Id = 7031, 7034, 7036, 7040, 7043 } -MaxEvents 5000 -ErrorAction Stop |
                Where-Object { $_.Message -match '(?i)SQL Server Reporting Services|Report Server|Power BI Report Server' })
        } catch { if ($_.Exception.Message -notmatch '(?i)no events') { $r.Errors += "Events System: $($_.Exception.Message)" } }
        $r.Events = @($ev | Sort-Object TimeCreated -Descending | Select-Object -First 80 | ForEach-Object {
            $msg = ((([string]$_.Message) -replace '\s+', ' ') -replace "'/[^']*'", "'<item>'" -replace '\(/[^)]*\)', '(<item>)').Trim()
            [ordered]@{ Time = $_.TimeCreated.ToString('yyyy-MM-dd HH:mm:ss'); Log = $_.LogName; Source = $_.ProviderName; Id = $_.Id; Level = $_.LevelDisplayName
                        Message = $(if ($msg.Length -gt 300) { $msg.Substring(0, 300) + '...' } else { $msg }) }
        })
    } catch { $r.Errors += "Events: $($_.Exception.Message)" }

    # --- Kerberos tickets in the service's logon session (needs admin on the node, no SQL access) ---
    try {
        $acct = $r.ServiceAccount
        if ($acct -and $acct -notmatch '^(NT SERVICE|NT AUTHORITY)\\') {
            $ErrorActionPreference = 'Continue'
            $short = ($acct -split '\\')[-1]
            $sess = @(& klist.exe sessions 2>$null | Where-Object { $_ -match '0:(0x[0-9a-fA-F]+)' -and $_ -match [regex]::Escape($short) })
            $found = @()
            foreach ($line in $sess) {
                $luid = [regex]::Match($line, '0:(0x[0-9a-fA-F]+)').Groups[1].Value
                foreach ($l in @(& klist.exe -li $luid tickets 2>$null)) {
                    $m = [regex]::Match([string]$l, 'Server:\s*(MSSQLSvc/\S+)')
                    if ($m.Success) { $found += $m.Groups[1].Value }
                }
            }
            $ErrorActionPreference = 'Stop'
            $r.ServiceTickets = [ordered]@{ Sessions = $sess.Count; MssqlTickets = @($found | Select-Object -Unique) }
        }
    } catch { $ErrorActionPreference = 'Stop'; $r.Errors += "klist: $($_.Exception.Message)" }

    # --- How does SSRS reach SQL? Live TCP connections (no SQL access needed) ---
    # Shared Memory and Named Pipes leave no TCP connection, so "none while SSRS is busy" points to them.
    # Uses netstat -ano and .NET, not Get-NetTCPConnection / Get-NetIPAddress: those CIM cmdlets returned
    # nothing on one production node, which made the node look idle.
    try {
        $tr = [ordered]@{ ProcessFound = $false; Prefix = $null; Host = $null; HostIsLocal = $null; LocalSqlService = $null; TcpToSqlPort = 0; RemoteAddresses = @(); LoopbackOrLocal = 0; Source = 'netstat' }

        $ErrorActionPreference = 'Continue'
        $conns = @(foreach ($line in @(& netstat.exe -ano -p TCP 2>$null) + @(& netstat.exe -ano -p TCPv6 2>$null)) {
            $m = [regex]::Match([string]$line, '^\s*TCP\s+(\S+):(\d+)\s+(\S+):(\d+)\s+(\S+)\s+(\d+)\s*$')
            if ($m.Success) {
                [pscustomobject]@{
                    LocalAddress  = $m.Groups[1].Value.Trim('[', ']')
                    LocalPort     = [int]$m.Groups[2].Value
                    RemoteAddress = $m.Groups[3].Value.Trim('[', ']')
                    RemotePort    = [int]$m.Groups[4].Value
                    State         = $m.Groups[5].Value
                    OwningProcess = [int]$m.Groups[6].Value
                }
            }
        })
        $ErrorActionPreference = 'Stop'
        $tr.NetstatRows = $conns.Count

        $localIps = @([System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces() |
            ForEach-Object { $_.GetIPProperties().UnicastAddresses } |
            ForEach-Object { ($_.Address.IPAddressToString -split '%')[0] } | Select-Object -Unique)
        $localAll = @($localIps) + @('127.0.0.1', '::1', '0.0.0.0', '::')
        $tr.LocalIPv4 = @($localIps | Where-Object { $_ -match '^\d+\.\d+\.\d+\.\d+$' -and $_ -ne '127.0.0.1' })

        $dbs = [string]$r.DatabaseServer
        if ($dbs) {
            if ($dbs -match '^(?i)(tcp|np|lpc):') { $tr.Prefix = $Matches[1].ToLower() }
            $h = ($dbs -replace '^(?i)(tcp|np|lpc):', '') -split '[\\,]' | Select-Object -First 1
            $tr.Host = $h
            try {
                $ips = @([System.Net.Dns]::GetHostAddresses($h) | ForEach-Object { $_.ToString() })
                $tr.HostAddresses = $ips
                $tr.HostIsLocal = [bool](@($ips | Where-Object { $_ -in $localAll }).Count)
            } catch { $tr.HostIsLocal = $null }
        }
        $tr.LocalSqlService = [bool](@(Get-Service -ErrorAction SilentlyContinue | Where-Object { $_.Name -eq 'MSSQLSERVER' -or $_.Name -like 'MSSQL$*' } | Where-Object { $_.Status -eq 'Running' }).Count)

        $est = @($conns | Where-Object { $_.State -eq 'ESTABLISHED' })
        # SSRS 2022 runs several processes; all of them open catalog connections.
        $procs = @(Get-Process -Name RSHostingService, ReportingServicesService, RSPortal, RSPowerBI, RSManagement -ErrorAction SilentlyContinue)
        $tr.SsrsProcesses = @($procs | ForEach-Object { "$($_.Name)/$($_.Id)" })
        if ($procs.Count) {
            $tr.ProcessFound = $true
            $pids = @($procs | ForEach-Object { $_.Id })
            $c = @($est | Where-Object { $_.OwningProcess -in $pids -and $_.RemotePort -eq $Port })
            $tr.TcpToSqlPort = $c.Count
            $tr.RemoteAddresses = @($c | ForEach-Object { $_.RemoteAddress } | Select-Object -Unique)
            $tr.LoopbackOrLocal = @($c | Where-Object { $_.RemoteAddress -in $localAll }).Count
        }

        # Every established connection on the SQL port, by owning process and side
        # (Client = this machine connects out, Server = SQL here accepts).
        $all = @($est | Where-Object { $_.RemotePort -eq $Port -or $_.LocalPort -eq $Port })
        $tr.PortConnections = @($all | Group-Object OwningProcess, { if ($_.RemotePort -eq $Port) { 'Client' } else { 'Server' } } | ForEach-Object {
            $first = $_.Group[0]
            [ordered]@{
                Process = (Get-Process -Id $first.OwningProcess -ErrorAction SilentlyContinue).Name
                PID     = $first.OwningProcess
                Side    = if ($first.RemotePort -eq $Port) { 'Client' } else { 'Server' }
                Count   = $_.Count
                Peers   = @($_.Group | ForEach-Object { $_.RemoteAddress } | Select-Object -Unique)
            }
        })

        # Ports the local SQL engine listens on (if SQL is not on $Port, K12 looks at the wrong port)
        $sqlPids = @(Get-Process -Name sqlservr -ErrorAction SilentlyContinue | ForEach-Object { $_.Id })
        $tr.SqlListenPorts = @($conns | Where-Object { $_.State -eq 'LISTENING' -and $_.OwningProcess -in $sqlPids } | ForEach-Object { $_.LocalPort } | Sort-Object -Unique)
        $r.SqlTransport = $tr
    } catch { $ErrorActionPreference = 'Stop'; $r.Errors += "SqlTransport: $($_.Exception.Message)" }

    # --- Loopback check registry values ---
    try {
        $lsa = Get-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Lsa' -ErrorAction SilentlyContinue
        $msv = Get-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Lsa\MSV1_0' -ErrorAction SilentlyContinue
        $r.Loopback = [ordered]@{
            DisableLoopbackCheck    = if ($lsa) { $lsa.DisableLoopbackCheck } else { $null }
            BackConnectionHostNames = if ($msv) { @($msv.BackConnectionHostNames) } else { @() }
        }
    } catch { $r.Errors += "Registry: $($_.Exception.Message)" }

    $r.OS = (Get-CimInstance -ClassName Win32_OperatingSystem).Caption
    $r | ConvertTo-Json -Depth 6 -Compress
}

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
function Invoke-ReadQuery {
    param([string]$Server, [string]$Database, [string]$Query)
    $cs = "Server=$Server;Database=$Database;Integrated Security=SSPI;Application Name=Get-SsrsNlbConfig;Connect Timeout=15"
    $cn = New-Object System.Data.SqlClient.SqlConnection $cs
    try {
        $cn.Open()
        $cmd = $cn.CreateCommand()
        $cmd.CommandText = $Query
        $cmd.CommandTimeout = 120
        $table = New-Object System.Data.DataTable
        $table.Load($cmd.ExecuteReader())
        foreach ($row in $table.Rows) {
            $o = [ordered]@{}
            foreach ($col in $table.Columns) {
                $v = $row[$col.ColumnName]
                $o[$col.ColumnName] = if ($v -is [DBNull]) { $null }
                                      elseif ($v -is [datetime]) { $v.ToString('yyyy-MM-dd HH:mm:ss') }
                                      else { $v }
            }
            [pscustomobject]$o
        }
    } finally { $cn.Dispose() }
}

function Get-QueryResult {
    param([string]$Name, [string]$Server, [string]$Database, [string]$Query)
    Write-Host "  SQL: $Name"
    if ($script:SqlDown) { return [ordered]@{ Name = $Name; Rows = @(); Error = $(if ($SkipSql) { 'skipped: -SkipSql' } else { 'skipped: no connection to the catalog server' }) } }
    try { [ordered]@{ Name = $Name; Rows = @(Invoke-ReadQuery -Server $Server -Database $Database -Query $Query); Error = $null } }
    catch {
        # Report the SqlException (clearer than the wrapper or the inner Win32 error).
        $e = $_.Exception
        $sqlEx = $null
        for ($x = $e; $x; $x = $x.InnerException) {
            if ($x -is [System.Data.SqlClient.SqlException]) { $sqlEx = $x; break }
        }
        if ($sqlEx) {
            # Connection or login failures: skip the remaining queries instead of repeating the error.
            if ($sqlEx.Number -in @(2, 53, 40, -1, 18456, 4060)) { $script:SqlDown = $true }
            $msg = "SQL error $($sqlEx.Number): $($sqlEx.Message)"
        } else {
            $msg = $e.Message
        }
        [ordered]@{ Name = $Name; Rows = @(); Error = $msg }
    }
}

function Invoke-Setspn {
    param([string[]]$Arguments)
    # setspn writes some results to stderr; in 5.1 that must not become a terminating error.
    $ErrorActionPreference = 'Continue'
    try {
        $lines = & setspn.exe @Arguments 2>&1 | ForEach-Object {
            if ($_ -is [System.Management.Automation.ErrorRecord]) { $_.Exception.Message } else { "$_" }
        }
        ($lines | Where-Object { $_ -and $_.Trim() -and $_ -notmatch '^Processing entry' }) -join [Environment]::NewLine
    }
    catch { "setspn failed: $($_.Exception.Message)" }
}

# ---------------------------------------------------------------------------
# 1. Nodes
# ---------------------------------------------------------------------------
$report = [ordered]@{
    Tool        = "Get-SsrsNlbConfig $ScriptVersion"
    Generated   = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    RunFrom     = $env:COMPUTERNAME
    PowerShell  = $PSVersionTable.PSVersion.ToString()
    Nodes       = @()
    Sql         = $null
    Dns         = $null
    Spn         = $null
}

foreach ($c in $ComputerName) {
    Write-Host "Node: $c"
    try {
        if ($c -eq $env:COMPUTERNAME -or $c -eq 'localhost' -or $c -eq '.') {
            $json = & $collectNode $ConfigPath $SqlPort $Days
        } else {
            $json = Invoke-Command -ComputerName $c -ScriptBlock $collectNode -ArgumentList $ConfigPath, $SqlPort, $Days
        }
        $report.Nodes += ($json | ConvertFrom-Json)
    } catch {
        $report.Nodes += [pscustomobject]@{ Computer = $c; Errors = @("Could not read node: $($_.Exception.Message)") }
    }
}

$first = $report.Nodes | Where-Object { $_.DatabaseServer } | Select-Object -First 1
if (-not $SqlInstance -and $first)    { $SqlInstance    = $first.DatabaseServer }
if (-not $ReportServerDb -and $first) { $ReportServerDb = $first.DatabaseName }
if (-not $ReportServerDb)             { $ReportServerDb = 'ReportServer' }
if (-not $ServiceAccount -and $first) { $ServiceAccount = $first.ServiceAccount }
$tempDb = "${ReportServerDb}TempDB"

# ---------------------------------------------------------------------------
# 2. Catalog (read-only queries)
# ---------------------------------------------------------------------------
if ($SqlInstance) {
    Write-Host "Catalog: $SqlInstance / $ReportServerDb"
    $q = @()
    $q += Get-QueryResult 'Server properties' $SqlInstance $ReportServerDb @'
SELECT Name, Value FROM dbo.ConfigurationInfo WITH (NOLOCK) ORDER BY Name;
'@
    $q += Get-QueryResult 'Scale-out members (dbo.Keys, no key material)' $SqlInstance $ReportServerDb @'
SELECT MachineName, InstanceName, InstallationID FROM dbo.Keys WITH (NOLOCK) ORDER BY MachineName;
'@
    $q += Get-QueryResult "Executions per node, last $Days days" $SqlInstance $ReportServerDb @"
SELECT InstanceName,
       COUNT(*) AS Executions,
       SUM(CASE WHEN [Status] = 'rsSuccess' THEN 1 ELSE 0 END) AS Succeeded,
       MAX((TimeDataRetrieval + TimeProcessing + TimeRendering) / 1000) AS MaxSeconds,
       SUM(CASE WHEN (TimeDataRetrieval + TimeProcessing + TimeRendering) > 300000 THEN 1 ELSE 0 END) AS Over300s,
       SUM(CASE WHEN (TimeDataRetrieval + TimeProcessing + TimeRendering) > 900000 THEN 1 ELSE 0 END) AS Over900s
FROM dbo.ExecutionLog3 WITH (NOLOCK)
WHERE TimeStart >= DATEADD(day, -$Days, GETDATE())
GROUP BY InstanceName ORDER BY InstanceName;
"@
    $q += Get-QueryResult "Execution status counts, last $Days days" $SqlInstance $ReportServerDb @"
SELECT [Status], COUNT(*) AS Executions
FROM dbo.ExecutionLog3 WITH (NOLOCK)
WHERE TimeStart >= DATEADD(day, -$Days, GETDATE())
GROUP BY [Status] ORDER BY Executions DESC;
"@
    $q += Get-QueryResult "Longest renders, last $Days days (top 10)" $SqlInstance $ReportServerDb @"
SELECT TOP 10 InstanceName, ItemPath, Format, TimeStart,
       (TimeDataRetrieval + TimeProcessing + TimeRendering) / 1000 AS TotalSeconds, [Status]
FROM dbo.ExecutionLog3 WITH (NOLOCK)
WHERE TimeStart >= DATEADD(day, -$Days, GETDATE())
ORDER BY TimeDataRetrieval + TimeProcessing + TimeRendering DESC;
"@
    $q += Get-QueryResult "Non-success executions per hour, last $Days days (top 100)" $SqlInstance $ReportServerDb @"
SELECT TOP 100 CONVERT(char(13), TimeStart, 120) + ':00' AS [Hour], InstanceName, [Status], COUNT(*) AS Executions
FROM dbo.ExecutionLog3 WITH (NOLOCK)
WHERE TimeStart >= DATEADD(day, -$Days, GETDATE()) AND [Status] <> 'rsSuccess'
GROUP BY CONVERT(char(13), TimeStart, 120), InstanceName, [Status]
ORDER BY [Hour] DESC, Executions DESC;
"@
    $q += Get-QueryResult "Idle gaps inside one execution session, last $Days days (SessionAccessTimeout test)" $SqlInstance $ReportServerDb @"
WITH x AS (
    SELECT InstanceName, [Status],
           DATEDIFF(second, LAG(TimeStart) OVER (PARTITION BY ExecutionId ORDER BY TimeStart), TimeStart) AS GapSec
    FROM dbo.ExecutionLog3 WITH (NOLOCK)
    WHERE TimeStart >= DATEADD(day, -$Days, GETDATE()) AND ExecutionId IS NOT NULL)
SELECT InstanceName,
       CASE WHEN GapSec <= 600 THEN '1: 5-10 min' WHEN GapSec <= 1800 THEN '2: 10-30 min'
            WHEN GapSec <= 7200 THEN '3: 30-120 min' ELSE '4: over 120 min' END AS IdleGap,
       [Status], COUNT(*) AS Requests
FROM x WHERE GapSec > 300
GROUP BY InstanceName, CASE WHEN GapSec <= 600 THEN '1: 5-10 min' WHEN GapSec <= 1800 THEN '2: 10-30 min'
            WHEN GapSec <= 7200 THEN '3: 30-120 min' ELSE '4: over 120 min' END, [Status]
ORDER BY InstanceName, IdleGap, Requests DESC;
"@
    $q += Get-QueryResult "Longest idle gaps inside one execution session, last $Days days (top 25)" $SqlInstance $ReportServerDb @"
WITH x AS (
    SELECT InstanceName, UserName, ItemPath, ItemAction, TimeStart, [Status],
           DATEDIFF(second, LAG(TimeStart) OVER (PARTITION BY ExecutionId ORDER BY TimeStart), TimeStart) AS GapSec
    FROM dbo.ExecutionLog3 WITH (NOLOCK)
    WHERE TimeStart >= DATEADD(day, -$Days, GETDATE()) AND ExecutionId IS NOT NULL)
SELECT TOP 25 InstanceName, UserName, ItemPath, ItemAction, TimeStart, GapSec, [Status]
FROM x WHERE GapSec > 300 ORDER BY GapSec DESC;
"@
    # K15: sessions that failed in the SSRS logs, looked up in ExecutionLog3 (ExecutionId = session id).
    #      IdleSec = error time minus the end of the last logged request of that session. The report viewer
    #      keeps a session alive with requests ExecutionLog3 does not record, so the real idle time is at most
    #      IdleSec: IdleSec below SessionAccessTimeout means the session was lost while still in use.
    $fsAll = @(foreach ($n in $report.Nodes) { if ($n.LogScan -and $n.LogScan.FailedSessions) { foreach ($x in @($n.LogScan.FailedSessions)) { if ($x.SessionId -match '^[a-z0-9]{24}$' -and $x.FirstError -match '^\d{4}-\d\d-\d\d \d\d:\d\d:\d\d$') { $x | Add-Member -NotePropertyName Node -NotePropertyValue $n.Computer -Force -PassThru } } } })
    if ($fsAll.Count) {
        $vals = (@($fsAll | ForEach-Object { "('$($_.SessionId)', N'$(([string]$_.Node) -replace "'", "''")', '$($_.Kind)', CONVERT(datetime, '$($_.FirstError)', 120), $([int]$_.Errors))" }) -join ",`n       ")
        $q += Get-QueryResult "Failed sessions from the SSRS logs, looked up in ExecutionLog3 (K15)" $SqlInstance $ReportServerDb @"
WITH f(SessionId, Node, Kind, FirstError, Errors) AS (
    SELECT * FROM (VALUES
       $vals) v(a, b, c, d, e)),
e AS (
    SELECT ExecutionId, InstanceName, UserName, ItemPath, TimeStart, TimeEnd
    FROM dbo.ExecutionLog3 WITH (NOLOCK)
    WHERE TimeStart >= DATEADD(day, -($Days + 1), GETDATE()) AND ExecutionId IN (SELECT SessionId FROM f))
SELECT f.Node, f.Kind, f.SessionId, CONVERT(char(19), f.FirstError, 120) AS FirstError, f.Errors,
       COUNT(e.ExecutionId) AS Requests,
       CONVERT(char(19), MIN(e.TimeStart), 120) AS FirstRequest,
       CONVERT(char(19), MAX(CASE WHEN e.TimeStart <= f.FirstError THEN e.TimeEnd END), 120) AS LastBefore,
       DATEDIFF(second, MAX(CASE WHEN e.TimeStart <= f.FirstError THEN e.TimeEnd END), f.FirstError) AS IdleSec,
       DATEDIFF(second, MIN(e.TimeStart), f.FirstError) AS AgeSec,
       SUM(CASE WHEN e.TimeStart > f.FirstError THEN 1 ELSE 0 END) AS RequestsAfter,
       MAX(e.InstanceName) AS InstanceName, MAX(e.UserName) AS UserName, MAX(e.ItemPath) AS ItemPath
FROM f LEFT JOIN e ON e.ExecutionId = f.SessionId
GROUP BY f.Node, f.Kind, f.SessionId, f.FirstError, f.Errors
ORDER BY f.FirstError DESC;
"@
    }
    # K16: report-side problems. ExecutionLog3.ItemPath = Catalog.Path, so the REPORT tokens match the log section.
    $q += Get-QueryResult "Failed runs per report, last $Days days (K16)" $SqlInstance $ReportServerDb @"
WITH e AS (
    SELECT ISNULL(ItemPath, '(none)') AS ItemPath, [Status], UserName, TimeStart, RequestType
    FROM dbo.ExecutionLog3 WITH (NOLOCK)
    WHERE TimeStart >= DATEADD(day, -$Days, GETDATE())),
t AS (SELECT ItemPath, COUNT(*) AS Runs FROM e GROUP BY ItemPath)
SELECT TOP 50 e.ItemPath, e.[Status], COUNT(*) AS Failed, MAX(t.Runs) AS Runs,
       CAST(100.0 * COUNT(*) / MAX(t.Runs) AS decimal(5, 1)) AS FailPct,
       COUNT(DISTINCT e.UserName) AS Users,
       SUM(CASE WHEN e.RequestType = 'Subscription' THEN 1 ELSE 0 END) AS BySubscription,
       CONVERT(char(19), MIN(e.TimeStart), 120) AS FirstFailed, CONVERT(char(19), MAX(e.TimeStart), 120) AS LastFailed
FROM e JOIN t ON t.ItemPath = e.ItemPath
WHERE e.[Status] <> 'rsSuccess'
GROUP BY e.ItemPath, e.[Status]
ORDER BY Failed DESC;
"@
    $q += Get-QueryResult "Failed runs by action, source and format, last $Days days (K16)" $SqlInstance $ReportServerDb @"
SELECT TOP 50 [Status], ItemAction, Source, Format, RequestType, COUNT(*) AS Executions
FROM dbo.ExecutionLog3 WITH (NOLOCK)
WHERE TimeStart >= DATEADD(day, -$Days, GETDATE()) AND [Status] <> 'rsSuccess'
GROUP BY [Status], ItemAction, Source, Format, RequestType
ORDER BY Executions DESC;
"@
    $q += Get-QueryResult "Data sources: broken references, and the data sources of the reports that failed (K16)" $SqlInstance $ReportServerDb @"
WITH f AS (
    SELECT TOP 50 ItemPath FROM dbo.ExecutionLog3 WITH (NOLOCK)
    WHERE TimeStart >= DATEADD(day, -$Days, GETDATE()) AND [Status] <> 'rsSuccess' AND ItemPath IS NOT NULL
    GROUP BY ItemPath ORDER BY COUNT(*) DESC)
SELECT TOP 200 c.Path AS ItemPath, ds.Name AS DataSourceName,
       CASE WHEN ds.Link IS NOT NULL AND s.ItemID IS NULL THEN 'shared data source deleted'
            WHEN ds.Link IS NULL AND ds.Extension IS NULL THEN 'reference not set (broken)'
            ELSE '' END AS Problem,
       s.Path AS SharedPath, COALESCE(sds.Extension, ds.Extension) AS Extension,
       CASE COALESCE(sds.CredentialRetrieval, ds.CredentialRetrieval) WHEN 1 THEN 'Prompt' WHEN 2 THEN 'Store'
            WHEN 3 THEN 'Integrated' WHEN 4 THEN 'None' END AS Credentials,
       CASE WHEN c.Path IN (SELECT ItemPath FROM f) THEN 'yes' ELSE '' END AS ReportFailed
FROM dbo.DataSource ds WITH (NOLOCK)
JOIN dbo.Catalog c WITH (NOLOCK) ON c.ItemID = ds.ItemID
LEFT JOIN dbo.Catalog s WITH (NOLOCK) ON s.ItemID = ds.Link
LEFT JOIN dbo.DataSource sds WITH (NOLOCK) ON sds.ItemID = ds.Link
WHERE (ds.Link IS NOT NULL AND s.ItemID IS NULL) OR (ds.Link IS NULL AND ds.Extension IS NULL)
   OR c.Path IN (SELECT ItemPath FROM f)
ORDER BY Problem DESC, c.Path;
"@
    $q += Get-QueryResult 'Subscriptions whose last run failed (K16)' $SqlInstance $ReportServerDb @'
SELECT TOP 100 c.Path AS ItemPath, s.DeliveryExtension AS Delivery, s.EventType,
       CONVERT(char(19), s.LastRunTime, 120) AS LastRun, s.InactiveFlags,
       LEFT(REPLACE(REPLACE(s.LastStatus, CHAR(13), ' '), CHAR(10), ' '), 300) AS LastStatus
FROM dbo.Subscriptions s WITH (NOLOCK)
JOIN dbo.Catalog c WITH (NOLOCK) ON c.ItemID = s.Report_OID
WHERE (s.LastStatus LIKE '%fail%' OR s.LastStatus LIKE '%error%' OR s.LastStatus LIKE '%cannot%' OR s.LastStatus LIKE '%not valid%')
  AND s.LastStatus NOT LIKE '%; 0 errors.%'
ORDER BY s.LastRunTime DESC;
'@
    $chDays = [math]::Max(30, $Days)
    $q += Get-QueryResult "Reports, data sources and datasets changed in the last $chDays days, with failed runs before and after the change (K16)" $SqlInstance $ReportServerDb @"
WITH e AS (
    SELECT ItemPath, TimeStart, [Status] FROM dbo.ExecutionLog3 WITH (NOLOCK)
    WHERE TimeStart >= DATEADD(day, -$chDays, GETDATE()))
SELECT TOP 50 c.Path AS ItemPath,
       CASE c.Type WHEN 2 THEN 'Report' WHEN 4 THEN 'Linked report' WHEN 5 THEN 'Data source' WHEN 8 THEN 'Shared dataset' END AS ItemType,
       CONVERT(char(19), c.ModifiedDate, 120) AS Modified, u.UserName,
       SUM(CASE WHEN e.TimeStart < c.ModifiedDate THEN 1 ELSE 0 END) AS RunsBefore,
       SUM(CASE WHEN e.TimeStart < c.ModifiedDate AND e.[Status] <> 'rsSuccess' THEN 1 ELSE 0 END) AS FailedBefore,
       SUM(CASE WHEN e.TimeStart >= c.ModifiedDate THEN 1 ELSE 0 END) AS RunsAfter,
       SUM(CASE WHEN e.TimeStart >= c.ModifiedDate AND e.[Status] <> 'rsSuccess' THEN 1 ELSE 0 END) AS FailedAfter
FROM dbo.Catalog c WITH (NOLOCK)
LEFT JOIN dbo.Users u WITH (NOLOCK) ON u.UserID = c.ModifiedByID
LEFT JOIN e ON e.ItemPath = c.Path
WHERE c.Type IN (2, 4, 5, 8) AND c.ModifiedDate >= DATEADD(day, -$chDays, GETDATE())
GROUP BY c.Path, c.Type, c.ModifiedDate, u.UserName
ORDER BY c.ModifiedDate DESC;
"@
    $q += Get-QueryResult "Slowest reports by phase, last $Days days (top 25 by total time) (K16)" $SqlInstance $ReportServerDb @"
SELECT TOP 25 ISNULL(ItemPath, '(none)') AS ItemPath, COUNT(*) AS Runs,
       CAST(AVG(CAST(TimeDataRetrieval AS float)) / 1000 AS decimal(9, 1)) AS AvgDataSec,
       MAX(TimeDataRetrieval) / 1000 AS MaxDataSec,
       CAST(AVG(CAST(TimeProcessing AS float)) / 1000 AS decimal(9, 1)) AS AvgProcSec,
       CAST(AVG(CAST(TimeRendering AS float)) / 1000 AS decimal(9, 1)) AS AvgRenderSec,
       MAX(CAST(TimeDataRetrieval AS bigint) + TimeProcessing + TimeRendering) / 1000 AS MaxTotalSec,
       SUM(CASE WHEN CAST(TimeDataRetrieval AS bigint) + TimeProcessing + TimeRendering > 300000 THEN 1 ELSE 0 END) AS Over300s,
       SUM(CASE WHEN [Status] = 'rsProcessingAborted' THEN 1 ELSE 0 END) AS Aborted
FROM dbo.ExecutionLog3 WITH (NOLOCK)
WHERE TimeStart >= DATEADD(day, -$Days, GETDATE())
GROUP BY ISNULL(ItemPath, '(none)')
ORDER BY SUM(CAST(TimeDataRetrieval AS bigint) + TimeProcessing + TimeRendering) DESC;
"@
    $q += Get-QueryResult "Live sessions in $tempDb by timeout (the timeout new sessions get)" $SqlInstance $tempDb @'
SELECT Timeout, COUNT(*) AS Sessions,
       CONVERT(char(19), MIN(CreationTime), 120) AS OldestCreated, CONVERT(char(19), MAX(CreationTime), 120) AS NewestCreated,
       CONVERT(char(19), MAX(Expiration), 120) AS LatestExpiration
FROM dbo.SessionData WITH (NOLOCK)
GROUP BY Timeout ORDER BY Timeout;
'@
    $q += Get-QueryResult "$tempDb files" $SqlInstance $tempDb @'
SELECT name AS LogicalName, physical_name AS PhysicalPath, type_desc AS Type,
       size * 8 / 1024 AS SizeMB,
       CASE WHEN is_percent_growth = 1 THEN CAST(growth AS varchar(10)) + '%'
            ELSE CAST(growth * 8 / 1024 AS varchar(10)) + ' MB' END AS Growth,
       CASE WHEN max_size = -1 THEN 'unlimited' ELSE CAST(CAST(max_size AS bigint) * 8 / 1024 AS varchar(20)) + ' MB' END AS MaxSize
FROM sys.database_files;
'@
    $q += Get-QueryResult "$tempDb space per table (top 15)" $SqlInstance $tempDb @'
SELECT TOP 15 t.name AS TableName, SUM(ps.row_count) AS RowsCount,
       SUM(ps.reserved_page_count) * 8 / 1024 AS ReservedMB
FROM sys.dm_db_partition_stats ps
JOIN sys.tables t ON t.object_id = ps.object_id
WHERE ps.index_id IN (0, 1)
GROUP BY t.name ORDER BY ReservedMB DESC, RowsCount DESC;
'@
    $q += Get-QueryResult "$tempDb recovery model and state" $SqlInstance 'master' @"
SELECT name, recovery_model_desc AS RecoveryModel, state_desc AS State, compatibility_level AS CompatLevel
FROM sys.databases WHERE name IN (N'$ReportServerDb', N'$tempDb');
"@
    $report.Sql = [ordered]@{ Instance = $SqlInstance; Database = $ReportServerDb; TempDb = $tempDb; Queries = $q }
} else {
    Write-Warning 'No catalog server found (WMI unreadable and -SqlInstance not given); skipping SQL checks.'
}

# ---------------------------------------------------------------------------
# 3. DNS and SPNs
# ---------------------------------------------------------------------------
$spn = [ordered]@{}
if ($VipFqdn) {
    try { $report.Dns = [ordered]@{ Name = $VipFqdn; Addresses = @([System.Net.Dns]::GetHostAddresses($VipFqdn) | ForEach-Object { $_.ToString() }) } }
    catch { $report.Dns = [ordered]@{ Name = $VipFqdn; Error = $_.Exception.Message } }
    $short = $VipFqdn.Split('.')[0]
    Write-Host "SPN: HTTP/$VipFqdn, HTTP/$short"
    $spn["HTTP/$VipFqdn"] = Invoke-Setspn -Arguments @('-Q', "HTTP/$VipFqdn")
    $spn["HTTP/$short"]   = Invoke-Setspn -Arguments @('-Q', "HTTP/$short")
}
if ($ServiceAccount -and $ServiceAccount -notmatch '^(NT SERVICE|NT AUTHORITY)\\') {
    Write-Host "SPN: $ServiceAccount"
    $spn["Account $ServiceAccount"] = Invoke-Setspn -Arguments @('-L', $ServiceAccount)
}
if ($spn.Count) { $report.Spn = $spn }

# ---------------------------------------------------------------------------
# 3a. F5 persistence (K5) from the client side, no F5 access needed.
#     Cookie persistence sets BIGipServer<pool> = "<ip as int>.<port byte-swapped>.0000";
#     an encrypted cookie starts with '!'. No cookie = source-address persistence or none.
# ---------------------------------------------------------------------------
function Convert-BigIpCookie([string]$Value) {
    if ($Value -match '^(\d+)\.(\d+)\.\d+$') {
        $ip = (New-Object System.Net.IPAddress ([int64]$Matches[1])).ToString()
        $p = [int]$Matches[2]
        return '{0}:{1}' -f $ip, ((($p -band 0xFF) -shl 8) -bor ($p -shr 8))
    }
    if ($Value -like '!*') { return 'encrypted' }
    'unknown format'
}
if ($PersistenceRequests -gt 0) {
    $vipUrl = if ($VipFqdn) { "https://$VipFqdn/ReportServer" } else { @($report.Nodes | ForEach-Object { if ($_.Config) { $_.Config.UrlRoot } } | Where-Object { $_ }) | Select-Object -First 1 }
    $f5 = [ordered]@{ Url = $vipUrl; Requests = @(); FreshSessions = @(); Error = $null }
    if ($vipUrl) {
        Write-Host "F5 persistence test: $vipUrl ($PersistenceRequests requests + 5 fresh sessions)"
        try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch { }
        $getCookie = {
            param($session)
            $c = @($session.Cookies.GetCookies([uri]$vipUrl) | Where-Object { $_.Name -like 'BIGipServer*' }) | Select-Object -First 1
            if ($c) { [ordered]@{ Cookie = $c.Name; Member = (Convert-BigIpCookie $c.Value); ValueHash = ([string]$c.Value).GetHashCode() } }
            else { [ordered]@{ Cookie = $null; Member = $null; ValueHash = $null } }
        }
        try {
            $s = $null
            for ($i = 1; $i -le $PersistenceRequests; $i++) {
                $sw = [Diagnostics.Stopwatch]::StartNew()
                if ($i -eq 1) { $resp = Invoke-WebRequest -Uri $vipUrl -UseDefaultCredentials -UseBasicParsing -SessionVariable s -TimeoutSec 30 }
                else { $resp = Invoke-WebRequest -Uri $vipUrl -UseDefaultCredentials -UseBasicParsing -WebSession $s -TimeoutSec 30 }
                $row = & $getCookie $s
                $row.N = $i; $row.Status = [int]$resp.StatusCode; $row.Ms = $sw.ElapsedMilliseconds
                $f5.Requests += $row
            }
            for ($i = 1; $i -le 5; $i++) {
                $resp = Invoke-WebRequest -Uri $vipUrl -UseDefaultCredentials -UseBasicParsing -SessionVariable fresh -TimeoutSec 30
                $row = & $getCookie $fresh
                $row.N = $i; $row.Status = [int]$resp.StatusCode
                $f5.FreshSessions += $row
            }
        } catch { $f5.Error = $_.Exception.Message }
    } else { $f5.Error = 'no VIP URL: give -VipFqdn' }
    # Map a decoded member IP to a node, using the IPs the nodes reported
    $f5.NodeByIp = [ordered]@{}
    foreach ($n in $report.Nodes) { foreach ($ip in @($n.SqlTransport.LocalIPv4)) { if ($ip) { $f5.NodeByIp[[string]$ip] = $n.Computer } } }
    $report.F5Persistence = $f5
}

# ---------------------------------------------------------------------------
# 3a2. SSRS system properties (K13) through the SOAP API, read-only (GetSystemProperties).
#      SessionAccessTimeout (default 600 s) can expire a session that SessionTimeout
#      would still keep: a user idle longer than it gets rsExecutionNotFound.
#      A property that was never set is not returned: then the default applies.
# ---------------------------------------------------------------------------
$propUrl = if ($VipFqdn) { "https://$VipFqdn/ReportServer" } else { @($report.Nodes | ForEach-Object { if ($_.Config) { $_.Config.UrlRoot } } | Where-Object { $_ }) | Select-Object -First 1 }
$sysProps = [ordered]@{ Url = $null; Values = [ordered]@{}; NotSet = @(); Error = $null }
if ($propUrl) {
    $sysProps.Url = ($propUrl.TrimEnd('/')) + '/ReportService2010.asmx'
    Write-Host "SSRS system properties: $($sysProps.Url)"
    try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch { }
    $ns = 'http://schemas.microsoft.com/sqlserver/reporting/2010/03/01/ReportServer'
    $wanted = @('SessionTimeout', 'SessionAccessTimeout')
    $propXml = ($wanted | ForEach-Object { "<Property><Name>$_</Name></Property>" }) -join ''
    $soap = '<?xml version="1.0" encoding="utf-8"?><soap:Envelope xmlns:soap="http://schemas.xmlsoap.org/soap/envelope/"><soap:Body>' +
            "<GetSystemProperties xmlns=`"$ns`"><Properties>$propXml</Properties></GetSystemProperties></soap:Body></soap:Envelope>"
    try {
        $resp = Invoke-WebRequest -Uri $sysProps.Url -Method Post -Body ([Text.Encoding]::UTF8.GetBytes($soap)) -ContentType 'text/xml; charset=utf-8' `
            -Headers @{ SOAPAction = "`"$ns/GetSystemProperties`"" } -UseDefaultCredentials -UseBasicParsing -TimeoutSec 30
        $doc = [xml]$resp.Content
        foreach ($p in @($doc.SelectNodes("//*[local-name()='Property']"))) {
            $nm = $p.SelectSingleNode("*[local-name()='Name']"); $vl = $p.SelectSingleNode("*[local-name()='Value']")
            if ($nm) { $sysProps.Values[$nm.InnerText] = $(if ($vl) { $vl.InnerText } else { $null }) }
        }
        $sysProps.NotSet = @($wanted | Where-Object { -not $sysProps.Values.Contains($_) -or [string]::IsNullOrEmpty([string]$sysProps.Values[$_]) })
    } catch {
        $msg = $_.Exception.Message
        if ($_.Exception.Response) { try { $msg += ' ' + (New-Object IO.StreamReader ($_.Exception.Response.GetResponseStream())).ReadToEnd() } catch { } }
        if ($msg.Length -gt 400) { $msg = $msg.Substring(0, 400) + '...' }
        $sysProps.Error = $msg
    }
} else { $sysProps.Error = 'no report server URL: give -VipFqdn' }
$report.SystemProperties = $sysProps

# ---------------------------------------------------------------------------
# 3b. Kerberos checks K1-K10 (Amnon's action plan of 21 Dec 2026). Read-only.
#     Run this on the SSRS node that hosts the Primary Replica (GEN) so the
#     "own connection" check (K3) tests the same loopback path SSRS uses.
# ---------------------------------------------------------------------------
if (-not $ListenerName -and $SqlInstance) { $ListenerName = (($SqlInstance -split '[\\,]')[0]) -replace '^(?i)tcp:', '' }
$kerb = [ordered]@{ Listener = $ListenerName; Port = $SqlPort; Queries = @(); Spn = [ordered]@{}; Checks = @() }

function Add-Check([string]$Id, [string]$Result, [string]$Check, [string]$Detail) {
    $kerb.Checks += [pscustomobject]@{ Id = $Id; Result = $Result; Check = $Check; Detail = $Detail }
}

if ($ListenerName) {
    Write-Host "Kerberos checks: listener $ListenerName"

    # --- K1 / K2: MSSQLSvc SPNs ---
    $domainSuffix = if ($VipFqdn -and $VipFqdn -match '\.') { $VipFqdn.Substring($VipFqdn.IndexOf('.') + 1) } else { $env:USERDNSDOMAIN }
    function Get-SqlSpnNames([string]$HostName) {
        if (-not $HostName) { return @() }
        $short = $HostName.Split('.')[0]
        $fqdn  = if ($HostName -match '\.') { $HostName } elseif ($domainSuffix) { "$short.$domainSuffix" } else { $null }
        $names = @("MSSQLSvc/$short", "MSSQLSvc/${short}:$SqlPort")
        if ($fqdn) { $names += "MSSQLSvc/$fqdn"; $names += "MSSQLSvc/${fqdn}:$SqlPort" }
        $names
    }
    $listenerSpns = @(Get-SqlSpnNames $ListenerName)
    $nodeSpns     = @($report.Nodes | ForEach-Object { Get-SqlSpnNames $_.Computer } | Select-Object -Unique)
    foreach ($n in @($listenerSpns) + @($nodeSpns)) {
        if (-not $kerb.Spn.Contains($n)) { $kerb.Spn[$n] = Invoke-Setspn -Arguments @('-Q', $n) }
    }
    if ($SqlServiceAccount) { $kerb.Spn["Account $SqlServiceAccount"] = Invoke-Setspn -Arguments @('-L', $SqlServiceAccount) }
    $kerb.Spn['Duplicate SPN search (setspn -X)'] = Invoke-Setspn -Arguments @('-X')

    $spnState = {
        param([string]$Name)
        $out = [string]$kerb.Spn[$Name]
        $owners = @(($out -split "\r?\n") | Where-Object { $_ -match '^\s*CN=' }).Count
        if ($out -match 'No such SPN found') { 'missing' }
        elseif ($owners -eq 1) { 'ok' }
        elseif ($owners -gt 1) { "owned by $owners accounts" }
        else { 'unreadable' }
    }
    # Clients ask for MSSQLSvc/<host>:<port>; the no-port names are queried for the report but not judged.
    $badL = @(foreach ($n in @($listenerSpns | Where-Object { $_ -like "*:$SqlPort" })) { $s = & $spnState $n; if ($s -ne 'ok') { "$n ($s)" } })
    $badN = @(foreach ($n in @($nodeSpns | Where-Object { $_ -like "*:$SqlPort" })) { $s = & $spnState $n; if ($s -ne 'ok') { "$n ($s)" } })
    Add-Check 'K1a' $(if ($badL.Count) { 'FAIL' } else { 'PASS' }) 'MSSQLSvc SPNs for the listener (short, FQDN, port): exactly one owner each' $(if ($badL.Count) { $badL -join '; ' } else { "$($listenerSpns.Count) names checked" })
    Add-Check 'K1b' $(if ($badN.Count) { 'CHECK' } else { 'PASS' }) 'MSSQLSvc SPNs for the SSRS/SQL nodes: exactly one owner each' $(if ($badN.Count) { $badN -join '; ' } else { "$($nodeSpns.Count) names checked" })
    $dupOut = [string]$kerb.Spn['Duplicate SPN search (setspn -X)']
    # A duplicate group only matters here if it involves MSSQLSvc (kadmin/changepw on every krbtgt is normal in a forest).
    $dupMssql = $dupOut -match '(?i)MSSQLSvc'
    $dupRes = if ($dupOut -match 'found 0 groups? of duplicate SPNs') { 'PASS' } elseif ($dupMssql) { 'FAIL' } elseif ($dupOut -match 'duplicate') { 'CHECK' } else { 'CHECK' }
    $dupTxt = if ($dupRes -eq 'PASS') { 'none found' } elseif ($dupRes -eq 'FAIL') { 'duplicate MSSQLSvc SPN: read the setspn -X output below' } else { 'duplicates exist but none involve MSSQLSvc, or output unreadable: read the setspn -X output below' }
    Add-Check 'K2' $dupRes 'No duplicate MSSQLSvc SPNs in the domain (setspn -X)' $dupTxt

    # --- SQL checks, through the listener over TCP (lands on the Primary Replica) ---
    $kServer = "tcp:$ListenerName"
    $acctShort = if ($ServiceAccount -and $ServiceAccount -notmatch '^(NT SERVICE|NT AUTHORITY)\\') { (($ServiceAccount -split '\\')[-1]) -replace "'", "''" } else { $null }
    $who = "s.program_name LIKE N'%Report Server%'"
    if ($acctShort) { $who = "s.login_name LIKE N'%$acctShort%' OR $who" }

    $kq = @()
    $kq += Get-QueryResult 'K3 this script''s own connection (run it on the SSRS node)' $kServer $ReportServerDb @'
SELECT @@SERVERNAME AS ServerName, c.auth_scheme, c.net_transport, c.client_net_address
FROM sys.dm_exec_connections AS c WHERE c.session_id = @@SPID;
'@
    $kq += Get-QueryResult 'K4/K9 report server connections by authentication scheme' $kServer $ReportServerDb @"
SELECT s.login_name, c.auth_scheme, c.net_transport, c.client_net_address, COUNT(*) AS connections
FROM sys.dm_exec_connections AS c
JOIN sys.dm_exec_sessions    AS s ON s.session_id = c.session_id
WHERE $who
GROUP BY s.login_name, c.auth_scheme, c.net_transport, c.client_net_address
ORDER BY connections DESC;
"@
    $kq += Get-QueryResult 'K6 SessionLock rows versus active sessions' $kServer $tempDb @'
SELECT (SELECT COUNT_BIG(*) FROM dbo.SessionLock WITH (NOLOCK)) AS SessionLockRows,
       (SELECT COUNT_BIG(*) FROM dbo.SessionData WITH (NOLOCK)) AS SessionDataRows;
'@
    $kq += Get-QueryResult 'K7 ReportServer database file growth' $kServer $ReportServerDb @'
SELECT name AS LogicalName, type_desc AS Type, size * 8 / 1024 AS SizeMB, is_percent_growth AS IsPercent,
       CASE WHEN is_percent_growth = 1 THEN growth ELSE growth * 8 / 1024 END AS GrowthMBorPct
FROM sys.database_files;
'@
    $kerb.Queries = $kq
    $byName = { param($p) @($kq | Where-Object { $_.Name -like "$p*" } | Select-Object -First 1)[0] }

    # K3
    $r3 = & $byName 'K3'
    if ($r3.Error) { Add-Check 'K3' 'CHECK' 'Own connection to the listener uses Kerberos (loopback test)' $r3.Error }
    else {
        $row = $r3.Rows | Select-Object -First 1
        Add-Check 'K3' $(if ($row.auth_scheme -eq 'KERBEROS' -and $row.net_transport -eq 'TCP') { 'PASS' } else { 'FAIL' }) 'Own connection to the listener uses Kerberos over TCP (run on the SSRS node; FAIL on GEN only = loopback)' "scheme $($row.auth_scheme), transport $($row.net_transport), server $($row.ServerName)"
    }

    # K4 / K9
    $r4 = & $byName 'K4'
    if ($r4.Error) {
        Add-Check 'K4' 'CHECK' 'All report server connections use Kerberos' $r4.Error
        Add-Check 'K9' 'CHECK' 'Report server connections use TCP, not Shared Memory' $r4.Error
    } elseif (-not $r4.Rows.Count) {
        Add-Check 'K4' 'CHECK' 'All report server connections use Kerberos' 'no report server connections found: open a few reports and run again'
        Add-Check 'K9' 'CHECK' 'Report server connections use TCP, not Shared Memory' 'no connections found'
    } else {
        $ntlm = @($r4.Rows | Where-Object { $_.auth_scheme -ne 'KERBEROS' })
        $nNtlm = ($ntlm | Measure-Object connections -Sum).Sum
        $nAll  = ($r4.Rows | Measure-Object connections -Sum).Sum
        Add-Check 'K4' $(if ($ntlm.Count) { 'FAIL' } else { 'PASS' }) 'All report server connections use Kerberos (after klist purge / service restart)' "$([int]$nNtlm) of $nAll connections are not Kerberos"
        $shm = @($r4.Rows | Where-Object { $_.net_transport -ne 'TCP' })
        Add-Check 'K9a' $(if ($shm.Count) { 'FAIL' } else { 'PASS' }) 'Report server connections use TCP, not Shared Memory' $(if ($shm.Count) { "$($shm.Count) group(s) not on TCP" } else { 'all TCP' })
    }

    # K6
    $r6 = & $byName 'K6'
    if ($r6.Error) { Add-Check 'K6' 'CHECK' 'SessionLock rows cleaned up' $r6.Error }
    else {
        $row = $r6.Rows | Select-Object -First 1
        $lock = [int64]$row.SessionLockRows; $data = [int64]$row.SessionDataRows
        Add-Check 'K6' $(if ($lock -gt (2 * $data + 100)) { 'FAIL' } else { 'PASS' }) 'Orphaned SessionLock rows cleaned (reported before the fix: 10,832 against about 164 sessions)' "SessionLock $lock, SessionData $data"
    }

    # K7
    $r7 = & $byName 'K7'
    if ($r7.Error) { Add-Check 'K7' 'CHECK' 'Auto-growth: data file 256 MB, log file 1024 MB, fixed' $r7.Error }
    else {
        $bad = @(foreach ($f in $r7.Rows) {
            $want = if ($f.Type -eq 'LOG') { 1024 } else { 256 }
            if ($f.IsPercent -or [int]$f.GrowthMBorPct -ne $want) { "$($f.LogicalName) ($($f.Type)): $($f.GrowthMBorPct)$(if ($f.IsPercent) { '%' } else { ' MB' }), want $want MB" }
        })
        Add-Check 'K7' $(if ($bad.Count) { 'FAIL' } else { 'PASS' }) 'Auto-growth: data file 256 MB, log file 1024 MB, fixed (log size and backup: see the file list)' $(if ($bad.Count) { $bad -join '; ' } else { 'as required' })
    }

    # K8, K9b, K10 from the per-node data
    foreach ($n in $report.Nodes) {
        $nm = $n.Computer
        if ($n.ServiceTickets) {
            $tk = @($n.ServiceTickets.MssqlTickets)
            $lshort = $ListenerName.Split('.')[0]
            $hit = @($tk | Where-Object { $_ -like "MSSQLSvc/$lshort*" })
            if ($n.ServiceTickets.Sessions -eq 0) { Add-Check 'K11' 'CHECK' "Kerberos ticket for the listener in the SSRS service logon session, $nm" 'no logon session of the service account found (virtual account, or klist needs an elevated shell)' }
            elseif ($hit.Count) { Add-Check 'K11' 'PASS' "Kerberos ticket for the listener in the SSRS service logon session, $nm (no SQL access needed)" ($hit -join '; ') }
            elseif ($tk.Count) { Add-Check 'K11' 'CHECK' "Kerberos ticket for the listener in the SSRS service logon session, $nm" "tickets for other SQL names only: $($tk -join '; ')" }
            else { Add-Check 'K11' 'FAIL' "Kerberos ticket for the listener in the SSRS service logon session, $nm" 'none: SSRS uses NTLM to SQL, or no report has run since the last klist purge / restart (open reports, run again)' }
        }
        if ($n.LogScan) {
            $t = [int]$n.LogScan.CleanExpiredSessionsTimeouts
            Add-Check 'K8' $(if ($t -gt 0) { 'FAIL' } else { 'PASS' }) "CleanExpiredSessions without timeouts, $nm ($($n.LogScan.Files) log files, last $($n.LogScan.Days) days)" "cleanup timeouts $t, rsExecutionNotFound $($n.LogScan.ExecutionNotFound), error 5023 $($n.LogScan.Error5023), SQL timeouts $($n.LogScan.SqlTimeouts)"
        } else { Add-Check 'K8' 'CHECK' "CleanExpiredSessions without timeouts, $nm" 'log scan not available' }
        if ($n.SqlTransport) {
            $st = $n.SqlTransport
            $portHint = ''
            $lp = @(@($st.SqlListenPorts) | Where-Object { "$_" -ne '' })
            if ($lp.Count -and -not ($lp -contains $SqlPort)) { $portHint = " NOTE: local SQL listens on $($lp -join ', '), not ${SqlPort}: re-run with -SqlPort." }
            $srvSide = @(@($st.PortConnections) | Where-Object { $_.Side -eq 'Server' } | Measure-Object Count -Sum).Sum
            if ($srvSide) { $portHint += " Local SQL accepts $srvSide connection(s) on port $SqlPort (see the per-process table)." }
            if (-not $st.ProcessFound) { Add-Check 'K12' 'CHECK' "SSRS reaches SQL over TCP (live connections), $nm" 'no SSRS process found (RSHostingService, ReportingServicesService, RSPortal, RSPowerBI, RSManagement)' }
            elseif ($st.TcpToSqlPort -gt 0) { Add-Check 'K12' 'PASS' "SSRS reaches SQL over TCP (live connections), $nm (no SQL access needed)" "$($st.TcpToSqlPort) established TCP connection(s) to port $SqlPort; remote: $(@($st.RemoteAddresses) -join ', '); to this machine itself: $($st.LoopbackOrLocal)" }
            elseif ($st.HostIsLocal) { Add-Check 'K12' 'FAIL' "SSRS reaches SQL over TCP (live connections), $nm" "no TCP connection to port $SqlPort and the catalog name '$($st.Host)' resolves to this machine (prefix '$($st.Prefix)'): the catalog connection is probably Shared Memory / Named Pipes. Set tcp:<listener>, restart, open reports, run again.$portHint" }
            else { Add-Check 'K12' 'CHECK' "SSRS reaches SQL over TCP (live connections), $nm" "no established connection to port $SqlPort right now. The catalog name does not resolve to this machine, so Shared Memory is unlikely: this node is probably idle (is the F5 sending it traffic?). Open reports through this node and run again (prefix '$($st.Prefix)').$portHint" }
        }
        if ($n.LogScan -and $n.LogScan.Counts) {
            $lc = $n.LogScan.Counts
            $setTxt = if ($n.LogScan.Settings -and $n.LogScan.Settings.SessionAccessTimeout) { "; logged at start: SessionTimeout $($n.LogScan.Settings.SessionTimeout), SessionAccessTimeout $($n.LogScan.Settings.SessionAccessTimeout)$(if ($n.LogScan.SettingsAt -and $n.LogScan.SettingsAt.SessionAccessTimeout) { " (loaded $($n.LogScan.SettingsAt.SessionAccessTimeout))" })" } else { '' }
            Add-Check 'K14' $(if ([int]$lc.ExecutionNotFound -gt 0) { 'CHECK' } else { 'PASS' }) "rsExecutionNotFound in the SSRS logs, $nm (last $($n.LogScan.Days) days, see the node section)" "rsExecutionNotFound $($lc.ExecutionNotFound), session of another user ('does not belong to') $($lc.SessionNotOwner), invalid/expired session $($lc.SessionInvalid), ReportServerStorageException $($lc.StorageException), SQL timeouts $($lc.SqlTimeout), SQL errors $($lc.SqlError), service starts $($lc.ServiceStart), CleanBatch runs $($lc.CleanupRuns) removing $($lc.SessionsCleaned) sessions, noise lines skipped $($lc.Noise)$setTxt"
        }
        $db = [string]$n.DatabaseServer
        Add-Check 'K9b' $(if ($db -match '^(?i)tcp:') { 'PASS' } else { 'CHECK' }) "Catalog server set as tcp:<listener> in Configuration Manager, $nm" "configured value: $db"
        $to = if ($n.Config) { [string]$n.Config.DatabaseQueryTimeout } else { $null }
        $toLog = if ($n.LogScan -and $n.LogScan.Settings) { [string]$n.LogScan.Settings.DatabaseQueryTimeout } else { $null }
        $toEff = if ($to) { $to } else { $toLog }
        Add-Check 'K10a' $(if ($toEff -eq '120') { 'PASS' } elseif ($toEff) { 'FAIL' } else { 'CHECK' }) "DatabaseQueryTimeout = 120, $nm" "found: $(if ($to) { "$to (at $($n.Config.DatabaseQueryTimeoutPath))" } else { 'not in the config file or config unreadable' })$(if ($n.LogScan -and $n.LogScan.Settings -and $n.LogScan.Settings.DatabaseQueryTimeout) { "; SSRS logged at its last start: $($n.LogScan.Settings.DatabaseQueryTimeout)" })"
    }
    $hashes = @($report.Nodes | Where-Object { $_.Config -and $_.Config.MachineKey.Present } | ForEach-Object { $_.Config.MachineKey.Hash })
    if ($report.Nodes.Count -gt 1) {
        Add-Check 'K10b' $(if ($hashes.Count -eq $report.Nodes.Count -and @($hashes | Select-Object -Unique).Count -eq 1) { 'PASS' } else { 'FAIL' }) 'MachineKey identical on all nodes (hash)' "$($hashes.Count) of $($report.Nodes.Count) nodes readable, $(@($hashes | Select-Object -Unique).Count) distinct hash(es)"
    } else {
        Add-Check 'K10b' 'CHECK' 'MachineKey identical on all nodes (hash)' 'only one node given: add the other node to -ComputerName'
    }
    $f5 = $report.F5Persistence
    $k5name = 'F5 sticky sessions (persistence cookie on the VIP, tested from this machine)'
    if (-not $f5) { Add-Check 'K5' 'MANUAL' 'F5 sticky sessions (persistence profile on the VIP)' 'skipped (-PersistenceRequests 0). F5 owner: tmsh list ltm virtual <vs> persist' }
    elseif (-not @($f5.Requests).Count) { Add-Check 'K5' 'CHECK' $k5name "could not test: $($f5.Error)" }
    else {
        $nodeOf = { param($m) if ($m -match '^([\d.]+):') { $ip = $Matches[1]; if ($f5.NodeByIp.Contains($ip)) { "$m = $($f5.NodeByIp[$ip])" } else { "$m (not a node IP seen by this script)" } } else { $m } }
        $withCookie = @($f5.Requests | Where-Object { $_.Cookie })
        $values = @($withCookie | ForEach-Object { $_.ValueHash } | Select-Object -Unique)
        $freshMembers = @($f5.FreshSessions | Where-Object { $_.Member } | ForEach-Object { & $nodeOf $_.Member } | Select-Object -Unique)
        $freshText = if ($freshMembers.Count) { " Fresh sessions landed on: $($freshMembers -join '; ')." } else { '' }
        $errText = if ($f5.Error) { " (stopped early: $($f5.Error))" } else { '' }
        if (-not $withCookie.Count) {
            Add-Check 'K5' 'CHECK' $k5name "no BIGipServer cookie in $(@($f5.Requests).Count) request(s): persistence is by source address or there is none. With a priority-group pool all users land on one node anyway; before round robin, ask the F5 owner (tmsh list ltm virtual <vs> persist).$errText"
        } elseif ($values.Count -eq 1 -and $withCookie.Count -eq @($f5.Requests).Count) {
            Add-Check 'K5' 'PASS' $k5name "cookie $($withCookie[0].Cookie) stayed the same for all $($withCookie.Count) requests; member $(& $nodeOf $withCookie[0].Member).$freshText$errText"
        } else {
            Add-Check 'K5' 'FAIL' $k5name "persistence cookie changed or went missing within one session ($($values.Count) value(s) in $(@($f5.Requests).Count) requests): users can jump between nodes.$freshText$errText"
        }
    }
    Add-Check 'K4*' 'MANUAL' 'Purge and restart before K4 counts' 'klist -li 0x3e7 purge, or restart the ReportServer service (drained), then open a few reports and re-run this script'
} else {
    Write-Warning 'No listener name (give -ListenerName); skipping the Kerberos checks.'
}
$sp = $report.SystemProperties
$k13name = 'SessionAccessTimeout not shorter than SessionTimeout (idle sessions expire after SessionAccessTimeout)'
$logSet = @($report.Nodes | Where-Object { $_.LogScan -and $_.LogScan.Settings -and $_.LogScan.Settings.SessionAccessTimeout } | Select-Object -First 1)
if ($sp.Error -and -not $logSet.Count) { Add-Check 'K13' 'CHECK' $k13name "could not read the system properties: $($sp.Error). Alternative: SSMS > Reporting Services > Server Properties > Advanced, or SELECT Name, Value FROM dbo.ConfigurationInfo WHERE Name LIKE 'Session%'" }
else {
    if ($sp.Error) {
        # SOAP failed: use what SSRS wrote to its log at the last start ("Initializing SessionAccessTimeout to ...")
        $ls = $logSet[0].LogScan.Settings
        $st = if ($ls.SessionTimeout) { [int]$ls.SessionTimeout } else { 600 }
        $sa = [int]$ls.SessionAccessTimeout
        $desc = "from the SSRS log of $($logSet[0].Computer) at its last start (SOAP failed: $($sp.Error)): SessionTimeout $st s, SessionAccessTimeout $sa s"
    } else {
        $st = if ($sp.NotSet -contains 'SessionTimeout') { 600 } else { [int]$sp.Values['SessionTimeout'] }
        $sa = if ($sp.NotSet -contains 'SessionAccessTimeout') { 600 } else { [int]$sp.Values['SessionAccessTimeout'] }
        $desc = "SessionTimeout $st s$(if ($sp.NotSet -contains 'SessionTimeout') { ' (not set, default)' }), SessionAccessTimeout $sa s$(if ($sp.NotSet -contains 'SessionAccessTimeout') { ' (not set, default)' })"
    }
    if ($sa -lt $st) { Add-Check 'K13' 'CHECK' $k13name "$desc`: a session idle longer than $([math]::Round($sa / 60)) min is gone although SessionTimeout allows $([math]::Round($st / 60)) min; paging/export after that gives rsExecutionNotFound. Fix: set SessionAccessTimeout = $st (SSMS > Reporting Services > Server Properties > Advanced)." }
    else { Add-Check 'K13' 'PASS' $k13name $desc }
}

# K15: how long the failed sessions were idle before the error (needs the K15 query above)
$k15name = 'Failed sessions were idle longer than the session timeouts (normal expiry, not lost while in use)'
# @() outside the if: an if returns a one-element array as the element (an OrderedDictionary, whose [0] is its first value)
$k15q = @(if ($report.Sql) { $report.Sql.Queries | Where-Object { $_.Name -like 'Failed sessions*' } })
$fsCount = @($report.Nodes | ForEach-Object { if ($_.LogScan) { [int]$_.LogScan.FailedSessionsTotal } }) | Measure-Object -Sum
if (-not @($report.Nodes | Where-Object { $_.LogScan }).Count) { Add-Check 'K15' 'CHECK' $k15name 'log scan not available on any node' }
elseif (-not $fsCount.Sum) { Add-Check 'K15' 'PASS' $k15name 'no failed sessions in the SSRS logs' }
elseif (-not $k15q.Count -or $k15q[0].Error) { Add-Check 'K15' 'CHECK' $k15name "$($fsCount.Sum) failed session(s) in the logs; ExecutionLog3 lookup not available$(if ($k15q.Count) { ": $($k15q[0].Error)" })" }
else {
    $stK = if ($sp -and -not $sp.Error -and $sp.Values -and $sp.Values['SessionTimeout']) { [int]$sp.Values['SessionTimeout'] } else { 7200 }
    $parts = @(); $lost = 0
    foreach ($grp in @($k15q[0].Rows | Group-Object Node, Kind)) {
        $first = $grp.Group[0]
        # SessionAccessTimeout this node had loaded when the error happened
        $nd = @($report.Nodes | Where-Object { $_.Computer -eq $first.Node } | Select-Object -First 1)
        $hist = if ($nd.Count -and $nd[0].LogScan) { @($nd[0].LogScan.SettingHistory | Where-Object { $_.Name -eq 'SessionAccessTimeout' -and $_.Time }) } else { @() }
        $b = [ordered]@{ 'not in ExecutionLog3' = 0; 'idle < SessionAccessTimeout (lost while in use)' = 0; 'idle >= SessionAccessTimeout' = 0; "idle >= SessionTimeout ($stK s)" = 0 }
        foreach ($row in $grp.Group) {
            $saAt = 600
            foreach ($h in $hist) { if ($h.Time -le $row.FirstError) { $saAt = [int]$h.Value } }
            if (-not [int]$row.Requests -or $null -eq $row.IdleSec) { $b['not in ExecutionLog3']++ }
            elseif ([int]$row.IdleSec -ge $stK) { $b["idle >= SessionTimeout ($stK s)"]++ }
            elseif ([int]$row.IdleSec -ge $saAt) { $b['idle >= SessionAccessTimeout']++ }
            else { $b['idle < SessionAccessTimeout (lost while in use)']++ }
        }
        $parts += "$($first.Node) $($first.Kind): $($grp.Count) session(s): " + ((@($b.Keys | Where-Object { $b[$_] }) | ForEach-Object { "$($b[$_]) $_" }) -join ', ')
        $lost += $b['idle < SessionAccessTimeout (lost while in use)']
    }
    $shown = @($k15q[0].Rows).Count
    $note = if ($fsCount.Sum -gt $shown) { " (latest $shown of $($fsCount.Sum) looked up)" } else { '' }
    Add-Check 'K15' $(if ($lost) { 'CHECK' } else { 'PASS' }) $k15name "$($parts -join '; ')$note. Idle = error time minus the end of the last request ExecutionLog3 has for that session; NotOwner sessions belonged to another user (F5 OneConnect).$(if ($lost) { ' Sessions lost while in use: see the K15 table in the catalog section.' })"
}
$report.Kerberos = $kerb

# ---------------------------------------------------------------------------
# 4. Anonymize: every server name, IP, domain, account, AD path, URL host,
#    GUID and report path becomes a token (NODE1, SQLHOST1, VIP1, IP1, DN1, ...).
#    The same value always gets the same token, so nodes can still be compared.
#    The token-to-value map goes to a separate private file.
# ---------------------------------------------------------------------------
$script:TokenOf  = New-Object 'System.Collections.Generic.Dictionary[string,string]' ([StringComparer]::OrdinalIgnoreCase)
$script:Counter  = @{}
$script:MapRows  = New-Object System.Collections.Generic.List[object]
$script:Known    = New-Object System.Collections.Generic.List[object]   # literal names to replace
$builtinDomains  = '^(NT SERVICE|NT AUTHORITY|BUILTIN|NT VIRTUAL MACHINE|IIS APPPOOL|Window Manager|Font Driver Host)$'
$fileExtensions  = '^(config|json|txt|exe|dll|bak|log|ps1|psd1|psm1|mdf|ldf|ndf|xml|csv|crt|key|pem|pfx|cer|rdl|rds|rsd|aspx|asmx|svc|html?|js|css|sh|app)$'

function Get-Token([string]$Kind, [string]$Value) {
    $k = "$Kind|$Value"
    if (-not $script:TokenOf.ContainsKey($k)) {
        $script:Counter[$Kind] = 1 + [int]$script:Counter[$Kind]
        $t = "$Kind$($script:Counter[$Kind])"
        $script:TokenOf[$k] = $t
        $script:MapRows.Add([pscustomobject]@{ Token = $t; Kind = $Kind; Value = $Value })
    }
    $script:TokenOf[$k]
}

function Test-IPAddress([string]$s) {
    $ip = $null
    [System.Net.IPAddress]::TryParse($s, [ref]$ip) -and $s -match '[.:]'
}

# A host is keyed by its first label, so "web01" and "web01.contoso.com" get the same token.
function Register-Host([string]$Name, [string]$Kind) {
    if (-not $Name) { return }
    $Name = $Name.Trim().TrimStart('\')
    if ($Name -in @('.', 'localhost', '(local)', '+', '*') -or (Test-IPAddress $Name)) { return }
    $short = $Name.Split('.')[0]
    if ($short.Length -lt 3) { return }
    $existing = $script:MapRows | Where-Object { $_.Value -ieq $short -and $_.Kind -in 'NODE', 'SQLHOST', 'VIP', 'HOST', 'DOMAIN' } | Select-Object -First 1
    $token = if ($existing) { $existing.Token } else { Get-Token $Kind $short }
    $script:Known.Add([pscustomobject]@{ Value = $short; Token = $token })
}

# A literal name to replace in the report; names under 3 characters are too common
function Add-Known([string]$Kind, [string]$Value) {
    if ($Value.Length -ge 3) { $script:Known.Add([pscustomobject]@{ Value = $Value; Token = (Get-Token $Kind $Value) }) }
}

function Register-SqlInstance([string]$Name) {
    if (-not $Name) { return }
    $hostPart = ($Name -split '[\\,]')[0]
    Register-Host $hostPart 'SQLHOST'
    if ($Name -match '\\([^,]+)') {
        $inst = $Matches[1]
        if ($inst -ne 'MSSQLSERVER') { Add-Known 'SQLINSTANCE' $inst }
    }
}

function Register-Account([string]$Account) {
    if (-not $Account) { return }
    if ($Account -match '^(.+?)\\(.+)$') {
        $dom = $Matches[1]; $user = $Matches[2]
        if ($dom -match $builtinDomains) { return }
        Register-Host $dom 'DOMAIN'
        Add-Known 'ACCOUNT' $user
    } elseif ($Account -match '^(.+)@(.+)$') {
        Add-Known 'ACCOUNT' $Matches[1]
        Register-Host $Matches[2] 'DOMAIN'
    }
}

# Token for a host name: the known token if its first label is known, else an IP or HOST token.
function Resolve-HostToken([string]$Name) {
    if ($Name -in @('+', '*', 'localhost') -or $Name -match '^(NODE|SQLHOST|VIP|HOST|DOMAIN|IP)\d+$') { return $Name }
    if (Test-IPAddress $Name) { return Get-Token 'IP' $Name }
    $short = $Name.Split('.')[0]
    $k = $script:Known | Where-Object { $_.Value -ieq $short } | Select-Object -First 1
    if ($k) { $k.Token } else { Get-Token 'HOST' $short }
}

function Protect-Text([string]$Text) {
    if (-not $Text) { return $Text }
    $s = $Text

    # 1. AD distinguished names (CN=...,OU=...,DC=...), before anything inside them is replaced
    $s = [regex]::Replace($s, '(?i)\b(?:(?:CN|OU|O|L|C|ST)=[^,"\r\n]+?,\s*)*DC=[A-Za-z0-9-]+(?:,\s*DC=[A-Za-z0-9-]+)*',
        { param($m) Get-Token 'DN' $m.Value })

    # 2. User principal names and e-mail addresses
    $s = [regex]::Replace($s, '\b[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+\b',
        { param($m) Get-Token 'UPN' $m.Value })

    # 3. Known names, longest first. A host name also swallows any DNS suffix after it.
    #    Not after "/" (so the /Reports path is not taken for a host called "reports");
    #    SPNs and URLs are handled next.
    foreach ($k in ($script:Known | Sort-Object { $_.Value.Length } -Descending)) {
        $pattern = '(?<![A-Za-z0-9_./-])' + [regex]::Escape($k.Value) + '(?:\.[A-Za-z0-9_-]+)*(?![A-Za-z0-9_-])'
        $s = [regex]::Replace($s, $pattern, $k.Token, 'IgnoreCase')
    }

    # 4. SPNs (HTTP/host, MSSQLSvc/host:1433, ...), UNC paths and URL hosts
    $s = [regex]::Replace($s, '\b(HTTP|HOST|MSSQLSvc|RestrictedKrbHost|WSMAN|TERMSRV|ldap|cifs|GC|DNS)/([A-Za-z][A-Za-z0-9_.-]*)', {
        param($m) $m.Groups[1].Value + '/' + (Resolve-HostToken $m.Groups[2].Value)
    }, 'IgnoreCase')
    #    A UNC path starts a value (\\server\share, or \\\\server\\share inside JSON);
    #    "C:\Users" is not one.
    $s = [regex]::Replace($s, '(?<=(?:^|[\s"''=(,])(?:\\\\\\\\|\\\\))[A-Za-z0-9_.-]+(?=\\)', {
        param($m) Resolve-HostToken $m.Value
    }, 'Multiline')
    $s = [regex]::Replace($s, '(?i)(?<=\bhttps?://)[^/:\s\[\]"''<>]+', { param($m) Resolve-HostToken $m.Value })

    # 5. GUIDs (InstallationIDs): same GUID, same token, so duplicates stay visible
    $s = [regex]::Replace($s, '(?i)\b[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\b',
        { param($m) Get-Token 'GUID' $m.Value.ToLowerInvariant() })

    # 6. IP addresses, line by line, skipping version lines (16.0.1.2 is a version, not an IP)
    $lines = $s -split "`n"
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -match '(?i)version|PSVersion|"PowerShell"') { continue }
        $lines[$i] = [regex]::Replace($lines[$i], '(?<![\d.])(?:(?:25[0-5]|2[0-4]\d|1?\d?\d)\.){3}(?:25[0-5]|2[0-4]\d|1?\d?\d)(?![\d.])', {
            param($m)
            if ($m.Value -in @('0.0.0.0', '127.0.0.1') -or $m.Value -like '255.*') { $m.Value } else { Get-Token 'IP' $m.Value }
        })
        $lines[$i] = [regex]::Replace($lines[$i], '(?i)(?<![0-9a-f:])(?:[0-9a-f]{0,4}:){2,7}[0-9a-f]{0,4}(?:%\d+)?(?![0-9a-f:])', {
            param($m)
            $v = $m.Value
            $colons = ($v.ToCharArray() | Where-Object { $_ -eq ':' }).Count
            if (($colons -ge 3 -or $v.Contains('::')) -and $v -match '[0-9a-f]' -and (Test-IPAddress ($v -replace '%\d+$', ''))) { Get-Token 'IP' $v } else { $v }
        })
    }
    $s = $lines -join "`n"

    # 7. Any other DNS name, keeping a file extension: three or more labels, or two with an
    #    alphabetic TLD. Version numbers (v16.0.1) and .NET type names are left alone.
    $s = [regex]::Replace($s, '(?<![A-Za-z0-9_.-])[A-Za-z0-9_-]*[A-Za-z][A-Za-z0-9_-]*(?:\.[A-Za-z0-9_-]+)+(?![A-Za-z0-9_-])', {
        param($m)
        $labels = @($m.Value.Split('.'))
        $ext = ''
        if ($labels[-1] -match $fileExtensions) { $ext = '.' + $labels[-1]; $labels = @($labels[0..($labels.Count - 2)]) }
        if ($labels.Count -lt 2) { return $m.Value }
        if ($labels[0] -match '^(System|Microsoft|Windows|dbo|sys|INFORMATION_SCHEMA)$') { return $m.Value }
        if (@($labels[1..($labels.Count - 1)] | Where-Object { $_ -notmatch '^\d+$' }).Count -eq 0) { return $m.Value }
        if ($labels.Count -eq 2 -and $labels[-1] -notmatch '^[A-Za-z]{2,24}$') { return $m.Value }
        (Get-Token 'HOST' $labels[0]) + $ext
    })
    $s
}

$Anonymize = -not $ShowNames
if ($Anonymize) {
    if ($VipFqdn) { Register-Host $VipFqdn 'VIP' }
    foreach ($n in $report.Nodes) {
        Register-Host $n.Computer 'NODE'
        Register-SqlInstance $n.DatabaseServer
        Register-Account $n.ServiceAccount
        if ($n.Service) { Register-Account $n.Service.StartName }
        if ($n.Config) {
            foreach ($h in @($n.Config.Hostname)) { Register-Host $h 'HOST' }
            foreach ($u in @($n.Config.UrlReservations)) { Register-Account $u.Account }
        }
        if ($n.Loopback) { foreach ($h in @($n.Loopback.BackConnectionHostNames)) { Register-Host $h 'HOST' } }
        # Report paths in the K16 log rows: the same token as in ExecutionLog3
        if ($n.LogScan) { foreach ($re in @($n.LogScan.ReportErrors)) { if ($re -and $re.ItemPath) { $re.ItemPath = Get-Token 'REPORT' $re.ItemPath } } }
        # Accounts named in log lines and events (e.g. 'does not belong to DOMAIN\user')
        $logText = (@($n.LogScan.Recent | ForEach-Object { $_.Line; $_.Before }) + @($n.LogScan.ReportErrors | ForEach-Object { $_.Error }) + @($n.Events | ForEach-Object { $_.Message })) -join "`n"
        #     Only where SSRS names a user, so path parts such as SSRS\LogFiles are not taken for DOMAIN\user.
        foreach ($m in [regex]::Matches($logText, "(?i)(?:belong to|User:|userName:|for user)\s+'?([A-Za-z][A-Za-z0-9-]{1,30}\\[A-Za-z0-9._$-]{2,64})")) {
            if ((($m.Groups[1].Value -split '\\')[0]) -notmatch $builtinDomains) { Register-Account $m.Groups[1].Value }
        }
    }
    Register-SqlInstance $SqlInstance
    Register-Account $ServiceAccount
    Register-Account $SqlServiceAccount
    Register-Host $ListenerName 'SQLHOST'
    Register-Host $env:COMPUTERNAME 'HOST'
    $allQueries = @()
    if ($report.Sql) { $allQueries += @($report.Sql.Queries) }
    if ($report.Kerberos) { $allQueries += @($report.Kerberos.Queries) }
    if ($allQueries.Count) {
        foreach ($qr in $allQueries) {
            foreach ($row in $qr.Rows) {
                foreach ($col in 'MachineName', 'InstanceName', 'ServerName') {
                    # dbo.Keys.InstanceName is the bare instance name (SSRS), not a machine: only HOST\INSTANCE names a node.
                    if ($col -eq 'InstanceName' -and [string]$row.$col -notmatch '\\') { continue }
                    if ($row.PSObject.Properties[$col] -and $row.$col) { Register-Host (($row.$col -split '\\')[0]) 'NODE' }
                }
                # Report paths can name departments or customers: replace them outright.
                if ($row.PSObject.Properties['ItemPath'] -and $row.ItemPath -and $row.ItemPath -ne '(none)') { $row.ItemPath = Get-Token 'REPORT' $row.ItemPath }
                if ($row.PSObject.Properties['SharedPath'] -and $row.SharedPath) { $row.SharedPath = Get-Token 'DATASOURCE' $row.SharedPath }
                if ($row.PSObject.Properties['UserName'] -and $row.UserName) { $row.UserName = Get-Token 'USER' $row.UserName }
            }
        }
    }
    if ($report.Dns -and $report.Dns.Addresses) { foreach ($a in $report.Dns.Addresses) { [void](Get-Token 'IP' $a) } }
}

# K16: report-side problems (after anonymizing, so the detail names REPORT tokens, not report paths)
$k16name = 'Report-side errors: dataset, data source, parameter and subscription failures (fixed in the report or its source, not the infrastructure)'
# @() around each call: a scriptblock returns a one-element array as the element (an OrderedDictionary)
$getQ = { param($p) if ($report.Sql) { $report.Sql.Queries | Where-Object { $_.Name -like "$p*" } } }
$k16parts = @(); $k16found = 0; $k16avail = 0
foreach ($n in @($report.Nodes | Where-Object { $_.LogScan })) {
    $k16avail++
    $tot = [int]$n.LogScan.ReportErrorsTotal
    if ($tot) {
        $k16found += $tot
        $top = @(@($n.LogScan.ReportErrors) | Select-Object -First 3 | ForEach-Object {
            $e1 = [string]$_.Error; if ($e1.Length -gt 90) { $e1 = $e1.Substring(0, 90) + '...' }
            "$(if ($_.ItemPath) { $_.ItemPath } else { 'report unknown' }) $($_.What)$(if ($_.Dataset) { " dataset '$($_.Dataset)'" }) $($_.Hits)x ($e1)"
        })
        $k16parts += "$($n.Computer) log: $tot report failure(s), $(@($n.LogScan.ReportErrors).Count) distinct; top: $($top -join '; ')"
    } else { $k16parts += "$($n.Computer) log: no report failures" }
}
$qFail = @(& $getQ 'Failed runs per report')
if ($qFail.Count -and -not $qFail[0].Error) {
    $k16avail++
    $fr = @($qFail[0].Rows)
    $sumF = ($fr | Measure-Object -Property Failed -Sum).Sum
    if ($fr.Count) {
        $k16found += [int]$sumF
        $k16parts += "ExecutionLog3: $([int]$sumF) failed run(s) in $(@($fr | Select-Object -ExpandProperty ItemPath -Unique).Count) report(s); top: " + ((@($fr | Select-Object -First 3) | ForEach-Object { "$($_.ItemPath) $($_.Status) $($_.Failed) of $($_.Runs)" }) -join '; ')
    } else { $k16parts += 'ExecutionLog3: no failed runs' }
}
$qDs = @(& $getQ 'Data sources:')
if ($qDs.Count -and -not $qDs[0].Error) {
    $k16avail++
    $broken = @($qDs[0].Rows | Where-Object { $_.Problem })
    $k16found += $broken.Count
    $k16parts += "$($broken.Count) broken data source reference(s)"
}
$qSub = @(& $getQ 'Subscriptions whose')
if ($qSub.Count -and -not $qSub[0].Error) {
    $k16avail++
    $k16found += @($qSub[0].Rows).Count
    $k16parts += "$(@($qSub[0].Rows).Count) subscription(s) whose last run failed"
}
if (-not $k16avail) { Add-Check 'K16' 'CHECK' $k16name 'no log scan and no catalog access' }
elseif (-not $k16found) { Add-Check 'K16' 'PASS' $k16name ($k16parts -join '; ') }
else { Add-Check 'K16' 'CHECK' $k16name "$($k16parts -join '; '). Tables: 'Report errors in the logs' in each node section, and the K16 queries in the catalog section. The MAP-PRIVATE file names the reports." }

# ---------------------------------------------------------------------------
# 5. Write the report
# ---------------------------------------------------------------------------
$stamp    = Get-Date -Format 'yyyyMMdd-HHmmss'
$jsonPath = Join-Path $OutputFolder "SsrsNlbConfig-$stamp.json"
$txtPath  = Join-Path $OutputFolder "SsrsNlbConfig-$stamp.txt"
$mapPath  = Join-Path $OutputFolder "SsrsNlbConfig-$stamp-MAP-PRIVATE.csv"

$jsonText = $report | ConvertTo-Json -Depth 8
if ($Anonymize) { $jsonText = Protect-Text $jsonText }
$jsonText | Set-Content -LiteralPath $jsonPath -Encoding UTF8

$sb = New-Object System.Text.StringBuilder
function Add-Line([string]$s = '') { [void]$sb.AppendLine($s) }
function Add-Block($obj) { [void]$sb.AppendLine((($obj | Out-String -Width 220).Trim("`r", "`n"))) }
function Add-Header([string]$Title) { Add-Line ('=' * 78); Add-Line $Title; Add-Line ('=' * 78) }

Add-Line "$($report.Tool)  generated $($report.Generated) on $($report.RunFrom) (PowerShell $($report.PowerShell))"
Add-Line 'Read-only report. MachineKey values are shown as a hash only.'
Add-Line

foreach ($n in $report.Nodes) {
    Add-Header "NODE $($n.Computer)"
    Add-Block ([pscustomobject]@{
        OS             = $n.OS
        Edition        = $n.Edition
        Version        = $n.Version
        Instance       = $n.InstanceName
        Catalog        = if ($n.DatabaseServer) { "$($n.DatabaseServer) / $($n.DatabaseName)" } else { $null }
        ServiceAccount = $n.ServiceAccount
        ServiceState   = if ($n.Service) { "$($n.Service.State), $($n.Service.StartMode), runs as $($n.Service.StartName)" } else { $null }
        ConfigPath     = $n.ConfigPath
    } | Format-List)
    if ($n.Config) {
        $cfg = $n.Config
        Add-Line '-- RSReportServer.config'
        Add-Block ([pscustomobject]@{
            LastWriteTime        = $cfg.LastWriteTime
            ReadOnly             = $cfg.ReadOnly
            InstallationID       = $cfg.InstallationID
            Hostname             = $cfg.Hostname
            UrlRoot              = $cfg.UrlRoot
            ReportServerUrl      = $cfg.ReportServerUrl
            AuthenticationTypes  = ($cfg.AuthenticationTypes -join ', ')
            ExtProtectionLevel   = $cfg.ExtendedProtectionLevel
            ExtProtectionScenario= $cfg.ExtendedProtectionScenario
            MachineKey           = if ($cfg.MachineKey.Present) {
                                      "present, hash $($cfg.MachineKey.Hash), $($cfg.MachineKey.Validation)/$($cfg.MachineKey.Decryption), key lengths $($cfg.MachineKey.ValidationKeyLength)/$($cfg.MachineKey.DecryptionKeyLength)"
                                   } else { 'not present' }
            Backups              = ($cfg.Backups -join ', ')
        } | Format-List)
        if ($cfg.UrlReservations) {
            Add-Line '-- URL reservations'
            Add-Block ($cfg.UrlReservations | ForEach-Object { [pscustomobject]@{ Application = $_.Application; Url = $_.Url; Account = $_.Account } } | Format-Table -AutoSize)
        }
    }
    if ($n.Loopback) {
        Add-Line '-- Loopback check'
        Add-Block ([pscustomobject]@{
            DisableLoopbackCheck    = $n.Loopback.DisableLoopbackCheck
            BackConnectionHostNames = ($n.Loopback.BackConnectionHostNames -join ', ')
        } | Format-List)
    }
    if ($n.SqlTransport) {
        Add-Line '-- SSRS to SQL transport (live TCP connections of the SSRS process)'
        Add-Block ([pscustomobject]@{
            CatalogServer       = $n.DatabaseServer
            Prefix              = $n.SqlTransport.Prefix
            CatalogHostIsLocal  = $n.SqlTransport.HostIsLocal
            LocalSqlRunning     = $n.SqlTransport.LocalSqlService
            TcpToSqlPort        = $n.SqlTransport.TcpToSqlPort
            ToThisMachineItself = $n.SqlTransport.LoopbackOrLocal
            RemoteAddresses     = (@($n.SqlTransport.RemoteAddresses) -join ', ')
            CatalogResolvesTo   = (@($n.SqlTransport.HostAddresses) -join ', ')
            LocalIPv4           = (@($n.SqlTransport.LocalIPv4) -join ', ')
            SqlListenPorts      = (@($n.SqlTransport.SqlListenPorts) -join ', ')
            SsrsProcesses       = (@($n.SqlTransport.SsrsProcesses) -join ', ')
            NetstatRows         = $n.SqlTransport.NetstatRows
        } | Format-List)
        if (@($n.SqlTransport.PortConnections).Count) {
            Add-Line "-- All established connections on port $SqlPort, by process (Client = connects out, Server = local SQL accepts)"
            Add-Block (@($n.SqlTransport.PortConnections) | ForEach-Object { [pscustomobject]@{ Process = $_.Process; PID = $_.PID; Side = $_.Side; Count = $_.Count; Peers = (@($_.Peers) -join ', ') } } | Format-Table -AutoSize)
        } else {
            Add-Line "-- All established connections on port ${SqlPort}: none"
        }
    }
    if ($n.ServiceTickets) {
        Add-Line '-- Kerberos tickets of the service account (MSSQLSvc only)'
        Add-Block ([pscustomobject]@{
            LogonSessions = $n.ServiceTickets.Sessions
            MssqlTickets  = ($n.ServiceTickets.MssqlTickets -join ', ')
        } | Format-List)
    }
    if ($n.LogScan) {
        $ls = $n.LogScan
        Add-Line "-- SSRS logs, last $($ls.Days) days: $($ls.Files) file(s), oldest written $($ls.OldestFileWritten)"
        foreach ($fn in @($ls.FileNames)) { Add-Line "   $fn" }
        Add-Block ($ls.Counts | Format-List)
        if ($ls.Settings -and @($ls.Settings.PSObject.Properties).Count) {
            Add-Line '-- Settings SSRS logged at its last start (Initializing ...)'
            Add-Block ($ls.Settings | Format-List)
        }
        if (@($ls.SettingHistory).Count) {
            Add-Line '-- Session and timeout settings as SSRS loaded them (first value seen, then each change)'
            Add-Block (@($ls.SettingHistory) | ForEach-Object { [pscustomobject]@{ Time = $_.Time; Name = $_.Name; Value = $_.Value; Previous = $_.Previous; File = $_.File } } | Format-Table -AutoSize)
        }
        if ([int]$ls.FailedSessionsTotal) {
            Add-Line "-- Failed sessions in the logs: $($ls.FailedSessionsTotal) (latest 30; all of them, up to 300, are looked up in the catalog section, K15)"
            Add-Block (@($ls.FailedSessions) | Select-Object -First 30 | ForEach-Object { [pscustomobject]@{ SessionId = $_.SessionId; Kind = $_.Kind; FirstError = $_.FirstError; LastError = $_.LastError; Errors = $_.Errors } } | Format-Table -AutoSize)
        }
        if ([int]$ls.ReportErrorsTotal) {
            Add-Line "-- Report errors in the logs (K16): $($ls.ReportErrorsTotal) failure(s), $(@($ls.ReportErrors).Count) distinct, most frequent first (Subscription = scheduled run)"
            foreach ($re in @(@($ls.ReportErrors) | Select-Object -First 40)) {
                Add-Line ('   {0,4}x  {1} .. {2}  {3}  {4}  {5}{6}{7}{8}' -f $re.Hits, $re.First, $re.Last, $(if ($re.ItemPath) { $re.ItemPath } else { '(report unknown)' }), $re.Source, $re.What,
                    $(if ($re.Dataset) { "  dataset '$($re.Dataset)'" }), $(if ($re.DataSource) { "  data source '$($re.DataSource)'" }), $(if ($re.Codes) { "  [$($re.Codes)]" }))
                if ($re.Error) { Add-Line "          $($re.Error)" }
            }
        }
        $probHours = @($ls.Hours | Where-Object { @($_.PSObject.Properties | Where-Object { $_.Name -notin 'Hour', 'SessionsCleaned' }).Count })
        if ($probHours.Count) {
            Add-Line '-- Hours with problems (SessionsCleaned = sessions removed by CleanBatch in that hour)'
            $cols = @('Hour') + @($probHours | ForEach-Object { $_.PSObject.Properties.Name } | Where-Object { $_ -ne 'Hour' } | Select-Object -Unique) + @('SessionsCleaned')
            Add-Block (@($probHours | ForEach-Object { $h = $_; $o = [ordered]@{}; foreach ($c in ($cols | Select-Object -Unique)) { $o[$c] = $h.$c }; [pscustomobject]$o }) | Format-Table -AutoSize)
        }
        if (@($ls.Recent).Count) {
            Add-Line "-- Latest $(@($ls.Recent).Count) matching lines (noise excluded, item paths masked)"
            foreach ($rl in @($ls.Recent)) {
                foreach ($bl in @(@($rl.Before) | Where-Object { $_ })) { Add-Line "     | $bl" }
                Add-Line "   [$($rl.Category)] $($rl.Line)"
            }
        }
    }
    if (@($n.Events).Count) {
        Add-Line "-- Windows events (SSRS errors/warnings, service start/stop), newest first"
        Add-Block (@($n.Events) | ForEach-Object { [pscustomobject]@{ Time = $_.Time; Log = $_.Log; Id = $_.Id; Level = $_.Level; Source = $_.Source; Message = $_.Message } } | Format-Table -AutoSize -Wrap)
    }
    if ($n.Errors) { Add-Line '-- Errors'; foreach ($e in $n.Errors) { Add-Line "   $e" } }
    Add-Line
}

if ($report.Nodes.Count -gt 1) {
    Add-Header 'COMPARISON ACROSS NODES (should match, InstallationID should differ)'
    Add-Block ($report.Nodes | ForEach-Object {
        [pscustomobject]@{
            Node           = $_.Computer
            Version        = $_.Version
            Catalog        = "$($_.DatabaseServer)/$($_.DatabaseName)"
            ServiceAccount = $_.ServiceAccount
            MachineKey     = if ($_.Config -and $_.Config.MachineKey.Present) { $_.Config.MachineKey.Hash } else { '-' }
            Hostname       = if ($_.Config) { $_.Config.Hostname } else { $null }
            UrlRoot        = if ($_.Config) { $_.Config.UrlRoot } else { $null }
            InstallationID = if ($_.Config) { $_.Config.InstallationID } else { $null }
        }
    } | Format-Table -AutoSize)
    $ids = @($report.Nodes | Where-Object { $_.Config -and $_.Config.InstallationID } | ForEach-Object { $_.Config.InstallationID })
    if ($ids.Count -ne @($ids | Select-Object -Unique).Count) { Add-Line '!! Duplicate InstallationID found: see runbook step 0.2 before changing anything.' }
    Add-Line
}

if ($report.Sql) {
    Add-Header "CATALOG $($report.Sql.Instance) / $($report.Sql.Database)"
    foreach ($qr in $report.Sql.Queries) {
        Add-Line "-- $($qr.Name)"
        if ($qr.Error) { Add-Line "   ERROR: $($qr.Error)" }
        elseif (-not $qr.Rows.Count) { Add-Line '   (no rows)' }
        else { Add-Block ($qr.Rows | Format-Table -AutoSize) }
        Add-Line
    }
}

if ($report.Dns -or $report.Spn) {
    Add-Header 'DNS AND SPNs'
    if ($report.Dns) {
        if ($report.Dns.Error) { Add-Line "DNS $($report.Dns.Name): ERROR $($report.Dns.Error)" }
        else { Add-Line "DNS $($report.Dns.Name): $($report.Dns.Addresses -join ', ')" }
        Add-Line
    }
    if ($report.Spn) { foreach ($k in $report.Spn.Keys) { Add-Line "-- setspn for $k"; Add-Line $report.Spn[$k]; Add-Line } }
}

if ($report.F5Persistence) {
    $f5 = $report.F5Persistence
    Add-Header 'F5 PERSISTENCE TEST (K5, from this machine)'
    Add-Line "URL: $($f5.Url)"
    if ($f5.Error) { Add-Line "Error: $($f5.Error)" }
    if (@($f5.Requests).Count) {
        Add-Line '-- one web session (the cookie should not change)'
        Add-Block (@($f5.Requests) | ForEach-Object { [pscustomobject]@{ N = $_.N; Status = $_.Status; Ms = $_.Ms; Cookie = $_.Cookie; Member = $_.Member } } | Format-Table -AutoSize)
    }
    if (@($f5.FreshSessions).Count) {
        Add-Line '-- fresh session each time (shows where new users land)'
        Add-Block (@($f5.FreshSessions) | ForEach-Object { [pscustomobject]@{ N = $_.N; Status = $_.Status; Cookie = $_.Cookie; Member = $_.Member } } | Format-Table -AutoSize)
    }
    Add-Line
}

if ($report.SystemProperties) {
    $sp = $report.SystemProperties
    Add-Header 'SSRS SYSTEM PROPERTIES (K13, SOAP GetSystemProperties)'
    Add-Line "URL: $($sp.Url)"
    if ($sp.Error) { Add-Line "Error: $($sp.Error)" }
    foreach ($k in $sp.Values.Keys) { Add-Line ("{0,-22} {1}" -f $k, $sp.Values[$k]) }
    foreach ($k in $sp.NotSet) { Add-Line ("{0,-22} not set (default 600)" -f $k) }
    Add-Line
}

if ($report.Kerberos -and $report.Kerberos.Checks.Count) {
    Add-Header 'KERBEROS CHECKS (action plan of 21 Dec 2026)'
    foreach ($ck in $report.Kerberos.Checks) {
        Add-Line ('[{0,-6}] {1,-4} {2}' -f $ck.Result, $ck.Id, $ck.Check)
        if ($ck.Detail) { Add-Line ('                 {0}' -f $ck.Detail) }
    }
    Add-Line
    Add-Line 'PASS = as required. FAIL = fix needed. CHECK = could not decide, read the detail. MANUAL = do by hand.'
    Add-Line
    foreach ($qr in $report.Kerberos.Queries) {
        Add-Line "-- $($qr.Name)"
        if ($qr.Error) { Add-Line "   ERROR: $($qr.Error)" }
        elseif (-not $qr.Rows.Count) { Add-Line '   (no rows)' }
        else { Add-Block ($qr.Rows | Format-Table -AutoSize) }
        Add-Line
    }
    foreach ($k in $report.Kerberos.Spn.Keys) { Add-Line "-- setspn for $k"; Add-Line $report.Kerberos.Spn[$k]; Add-Line }
}

$text = $sb.ToString()
if ($Anonymize) { $text = Protect-Text $text }
$text | Set-Content -LiteralPath $txtPath -Encoding UTF8
$global:PortalReportFiles += @($txtPath, $jsonPath)   # never the MAP-PRIVATE file

Write-Host ''
Write-Host "Report: $txtPath"
Write-Host "Data:   $jsonPath"
if ($Anonymize) {
    $script:MapRows | Sort-Object Kind, Token | Export-Csv -LiteralPath $mapPath -NoTypeInformation -Encoding UTF8
    Write-Host "Map:    $mapPath"
    Write-Host '        The map turns tokens back into real names. Keep it private; share only the report.' -ForegroundColor Yellow
} else {
    Write-Host 'Names are NOT anonymized (-ShowNames). Do not share this report outside your organization.' -ForegroundColor Yellow
}

# ---------------------------------------------------------------------------
# 6. Mail the report (only with -MailTo). Never the MAP file.
# ---------------------------------------------------------------------------
if ($MailTo) {
    $shared = @{}
    $globalHelper = Join-Path $PSScriptRoot '..\Common\Get-GlobalSettings.ps1'
    if (Test-Path -LiteralPath $globalHelper) { . $globalHelper; $shared = Add-GlobalSettings $shared }
    if (-not $PSBoundParameters.ContainsKey('SmtpServer') -and $shared.MailSmtpServer) { $SmtpServer = $shared.MailSmtpServer }
    if (-not $MailFrom) { $MailFrom = $shared.MailFrom }
    $from = if ($MailFrom) { $MailFrom } elseif ($env:USERDNSDOMAIN) { "$($env:USERNAME)@$($env:USERDNSDOMAIN.ToLower())" } else { "$($env:USERNAME)@$($env:COMPUTERNAME)" }
    $checks = @(if ($report.Kerberos) { $report.Kerberos.Checks })
    $nFail  = @($checks | Where-Object { $_.Result -eq 'FAIL' }).Count
    $nCheck = @($checks | Where-Object { $_.Result -eq 'CHECK' }).Count
    $nPass  = @($checks | Where-Object { $_.Result -eq 'PASS' }).Count
    $subject = "Get-SsrsNlbConfig $ScriptVersion $stamp - FAIL $nFail, CHECK $nCheck, PASS $nPass"
    if (-not $Anonymize) {
        $subject += ' (NOT anonymized)'
        Write-Warning 'Mailing a report that is NOT anonymized (-ShowNames).'
    }
    try {
        Send-MailMessage -SmtpServer $SmtpServer -From $from -To $MailTo -Subject $subject -Body $text `
            -Attachments $jsonPath -Encoding ([System.Text.Encoding]::UTF8) -ErrorAction Stop `
            -Port $(if ($shared.MailPort) { [int]$shared.MailPort } else { 25 }) -UseSsl:([bool]$shared.MailUseSsl) -WarningAction SilentlyContinue
        Write-Host "Mailed: $($MailTo -join ', ') via $SmtpServer"
    } catch {
        Write-Warning "Mail via $SmtpServer failed: $($_.Exception.Message). The report is still in $txtPath"
    }
}
exit 0
