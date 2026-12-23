# Checks that the debug mail text carries no company data. All names are made up.
# Run: powershell -File .\tests\Test-Protect-DebugText.ps1
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '..\Common\Protect-DebugText.ps1')

$script:Failed = 0
function Assert {
    param([string]$Name, [bool]$Condition)
    if ($Condition) { Write-Host "ok    $Name" }
    else { Write-Host "FAIL  $Name"; $script:Failed++ }
}
$known = @{ 'SRVSCCM01' = 'computer'; 'CONTOSO' = 'domain'; 'contoso.local' = 'domain'; 'dana' = 'user'
            'P01' = 'site'; 'CM_P01' = 'database'; 'Contoso Ltd' = 'company'; 'System' = 'user' }
function Mask($Text) { Protect-DebugText -Text $Text -Known $known }
function Clean($Name, $Text, [string[]]$Secret) {
    $masked = Mask $Text
    $left = @($Secret | Where-Object { $masked.IndexOf($_, [StringComparison]::OrdinalIgnoreCase) -ge 0 })
    Assert "$Name -> $masked" (-not $left)
}

Clean 'computer name, also as FQDN' 'Computer: SRVSCCM01 | srvsccm01.contoso.local' 'srvsccm01', 'contoso'
Clean 'domain\user' 'Run as: CONTOSO\dana and FABRIKAM\svc_sql' 'contoso', 'dana', 'fabrikam', 'svc_sql'
Clean 'IPv4 and IPv6' 'client 10.20.30.40 and fe80::1c2d:3e4f:5a6b:7c8d%12' '10.20.30.40', '1c2d'
Clean 'URL' 'took 15s http://crl.fabrikam.com/ca.crl (error 80092013)' 'fabrikam'
Clean 'UNC path with spaces' '\\fileserver7\Fabrikam Share\logon.cmd' 'fileserver7', 'Fabrikam'
Clean 'local path' 'cannot read D:\Fabrikam Apps\Logs\smsexec.log: denied' 'Fabrikam'
Clean 'certificate subject' 'Subject: CN=Dana Cohen, OU=Finance, O=Fabrikam, DC=fabrikam, DC=com' 'Cohen', 'Finance', 'Fabrikam'
Clean 'e-mail address' 'mail to dana.cohen@fabrikam.com' 'cohen', 'fabrikam'
Clean 'SID, GUID and thumbprint' 'S-1-5-21-111-222-333-1105 {0f8fad5b-d9cb-469f-a165-70867728950e} AABBCCDDEEFF00112233445566778899AABBCCDD' '111-222', '0f8fad5b', 'AABBCCDDEEFF'
Clean 'host name not known in advance' 'cannot reach dp02.fabrikam.com now' 'dp02', 'fabrikam'
Clean 'quoted names' 'Package "Fabrikam Payroll" failed; Login failed for user ''appuser''.' 'Payroll', 'appuser'
Clean 'site code, database and company' 'Site P01 SMS_P01 database CM_P01 of Contoso Ltd' 'P01', 'Contoso'

Clean 'computer named in a message' 'ERROR: Machine PC999-123 is offline; Machine LP999-7 too; machine BUILDBOX is invalid' 'PC999', 'LP999', 'BUILDBOX'
Clean 'computer name in a file name' 'Cannot process MIF QWE123ABC.MIF, moving it' 'QWE123ABC'
$codes = 'KB5034441 SHA256 error 80070005 (0x80070002) W3SVC TLS 1.2 UTF8 on this machine is off'
Assert 'update numbers, error codes and algorithm names stay' ((Mask $codes) -eq $codes)
Clean 'certificate serial number' 'Serial Number: 1a00000f3c9d2b7e4a11000000000f3c' '1a00000f3c9d'
Clean 'card and key container names' "Card: Fabrikam Staff Card`r`n  Key Container = te-fabrikamuser-12`r`n  Simple container name: dcohen-key" 'Fabrikam', 'dcohen'
Assert 'same value, same placeholder' ((Mask 'SRVSCCM01 then SRVSCCM01') -eq '<computer-1> then <computer-1>')
Assert 'log file name stays readable' ((Mask 'D:\Fabrikam\Logs\smsexec.log') -like '*smsexec.log')
$plain = '  12.0s  Group Policy | smsexec.log: 4 errors at 14:40:05 | System.Data.SqlClient | Microsoft ODBC Driver 18 for SQL Server | 18.3.2.1 | installed 20260105 | NT AUTHORITY\SYSTEM | HKLM:\SOFTWARE\Microsoft\SMS'
Assert 'ordinary text is left alone' ((Mask $plain) -eq $plain)
Assert 'an apostrophe is not a quote' ((Mask "can't open, doesn't exist") -eq "can't open, doesn't exist")
Assert 'empty text' ((Mask '') -eq '')
$names = Get-DebugKnownNames
Assert 'this computer is always known' ($names.ContainsKey($env:COMPUTERNAME))

if ($script:Failed) { Write-Host "$script:Failed check(s) failed"; exit 1 }
Write-Host 'All checks passed'
exit 0
