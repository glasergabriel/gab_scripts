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

# --- a CSV that cannot be written must not leave KeePass ahead of AD ---
# (KeePass is not needed: its two write functions are replaced here)
$script:Undone = $false
function Set-KeePassPassword { param($Store, $UserName, $Password, $Notes) 'undo-token' }
function Undo-KeePassPassword { param($Store, $Undo) $script:Undone = ($Undo -eq 'undo-token') }
$Csv = Join-Path $env:TEMP ('sap-test-{0}.csv' -f [guid]::NewGuid().ToString('N'))
try {
    Initialize-CsvStore -Path $Csv
    $Lock = [IO.File]::Open($Csv, 'Open', 'ReadWrite', 'None')
    $Threw = $false
    try { $null = Save-NewPassword -Store 'store' -CsvPath $Csv -UserName 'CONTOSO\svc1' -Password (New-AccountPassword -UserName 'svc1') -Notes 'n' }
    catch { $Threw = $true }
    finally { $Lock.Dispose() }
    Assert 'locked CSV: saving fails and the KeePass entry is put back' ($Threw -and $script:Undone)
}
finally { Remove-Item -LiteralPath $Csv -Force -ErrorAction SilentlyContinue }

# --- -UpdateOnly only pushes a password that AD accepts ---
function New-FakeAccount([string]$Current, [bool]$Locked) {
    $Context = [pscustomobject]@{ Current = $Current; Principal = $null }
    $Principal = [pscustomobject]@{ SamAccountName = 'svc1'; Context = $Context; Locked = $Locked }
    $Context.Principal = $Principal
    $Context | Add-Member ScriptMethod ValidateCredentials { param($u, $p) (-not $this.Principal.Locked) -and $p -ceq $this.Current }
    $Principal | Add-Member ScriptMethod IsAccountLockedOut { $this.Locked }
    $Principal | Add-Member ScriptMethod UnlockAccount { $this.Locked = $false }
    [pscustomobject]@{ Principal = $Principal }
}
$Secure = New-AccountPassword -UserName 'svc1'
$Text = ConvertTo-PlainText $Secure
Assert 'current password is accepted' (Test-AccountPassword -Account (New-FakeAccount $Text $false) -Password $Secure)
Assert 'old password is rejected' (-not (Test-AccountPassword -Account (New-FakeAccount 'other' $false) -Password $Secure))
$Locked = New-FakeAccount $Text $true
Assert 'unlock reports that it unlocked' ((Unlock-AccountIfLocked -Account $Locked) -eq $true)
Assert 'after unlocking, the password is accepted' (Test-AccountPassword -Account $Locked -Password $Secure)
Assert 'unlock reports nothing to do' ((Unlock-AccountIfLocked -Account $Locked) -eq $false)

# --- after a failed AD reset both stores are put right, whichever one fails ---
function Undo-KeePassPassword { param($Store, $Undo) throw 'kdbx not writable' }
$Csv = Join-Path $env:TEMP ('sap-test-{0}.csv' -f [guid]::NewGuid().ToString('N'))
try {
    Initialize-CsvStore -Path $Csv
    Add-CsvPassword -Path $Csv -UserName 'CONTOSO\svc1' -Password $Secure -Notes 'n'
    $Problems = @(Undo-NewPassword -Store 'store' -Undo 'undo-token' -CsvPath $Csv -UserName 'CONTOSO\svc1' -Status 'NOT APPLIED')
    Assert 'KeePass undo failure is reported' ($Problems.Count -eq 1 -and $Problems[0] -like '*kdbx not writable*')
    Assert 'the CSV row is still marked' (@(Import-Csv -LiteralPath $Csv)[0].Notes -like 'NOT APPLIED*')
}
finally { Remove-Item -LiteralPath $Csv -Force -ErrorAction SilentlyContinue }

# --- a server that cannot translate a listed name must say so ---
function Invoke-Scan([string]$StartName) {
    function Get-CimInstance { param($ClassName) [pscustomobject]@{ Name = 'svcA'; StartName = $StartName; State = 'Running' } }
    function Get-Service { param($Name) }
    function Get-ScheduledTask { }
    & $ScanScript -Sid 'S-1-5-21-1-2-3-1000' -SidFunction ${function:Get-AccountSid}.ToString() -AccountName 'svc_web', 'web.service@contoso.invalid'
}
foreach ($N in 'NOSUCHDOMAIN\svc_web', 'svc_web@nosuch.invalid', 'web.service@contoso.invalid') {
    Assert "unresolved listed account is reported: $N" (@(Invoke-Scan $N | Where-Object { $_.Kind -eq 'ScanError' }).Count -eq 1)
}
foreach ($N in 'NOSUCHDOMAIN\other', '.\svc_web', "$env:COMPUTERNAME\svc_web", 'LocalSystem') {
    Assert "no false alarm for: $N" (@(Invoke-Scan $N | Where-Object { $_.Kind -eq 'ScanError' }).Count -eq 0)
}

# --- servers and users from an OU (the LDAP search is replaced here) ---
function Search-Directory {
    param($Domain, $Ou, $Filter, $Property, $Credential)
    $script:Asked = [pscustomobject]@{ Domain = $Domain; Ou = $Ou; Filter = $Filter }
    if ($Filter -like '*objectCategory=computer*') {
        @{ dnshostname = 'srv01.contoso.invalid'; name = 'SRV01' }
        @{ dnshostname = $null; name = 'SRV02' }
    }
    else { @{ samaccountname = 'svc_web' }; @{ samaccountname = 'svc_sql' } }
}
$List = @(Get-OuComputer -Ou 'OU=App Servers,DC=contoso,DC=invalid')
Assert 'OU computers: DNS name, else the computer name' (($List -join ',') -eq 'srv01.contoso.invalid,SRV02')
Assert 'OU computers: the domain comes from the OU' ($script:Asked.Domain -eq 'contoso.invalid')
Assert 'OU computers: disabled ones are left out' ($script:Asked.Filter -like '*(!(userAccountControl:1.2.840.113556.1.4.803:=2))*')
$List = @(Get-OuUser -Ou 'OU=Service Accounts,DC=contoso,DC=invalid')
Assert 'OU users: qualified with the domain of the OU' (($List -join ',') -eq 'contoso.invalid\svc_web,contoso.invalid\svc_sql')
Assert 'OU users: enabled users only' ($script:Asked.Filter -like '*objectCategory=person*' -and $script:Asked.Filter -like '*(!(userAccountControl:1.2.840.113556.1.4.803:=2))*')
$Refused = $false
try { $null = Get-OuUser -Ou 'Service Accounts' } catch { $Refused = $true }
Assert 'a plain OU name instead of a distinguished name is refused' $Refused
$List = @(Select-UniqueName -Name 'SRV01', $null, 'srv01', 'SRV02')
Assert 'names from a list and an OU are merged without duplicates' (($List -join ',') -eq 'SRV01,SRV02')

if ($script:Failed) { Write-Host "$script:Failed check(s) failed"; exit 1 }
Write-Host 'All checks passed'
exit 0
