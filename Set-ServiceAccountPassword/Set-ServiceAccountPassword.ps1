<#
.SYNOPSIS
    Set-ServiceAccountPassword.ps1 1.5.1 - finds where domain accounts are used
    on a list of servers (services, IIS application pools, scheduled tasks),
    resets their passwords in Active Directory, updates the servers and keeps
    the new passwords in KeePass 2.x.

.DESCRIPTION
    Runs on an admin computer with Windows PowerShell 5.1, KeePass 2.x, access
    to the domain and PowerShell remoting (WinRM) with admin rights on the
    servers. The ActiveDirectory module is not needed.

    WITHOUT -Apply THE SCRIPT ONLY REPORTS: where each user is used, what -Apply
    would change in AD and on the servers, and a sample password file
    (passwords_PREVIEW.csv in the run folder) with DEMO passwords that are set
    nowhere.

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

.PARAMETER ExcludeUsers
    Users to leave alone, from -Users or -UserOU: names separated by commas, or
    a text file. The domain part is not needed.

.PARAMETER Apply
    Really change the passwords. Asks for confirmation once.

.PARAMETER UpdateOnly
    With -Apply: do not reset anything in AD; take the passwords already in
    KeePass and put them on the servers (retry after a failed update).

.PARAMETER GrantLogonAsService
    The scan (also without -Apply) checks the "Log on as a service" right of
    every service account on its server and warns where it is missing.
    With -Apply: before a service is restarted, give its account the "Log on
    as a service" right on that server when the account does not have it
    (Windows refuses to start the service otherwise). Off by default. Only the
    direct right is checked, and a Group Policy that sets this right can take
    it away again at its next refresh: then add the account to that policy.
    Without this switch the check below still shows where the right is missing, in the report and in the log.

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

.PARAMETER ReportDir
    Every run gets its own folder here: LOCAL_ONLY_real_names (HTML report,
    log, alias map) and debug_bundle (the same report and log with server,
    user and item names replaced), plus a zip of the bundle to share.
    Default C:\ProgramData\ServiceAccountPassword\Runs

.PARAMETER NoOpenReport
    Do not open the HTML report at the end of the run.

    -Debug (common parameter): mail the debug bundle files at the end, only
    when the leak check is clean. Mail settings: see
    Set-ServiceAccountPassword.settings.example.psd1.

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
    [string[]]$ExcludeUsers = @(),
    [switch]$Apply,
    [switch]$UpdateOnly,
    [switch]$NoRestart,
    [switch]$GrantLogonAsService,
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
    [string]$ReportDir = (Join-Path $env:ProgramData 'ServiceAccountPassword\Runs'),
    [switch]$NoOpenReport,
    # For Test-Functions.ps1: only load the functions
    [switch]$FunctionsOnly,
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
$ScriptVersion = '1.7.1'
$MailDebug = [bool]$PSBoundParameters['Debug']
$DebugPreference = 'SilentlyContinue'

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

# The entries of -ExcludeUsers that mean this account. Compared without the
# domain: DOMAIN\name, name@domain and name are the same user.
function Find-ExcludedName {
    param([string[]]$Name, [string[]]$Exclude)
    $Keys = { param($N) $N; ($N -split '\\')[-1]; (($N -split '\\')[-1] -split '@')[0] }
    $Mine = @($Name | Where-Object { $_ } | ForEach-Object { & $Keys $_ })
    foreach ($E in $Exclude) {
        if (@(& $Keys $E | Where-Object { $Mine -contains $_ }).Count) { $E }
    }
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
    param([string[]]$Sid, [string]$SidFunction, [string[]]$AccountName, [string]$RightCode)
    $ErrorActionPreference = 'Stop'
    . ([scriptblock]::Create($RightCode))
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
        [pscustomobject]@{ Kind = $Kind; Sid = $Sid; Name = $Name; Path = $Path; State = "$State"; CanUpdate = [bool]$CanUpdate; LogonRight = $null }
    }

    try {
        foreach ($S in Get-CimInstance -ClassName Win32_Service) {
            $Found = Find-Sid $S.StartName
            if ($Found -and $Sid -contains $Found) {
                $Usage = New-Usage 'Service' $Found $S.Name '' $S.State $true
                # $null when it cannot be read (not an administrator, no access)
                try { $Usage.LogonRight = [bool](Test-LogonRight -Sid $Found) } catch { }
                $Usage
            }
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

# Reads and adds rights of the Windows Local Security Authority ("Log on as a
# service" is SeServiceLogonRight). Runs on the server, so it is passed there
# as text. Test-LogonRight: is the right given to this account directly.
$LogonRightCode = @'
if (-not ('LsaRights' -as [type])) {
    Add-Type -TypeDefinition @"
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Security.Principal;
public static class LsaRights {
    [StructLayout(LayoutKind.Sequential)] struct ObjectAttributes { public int Length; public IntPtr Root; public IntPtr Name; public int Attributes; public IntPtr Descriptor; public IntPtr Quality; }
    [StructLayout(LayoutKind.Sequential)] struct UnicodeString { public ushort Length; public ushort MaximumLength; public IntPtr Buffer; }
    [DllImport("advapi32.dll")] static extern uint LsaOpenPolicy(IntPtr system, ref ObjectAttributes attributes, uint access, out IntPtr policy);
    [DllImport("advapi32.dll")] static extern uint LsaEnumerateAccountRights(IntPtr policy, byte[] sid, out IntPtr rights, out uint count);
    [DllImport("advapi32.dll")] static extern uint LsaAddAccountRights(IntPtr policy, byte[] sid, UnicodeString[] rights, uint count);
    [DllImport("advapi32.dll")] static extern uint LsaFreeMemory(IntPtr buffer);
    [DllImport("advapi32.dll")] static extern uint LsaClose(IntPtr policy);
    [DllImport("advapi32.dll")] static extern int LsaNtStatusToWinError(uint status);
    static IntPtr Open(uint access) {
        ObjectAttributes a = new ObjectAttributes(); a.Length = Marshal.SizeOf(typeof(ObjectAttributes));
        IntPtr policy; uint r = LsaOpenPolicy(IntPtr.Zero, ref a, access, out policy);
        if (r != 0) throw new System.ComponentModel.Win32Exception(LsaNtStatusToWinError(r));
        return policy;
    }
    static byte[] Bytes(string sid) { SecurityIdentifier s = new SecurityIdentifier(sid); byte[] b = new byte[s.BinaryLength]; s.GetBinaryForm(b, 0); return b; }
    public static string[] Get(string sid) {
        IntPtr policy = Open(0x800);
        try {
            IntPtr rights; uint count;
            uint r = LsaEnumerateAccountRights(policy, Bytes(sid), out rights, out count);
            if (r == 0xC0000034) return new string[0];   // account has no rights at all
            if (r != 0) throw new System.ComponentModel.Win32Exception(LsaNtStatusToWinError(r));
            List<string> list = new List<string>();
            for (uint i = 0; i < count; i++) {
                UnicodeString u = (UnicodeString)Marshal.PtrToStructure(new IntPtr(rights.ToInt64() + i * Marshal.SizeOf(typeof(UnicodeString))), typeof(UnicodeString));
                list.Add(Marshal.PtrToStringUni(u.Buffer, u.Length / 2));
            }
            LsaFreeMemory(rights);
            return list.ToArray();
        }
        finally { LsaClose(policy); }
    }
    public static void Add(string sid, string right) {
        IntPtr policy = Open(0x811);
        try {
            UnicodeString u = new UnicodeString(); u.Length = (ushort)(right.Length * 2); u.MaximumLength = (ushort)(u.Length + 2);
            u.Buffer = Marshal.StringToHGlobalUni(right);
            try {
                uint r = LsaAddAccountRights(policy, Bytes(sid), new UnicodeString[] { u }, 1);
                if (r != 0) throw new System.ComponentModel.Win32Exception(LsaNtStatusToWinError(r));
            }
            finally { Marshal.FreeHGlobal(u.Buffer); }
        }
        finally { LsaClose(policy); }
    }
}
"@
}
function Test-LogonRight {
    param([string]$Sid, [string]$Right = 'SeServiceLogonRight')
    return ([LsaRights]::Get($Sid) -contains $Right)
}
function Grant-LogonRight {
    param([string]$Sid, [string]$Right = 'SeServiceLogonRight')
    [LsaRights]::Add($Sid, $Right)
}
'@

# Puts the password into every item of one user and restarts what was running
$UpdateScript = {
    param([object[]]$Item, [string]$UserName, [Security.SecureString]$Password, [bool]$Restart, [bool]$Grant, [string]$RightCode)
    $ErrorActionPreference = 'Stop'
    . ([scriptblock]::Create($RightCode))
    $Plain = (New-Object Net.NetworkCredential('', $Password)).Password
    function New-Result($I, $Ok, $Message) {
        [pscustomobject]@{ Kind = $I.Kind; Name = $I.Name; Path = $I.Path; Ok = [bool]$Ok; Message = "$Message".Replace($Plain, '***') }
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
        $Missing = $false
        try {
            if ($Restart -and $I.Kind -eq 'Service') {
                try { $Missing = -not (Test-LogonRight -Sid $I.Sid) } catch { }
                if ($Missing -and $Grant) {
                    Grant-LogonRight -Sid $I.Sid
                    $Missing = $false
                    $Done = 'password set, "Log on as a service" right granted'
                }
                $Svc = Get-Service -Name $I.Name
                if ($Svc.Status -eq 'Running') {
                    # Stopping also stops the services that depend on it
                    $Dependents = @($Svc.DependentServices | Where-Object { $_.Status -eq 'Running' })
                    Stop-Service -InputObject $Svc -Force
                    Start-Service -Name $I.Name
                    foreach ($D in $Dependents) { Start-Service -Name $D.Name }
                    $Done = $Done + ', restarted'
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
        catch {
            $Hint = if ($Missing) { ' - the account has no "Log on as a service" right here (add it in Group Policy, or use -GrantLogonAsService)' } else { '' }
            New-Result $I $false "password set, but restart failed: $($_.Exception.Message)$Hint"
        }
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
        ArgumentList = @($Account | ForEach-Object { $_.Sid }), ${function:Get-AccountSid}.ToString(), $Names, $LogonRightCode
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
                Name = $U.Name; Path = $U.Path; State = $U.State; CanUpdate = $U.CanUpdate; LogonRight = $U.LogonRight }
        }
    }
    return [pscustomobject]@{ Usage = $Usage; Unreachable = $Unreachable }
}

# Updates one user's items, one server after the other, so that servers of one
# farm do not restart at the same time. Returns one result per item, including
# the items of servers that did not answer.
function Update-AccountUsage {
    param([object[]]$Usage, [string]$UserName, [Security.SecureString]$Password, [bool]$Restart, [bool]$Grant, [pscredential]$Credential)
    foreach ($Group in ($Usage | Group-Object Server)) {
        $Server = $Group.Name
        $Invoke = @{
            ComputerName = $Server
            ScriptBlock  = $UpdateScript
            ArgumentList = @($Group.Group), $UserName, $Password, $Restart, $Grant, $LogonRightCode
        }
        if ($Credential) { $Invoke['Credential'] = $Credential }
        try {
            foreach ($R in @(Invoke-Command @Invoke)) {
                [pscustomobject]@{ Server = $Server; Kind = $R.Kind; Name = $R.Name; Path = $R.Path; Ok = $R.Ok; Message = $R.Message }
            }
        }
        catch {
            foreach ($I in $Group.Group) {
                [pscustomobject]@{ Server = $Server; Kind = $I.Kind; Name = $I.Name; Path = $I.Path; Ok = $false; Message = "server not updated: $($_.Exception.Message)" }
            }
        }
    }
}

# ---------------------------------------------------------------------------
# Masking: real names never reach the debug bundle
# ---------------------------------------------------------------------------
$script:Masks = @{}          # real name (any case) -> alias
$script:MaskNumber = @{}     # kind -> last number used
$script:MaskSecrets = @()    # passwords
$script:MaskRegex = $null

# One alias for all the forms of one thing
function Add-MaskName {
    param([string]$Kind, [string[]]$Form)
    $Form = @($Form | Where-Object { $_ -and $_.Trim().Length -ge 2 -and $_ -notin 'localhost', 'Microsoft', 'Windows' } | ForEach-Object { $_.Trim() })
    if (-not $Form.Count) { return }
    $Alias = $Form | ForEach-Object { $script:Masks[$_] } | Where-Object { $_ } | Select-Object -First 1
    if (-not $Alias) {
        if ($Kind -eq 'domain') { $Alias = '<domain>' }
        else {
            $script:MaskNumber[$Kind] = 1 + $script:MaskNumber[$Kind]
            $Alias = "<$Kind-$($script:MaskNumber[$Kind])>"
        }
    }
    foreach ($F in $Form) { if (-not $script:Masks.ContainsKey($F)) { $script:Masks[$F] = $Alias; $script:MaskRegex = $null } }
}

function Add-MaskDomain {
    param([string]$Name)
    if (-not $Name -or $Name -eq '.') { return }
    $Labels = $Name -split '\.'
    # the parent domains too: other hosts of the organisation end in them
    $Forms = @($Name) + @(for ($i = 1; $i -lt $Labels.Count - 1; $i++) { $Labels[$i..($Labels.Count - 1)] -join '.' })
    # "ad" alone would mask the word AD everywhere
    if ($Labels[0] -ne 'ad') { $Forms += $Labels[0] }
    Add-MaskName 'domain' $Forms
}

function Add-MaskServer {
    param([string]$Name)
    if (-not $Name -or $Name -match '^[\d.]+$' -or $Name -match ':') { return }   # addresses are masked anyway
    $Short, $Domain = $Name -split '\.', 2
    Add-MaskName 'server' $Name, $Short
    if ($Domain) { Add-MaskDomain $Domain }
}

# DOMAIN\user, user@domain or user
function Add-MaskUser {
    param([string]$Name)
    if ($Name -match '^([^\\]+)\\(.+)$') { Add-MaskDomain $Matches[1]; Add-MaskName 'user' $Matches[2], $Name }
    elseif ($Name -match '^([^@]+)@(.+)$') { $User = $Matches[1]; Add-MaskDomain $Matches[2]; Add-MaskName 'user' $Name, $User }
    else { Add-MaskName 'user' $Name }
}

function Add-MaskSecret {
    param([string]$Text)
    if ($Text) { $script:MaskSecrets += $Text }
}

function Get-MaskRegex {
    if (-not $script:MaskRegex -and $script:Masks.Count) {
        # A dotted name (FQDN, domain) is masked even when a word is glued to it
        $Names = $script:Masks.Keys | Sort-Object { $_.Length } -Descending |
            ForEach-Object { [regex]::Escape($_) + $(if (-not $_.Contains('.')) { '(?![A-Za-z0-9])' }) }
        $script:MaskRegex = New-Object Text.RegularExpressions.Regex("(?<![A-Za-z0-9])(?:$($Names -join '|'))", 'IgnoreCase')
    }
    return $script:MaskRegex
}

$SidPattern = 'S-1-\d+(?:-\d+)+'
$Octet = '(?:25[0-5]|2[0-4]\d|1?\d?\d)'
$IpPattern = "(?<![\d.])(?:$Octet\.){3}$Octet(?!\.?\d)|(?i:\b(?:[0-9a-f]{1,4}:){4,7}[0-9a-f]{1,4}\b|\bfe80::[0-9a-f:%]+)"

function Protect-Text {
    param([string]$Text)
    if (-not $Text) { return $Text }
    foreach ($S in $script:MaskSecrets) { $Text = $Text.Replace($S, '<password>') }
    # Distinguished names hold display names of people and OUs
    $Text = $Text -replace '\b(?:CN|OU|DC)=[^;''"\r\n]+', '<dn>'
    $Regex = Get-MaskRegex
    if ($Regex) { $Text = $Regex.Replace($Text, [Text.RegularExpressions.MatchEvaluator] { param($M) $script:Masks[$M.Value] }) }
    # Names the script never learned: hosts and accounts of the domain, shares
    $Text = $Text -replace '[\w-]+(?=\.<domain>)', '<host>'
    $Text = $Text -replace '<domain>\\[\w.$-]+', '<domain>\<user>'
    $Text = $Text -replace '\\\\[\w.-]+(?=\\)', '\\<host>'
    $Text = $Text -replace '[\w.+-]+@[\w.-]+\.[A-Za-z]{2,}', '<email>'
    $Text = $Text -replace $SidPattern, '<sid>'
    return $Text -replace $IpPattern, '<ip>'
}

# What is still there that must not be. Names are reported by alias only.
function Find-Leak {
    param([string]$Text)
    if ($Text -match '<(server|host|domain)(-\d+)?>\.[A-Za-z]') { 'part of a domain name' }
    $Text = $Text -replace '<[a-z]+(-\d+)?>', ' '
    $Regex = Get-MaskRegex
    if ($Regex) { foreach ($M in $Regex.Matches($Text)) { "name of $($script:Masks[$M.Value])" } }
    foreach ($S in $script:MaskSecrets) { if ($Text.Contains($S)) { 'a password' } }
    if ($Text -match $SidPattern) { 'a SID' }
    if ($Text -match $IpPattern) { 'an IP address' }
}

# ---------------------------------------------------------------------------
# HTML report: one page, no scripts, nothing from the internet
# ---------------------------------------------------------------------------
function New-HtmlReport {
    param($Run, [switch]$Sanitize)
    $Enc = {
        param($Value)
        $Text = "$Value"
        if ($Sanitize) { $Text = Protect-Text $Text }
        [Net.WebUtility]::HtmlEncode($Text)
    }
    $Items = @($Run.Items)
    $Failed = @($Items | Where-Object { $_.Ok -eq $false }).Count
    $Banner, $Class = if ($Run.ExitCode -eq 2) { 'STOPPED - see Needs attention', 'bad' }
        elseif ($Run.ExitCode -ne 0) { 'ATTENTION REQUIRED', 'bad' }
        elseif ($Run.Mode -like 'REPORT*') { 'REPORT ONLY - nothing was changed', 'info' }
        else { 'SUCCESS', 'good' }
    $Cards = [ordered]@{
        'Users'          = @($Run.Users).Count
        'Servers'        = @($Run.Servers).Count
        'Places found'   = $Items.Count
        'Updated'        = @($Items | Where-Object { $_.Ok -eq $true }).Count
        'Failed'         = $Failed
    }

    $H = New-Object Text.StringBuilder
    [void]$H.Append(@"
<!doctype html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>Service account passwords $($Run.Started.ToString('yyyy-MM-dd HH:mm'))</title>
<style>
 body { font: 14px/1.45 "Segoe UI", Arial, sans-serif; color: #1f2328; background: #f6f8fa; margin: 0; padding: 24px; }
 h1 { font-size: 22px; margin: 0 0 4px; }
 .meta, .small { color: #57606a; } .small { font-size: 12px; } .meta { margin-bottom: 16px; }
 .banner { padding: 12px 16px; border-radius: 6px; font-weight: 600; font-size: 16px; margin-bottom: 16px; border: 1px solid; }
 .banner.good { background: #dafbe1; color: #116329; border-color: #4ac26b; }
 .banner.bad  { background: #ffebe9; color: #a40e26; border-color: #ff8182; }
 .banner.info { background: #ddf4ff; color: #0969da; border-color: #54aeff; }
 .cards { display: flex; flex-wrap: wrap; gap: 8px; margin-bottom: 16px; }
 .card { background: #fff; border: 1px solid #d0d7de; border-radius: 6px; padding: 8px 12px; min-width: 110px; }
 .card .n { font-size: 20px; font-weight: 600; } .card .l { color: #57606a; font-size: 12px; }
 .card.warn { border-color: #ff8182; background: #fff5f5; }
 .attention { background: #fff; border: 1px solid #ff8182; border-radius: 6px; padding: 8px 16px; margin-bottom: 16px; }
 .attention h2 { font-size: 15px; margin: 4px 0; color: #a40e26; } .attention li { margin: 3px 0; }
 .scroll { overflow-x: auto; }
 table { border-collapse: collapse; width: 100%; background: #fff; border: 1px solid #d0d7de; }
 th { background: #eaeef2; text-align: left; padding: 6px 8px; font-size: 12px; border-bottom: 1px solid #d0d7de; }
 td { padding: 5px 8px; border-bottom: 1px solid #eaeef2; vertical-align: top; }
 tr.user td { background: #f0f3f6; font-weight: 600; border-top: 2px solid #d0d7de; }
 tr.bad td { background: #fff5f5; } tr.good td { background: #f4fdf6; }
</style></head><body>
<h1>Service account passwords</h1>
<div class="meta">$(& $Enc $Run.Mode) &middot; $($Run.Started.ToString('yyyy-MM-dd HH:mm:ss')) &middot; script $(& $Enc $Run.Version)$(if ($Sanitize) { ' &middot; names replaced' })</div>
<div class="banner $Class">$Banner</div>
<div class="cards">

"@)
    foreach ($C in $Cards.GetEnumerator()) {
        $Warn = if ($C.Key -eq 'Failed' -and $C.Value) { ' warn' }
        [void]$H.Append("<div class=`"card$Warn`"><div class=n>$($C.Value)</div><div class=l>$($C.Key)</div></div>`n")
    }
    [void]$H.Append("</div>`n")

    if (@($Run.Attention).Count) {
        [void]$H.Append("<div class=attention><h2>Needs attention</h2><ul>`n")
        foreach ($A in $Run.Attention) { [void]$H.Append("<li>$(& $Enc $A)</li>`n") }
        [void]$H.Append("</ul></div>`n")
    }

    [void]$H.Append("<div class=scroll><table><thead><tr><th>Server</th><th>Type</th><th>Name</th><th>State</th><th>Result</th></tr></thead><tbody>`n")
    foreach ($U in $Run.Users) {
        [void]$H.Append("<tr class=user><td colspan=5>$(& $Enc $U.Name) <span class=small>password: $(& $Enc $U.Password)</span></td></tr>`n")
        $Mine = @($Items | Where-Object { $_.User -eq $U.Name } | Sort-Object Server, Kind, Name)
        if (-not $Mine.Count) { [void]$H.Append("<tr><td colspan=5 class=small>not found on any server</td></tr>`n") }
        foreach ($I in $Mine) {
            $Row = if ($I.Ok -eq $true) { 'good' } elseif ($I.Ok -eq $false) { 'bad' }
            $Cells = $I.Server, $I.Kind, "$($I.Path)$($I.Name)", $I.State, $I.Result | ForEach-Object { "<td>$(& $Enc $_)</td>" }
            [void]$H.Append("<tr class=`"$Row`">$($Cells -join '')</tr>`n")
        }
    }
    [void]$H.Append("</tbody></table></div>`n$(if (@($Run.Ignored).Count) { "<p class=small>Ignored users: $(& $Enc (@($Run.Ignored) -join ', '))</p>`n" })<p class=small>Servers checked: $(& $Enc (@($Run.Servers) -join ', '))</p>`n</body></html>`n")
    return $H.ToString()
}

# ---------------------------------------------------------------------------
# Run folder, debug bundle, mail
# ---------------------------------------------------------------------------

# LOCAL_ONLY_real_names and debug_bundle; the bundle is zipped only when the
# leak check is clean.
function Write-RunOutput {
    param([string]$Folder, $Run, [string[]]$Line)
    $Local = Join-Path $Folder 'LOCAL_ONLY_real_names'
    $Bundle = Join-Path $Folder 'debug_bundle'
    foreach ($D in $Local, $Bundle) { New-Item -ItemType Directory -Path $D -Force -WhatIf:$false -Confirm:$false | Out-Null }
    $Utf8 = New-Object Text.UTF8Encoding($false)
    $Write = { param($Path, $Text) [IO.File]::WriteAllText($Path, $Text, $Utf8) }

    # A sample of the password file, only in the local folder. The passwords are
    # made up and marked, so that they cannot be mistaken for real ones.
    if (@($Run.Preview).Count) {
        $Rows = foreach ($P in $Run.Preview) {
            $Demo = 'DEMO-' + (ConvertTo-PlainText (New-AccountPassword -UserName $P.Name)).Substring(5)
            Add-MaskSecret $Demo
            [pscustomobject]@{ Title = $P.Name; UserName = $P.Name; Password = $Demo; URL = ''; Notes = "DEMO, not set in AD - $($P.Notes)" }
        }
        $Rows | Export-Csv -LiteralPath (Join-Path $Local 'passwords_PREVIEW.csv') -NoTypeInformation -Encoding UTF8 -WhatIf:$false -Confirm:$false
    }

    $Report = Join-Path $Local 'report.html'
    & $Write $Report (New-HtmlReport -Run $Run)
    & $Write (Join-Path $Local 'run.log') (($Line -join "`r`n") + "`r`n")
    & $Write (Join-Path $Bundle 'report.html') (New-HtmlReport -Run $Run -Sanitize)
    & $Write (Join-Path $Bundle 'run.log') ((@($Line | ForEach-Object { Protect-Text $_ }) -join "`r`n") + "`r`n")
    $script:Masks.GetEnumerator() | ForEach-Object { [pscustomobject]@{ Alias = $_.Value; RealName = $_.Key } } |
        Sort-Object Alias, RealName | Export-Csv -LiteralPath (Join-Path $Local 'alias_map.csv') -NoTypeInformation -Encoding UTF8 -WhatIf:$false -Confirm:$false

    # In HTML only the text counts, not the tags and the style sheet
    $Found = @(foreach ($File in Get-ChildItem -LiteralPath $Bundle -File) {
        $Text = [IO.File]::ReadAllText($File.FullName)
        if ($File.Extension -eq '.html') {
            $Text = [Net.WebUtility]::HtmlDecode(($Text -replace '(?s)<style>.*?</style>', ' ' -replace '</?(!doctype|html|head|body|meta|title|style|h1|h2|div|span|ul|li|p|table|thead|tbody|tr|th|td)\b[^>]*>', ' '))
            # fixed words of the report itself
            $Text = $Text -replace 'Service account passwords|Needs attention|Places found|Servers checked|Ignored users', ' '
        }
        Find-Leak $Text | ForEach-Object { "$($File.Name): $_" }
    }) | Sort-Object -Unique
    $Clean = -not $Found.Count
    $Check = if ($Clean) { 'CLEAN - no known names, IP addresses, SIDs or passwords found.' } else { "FINDINGS - not zipped:`r`n  " + ($Found -join "`r`n  ") }
    & $Write (Join-Path $Bundle 'sanitizer_check.txt') "$Check`r`n"

    $Zip = "$($Folder)_debug_bundle.zip"
    if ($Clean) {
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        [IO.Compression.ZipFile]::CreateFromDirectory($Bundle, $Zip)
    }
    return [pscustomobject]@{ Report = $Report; Local = $Local; Bundle = $Bundle; Zip = $(if ($Clean) { $Zip }); Clean = $Clean }
}

# KeePass note: where the account is used
function Format-UsedOn($Items) { 'Used on: ' + (($Items | ForEach-Object { "$($_.Server) $($_.Kind) $($_.Path)$($_.Name)" }) -join '; ') }

# Mails the bundle files. Returns what happened; never throws.
function Send-DebugMail {
    param([hashtable]$Settings, $Output)
    $Missing = @('MailSmtpServer', 'MailFrom', 'MailTo' | Where-Object { -not $Settings[$_] })
    if ($Missing.Count) { return "Debug mail NOT sent: $($Missing -join ', ') missing in Set-ServiceAccountPassword.settings.psd1" }
    if (-not $Output.Clean) { return "Debug mail NOT sent: the leak check found something, see $(Join-Path $Output.Bundle 'sanitizer_check.txt')" }
    try {
        $Mail = @{
            SmtpServer  = "$($Settings.MailSmtpServer)"
            Port        = if ($Settings.MailPort) { [int]$Settings.MailPort } else { 25 }
            From        = "$($Settings.MailFrom)"
            To          = @($Settings.MailTo)
            Subject     = "Set-ServiceAccountPassword debug $(Split-Path -Leaf (Split-Path -Parent $Output.Bundle))"
            Body        = 'Report and log with server, user and item names replaced.'
            Attachments = @(Get-ChildItem -LiteralPath $Output.Bundle -File | ForEach-Object { $_.FullName })
            ErrorAction = 'Stop'
        }
        if ($Settings.MailUseSsl) { $Mail.UseSsl = $true }
        Send-MailMessage @Mail
        return "Debug files mailed to $($Mail.To -join ', ') (accepted by $($Mail.SmtpServer))."
    }
    catch { return "Debug mail FAILED: $($_.Exception.GetBaseException().Message)" }
}

# One console line: server, type, the rest. Always a space between them.
function Format-UsageLine {
    param([string]$Server, [int]$Width, [string]$Kind, [string]$Text)
    return "  $($Server.PadRight($Width)) $($Kind.PadRight(8)) $Text"
}

# What -Apply would do with one place; the same rules as $UpdateScript
function Get-PlannedAction {
    param($Item, [bool]$Restart, [switch]$Grant)
    if (-not $Item.CanUpdate) { return 'no stored password - would not be changed' }
    $Text = 'would set the password'
    if ($Restart -and $Item.Kind -eq 'Service' -and $Item.State -eq 'Running') { $Text = 'would set the password and restart' }
    if ($Restart -and $Item.Kind -eq 'AppPool' -and $Item.State -eq 'Started') { $Text = 'would set the password and recycle' }
    if ($Item.Kind -eq 'Service' -and $Item.LogonRight -eq $false) {
        if ($Grant -and $Restart) { return $Text.Replace('would set', 'would grant "Log on as a service", set') }
        return "$Text - the account has no `"Log on as a service`" right here, the service will not start (add it in Group Policy, or use -GrantLogonAsService)"
    }
    return $Text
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

$LogLines = New-Object Collections.Generic.List[string]
$Attention = New-Object Collections.Generic.List[string]

# DEBUG goes to the log files only
function Write-Log {
    param([string]$Message, [ValidateSet('DEBUG', 'INFO', 'WARN', 'ERROR')][string]$Level = 'INFO')
    if ($Level -eq 'INFO') { Write-Host $Message }
    elseif ($Level -ne 'DEBUG') {
        Write-Host "$Level  $Message" -ForegroundColor $(if ($Level -eq 'WARN') { 'Yellow' } else { 'Red' })
        $script:Attention.Add($Message)
    }
    $Line = '{0}  {1,-5}  {2}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $Level, $Message
    $script:LogLines.Add($Line)
    if ($script:LogReady) {
        try { Add-Content -LiteralPath $script:LogPath -Value $Line -Encoding UTF8 -WhatIf:$false -Confirm:$false } catch { }
    }
}

# What the report shows; filled while the script runs
$Run = @{ Version = $ScriptVersion; Started = Get-Date; Mode = 'START'; ExitCode = 0; Servers = @(); Users = @(); Items = @(); Attention = @(); Ignored = @(); Preview = @() }

# Every end of the script goes through here: report, debug bundle, mail
function Complete-Run {
    param([int]$Code)
    try {
        $Run.ExitCode = $Code
        $Run.Attention = @($script:Attention)
        Write-Log "Exit code $Code" 'DEBUG'
        $Kind = if ($Run.Mode -like 'REPORT*') { 'REPORT' } elseif ($Run.Mode -like 'UPDATE*') { 'UPDATE' } else { 'CHANGE' }
        $Folder = Join-Path $ReportDir ('{0:yyyy-MM-dd_HHmmss}_{1}' -f $Run.Started, $Kind)
        $Output = Write-RunOutput -Folder $Folder -Run $Run -Line $script:LogLines.ToArray()
        # The HTML report only (no passwords in it) - never the -CsvPath file or the alias map
        $global:PortalReportFiles += @($Output.Report)
        Write-Host ''
        Write-Host "Report (real names):  $($Output.Report)"
        if ($Run.Preview.Count) { Write-Host "Sample password file (DEMO passwords):  $(Join-Path $Output.Local 'passwords_PREVIEW.csv')" }
        if ($Output.Clean) { Write-Host "To share (names replaced):  $($Output.Zip)" -ForegroundColor Green }
        else { Write-Host "Debug bundle NOT zipped, a name was left in it: $(Join-Path $Output.Bundle 'sanitizer_check.txt')" -ForegroundColor Red }
        if ($MailDebug) {
            $Settings = @{}
            $SettingsPath = Join-Path $PSScriptRoot 'Set-ServiceAccountPassword.settings.psd1'
            if (Test-Path -LiteralPath $SettingsPath) { $Settings = Import-PowerShellDataFile -LiteralPath $SettingsPath }
            $globalHelper = Join-Path $PSScriptRoot '..\Common\Get-GlobalSettings.ps1'
            if (Test-Path -LiteralPath $globalHelper) { . $globalHelper; $Settings = Add-GlobalSettings $Settings }
            $Result = Send-DebugMail -Settings $Settings -Output $Output
            Write-Host $Result
            [IO.File]::AppendAllText((Join-Path $Output.Local 'debug_mail_result.txt'), "$Result`r`n")
        }
        if (-not $NoOpenReport -and [Environment]::UserInteractive) { Invoke-Item -LiteralPath $Output.Report -WhatIf:$false -Confirm:$false }
    }
    catch { Write-Host "WARN  Report not written: $($_.Exception.Message)" -ForegroundColor Yellow }
    exit $Code
}

function Stop-Script {
    param([string]$Message)
    Write-Log $Message 'ERROR'
    Complete-Run 2
}

# ---------------------------------------------------------------------------
# Start
# ---------------------------------------------------------------------------
trap {
    Write-Log "Script error (line $($_.InvocationInfo.ScriptLineNumber)): $($_.Exception.Message)" 'ERROR'
    Write-Log "$($_.Exception.GetType().FullName): $($_.ScriptStackTrace)" 'DEBUG'
    Complete-Run 2
}

$Mode = if (-not $Apply) { 'REPORT ONLY (add -Apply to change)' } elseif ($UpdateOnly) { 'UPDATE SERVERS from KeePass' } else { 'CHANGE PASSWORDS' }
$Run.Mode = $Mode

# Names to mask before anything can be logged about them
Add-MaskName 'adminhost' $env:COMPUTERNAME
Add-MaskDomain $env:USERDNSDOMAIN
if ($env:USERDOMAIN -ne $env:COMPUTERNAME) { Add-MaskDomain $env:USERDOMAIN }
Add-MaskName 'account' "$env:USERDOMAIN\$env:USERNAME", "Users\$env:USERNAME", "Users\$(Split-Path -Leaf $env:USERPROFILE)"
if ($env:USERNAME -notin 'user', 'admin', 'administrator') { Add-MaskName 'account' $env:USERNAME, "Users\$env:USERNAME" }
if ($Credential) { Add-MaskUser $Credential.UserName }
foreach ($Path in $KeePassDatabase, $KeyFile, $CsvPath) { if ($Path) { Add-MaskName 'file' $Path, (Split-Path -Leaf $Path) } }
Write-Log "PowerShell $($PSVersionTable.PSVersion), $([Environment]::OSVersion.VersionString), parameters: $(($PSBoundParameters.Keys | Sort-Object) -join ' ')" 'DEBUG'

$OuUsers = @(foreach ($Ou in $UserOU) { Get-OuUser -Ou $Ou -Credential $Credential })
$OuServers = @(foreach ($Ou in $ServerOU) { Get-OuComputer -Ou $Ou -Credential $Credential })
$UserList = @(Select-UniqueName -Name (@(Read-NameList -Value $Users) + $OuUsers))
$ServerList = @(Select-UniqueName -Name (@(Read-NameList -Value $Servers) + $OuServers))
$Excluded = @(Read-NameList -Value $ExcludeUsers)
foreach ($N in @($UserList) + $Excluded) { Add-MaskUser $N }
foreach ($N in $ServerList) { Add-MaskServer $N }
$Run.Servers = $ServerList
if (-not $UserList.Count -or -not $ServerList.Count) { Stop-Script 'Give -Users or -UserOU, and -Servers or -ServerOU (no user or no server was found).' }
if ($UpdateOnly -and -not $KeePassDatabase) { Stop-Script '-UpdateOnly needs -KeePassDatabase.' }
if ($Apply -and -not $KeePassDatabase -and -not $CsvPath) { Stop-Script '-Apply needs -KeePassDatabase or -CsvPath, or the new passwords would be lost.' }

Write-Log "=== Set-ServiceAccountPassword $ScriptVersion - $Mode"
Write-Log "$($UserList.Count) user(s), $($ServerList.Count) server(s)"
if ($UserOU) { Write-Log "Users from AD: $($OuUsers -join ', ')" }
if ($ServerOU) { Write-Log "Servers from AD: $($OuServers -join ', ')" }

# Users
$Ignored = @()
$Used = @()
$UserList = @(foreach ($Name in $UserList) {
    $Hit = @(Find-ExcludedName -Name $Name -Exclude $Excluded)
    if ($Hit.Count) { $Ignored += $Name; $Used += $Hit } else { $Name }
})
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
# Again with what AD says: an entry can be the UPN of a listed account
$Accounts = @(foreach ($A in $Accounts) {
    $Hit = @(Find-ExcludedName -Name $A.DomainUser, $A.Upn -Exclude $Excluded)
    if ($Hit.Count) { $Ignored += $A.DomainUser; $Used += $Hit; Add-MaskUser $A.DomainUser } else { $A }
})
if ($Ignored.Count) { Write-Log "Ignored (-ExcludeUsers): $($Ignored -join ', ')" }
# A typing mistake here would change a password that was meant to stay
foreach ($E in ($Excluded | Where-Object { $Used -notcontains $_ })) { Write-Log "-ExcludeUsers: '$E' matches none of the users" 'WARN' }
$Run.Ignored = $Ignored
if ($Apply -and $Missing.Count) { Stop-Script "Nothing changed: user(s) not usable: $($Missing -join ', ')" }
if (-not $Accounts.Count) { Stop-Script 'No user left: all are ignored or none could be looked up.' }

foreach ($A in $Accounts) { Add-MaskUser $A.DomainUser; if ($A.Upn) { Add-MaskUser $A.Upn } }
$Run.Users = @($Accounts | ForEach-Object { @{ Name = $_.DomainUser; Password = 'not changed' } })

# Changing the account the script itself runs with would cut it off halfway
$RunAs = if ($Credential) { Get-AccountSid $Credential.UserName } else { [Security.Principal.WindowsIdentity]::GetCurrent().User.Value }
if ($Apply -and -not $UpdateOnly -and @($Accounts | Where-Object { $_.Sid -eq $RunAs }).Count) {
    Stop-Script 'Nothing changed: the list contains the account this script runs with.'
}

# Find
Write-Log "Checking $($ServerList.Count) server(s)..."
$Watch = [Diagnostics.Stopwatch]::StartNew()
$Scan = Find-AccountUsage -Server $ServerList -Account $Accounts -Credential $Credential
Write-Log "Scan took $([int]$Watch.Elapsed.TotalSeconds) s: $(@($Scan.Usage).Count) place(s), $(@($Scan.Unreachable).Count) problem(s)" 'DEBUG'
$KindAlias = @{ Service = 'svc'; AppPool = 'pool'; Task = 'task' }
foreach ($U in $Scan.Usage) {
    Add-MaskName $KindAlias[$U.Kind] $U.Name
    if ($U.Path) { foreach ($Part in ($U.Path -split '\\')) { Add-MaskName 'folder' $Part } }
    $Result = if ($U.CanUpdate) { 'not changed' } else { 'no stored password - not changed' }
    $U | Add-Member -NotePropertyMembers @{ Result = $Result; Ok = $null } -Force
}
$Run.Items = @($Scan.Usage)
$Width = ($ServerList | Measure-Object -Property Length -Maximum).Maximum
foreach ($A in $Accounts) {
    Write-Log ''
    Write-Log "##### $($A.DomainUser)"
    $Mine = @($Scan.Usage | Where-Object { $_.Sid -eq $A.Sid } | Sort-Object Server, Kind, Name)
    if (-not $Mine.Count) { Write-Log '  not found on any server' }
    foreach ($U in $Mine) {
        $Note = if (-not $U.CanUpdate) { '  (no stored password - not changed)' } elseif ($U.LogonRight -eq $false) { '  (NO "Log on as a service" right)' } else { '' }
        Write-Log (Format-UsageLine -Server $U.Server -Width $Width -Kind $U.Kind -Text ('{0,-9} {1}{2}{3}' -f $U.State, $U.Path, $U.Name, $Note))
    }
}
if ($Scan.Unreachable.Count) {
    Write-Log ''
    foreach ($X in $Scan.Unreachable) { Write-Log "$($X.Server): $($X.Message)" 'WARN' }
}
$NoRight = @($Scan.Usage | Where-Object { $_.Kind -eq 'Service' -and $_.LogonRight -eq $false })
if ($NoRight.Count) {
    Write-Log ''
    Write-Log "$($NoRight.Count) service(s) run as an account without the `"Log on as a service`" right on that server: after the password change they would not start. Add the right in Group Policy, or use -Apply -GrantLogonAsService." 'WARN'
}

if (-not $Apply) {
    Write-Log ''
    Write-Log '=== What -Apply would do (nothing is done now)'
    $Resets = 0
    $Places = 0
    foreach ($A in $Accounts) {
        $State = $Run.Users | Where-Object { $_.Name -eq $A.DomainUser } | Select-Object -First 1
        $Mine = @($Scan.Usage | Where-Object { $_.Sid -eq $A.Sid } | Sort-Object Server, Kind, Name)
        foreach ($U in $Mine) { $U.Result = Get-PlannedAction -Item $U -Restart (-not $NoRestart) -Grant:$GrantLogonAsService }
        $Change = @($Mine | Where-Object { $_.CanUpdate })
        Write-Log ''
        if (-not $Change.Count) {
            $Why = if ($Mine.Count) { 'no place with a stored password' } else { 'not found on any server' }
            Write-Log "$($A.DomainUser): password NOT changed ($Why)"
            continue
        }
        if ($UpdateOnly) {
            $State.Password = 'would be taken from KeePass'
            Write-Log "$($A.DomainUser): WOULD take the password from KeePass, no AD reset, then:"
        }
        else {
            $State.Password = 'would be reset in AD'
            Write-Log "$($A.DomainUser): WOULD reset the password in AD (new, 20 characters) and save it, then:"
            $Run.Preview += @{ Name = $A.DomainUser; Notes = Format-UsedOn $Change }
            if ($A.Sid -eq $RunAs) { Write-Log "$($A.DomainUser) is the account this script runs with: -Apply would stop." 'WARN' }
        }
        foreach ($U in $Change) { Write-Log (Format-UsageLine -Server $U.Server -Width $Width -Kind $U.Kind -Text "$($U.Path)$($U.Name) - $($U.Result)") }
        $Resets++
        $Places += $Change.Count
    }
    Write-Log ''
    Write-Log "With -Apply: $Resets user(s) and $Places place(s) would be changed."
    if ($Scan.Unreachable.Count -and -not $IgnoreUnreachable) { Write-Log '-Apply would stop now: not every server could be checked.' 'WARN' }
    Write-Log 'Report only - nothing was changed.'
    if ($Scan.Unreachable.Count) { Complete-Run 3 }
    Complete-Run 0
}

# Checks before the first change
if ($Scan.Unreachable.Count -and -not $IgnoreUnreachable) {
    Write-Log 'Nothing changed: not every server could be checked (-IgnoreUnreachable to continue anyway).' 'ERROR'
    Complete-Run 3
}
$Updatable = @($Scan.Usage | Where-Object { $_.CanUpdate })
$Todo = @($Accounts | Where-Object { $Sid = $_.Sid; @($Updatable | Where-Object { $_.Sid -eq $Sid }).Count })
if (-not $Todo.Count) {
    Write-Log 'Nothing to change.'
    if ($Scan.Unreachable.Count) { Complete-Run 3 }
    Complete-Run 0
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
    Complete-Run 0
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
    $State = $Run.Users | Where-Object { $_.Name -eq $A.DomainUser } | Select-Object -First 1

    if ($UpdateOnly) {
        $Password = Get-KeePassPassword -Store $Store -UserName $A.DomainUser
        if (-not $Password) {
            $State.Password = 'none in KeePass - servers not touched'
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
            $State.Password = 'KeePass password not accepted by AD - servers not touched'
            $Failures += "$($A.DomainUser): KeePass password not accepted by AD"
            Write-Log 'AD does not accept the password in KeePass - servers not touched. Run without -UpdateOnly to set a new one.' 'ERROR'
            continue
        }
        Add-MaskSecret (ConvertTo-PlainText $Password)
        $State.Password = 'taken from KeePass'
    }
    else {
        $Password = New-AccountPassword -UserName $A.DomainUser
        Add-MaskSecret (ConvertTo-PlainText $Password)
        $Notes = Format-UsedOn $Mine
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
            $State.Password = 'AD reset failed - not changed'
            $Failures += "$($A.DomainUser): AD reset failed"
            Write-Log "AD reset failed, user skipped: $($_.Exception.GetBaseException().Message)" 'ERROR'
            foreach ($Problem in (Undo-NewPassword -Store $Store -Undo $Undo -CsvPath $CsvPath -UserName $A.DomainUser -Status 'NOT APPLIED (AD reset failed)')) {
                Write-Log $Problem 'ERROR'
            }
            continue
        }
        $State.Password = 'saved and reset in AD'
        Write-Log 'Password saved and reset in AD.'
    }

    foreach ($R in @(Update-AccountUsage -Usage $Mine -UserName $A.DomainUser -Password $Password -Restart (-not $NoRestart) -Grant ([bool]$GrantLogonAsService) -Credential $Credential)) {
        $Line = Format-UsageLine -Server $R.Server -Width $Width -Kind $R.Kind -Text "$($R.Name) - $($R.Message)"
        foreach ($I in ($Mine | Where-Object { $_.Server -eq $R.Server -and $_.Kind -eq $R.Kind -and $_.Name -eq $R.Name -and $_.Path -eq $R.Path })) {
            $I.Result = $R.Message
            $I.Ok = $R.Ok
        }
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
if ($Scan.Unreachable.Count) { Complete-Run 3 }
if ($Failures.Count) { Complete-Run 1 }
Complete-Run 0
