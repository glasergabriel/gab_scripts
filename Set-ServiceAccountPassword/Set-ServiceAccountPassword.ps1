<#
.SYNOPSIS
    Set-ServiceAccountPassword.ps1 1.1.0 - finds where domain accounts are used
    on a list of servers (services, IIS application pools, scheduled tasks),
    resets their passwords in Active Directory, updates the servers and keeps
    the new passwords in KeePass 2.x.

.DESCRIPTION
    Runs on an admin computer with Windows PowerShell 5.1, KeePass 2.x, access
    to the domain and PowerShell remoting (WinRM) with admin rights on the
    servers. The ActiveDirectory module is not needed.

    WITHOUT -Apply THE SCRIPT ONLY REPORTS where each user is used.

    With -Apply, one user at a time: generate a 20 character password, save it
    to KeePass and/or a CSV file, reset it in AD, update the services, pools
    and tasks, restart what was running. Nothing is changed when a server
    cannot be reached, a user is not in AD or the password store cannot be
    written. A user found on none of the servers is not changed.

.PARAMETER Users
    Domain accounts: DOMAIN\user, user@domain or user. Names separated by
    commas, or a text file with one name per line (# starts a comment).

.PARAMETER Servers
    Server names, same formats as -Users.

.PARAMETER UserOU
    Distinguished name of an OU (sub OUs included), in quotes: all its enabled
    user accounts. Can be used with or instead of -Users.

.PARAMETER ServerOU
    Distinguished name of an OU (sub OUs included), in quotes: all its enabled
    computer accounts. Can be used with or instead of -Servers.

.PARAMETER Apply
    Really change the passwords. Asks for confirmation once.

.PARAMETER UpdateOnly
    With -Apply: do not reset anything in AD; take the passwords already in
    KeePass and put them on the servers (retry after a failed update).

.PARAMETER NoRestart
    Do not restart services or recycle application pools.

.PARAMETER IgnoreUnreachable
    Continue with -Apply although a server could not be checked.

.PARAMETER KeePassDatabase
    The .kdbx file to write the passwords into.

.PARAMETER KeyFile
    KeePass key file, if the database uses one.

.PARAMETER UseWindowsAccount
    The database is protected with the Windows user account.

.PARAMETER NoMasterPassword
    The database has no master password (key file or Windows account only).

.PARAMETER KeePassGroup
    Group in the database. Default "Service Accounts".

.PARAMETER KeePassExePath
    KeePass.exe 2.x. Default: the standard install folder.

.PARAMETER CsvPath
    New CSV file with the passwords, for KeePass import. PLAIN TEXT: import it
    and delete it.

.PARAMETER Credential
    Account for the servers and AD. Default: the current user. It must not be
    one of the accounts being changed.

.PARAMETER LogPath
    Log file, without passwords.
    Default C:\ProgramData\ServiceAccountPassword\ServiceAccountPassword.log

.EXAMPLE
    .\Set-ServiceAccountPassword.ps1 -Users .\users.txt -Servers .\servers.txt
    Report only.

.EXAMPLE
    .\Set-ServiceAccountPassword.ps1 -UserOU 'OU=Service Accounts,DC=contoso,DC=com' -ServerOU 'OU=Servers,DC=contoso,DC=com'
    Report only, users and servers taken from AD.

.EXAMPLE
    .\Set-ServiceAccountPassword.ps1 -Users CONTOSO\svc_web -Servers WEB01 -KeePassDatabase D:\it.kdbx -Apply

.EXAMPLE
    .\Set-ServiceAccountPassword.ps1 -Users .\users.txt -Servers .\servers.txt -KeePassDatabase D:\it.kdbx -Apply -UpdateOnly

.NOTES
    Exit codes: 0 done, 1 something failed to change, 2 script error or a
    check failed (nothing changed), 3 a server could not be checked.
#>
[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'High')]
param(
    [string[]]$Users = @(),
    [string[]]$Servers = @(),
    [string[]]$UserOU = @(),
    [string[]]$ServerOU = @(),
    [switch]$Apply,
    [switch]$UpdateOnly,
    [switch]$NoRestart,
    [switch]$IgnoreUnreachable,
    [string]$KeePassDatabase,
    [string]$KeyFile,
    [switch]$UseWindowsAccount,
    [switch]$NoMasterPassword,
    [string]$KeePassGroup = 'Service Accounts',
    [string]$KeePassExePath,
    [string]$CsvPath,
    [pscredential]$Credential,
    [string]$LogPath = (Join-Path $env:ProgramData 'ServiceAccountPassword\ServiceAccountPassword.log'),
    # For Test-Functions.ps1: only load the functions
    [switch]$FunctionsOnly
)

$ErrorActionPreference = 'Stop'
$ScriptVersion = '1.1.0'

# ---------------------------------------------------------------------------
# Input, names, passwords
# ---------------------------------------------------------------------------

# Each value is a name, a comma separated list, or a text file with one name
# per line. Blank lines, # comments and duplicates are dropped.
function Read-NameList {
    param([string[]]$Value)
    $Names = foreach ($V in $Value) {
        if (-not $V) { continue }
        if (Test-Path -LiteralPath $V -PathType Leaf) {
            Get-Content -LiteralPath $V | Where-Object { $_.Trim() -and -not $_.Trim().StartsWith('#') }
        }
        else { $V -split ',' }
    }
    Select-UniqueName -Name $Names
}

# Trimmed, without empty names and duplicates (any case), in the given order
function Select-UniqueName {
    param([string[]]$Name)
    $Seen = @{}
    foreach ($N in $Name) {
        $T = "$N".Trim()
        if ($T -and -not $Seen.ContainsKey($T)) { $Seen[$T] = $true; $T }
    }
}

# SID of an account name as this computer understands it, or $null. Also sent
# to the servers, so it must not depend on anything else in this script.
function Get-AccountSid {
    param([string]$Name)
    if (-not $Name) { return $null }
    if ($Name -match '^S-1-') { return $Name }
    if ($Name.StartsWith('.\')) { $Name = "$env:COMPUTERNAME\$($Name.Substring(2))" }
    try { return (New-Object Security.Principal.NTAccount($Name)).Translate([Security.Principal.SecurityIdentifier]).Value }
    catch { return $null }
}

function ConvertTo-PlainText {
    param([Security.SecureString]$Secure)
    return (New-Object Net.NetworkCredential('', $Secure)).Password
}

# Random password with upper case, lower case, digits and symbols, from the
# cryptographic random generator, not containing the user name.
function New-AccountPassword {
    param([string]$UserName, [int]$Length = 20)
    # No characters that need quoting (quotes, spaces, \ $ % & < > ^ |) and no
    # look-alikes (I l 1 O 0), in case one has to be typed.
    $Sets = 'ABCDEFGHJKLMNPQRSTUVWXYZ', 'abcdefghijkmnopqrstuvwxyz', '23456789', '!#*+-=?@_'
    $All = -join $Sets
    $Name = (("$UserName" -split '\\')[-1] -split '@')[0]
    $Rng = [Security.Cryptography.RandomNumberGenerator]::Create()
    $Byte = New-Object byte[] 1
    # Uniform number 0..Max-1 (bytes above the last full multiple are thrown away)
    $Next = {
        param([int]$Max)
        do { $Rng.GetBytes($Byte) } while ($Byte[0] -ge 256 - (256 % $Max))
        return $Byte[0] % $Max
    }
    try {
        do {
            $Chars = New-Object char[] $Length
            for ($i = 0; $i -lt $Length; $i++) { $Chars[$i] = $All[(& $Next $All.Length)] }
            $Text = -join $Chars
            $Ok = $true
            foreach ($S in $Sets) { if ($Text.IndexOfAny($S.ToCharArray()) -lt 0) { $Ok = $false } }
            if ($Name.Length -ge 3 -and $Text.IndexOf($Name, [StringComparison]::OrdinalIgnoreCase) -ge 0) { $Ok = $false }
        } until ($Ok)
    }
    finally { $Rng.Dispose() }
    return ConvertTo-SecureString -String $Text -AsPlainText -Force
}

# ---------------------------------------------------------------------------
# CSV export (columns for the KeePass generic CSV importer)
# ---------------------------------------------------------------------------

# Creates the empty file, readable by the current user only. Never overwrites:
# an older file may hold passwords that were not imported yet.
function Initialize-CsvStore {
    param([string]$Path)
    if (Test-Path -LiteralPath $Path) { throw "The CSV file already exists: $Path (import and delete it, or give another name)" }
    $Full = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
    [IO.File]::Create($Full).Dispose()
    $Acl = New-Object Security.AccessControl.FileSecurity
    $Acl.SetAccessRuleProtection($true, $false)
    $Me = [Security.Principal.WindowsIdentity]::GetCurrent().User
    $Acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule($Me, 'FullControl', 'Allow')))
    [IO.File]::SetAccessControl($Full, $Acl)
}

function Add-CsvPassword {
    param([string]$Path, [string]$UserName, [Security.SecureString]$Password, [string]$Notes)
    $Row = [pscustomobject]@{
        Title = $UserName; UserName = $UserName; Password = (ConvertTo-PlainText $Password); URL = ''; Notes = $Notes
    }
    $Row | Export-Csv -LiteralPath $Path -NoTypeInformation -Encoding UTF8 -Append -WhatIf:$false -Confirm:$false
}

# Puts a status in front of the notes of one user
function Set-CsvStatus {
    param([string]$Path, [string]$UserName, [string]$Status)
    $Rows = @(Import-Csv -LiteralPath $Path)
    foreach ($R in $Rows) { if ($R.UserName -eq $UserName) { $R.Notes = "$Status - $($R.Notes)" } }
    $Rows | Export-Csv -LiteralPath $Path -NoTypeInformation -Encoding UTF8 -WhatIf:$false -Confirm:$false
}

# ---------------------------------------------------------------------------
# KeePass 2.x, with KeePass.exe used as the library
# ---------------------------------------------------------------------------
function Open-KeePassStore {
    param([string]$Database, [string]$ExePath, [string]$Group, [string]$KeyFile,
          [bool]$UseWindowsAccount, [bool]$NoMasterPassword)
    if (-not $ExePath) {
        $ExePath = @($env:ProgramFiles, ${env:ProgramFiles(x86)}) | Where-Object { $_ } |
            ForEach-Object { Join-Path $_ 'KeePass Password Safe 2\KeePass.exe' } |
            Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
    }
    if (-not $ExePath -or -not (Test-Path -LiteralPath $ExePath)) { throw 'KeePass.exe (2.x) not found. Give its path with -KeePassExePath.' }
    if (-not (Test-Path -LiteralPath $Database -PathType Leaf)) { throw "KeePass database not found: $Database" }
    [void][Reflection.Assembly]::LoadFrom((Resolve-Path -LiteralPath $ExePath).ProviderPath)

    $Key = New-Object KeePassLib.Keys.CompositeKey
    if (-not $NoMasterPassword) {
        $Master = Read-Host -AsSecureString "Master password of $(Split-Path -Leaf $Database)"
        $Key.AddUserKey((New-Object KeePassLib.Keys.KcpPassword((ConvertTo-PlainText $Master))))
    }
    if ($KeyFile) { $Key.AddUserKey((New-Object KeePassLib.Keys.KcpKeyFile((Resolve-Path -LiteralPath $KeyFile).ProviderPath))) }
    if ($UseWindowsAccount) { $Key.AddUserKey((New-Object KeePassLib.Keys.KcpUserAccount)) }

    $Db = New-Object KeePassLib.PwDatabase
    $Ioc = [KeePassLib.Serialization.IOConnectionInfo]::FromPath((Resolve-Path -LiteralPath $Database).ProviderPath)
    $Db.Open($Ioc, $Key, $null)

    $Target = @($Db.RootGroup.Groups | Where-Object { $_.Name -eq $Group }) | Select-Object -First 1
    if (-not $Target) {
        $Target = New-Object KeePassLib.PwGroup($true, $true, $Group, [KeePassLib.PwIcon]::Folder)
        $Db.RootGroup.AddGroup($Target, $true)
    }
    return [pscustomobject]@{ Db = $Db; Group = $Target }
}

function Save-KeePassStore {
    param($Store)
    $Store.Db.Modified = $true
    $Store.Db.Save($null)
}

function Find-KeePassEntry {
    param($Store, [string]$UserName)
    foreach ($E in $Store.Group.Entries) {
        if ($E.Strings.ReadSafe('UserName') -eq $UserName) { return $E }
    }
}

function Set-KeePassString {
    param($Entry, [string]$Field, [string]$Value, [bool]$Protect)
    $Entry.Strings.Set($Field, (New-Object KeePassLib.Security.ProtectedString($Protect, $Value)))
}

# Adds or updates the entry and saves. Returns what Undo-KeePassPassword needs.
function Set-KeePassPassword {
    param($Store, [string]$UserName, [Security.SecureString]$Password, [string]$Notes)
    $Entry = Find-KeePassEntry -Store $Store -UserName $UserName
    $Undo = [pscustomobject]@{ Entry = $null; IsNew = $false; Password = ''; Notes = '' }
    if ($Entry) {
        $Undo.Password = $Entry.Strings.ReadSafe('Password')
        $Undo.Notes = $Entry.Strings.ReadSafe('Notes')
        # The old password stays in the entry history
        $Entry.CreateBackup($Store.Db)
    }
    else {
        $Entry = New-Object KeePassLib.PwEntry($true, $true)
        Set-KeePassString $Entry 'Title' $UserName $false
        Set-KeePassString $Entry 'UserName' $UserName $false
        $Store.Group.AddEntry($Entry, $true)
        $Undo.IsNew = $true
    }
    Set-KeePassString $Entry 'Password' (ConvertTo-PlainText $Password) $true
    Set-KeePassString $Entry 'Notes' $Notes $false
    $Entry.Touch($true)
    Save-KeePassStore $Store
    $Undo.Entry = $Entry
    return $Undo
}

function Undo-KeePassPassword {
    param($Store, $Undo)
    if ($Undo.IsNew) { [void]$Store.Group.Entries.Remove($Undo.Entry) }
    else {
        Set-KeePassString $Undo.Entry 'Password' $Undo.Password $true
        Set-KeePassString $Undo.Entry 'Notes' $Undo.Notes $false
        $Undo.Entry.Touch($true)
    }
    Save-KeePassStore $Store
}

function Get-KeePassPassword {
    param($Store, [string]$UserName)
    $Entry = Find-KeePassEntry -Store $Store -UserName $UserName
    if (-not $Entry) { return $null }
    $Text = $Entry.Strings.ReadSafe('Password')
    if (-not $Text) { return $null }
    return ConvertTo-SecureString -String $Text -AsPlainText -Force
}

# Saves a new password to KeePass and/or the CSV file, both or neither in
# KeePass: if the CSV fails, the KeePass entry is put back, so that it never
# holds a password that AD does not have. Returns what Undo needs.
function Save-NewPassword {
    param($Store, [string]$CsvPath, [string]$UserName, [Security.SecureString]$Password, [string]$Notes)
    $Undo = $null
    if ($Store) { $Undo = Set-KeePassPassword -Store $Store -UserName $UserName -Password $Password -Notes $Notes }
    if ($CsvPath) {
        try { Add-CsvPassword -Path $CsvPath -UserName $UserName -Password $Password -Notes $Notes }
        catch {
            if ($Undo) { Undo-KeePassPassword -Store $Store -Undo $Undo }
            throw
        }
    }
    return $Undo
}

# Takes back a saved password that did not reach AD. Each store is tried on
# its own; returns what could not be put right.
function Undo-NewPassword {
    param($Store, $Undo, [string]$CsvPath, [string]$UserName, [string]$Status)
    if ($Undo) {
        try { Undo-KeePassPassword -Store $Store -Undo $Undo }
        catch { "KeePass still holds the unused password of $UserName (the old one is in the entry history): $($_.Exception.Message)" }
    }
    if ($CsvPath) {
        try { Set-CsvStatus -Path $CsvPath -UserName $UserName -Status $Status }
        catch { "Do not import the CSV row of ${UserName}, it could not be marked: $($_.Exception.Message)" }
    }
}

# ---------------------------------------------------------------------------
# Active Directory
# ---------------------------------------------------------------------------

# One hashtable of the wanted properties (lower case names) per object in the OU
function Search-Directory {
    param([string]$Domain, [string]$Ou, [string]$Filter, [string[]]$Property, [pscredential]$Credential)
    # A / in the name of an OU has to be escaped in an LDAP path
    $Arguments = @("LDAP://$Domain/$($Ou -replace '(?<!\\)/', '\/')")
    if ($Credential) { $Arguments += $Credential.UserName, $Credential.GetNetworkCredential().Password }
    $Root = New-Object DirectoryServices.DirectoryEntry -ArgumentList $Arguments
    $Searcher = New-Object DirectoryServices.DirectorySearcher($Root, $Filter, $Property)
    # Without paging AD stops at 1000 objects
    $Searcher.PageSize = 500
    $Found = $Searcher.FindAll()
    try {
        foreach ($R in $Found) {
            $Values = @{}
            foreach ($P in $Property) { $Values[$P] = if ($R.Properties[$P].Count) { "$($R.Properties[$P][0])" } }
            $Values
        }
    }
    finally { $Found.Dispose(); $Searcher.Dispose(); $Root.Dispose() }
}

# DNS name of the domain an OU is in
function Get-OuDomain {
    param([string]$Ou)
    $Parts = @([regex]::Matches($Ou, '(?i)(?<=(^|,)\s*DC=)[^,]+') | ForEach-Object { $_.Value.Trim() })
    if (-not $Parts.Count) { throw "Not a distinguished name: '$Ou' (expected like 'OU=Servers,DC=contoso,DC=com', in quotes)" }
    return $Parts -join '.'
}

# userAccountControl bit 2 = disabled
$EnabledFilter = '(!(userAccountControl:1.2.840.113556.1.4.803:=2))'

# Names of the enabled computers in an OU and the OUs under it
function Get-OuComputer {
    param([string]$Ou, [pscredential]$Credential)
    Search-Directory -Domain (Get-OuDomain $Ou) -Ou $Ou -Filter "(&(objectCategory=computer)$EnabledFilter)" -Property 'dnshostname', 'name' -Credential $Credential |
        ForEach-Object { if ($_['dnshostname']) { $_['dnshostname'] } else { $_['name'] } }
}

# Enabled users in an OU and the OUs under it, as domain\user
function Get-OuUser {
    param([string]$Ou, [pscredential]$Credential)
    $Domain = Get-OuDomain $Ou
    Search-Directory -Domain $Domain -Ou $Ou -Filter "(&(objectCategory=person)(objectClass=user)$EnabledFilter)" -Property 'samaccountname' -Credential $Credential |
        ForEach-Object { "$Domain\$($_['samaccountname'])" }
}

# The AD user for a name; $null when it does not exist. Throws when the domain
# cannot be asked.
function Resolve-DomainAccount {
    param([string]$Name, [pscredential]$Credential)
    Add-Type -AssemblyName System.DirectoryServices.AccountManagement
    $Domain = $env:USERDNSDOMAIN
    $Sam = $Name
    $Type = 'SamAccountName'
    if ($Name -match '^([^\\]+)\\(.+)$') { $Domain = $Matches[1]; $Sam = $Matches[2] }
    elseif ($Name -match '@(.+)$') {
        $Type = 'UserPrincipalName'
        if (-not $Domain) { $Domain = $Matches[1] }
    }
    if (-not $Domain -or $Domain -eq '.' -or $Domain -eq $env:COMPUTERNAME) { throw "Not a domain account: $Name" }

    $Arguments = @([DirectoryServices.AccountManagement.ContextType]::Domain, $Domain)
    if ($Credential) { $Arguments += $Credential.UserName, $Credential.GetNetworkCredential().Password }
    $Context = New-Object DirectoryServices.AccountManagement.PrincipalContext -ArgumentList $Arguments
    $Principal = [DirectoryServices.AccountManagement.UserPrincipal]::FindByIdentity(
        $Context, [DirectoryServices.AccountManagement.IdentityType]$Type, $Sam)
    if (-not $Principal) { return $null }
    # Computer and gMSA accounts end with $ and have no password to manage
    if ($Principal.SamAccountName.EndsWith('$')) { throw "Computer or managed service account, not supported: $Name" }
    return [pscustomobject]@{
        DomainUser = $Principal.Sid.Translate([Security.Principal.NTAccount]).Value
        Sid        = $Principal.Sid.Value
        Upn        = $Principal.UserPrincipalName
        Principal  = $Principal
    }
}

# Unlocks the account if it is locked; True when it was
function Unlock-AccountIfLocked {
    param($Account)
    if (-not $Account.Principal.IsAccountLockedOut()) { return $false }
    $Account.Principal.UnlockAccount()
    return $true
}

# True when AD accepts this password for the account
function Test-AccountPassword {
    param($Account, [Security.SecureString]$Password)
    $P = $Account.Principal
    return [bool]$P.Context.ValidateCredentials($P.SamAccountName, (ConvertTo-PlainText $Password))
}

# ---------------------------------------------------------------------------
# On the servers
# ---------------------------------------------------------------------------

# Returns one object per place where one of the SIDs is used, one ScanError
# object per part that could not be read, and a final Done object.
$ScanScript = {
    param([string[]]$Sid, [string]$SidFunction, [string[]]$AccountName)
    $ErrorActionPreference = 'Stop'
    $GetSid = [scriptblock]::Create($SidFunction)
    # A listed account that this server cannot translate (DC not reachable,
    # broken trust) must not be skipped silently
    $Unresolved = @{}
    function Find-Sid([string]$Name) {
        $Found = & $GetSid $Name
        if (-not $Found -and $Name -and -not $Name.StartsWith('.\') -and $Name -notlike "$env:COMPUTERNAME\*") {
            $Short = (($Name -split '\\')[-1] -split '@')[0]
            if ($AccountName -contains $Name -or $AccountName -contains $Short) { $Unresolved[$Name] = $true }
        }
        return $Found
    }
    function New-Usage($Kind, $Sid, $Name, $Path, $State, $CanUpdate) {
        [pscustomobject]@{ Kind = $Kind; Sid = $Sid; Name = $Name; Path = $Path; State = "$State"; CanUpdate = [bool]$CanUpdate }
    }

    try {
        foreach ($S in Get-CimInstance -ClassName Win32_Service) {
            $Found = Find-Sid $S.StartName
            if ($Found -and $Sid -contains $Found) { New-Usage 'Service' $Found $S.Name '' $S.State $true }
        }
    }
    catch { New-Usage 'ScanError' '' 'services' '' "$($_.Exception.Message)" $false }

    try {
        # WAS is there when IIS is installed
        if (Get-Service -Name WAS -ErrorAction SilentlyContinue) {
            Import-Module WebAdministration
            foreach ($P in Get-ChildItem IIS:\AppPools) {
                if ("$($P.processModel.identityType)" -ne 'SpecificUser') { continue }
                $Found = Find-Sid $P.processModel.userName
                if ($Found -and $Sid -contains $Found) { New-Usage 'AppPool' $Found $P.Name '' $P.state $true }
            }
        }
    }
    catch { New-Usage 'ScanError' '' 'application pools' '' "$($_.Exception.Message)" $false }

    try {
        foreach ($T in Get-ScheduledTask) {
            $User = "$($T.Principal.UserId)"
            if (-not $User -or $User -match '^(SYSTEM|LOCAL SERVICE|NETWORK SERVICE|S-1-5-(18|19|20))$') { continue }
            # The task XML usually holds the SID, which cannot be confused with
            # a local account of the same name (Principal.UserId often has no domain)
            try { $Xml = [xml](Export-ScheduledTask -TaskName $T.TaskName -TaskPath $T.TaskPath); $User = "$($Xml.Task.Principals.Principal.UserId)" }
            catch { }
            $Found = Find-Sid $User
            if ($Found -and $Sid -contains $Found) {
                $HasPassword = "$($T.Principal.LogonType)" -in 'Password', 'InteractiveOrPassword'
                New-Usage 'Task' $Found $T.TaskName $T.TaskPath $T.State $HasPassword
            }
        }
    }
    catch { New-Usage 'ScanError' '' 'scheduled tasks' '' "$($_.Exception.Message)" $false }

    foreach ($N in $Unresolved.Keys) { New-Usage 'ScanError' '' "account $N" '' 'the name cannot be resolved on this server' $false }
    New-Usage 'Done' '' '' '' '' $false
}

# Puts the password into every item of one user and restarts what was running
$UpdateScript = {
    param([object[]]$Item, [string]$UserName, [Security.SecureString]$Password, [bool]$Restart)
    $ErrorActionPreference = 'Stop'
    $Plain = (New-Object Net.NetworkCredential('', $Password)).Password
    function New-Result($I, $Ok, $Message) {
        [pscustomobject]@{ Kind = $I.Kind; Name = $I.Name; Ok = [bool]$Ok; Message = "$Message".Replace($Plain, '***') }
    }
    if (@($Item | Where-Object { $_.Kind -eq 'AppPool' }).Count) { Import-Module WebAdministration }

    $Updated = @()
    foreach ($I in $Item) {
        try {
            if ($I.Kind -eq 'Service') {
                $Svc = Get-CimInstance -ClassName Win32_Service -Filter "Name='$($I.Name -replace "'", "\'")'"
                $R = Invoke-CimMethod -InputObject $Svc -MethodName Change -Arguments @{ StartName = $Svc.StartName; StartPassword = $Plain }
                if ($R.ReturnValue -ne 0) { throw "Win32_Service.Change returned $($R.ReturnValue)" }
            }
            elseif ($I.Kind -eq 'AppPool') {
                Set-ItemProperty -LiteralPath "IIS:\AppPools\$($I.Name)" -Name processModel.password -Value $Plain
            }
            else {
                Set-ScheduledTask -TaskName $I.Name -TaskPath $I.Path -User $UserName -Password $Plain | Out-Null
            }
            $Updated += $I
        }
        catch { New-Result $I $false "password not set: $($_.Exception.Message)" }
    }

    # Restart only after everything has the new password
    foreach ($I in $Updated) {
        $Done = 'password set'
        try {
            if ($Restart -and $I.Kind -eq 'Service') {
                $Svc = Get-Service -Name $I.Name
                if ($Svc.Status -eq 'Running') {
                    # Stopping also stops the services that depend on it
                    $Dependents = @($Svc.DependentServices | Where-Object { $_.Status -eq 'Running' })
                    Stop-Service -InputObject $Svc -Force
                    Start-Service -Name $I.Name
                    foreach ($D in $Dependents) { Start-Service -Name $D.Name }
                    $Done = 'password set, restarted'
                }
            }
            elseif ($Restart -and $I.Kind -eq 'AppPool') {
                if ((Get-WebAppPoolState -Name $I.Name).Value -eq 'Started') {
                    Restart-WebAppPool -Name $I.Name
                    $Done = 'password set, recycled'
                }
            }
            New-Result $I $true $Done
        }
        catch { New-Result $I $false "password set, but restart failed: $($_.Exception.Message)" }
    }
}

# Scans all servers in parallel
function Find-AccountUsage {
    param([string[]]$Server, [object[]]$Account, [pscredential]$Credential)
    # Short names and UPNs, to recognise an account a server cannot translate
    $Names = @(foreach ($A in $Account) {
        $A.DomainUser
        (($A.DomainUser -split '\\')[-1] -split '@')[0]
        if ($A.Upn) { $A.Upn; ($A.Upn -split '@')[0] }
    })
    $Invoke = @{
        ComputerName = $Server
        ScriptBlock  = $ScanScript
        ArgumentList = @($Account | ForEach-Object { $_.Sid }), ${function:Get-AccountSid}.ToString(), $Names
        ErrorAction  = 'SilentlyContinue'
        ErrorVariable = 'ScanErrors'
    }
    if ($Credential) { $Invoke['Credential'] = $Credential }
    $ScanErrors = @()
    $Output = @(Invoke-Command @Invoke)

    $Usage = @()
    $Unreachable = @()
    foreach ($S in $Server) {
        $Mine = @($Output | Where-Object { $_.PSComputerName -eq $S })
        $Problems = @($Mine | Where-Object { $_.Kind -eq 'ScanError' } | ForEach-Object { "cannot read $($_.Name): $($_.State)" })
        if (-not @($Mine | Where-Object { $_.Kind -eq 'Done' }).Count) {
            $E = @($ScanErrors | Where-Object { "$($_.TargetObject)" -eq $S -or $_.OriginInfo.PSComputerName -eq $S }) | Select-Object -First 1
            $Problems = @(if ($E) { "$($E.Exception.Message)" } else { 'no result (connection failed)' })
        }
        foreach ($P in $Problems) { $Unreachable += [pscustomobject]@{ Server = $S; Message = $P } }
        foreach ($U in ($Mine | Where-Object { $_.Kind -notin 'Done', 'ScanError' })) {
            $A = $Account | Where-Object { $_.Sid -eq $U.Sid } | Select-Object -First 1
            $Usage += [pscustomobject]@{ User = $A.DomainUser; Sid = $U.Sid; Server = $S; Kind = $U.Kind
                Name = $U.Name; Path = $U.Path; State = $U.State; CanUpdate = $U.CanUpdate }
        }
    }
    return [pscustomobject]@{ Usage = $Usage; Unreachable = $Unreachable }
}

# Updates one user's items, one server after the other, so that servers of one
# farm do not restart at the same time. Returns one result per item, including
# the items of servers that did not answer.
function Update-AccountUsage {
    param([object[]]$Usage, [string]$UserName, [Security.SecureString]$Password, [bool]$Restart, [pscredential]$Credential)
    foreach ($Group in ($Usage | Group-Object Server)) {
        $Server = $Group.Name
        $Invoke = @{
            ComputerName = $Server
            ScriptBlock  = $UpdateScript
            ArgumentList = @($Group.Group), $UserName, $Password, $Restart
        }
        if ($Credential) { $Invoke['Credential'] = $Credential }
        try {
            foreach ($R in @(Invoke-Command @Invoke)) {
                [pscustomobject]@{ Server = $Server; Kind = $R.Kind; Name = $R.Name; Ok = $R.Ok; Message = $R.Message }
            }
        }
        catch {
            foreach ($I in $Group.Group) {
                [pscustomobject]@{ Server = $Server; Kind = $I.Kind; Name = $I.Name; Ok = $false; Message = "server not updated: $($_.Exception.Message)" }
            }
        }
    }
}

if ($FunctionsOnly) { return }

# ---------------------------------------------------------------------------
# Console and log file (never passwords)
# ---------------------------------------------------------------------------
$LogReady = $false
try {
    $LogDir = Split-Path -Parent $LogPath
    if ($LogDir -and -not (Test-Path -LiteralPath $LogDir)) { New-Item -ItemType Directory -Path $LogDir -Force -WhatIf:$false -Confirm:$false | Out-Null }
    Add-Content -LiteralPath $LogPath -Value '' -WhatIf:$false -Confirm:$false
    $LogReady = $true
}
catch { Write-Host "WARN  Log file not available ($LogPath): $($_.Exception.Message)" -ForegroundColor Yellow }

function Write-Log {
    param([string]$Message, [ValidateSet('INFO', 'WARN', 'ERROR')][string]$Level = 'INFO')
    if ($Level -eq 'INFO') { Write-Host $Message }
    else { Write-Host "$Level  $Message" -ForegroundColor $(if ($Level -eq 'WARN') { 'Yellow' } else { 'Red' }) }
    if ($script:LogReady) {
        $Line = '{0}  {1,-5}  {2}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $Level, $Message
        try { Add-Content -LiteralPath $script:LogPath -Value $Line -Encoding UTF8 -WhatIf:$false -Confirm:$false } catch { }
    }
}

function Stop-Script {
    param([string]$Message)
    Write-Log $Message 'ERROR'
    exit 2
}

# ---------------------------------------------------------------------------
# Start
# ---------------------------------------------------------------------------
trap {
    Write-Log "Script error (line $($_.InvocationInfo.ScriptLineNumber)): $($_.Exception.Message)" 'ERROR'
    exit 2
}

$OuUsers = @(foreach ($Ou in $UserOU) { Get-OuUser -Ou $Ou -Credential $Credential })
$OuServers = @(foreach ($Ou in $ServerOU) { Get-OuComputer -Ou $Ou -Credential $Credential })
$UserList = @(Select-UniqueName -Name (@(Read-NameList -Value $Users) + $OuUsers))
$ServerList = @(Select-UniqueName -Name (@(Read-NameList -Value $Servers) + $OuServers))
if (-not $UserList.Count -or -not $ServerList.Count) { Stop-Script 'Give -Users or -UserOU, and -Servers or -ServerOU (no user or no server was found).' }
if ($UpdateOnly -and -not $KeePassDatabase) { Stop-Script '-UpdateOnly needs -KeePassDatabase.' }
if ($Apply -and -not $KeePassDatabase -and -not $CsvPath) { Stop-Script '-Apply needs -KeePassDatabase or -CsvPath, or the new passwords would be lost.' }

$Mode = if (-not $Apply) { 'REPORT ONLY (add -Apply to change)' } elseif ($UpdateOnly) { 'UPDATE SERVERS from KeePass' } else { 'CHANGE PASSWORDS' }
Write-Log "=== Set-ServiceAccountPassword $ScriptVersion - $Mode"
Write-Log "$($UserList.Count) user(s), $($ServerList.Count) server(s)"
if ($UserOU) { Write-Log "Users from AD: $($OuUsers -join ', ')" }
if ($ServerOU) { Write-Log "Servers from AD: $($OuServers -join ', ')" }

# Users
$Accounts = @()
$Missing = @()
foreach ($Name in $UserList) {
    try {
        $A = Resolve-DomainAccount -Name $Name -Credential $Credential
        if (-not $A) { throw 'not found in Active Directory' }
        if (-not @($Accounts | Where-Object { $_.Sid -eq $A.Sid }).Count) { $Accounts += $A }
    }
    catch {
        $Sid = Get-AccountSid $Name
        Write-Log "${Name}: $($_.Exception.Message)" 'WARN'
        $Missing += $Name
        # The report can still look for a name that Windows knows
        if (-not $Apply -and $Sid) { $Accounts += [pscustomobject]@{ DomainUser = $Name; Sid = $Sid; Principal = $null } }
    }
}
if ($Apply -and $Missing.Count) { Stop-Script "Nothing changed: user(s) not usable: $($Missing -join ', ')" }
if (-not $Accounts.Count) { Stop-Script 'No user could be looked up.' }

# Changing the account the script itself runs with would cut it off halfway
$RunAs = if ($Credential) { Get-AccountSid $Credential.UserName } else { [Security.Principal.WindowsIdentity]::GetCurrent().User.Value }
if ($Apply -and -not $UpdateOnly -and @($Accounts | Where-Object { $_.Sid -eq $RunAs }).Count) {
    Stop-Script 'Nothing changed: the list contains the account this script runs with.'
}

# Find
Write-Log "Checking $($ServerList.Count) server(s)..."
$Scan = Find-AccountUsage -Server $ServerList -Account $Accounts -Credential $Credential
foreach ($A in $Accounts) {
    Write-Log ''
    Write-Log "##### $($A.DomainUser)"
    $Mine = @($Scan.Usage | Where-Object { $_.Sid -eq $A.Sid } | Sort-Object Server, Kind, Name)
    if (-not $Mine.Count) { Write-Log '  not found on any server' }
    foreach ($U in $Mine) {
        $Note = if ($U.CanUpdate) { '' } else { '  (no stored password - not changed)' }
        Write-Log ('  {0,-20}{1,-9}{2,-10}{3}{4}{5}' -f $U.Server, $U.Kind, $U.State, $U.Path, $U.Name, $Note)
    }
}
if ($Scan.Unreachable.Count) {
    Write-Log ''
    foreach ($X in $Scan.Unreachable) { Write-Log "$($X.Server): $($X.Message)" 'WARN' }
}

if (-not $Apply) {
    Write-Log ''
    Write-Log 'Report only - nothing was changed.'
    if ($Scan.Unreachable.Count) { exit 3 }
    exit 0
}

# Checks before the first change
if ($Scan.Unreachable.Count -and -not $IgnoreUnreachable) {
    Write-Log 'Nothing changed: not every server could be checked (-IgnoreUnreachable to continue anyway).' 'ERROR'
    exit 3
}
$Updatable = @($Scan.Usage | Where-Object { $_.CanUpdate })
$Todo = @($Accounts | Where-Object { $Sid = $_.Sid; @($Updatable | Where-Object { $_.Sid -eq $Sid }).Count })
if (-not $Todo.Count) {
    Write-Log 'Nothing to change.'
    if ($Scan.Unreachable.Count) { exit 3 }
    exit 0
}

$Store = $null
if ($KeePassDatabase) {
    if (Get-Process -Name KeePass -ErrorAction SilentlyContinue) {
        Write-Log 'KeePass is running. Close this database there, or its next save can undo what the script writes.' 'WARN'
    }
    $Store = Open-KeePassStore -Database $KeePassDatabase -ExePath $KeePassExePath -Group $KeePassGroup -KeyFile $KeyFile -UseWindowsAccount $UseWindowsAccount -NoMasterPassword $NoMasterPassword
}

$Action = if ($UpdateOnly) { 'update the servers with the passwords from KeePass' } else { 'reset the AD password and update the servers' }
if (-not $NoRestart) { $Action += ', restarting services and application pools' }
if (-not $PSCmdlet.ShouldProcess("$($Todo.Count) user(s): $(($Todo | ForEach-Object { $_.DomainUser }) -join ', ')", $Action)) {
    Write-Log 'Cancelled - nothing was changed.'
    exit 0
}

# Prove that the stores can be written before any password changes
if (-not $UpdateOnly) {
    if ($Store) { Save-KeePassStore $Store }
    if ($CsvPath) { Initialize-CsvStore -Path $CsvPath }
}

$Failures = @()
foreach ($A in $Todo) {
    Write-Log ''
    Write-Log "=== $($A.DomainUser)"
    $Mine = @($Updatable | Where-Object { $_.Sid -eq $A.Sid })

    if ($UpdateOnly) {
        $Password = Get-KeePassPassword -Store $Store -UserName $A.DomainUser
        if (-not $Password) {
            $Failures += "$($A.DomainUser): no password in KeePass"
            Write-Log "No password for this user in the KeePass group '$KeePassGroup' - skipped." 'ERROR'
            continue
        }
        # An old password on every server would lock the account
        try {
            # A locked account would refuse the right password too
            if (Unlock-AccountIfLocked -Account $A) { Write-Log 'account was locked out - unlocked' 'WARN' }
            $Valid = Test-AccountPassword -Account $A -Password $Password
        }
        catch { $Valid = $false; Write-Log "Cannot check the password: $($_.Exception.GetBaseException().Message)" 'ERROR' }
        if (-not $Valid) {
            $Failures += "$($A.DomainUser): KeePass password not accepted by AD"
            Write-Log 'AD does not accept the password in KeePass - servers not touched. Run without -UpdateOnly to set a new one.' 'ERROR'
            continue
        }
    }
    else {
        $Password = New-AccountPassword -UserName $A.DomainUser
        $Notes = 'Used on: ' + (($Mine | ForEach-Object { "$($_.Server) $($_.Kind) $($_.Path)$($_.Name)" }) -join '; ')
        $Undo = $null
        # Stored BEFORE the reset, so a password that reached AD is never lost
        try {
            $Undo = Save-NewPassword -Store $Store -CsvPath $CsvPath -UserName $A.DomainUser -Password $Password -Notes $Notes
        }
        catch {
            Stop-Script "Cannot save the password, stopping. Not changed: this user and the ones after it. $($_.Exception.Message)"
        }
        try { $A.Principal.SetPassword((ConvertTo-PlainText $Password)) }
        catch {
            $Failures += "$($A.DomainUser): AD reset failed"
            Write-Log "AD reset failed, user skipped: $($_.Exception.GetBaseException().Message)" 'ERROR'
            foreach ($Problem in (Undo-NewPassword -Store $Store -Undo $Undo -CsvPath $CsvPath -UserName $A.DomainUser -Status 'NOT APPLIED (AD reset failed)')) {
                Write-Log $Problem 'ERROR'
            }
            continue
        }
        Write-Log 'Password saved and reset in AD.'
    }

    foreach ($R in @(Update-AccountUsage -Usage $Mine -UserName $A.DomainUser -Password $Password -Restart (-not $NoRestart) -Credential $Credential)) {
        $Line = '  {0,-20}{1,-9}{2} - {3}' -f $R.Server, $R.Kind, $R.Name, $R.Message
        if ($R.Ok) { Write-Log $Line }
        else { Write-Log $Line 'ERROR'; $Failures += "$($A.DomainUser) on $($R.Server): $($R.Kind) $($R.Name)" }
    }

    # An instance still using the old password may have locked the account
    try {
        if (Unlock-AccountIfLocked -Account $A) { Write-Log '  account was locked out - unlocked' 'WARN' }
    }
    catch { Write-Log "  could not check or unlock the account: $($_.Exception.Message)" 'WARN' }
}

Write-Log ''
Write-Log '=== Summary'
if ($CsvPath -and -not $UpdateOnly) { Write-Log "PASSWORDS IN PLAIN TEXT in $CsvPath - import into KeePass and delete the file." 'WARN' }
foreach ($X in $Scan.Unreachable) { Write-Log "Not checked: $($X.Server)" 'WARN' }
if ($Failures.Count) {
    foreach ($F in $Failures) { Write-Log "Failed: $F" 'ERROR' }
    Write-Log 'Fix the cause, then run again with -Apply -UpdateOnly -KeePassDatabase <file> (for a failed AD reset: without -UpdateOnly).'
}
else { Write-Log "Done: $($Todo.Count) user(s)." }
if ($Failures.Count -and -not $KeePassDatabase) { Write-Log 'Import the CSV into KeePass before any -UpdateOnly run.' 'WARN' }
if ($Scan.Unreachable.Count) { exit 3 }
if ($Failures.Count) { exit 1 }
exit 0
