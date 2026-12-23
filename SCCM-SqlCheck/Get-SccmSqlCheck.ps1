<#
.SYNOPSIS
    Read-only check of a Configuration Manager site server's connection to SQL.
.DESCRIPTION
    Run on the site server, elevated. Reads the site's SQL server and database
    from the registry, lists local SQL and SMS services, and opens one
    connection to the database. Then shows the latest SQL lines of the site's
    smsexec.log and, when SQL Server is on this computer, the latest login,
    SSPI, certificate, encryption and error lines of its ERRORLOG. Last, it
    connects with the drivers the site uses (ODBC 18, MSOLEDBSQL 19), with and
    without certificate validation, and shows the certificate SQL Server loaded.
    It also lists the installed SQL Server drivers with their install dates.
    Changes nothing, except with -AsSystem (see that parameter).
    The connection uses your account and the .NET SqlClient, while the site
    connects with its own account and driver: "Connected OK" does not rule out
    a permission, driver or certificate problem.
    -Debug (common parameter): adds details to the output (PowerShell version,
    full connection error) and mails all of it at the end, with names,
    addresses and paths replaced by placeholders
    (..\Common\Protect-DebugText.ps1). Mail settings come from -MailTo / -MailFrom /
    -SmtpServer or from Get-SccmSqlCheck.settings.psd1 next to the script
    (copy the .example file).
.PARAMETER AsSystem
    Also run the checks as SYSTEM, the account of the site services. Creates a
    temporary scheduled task, and removes it and its output file afterwards.
.PARAMETER MailTo
    Who gets the -Debug mail. Default: MailTo from the settings file.
.PARAMETER MailFrom
    Sender. Default: MailFrom from the settings file, else
    <user>@<DNS domain of the logged-on user>.
.PARAMETER SmtpServer
    SMTP relay (no authentication). Default: MailSmtpServer from the settings
    file, else "email".
.EXAMPLE
    .\Get-SccmSqlCheck.ps1 -Debug
.NOTES
    Exit codes: 0 = connected, 1 = not connected or site settings not found.
    The log sections do not change the exit code: 0 with errors in smsexec.log
    means your account connects and the site still may not.
    A failed mail does not change the exit code.
#>
[CmdletBinding()]
param(
    [switch]$AsSystem,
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

$ScriptVersion = '1.8.0'
$mailDebug = [bool]$PSBoundParameters['Debug']
$DebugPreference = 'SilentlyContinue'
$report = New-Object System.Collections.Generic.List[string]

function Out-Report {
    param([string]$Line)
    $report.Add($Line)
    Write-Output $Line
}

# Mails the report. Says what happened; never throws.
function Send-DebugMail {
    $settings = @{}
    $file = Join-Path $PSScriptRoot 'Get-SccmSqlCheck.settings.psd1'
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
        $code = (Get-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\SMS\Identification' -ErrorAction SilentlyContinue).'Site Code'
        if ($code) { $known[$code] = 'site' }
        if ($sqlHost) { $known[$sqlHost] = 'server' }
        if ($instance) { $known[$instance] = 'instance' }
        if ($database) { $known[$database] = 'database' }
        $body = Protect-DebugText -Text ($report -join "`r`n") -Known (Get-DebugKnownNames $known)
    } catch {
        return "Debug mail NOT sent: cannot mask the report: $($_.Exception.Message)"
    }
    $mail = @{
        SmtpServer    = $relay
        Port          = if ($settings.MailPort) { [int]$settings.MailPort } else { 25 }
        From          = $from
        To            = $to
        Subject       = "Get-SccmSqlCheck $ScriptVersion debug"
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

# Adds the last matching lines of a log file to the report; never throws.
function Out-LogLines {
    param([string]$Title, [string]$Path, [string]$Pattern, [int]$Last, [int]$Tail = 0)
    Out-Report ''
    Out-Report "$Title ($Path):"
    try {
        $read = @{ LiteralPath = $Path; ErrorAction = 'Stop' }
        if ($Tail) { $read.Tail = $Tail }
        $found = @(Get-Content @read | Select-String -Pattern $Pattern | Select-Object -Last $Last)
        if (-not $found) { Out-Report '  no matching lines' }
        foreach ($match in $found) { Out-Report "  $($match.Line)" }
    } catch {
        Out-Report "  cannot read: $($_.Exception.Message)"
    }
}

# One connection attempt with a site driver; never throws.
function Test-SiteDriver {
    param([string]$Title, $Connection)
    try {
        $Connection.Open()
        Out-Report "  $Title : connected"
    } catch {
        Out-Report "  $Title : $($_.Exception.GetBaseException().Message)"
    } finally {
        $Connection.Close()
    }
}

# Runs this script once as SYSTEM and adds its output to the report; never throws.
function Invoke-AsSystem {
    $name = "Get-SccmSqlCheck-$([guid]::NewGuid().ToString('N'))"
    $file = Join-Path $env:SystemRoot "Temp\$name.txt"
    $done = 'END OF SYSTEM RUN'
    $command = "& '$($PSCommandPath -replace "'", "''")' *> '$file'; '$done' | Out-File -LiteralPath '$file' -Append"
    $encoded = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($command))
    Out-Report ''
    Out-Report '===== The same checks as SYSTEM ====='
    try {
        $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -ExecutionPolicy Bypass -EncodedCommand $encoded"
        $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
        $null = Register-ScheduledTask -TaskName $name -Action $action -Principal $principal -ErrorAction Stop
        Start-ScheduledTask -TaskName $name -ErrorAction Stop
        $lines = @()
        for ($second = 0; $second -lt 180; $second++) {
            Start-Sleep -Seconds 1
            $lines = @(Get-Content -LiteralPath $file -ErrorAction SilentlyContinue)
            if ($lines -contains $done) { break }
        }
        if ($lines -notcontains $done) { Out-Report 'SYSTEM run did not finish in 180 seconds. Its output so far:' }
        foreach ($line in $lines) { if ($line -ne $done) { Out-Report $line } }
    } catch {
        Out-Report "Cannot run as SYSTEM (elevated PowerShell needed): $($_.Exception.Message)"
    } finally {
        Unregister-ScheduledTask -TaskName $name -Confirm:$false -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $file -ErrorAction SilentlyContinue
    }
}

# Every end of the script goes through here
function Complete-Run {
    param([int]$Code)
    if ($mailDebug) {
        $report.Add("Exit code: $Code")
        Write-Output (Send-DebugMail)
    }
    exit $Code
}

Out-Report "Get-SccmSqlCheck $ScriptVersion | Computer: $env:COMPUTERNAME | Run as: $([Security.Principal.WindowsIdentity]::GetCurrent().Name)"
Out-Report "Run time: $(Get-Date -Format 'MM-dd-yyyy HH:mm:ss') (compare with the times in the logs)"
if ($mailDebug) {
    Out-Report "PowerShell $($PSVersionTable.PSVersion) | 64-bit process: $([Environment]::Is64BitProcess)"
}

$key = 'HKLM:\SOFTWARE\Microsoft\SMS\SQL Server'
$site = Get-ItemProperty -Path $key -ErrorAction SilentlyContinue
if (-not $site -or -not $site.Server -or -not $site.'Database Name') {
    Out-Report "ERROR: SQL settings not found in $key. Run this on the site server, in 64-bit PowerShell."
    Complete-Run 1
}

# 'Database Name' is INSTANCE\DB for a named instance, else just DB
$server = $site.Server
$database = $site.'Database Name'
if ($database -match '\\') {
    $instance, $database = $database -split '\\', 2
    $server = "$server\$instance"
}
Out-Report "SQL: $server | Database: $database"

Out-Report 'Local services:'
$services = Get-Service -Name '*SQL*', 'SMS_EXECUTIVE', 'SMS_SITE_COMPONENT_MANAGER' -ErrorAction SilentlyContinue |
    Format-Table -Property Name, Status, StartType -AutoSize | Out-String
Out-Report $services.TrimEnd()

$connection = New-Object System.Data.SqlClient.SqlConnection "Server=$server;Database=$database;Integrated Security=True;Connect Timeout=15"
try {
    $connection.Open()
    Out-Report 'Connected OK'
    $code = 0
} catch {
    $base = $_.Exception.GetBaseException()
    Out-Report "Connection failed: $($base.Message)"
    if ($mailDebug) {
        if ($base -is [System.Data.SqlClient.SqlException]) { Out-Report "SQL error number: $($base.Number)" }
        Out-Report "$($_.Exception)"
    }
    $code = 1
} finally {
    $connection.Close()
}

# What the site itself reports
$siteDir = (Get-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\SMS\Identification' -ErrorAction SilentlyContinue).'Installation Directory'
if ($siteDir) {
    Out-LogLines -Title 'Site log, latest SQL lines' -Path (Join-Path $siteDir 'Logs\smsexec.log') -Pattern 'SQL' -Last 8 -Tail 300
} else {
    Out-Report 'Site log: installation directory not found in the registry.'
}

# What SQL Server recorded. Its ERRORLOG is only readable on the SQL computer.
$sqlHost = ($site.Server -split '[.,\\]')[0]
if ($sqlHost -eq $env:COMPUTERNAME) {
    $instanceName = if ($instance) { $instance } else { 'MSSQLSERVER' }
    $root = 'HKLM:\SOFTWARE\Microsoft\Microsoft SQL Server'
    $id = (Get-ItemProperty -Path "$root\Instance Names\SQL" -ErrorAction SilentlyContinue).$instanceName
    $startup = if ($id) { (Get-ItemProperty -Path "$root\$id\MSSQLServer\Parameters" -ErrorAction SilentlyContinue).SQLArg1 }
    if ($startup -like '-e*') {
        Out-LogLines -Title 'SQL ERRORLOG, latest matching lines' -Path $startup.Substring(2) -Pattern 'Login failed|SSPI|certificate|encrypt|Error:' -Last 30
    } else {
        Out-Report "SQL ERRORLOG: path of instance $instanceName not found in the registry."
    }
} else {
    Out-Report "SQL ERRORLOG: not read, SQL Server is on $sqlHost. Check it there."
}

# A driver installed or updated just before the failures started is a suspect
Out-Report ''
Out-Report 'Installed SQL Server drivers (install date yyyyMMdd):'
$drivers = Get-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*' -ErrorAction SilentlyContinue |
    Where-Object { $_.DisplayName -match 'ODBC Driver.*SQL Server|OLE DB Driver.*SQL Server|SQL Server.*Native Client' } |
    Sort-Object -Property DisplayName
if (-not $drivers) { Out-Report '  none found' }
foreach ($driver in $drivers) {
    Out-Report "  $($driver.DisplayName) | $($driver.DisplayVersion) | installed $($driver.InstallDate)"
}

# The site's drivers check the SQL certificate; SqlClient above did not
Out-Report ''
Out-Report "Site drivers, encrypted, as $([Security.Principal.WindowsIdentity]::GetCurrent().Name):"
foreach ($trust in 'No', 'Yes') {
    $odbc = "Driver={ODBC Driver 18 for SQL Server};Server=$server;Database=$database;Trusted_Connection=Yes;Encrypt=Yes;TrustServerCertificate=$trust"
    Test-SiteDriver -Title "ODBC 18, trust any certificate = $trust" -Connection (New-Object System.Data.Odbc.OdbcConnection $odbc)
    $oledb = "Provider=MSOLEDBSQL19;Data Source=$server;Initial Catalog=$database;Integrated Security=SSPI;Use Encryption for Data=Mandatory;Trust Server Certificate=$(if ($trust -eq 'Yes') { 'True' } else { 'False' })"
    Test-SiteDriver -Title "MSOLEDBSQL 19, trust any certificate = $trust" -Connection (New-Object System.Data.OleDb.OleDbConnection $oledb)
}

# The certificate named in the ERRORLOG lines above
$thumbprint = $report | Select-String -Pattern 'Cert Hash\(sha1\) "([0-9A-F]{40})"' |
    ForEach-Object { $_.Matches[0].Groups[1].Value } | Select-Object -Last 1
if ($thumbprint) {
    Out-Report ''
    Out-Report "SQL certificate $thumbprint :"
    $cert = Get-Item -LiteralPath "Cert:\LocalMachine\My\$thumbprint" -ErrorAction SilentlyContinue
    if ($cert) {
        $chain = New-Object System.Security.Cryptography.X509Certificates.X509Chain
        $trusted = $chain.Build($cert)
        Out-Report "  Subject: $($cert.Subject)"
        Out-Report "  Issuer: $($cert.Issuer)"
        Out-Report "  DNS names: $(($cert.DnsNameList | ForEach-Object { $_.Unicode }) -join ', ')"
        Out-Report "  Valid: $($cert.NotBefore.ToString('MM-dd-yyyy')) to $($cert.NotAfter.ToString('MM-dd-yyyy'))"
        Out-Report "  Chain trusted here: $trusted $(($chain.ChainStatus | ForEach-Object { $_.Status }) -join ', ')"
    } else {
        Out-Report '  not found in the Local Computer Personal store'
    }
}
if ($AsSystem) { Invoke-AsSystem }
Complete-Run $code
