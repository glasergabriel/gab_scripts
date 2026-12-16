# Checks for the parts of Set-ServiceAccountPassword.ps1 that need no server,
# no domain and no KeePass. Run: powershell -File .\Test-Functions.ps1
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Set-ServiceAccountPassword.ps1') -FunctionsOnly

$script:Failed = 0
function Assert {
    param([string]$Name, [bool]$Condition)
    if ($Condition) { Write-Host "ok    $Name" }
    else { Write-Host "FAIL  $Name"; $script:Failed++ }
}

# --- passwords ---
$All = foreach ($i in 1..500) { ConvertTo-PlainText (New-AccountPassword -UserName 'CONTOSO\abc') }
Assert 'password is 20 characters' (@($All | Where-Object { $_.Length -ne 20 }).Count -eq 0)
Assert 'password has upper, lower, digit and symbol' (@($All | Where-Object {
    $_ -cnotmatch '[A-Z]' -or $_ -cnotmatch '[a-z]' -or $_ -notmatch '[0-9]' -or $_ -notmatch '[!#*+\-=?@_]' }).Count -eq 0)
Assert 'password uses only the safe characters' (@($All | Where-Object { $_ -notmatch '^[A-Za-z0-9!#*+\-=?@_]+$' }).Count -eq 0)
Assert 'password does not contain the user name' (@($All | Where-Object { $_ -like '*abc*' }).Count -eq 0)
Assert 'passwords differ' (@($All | Sort-Object -CaseSensitive -Unique).Count -eq 500)

# --- user and server lists ---
$File = [IO.Path]::GetTempFileName()
try {
    Set-Content -LiteralPath $File -Value '# comment', '', '  SRV01  ', 'srv01', 'SRV02'
    $List = @(Read-NameList -Value $File)
    Assert 'list file: blanks, comments and duplicates dropped' (($List -join ',') -eq 'SRV01,SRV02')
    $List = @(Read-NameList -Value 'a,b', 'B', ' c ')
    Assert 'list on the command line: commas and duplicates' (($List -join ',') -eq 'a,b,c')
}
finally { Remove-Item -LiteralPath $File -Force }

# --- account names (uses the current local or domain account) ---
$Me = [Security.Principal.WindowsIdentity]::GetCurrent()
$Domain, $User = $Me.Name -split '\\', 2
Assert 'DOMAIN\user gives the account SID' ((Get-AccountSid $Me.Name) -eq $Me.User.Value)
Assert 'a SID is returned as is' ((Get-AccountSid $Me.User.Value) -eq $Me.User.Value)
if ($Domain -eq $env:COMPUTERNAME) {
    Assert '.\user is the local account' ((Get-AccountSid ".\$User") -eq $Me.User.Value)
}
Assert 'LocalSystem matches nobody' ((Get-AccountSid 'LocalSystem') -ne $Me.User.Value)
Assert 'unknown name gives nothing' ($null -eq (Get-AccountSid 'NOSUCHDOMAIN\nosuchuser'))

# --- CSV export ---
$Csv = Join-Path $env:TEMP ('sap-test-{0}.csv' -f [guid]::NewGuid().ToString('N'))
try {
    Initialize-CsvStore -Path $Csv
    $P1 = New-AccountPassword -UserName 'CONTOSO\svc1'
    $P2 = New-AccountPassword -UserName 'CONTOSO\svc2'
    Add-CsvPassword -Path $Csv -UserName 'CONTOSO\svc1' -Password $P1 -Notes 'SRV01 Service a'
    Add-CsvPassword -Path $Csv -UserName 'CONTOSO\svc2' -Password $P2 -Notes 'SRV02 AppPool b'
    Set-CsvStatus -Path $Csv -UserName 'CONTOSO\svc2' -Status 'NOT APPLIED'
    $Rows = @(Import-Csv -LiteralPath $Csv)
    Assert 'CSV keeps one row per user' ($Rows.Count -eq 2)
    Assert 'CSV keeps the password' ($Rows[0].Password -ceq (ConvertTo-PlainText $P1))
    Assert 'CSV status goes into the notes' ($Rows[1].Notes -like 'NOT APPLIED*' -and $Rows[0].Notes -notlike 'NOT APPLIED*')
    $Rules = @((Get-Acl -LiteralPath $Csv).Access)
    Assert 'CSV is readable by the current user only' ($Rules.Count -eq 1 -and $Rules[0].IdentityReference.Value -eq $Me.Name)
    $Refused = $false
    try { Initialize-CsvStore -Path $Csv } catch { $Refused = $true }
    Assert 'an existing CSV is not overwritten' $Refused
}
finally { Remove-Item -LiteralPath $Csv -Force -ErrorAction SilentlyContinue }

if ($script:Failed) { Write-Host "$script:Failed check(s) failed"; exit 1 }
Write-Host 'All checks passed'
exit 0
