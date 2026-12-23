<#
.SYNOPSIS
    Read-only check of a Configuration Manager site server's connection to SQL.
.DESCRIPTION
    Run on the site server, elevated. Reads the site's SQL server and database
    from the registry, lists local SQL and SMS services, and opens one
    connection to the database. Changes nothing.
    The connection uses your account and the .NET SqlClient, while the site
    connects with its own account and driver: "Connected OK" does not rule out
    a permission, driver or certificate problem.
.NOTES
    Exit codes: 0 = connected, 1 = not connected or site settings not found.
#>
[CmdletBinding()]
param()

$version = '1.0.0'
Write-Output "Get-SccmSqlCheck $version | Computer: $env:COMPUTERNAME | Run as: $([Security.Principal.WindowsIdentity]::GetCurrent().Name)"

$key = 'HKLM:\SOFTWARE\Microsoft\SMS\SQL Server'
$site = Get-ItemProperty -Path $key -ErrorAction SilentlyContinue
if (-not $site -or -not $site.Server -or -not $site.'Database Name') {
    Write-Output "ERROR: SQL settings not found in $key. Run this on the site server, in 64-bit PowerShell."
    exit 1
}

# 'Database Name' is INSTANCE\DB for a named instance, else just DB
$server = $site.Server
$database = $site.'Database Name'
if ($database -match '\\') {
    $instance, $database = $database -split '\\', 2
    $server = "$server\$instance"
}
Write-Output "SQL: $server | Database: $database"

Write-Output 'Local services:'
Get-Service -Name '*SQL*', 'SMS_EXECUTIVE', 'SMS_SITE_COMPONENT_MANAGER' -ErrorAction SilentlyContinue |
    Format-Table -Property Name, Status, StartType -AutoSize | Out-String

$connection = New-Object System.Data.SqlClient.SqlConnection "Server=$server;Database=$database;Integrated Security=True;Connect Timeout=15"
try {
    $connection.Open()
    Write-Output 'Connected OK'
    $code = 0
} catch {
    Write-Output "Connection failed: $($_.Exception.GetBaseException().Message)"
    $code = 1
} finally {
    $connection.Close()
}
exit $code
