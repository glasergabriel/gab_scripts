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
      - ReportServerTempDB file sizes, growth settings and space per table

    Kerberos: SPNs registered for the VIP name and for the SSRS service account.

    Writes a .txt report (for reading) and a .json file (complete data).
    The report contains server, database and account names, but no keys or passwords.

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
    How many days of ExecutionLog3 to summarise. Default 7.

.PARAMETER ConfigPath
    Full path of RSReportServer.config on the nodes, if WMI cannot supply it and SSRS is
    not in the default folder.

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
    [string]$ConfigPath,
    [string]$OutputFolder = (Get-Location).Path
)

$ErrorActionPreference = 'Stop'
$ScriptVersion = '1.0.0'
$script:SqlDown = $false

# ---------------------------------------------------------------------------
# Per-node collection. Runs on the node itself and returns JSON, so nested data
# survives remoting intact.
# ---------------------------------------------------------------------------
$collectNode = {
    param([string]$ConfigOverride)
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
    if ($script:SqlDown) { return [ordered]@{ Name = $Name; Rows = @(); Error = 'skipped: no connection to the catalog server' } }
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
        ($lines | Where-Object { $_ -and $_.Trim() }) -join [Environment]::NewLine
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
            $json = & $collectNode $ConfigPath
        } else {
            $json = Invoke-Command -ComputerName $c -ScriptBlock $collectNode -ArgumentList $ConfigPath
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
# 4. Write the report
# ---------------------------------------------------------------------------
$stamp    = Get-Date -Format 'yyyyMMdd-HHmmss'
$jsonPath = Join-Path $OutputFolder "SsrsNlbConfig-$stamp.json"
$txtPath  = Join-Path $OutputFolder "SsrsNlbConfig-$stamp.txt"

$report | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $jsonPath -Encoding UTF8

$sb = New-Object System.Text.StringBuilder
function Add-Line([string]$s = '') { [void]$sb.AppendLine($s) }
function Add-Block($obj) { [void]$sb.AppendLine((($obj | Out-String -Width 220).Trim("`r", "`n"))) }

Add-Line "$($report.Tool)  generated $($report.Generated) on $($report.RunFrom) (PowerShell $($report.PowerShell))"
Add-Line 'Read-only report. MachineKey values are shown as a hash only.'
Add-Line

foreach ($n in $report.Nodes) {
    Add-Line ('=' * 78)
    Add-Line "NODE $($n.Computer)"
    Add-Line ('=' * 78)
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
    if ($n.Errors) { Add-Line '-- Errors'; foreach ($e in $n.Errors) { Add-Line "   $e" } }
    Add-Line
}

if ($report.Nodes.Count -gt 1) {
    Add-Line ('=' * 78)
    Add-Line 'COMPARISON ACROSS NODES (should match, InstallationID should differ)'
    Add-Line ('=' * 78)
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
    Add-Line ('=' * 78)
    Add-Line "CATALOG $($report.Sql.Instance) / $($report.Sql.Database)"
    Add-Line ('=' * 78)
    foreach ($qr in $report.Sql.Queries) {
        Add-Line "-- $($qr.Name)"
        if ($qr.Error) { Add-Line "   ERROR: $($qr.Error)" }
        elseif (-not $qr.Rows.Count) { Add-Line '   (no rows)' }
        else { Add-Block ($qr.Rows | Format-Table -AutoSize) }
        Add-Line
    }
}

if ($report.Dns -or $report.Spn) {
    Add-Line ('=' * 78)
    Add-Line 'DNS AND SPNs'
    Add-Line ('=' * 78)
    if ($report.Dns) {
        if ($report.Dns.Error) { Add-Line "DNS $($report.Dns.Name): ERROR $($report.Dns.Error)" }
        else { Add-Line "DNS $($report.Dns.Name): $($report.Dns.Addresses -join ', ')" }
        Add-Line
    }
    if ($report.Spn) { foreach ($k in $report.Spn.Keys) { Add-Line "-- setspn for $k"; Add-Line $report.Spn[$k]; Add-Line } }
}

$sb.ToString() | Set-Content -LiteralPath $txtPath -Encoding UTF8
Write-Host ''
Write-Host "Report: $txtPath"
Write-Host "Data:   $jsonPath"
