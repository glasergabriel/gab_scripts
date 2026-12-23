#Requires -Version 5.1
# New-CredentialFile.ps1 - version 1.1.0
<#
.SYNOPSIS
    Saves a credential file (Export-Clixml, Windows DPAPI) for
    Staged-Reboot.ps1 -VCenterCredentialFile or -SqlCredentialFile: for the
    account running this, or for a gMSA (-RunAs).

.DESCRIPTION
    A credential file can only be read by the Windows user that saved it, on
    the same computer. Without -RunAs the file is saved for you (run this as
    the account that will run Staged-Reboot.ps1).

    A gMSA cannot log on interactively, so with -RunAs the credential is
    handed to a one-time scheduled task that runs as the gMSA:
      1. asks for the account and password (Get-Credential),
      2. writes them to a temporary folder under ProgramData that only
         SYSTEM, Administrators and the gMSA can open, the password encrypted
         with DPAPI for this computer,
      3. registers and starts a one-time task as the gMSA; it saves the file
         with Export-Clixml (DPAPI for the gMSA) and reads it back,
      4. removes the task and the temporary folder, also when a step fails.
    Run it as a local administrator on the host that runs the script (the
    InfraPortal server for the portal's worker). The gMSA needs "Log on as a
    batch job" there (Install-StagedRebootTask.ps1 and
    Install-WinUpdateWorker.ps1 grant it) and Modify on the folder of -Path.
    The password is never written to the console or to a log.

.PARAMETER Path
    The credential file to write, e.g. C:\Scripts\stage-reboot\vcenter.cred.
    Its folder must exist. An existing file is replaced.

.PARAMETER UserName
    The account to fill in at the prompt, e.g. svc-reboot@vsphere.local or
    DOMAIN\svc-reboot.

.PARAMETER RunAs
    The gMSA that will read the file, with its trailing $: DOMAIN\gmsa-name$

.PARAMETER Credential
    The account and password, instead of the prompt.

.PARAMETER TimeoutSeconds
    Max wait for the gMSA's task. Default 60 (10-600).

.EXAMPLE
    .\New-CredentialFile.ps1 -Path C:\Scripts\stage-reboot\vcenter.cred -UserName svc-reboot@vsphere.local
    For the account you are logged on with.

.EXAMPLE
    .\New-CredentialFile.ps1 -Path C:\Scripts\stage-reboot\vcenter.cred -RunAs CORP\gmsa-reboot$
    For the gMSA of the scheduled task or of InfraPortal's worker.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)] [string]$Path,
    [string]$UserName,
    [string]$RunAs,
    [System.Management.Automation.PSCredential]$Credential,
    [ValidateRange(10, 600)] [int]$TimeoutSeconds = 60,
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

# The account and the password, protected for THIS computer (DPAPI
# LocalMachine), for the hand-over to the gMSA's task. Never the clear text.
function Protect-CredentialForMachine {
    param([System.Management.Automation.PSCredential]$Credential, [string]$Target)
    Add-Type -AssemblyName System.Security
    $Bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($Credential.Password)
    try { $Bytes = [Text.Encoding]::UTF8.GetBytes([Runtime.InteropServices.Marshal]::PtrToStringBSTR($Bstr)) }
    finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($Bstr) }
    try { $Enc = [Security.Cryptography.ProtectedData]::Protect($Bytes, $null, [Security.Cryptography.DataProtectionScope]::LocalMachine) }
    finally { [Array]::Clear($Bytes, 0, $Bytes.Length) }
    return [PSCustomObject]@{ UserName = $Credential.UserName; Secret = [Convert]::ToBase64String($Enc); Target = $Target }
}

# Runs as the gMSA (the task's script is this function): reads input.xml from
# the folder, saves the credential file for the account it runs as, checks it
# reads back, writes "OK <account>" or "ERROR <message>" to result.txt and
# always deletes input.xml.
function Save-ProtectedCredential {
    param([string]$Folder)
    $InFile = Join-Path $Folder 'input.xml'
    $ResultFile = Join-Path $Folder 'result.txt'
    try {
        Add-Type -AssemblyName System.Security
        $In = Import-Clixml -LiteralPath $InFile
        $Bytes = [Security.Cryptography.ProtectedData]::Unprotect([Convert]::FromBase64String($In.Secret), $null, [Security.Cryptography.DataProtectionScope]::LocalMachine)
        $Sec = New-Object System.Security.SecureString
        try { foreach ($C in [Text.Encoding]::UTF8.GetChars($Bytes)) { $Sec.AppendChar($C) } }
        finally { [Array]::Clear($Bytes, 0, $Bytes.Length) }
        $Sec.MakeReadOnly()
        New-Object System.Management.Automation.PSCredential($In.UserName, $Sec) | Export-Clixml -LiteralPath $In.Target
        $Check = Import-Clixml -LiteralPath $In.Target
        if ($Check -isnot [System.Management.Automation.PSCredential]) { throw 'the saved file does not read back as a credential' }
        [IO.File]::WriteAllText($ResultFile, "OK $env:USERDOMAIN\$env:USERNAME")
    } catch {
        [IO.File]::WriteAllText($ResultFile, "ERROR $($_.Exception.Message)")
    } finally {
        Remove-Item -LiteralPath $InFile -Force -ErrorAction SilentlyContinue
    }
}

$Full = [IO.Path]::GetFullPath($Path)
$Dir = Split-Path -Parent $Full
if (-not (Test-Path -LiteralPath $Dir -PathType Container)) { throw "Folder not found: $Dir" }
if ($RunAs -and $RunAs -notmatch '^[^\\]+\\[^\\]+\$$') { throw "-RunAs takes a gMSA as DOMAIN\name with its trailing `$ (e.g. CORP\gmsa-reboot`$). For your own account leave -RunAs out." }

if (-not $Credential) {
    $Credential = if ($UserName) { Get-Credential -UserName $UserName -Message 'Account and password to save in the credential file' }
                  else { Get-Credential -Message 'Account and password to save in the credential file' }
    if (-not $Credential) { throw 'Cancelled - nothing was saved.' }
}

if (-not $RunAs) {
    $Credential | Export-Clixml -LiteralPath $Full
    $null = Import-Clixml -LiteralPath $Full
    Write-Host "Saved $Full (account $($Credential.UserName)). Only $env:USERDOMAIN\$env:USERNAME can read it, on $env:COMPUTERNAME."
    return
}

$Me = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $Me.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { throw 'With -RunAs run this as a local administrator (elevated): it registers a scheduled task.' }
try { $GmsaSid = (New-Object Security.Principal.NTAccount($RunAs)).Translate([Security.Principal.SecurityIdentifier]) }
catch { throw "Account not found: $RunAs ($($_.Exception.Message))" }

$Id = [guid]::NewGuid().ToString('N')
$Tmp = Join-Path $env:ProgramData "StagedReboot-cred-$Id"
$TaskName = "StagedReboot-SaveCredential-$Id"
$Registered = $false
try {
    # The folder's rights are set before the secret is written into it
    $null = New-Item -Path $Tmp -ItemType Directory
    $Acl = New-Object System.Security.AccessControl.DirectorySecurity
    $Acl.SetAccessRuleProtection($true, $false)
    foreach ($Sid in @((New-Object Security.Principal.SecurityIdentifier('S-1-5-18')), (New-Object Security.Principal.SecurityIdentifier('S-1-5-32-544')), $GmsaSid)) {
        $Acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($Sid, 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow')))
    }
    Set-Acl -LiteralPath $Tmp -AclObject $Acl

    Protect-CredentialForMachine -Credential $Credential -Target $Full | Export-Clixml -LiteralPath (Join-Path $Tmp 'input.xml')
    $Body = (Get-Command Save-ProtectedCredential).Definition
    $TaskScript = "param([string]`$Folder)`r`n`$ErrorActionPreference = 'Stop'`r`nfunction Save-ProtectedCredential {$Body}`r`nSave-ProtectedCredential -Folder `$Folder`r`n"
    [IO.File]::WriteAllText((Join-Path $Tmp 'save.ps1'), $TaskScript, [Text.Encoding]::ASCII)

    $Action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$Tmp\save.ps1`" -Folder `"$Tmp`""
    $Principal = New-ScheduledTaskPrincipal -UserId $RunAs -LogonType Password -RunLevel Limited
    $Settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Minutes 5)
    $null = Register-ScheduledTask -TaskName $TaskName -Action $Action -Principal $Principal -Settings $Settings
    $Registered = $true
    Start-ScheduledTask -TaskName $TaskName

    $ResultFile = Join-Path $Tmp 'result.txt'
    $Deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while (-not (Test-Path -LiteralPath $ResultFile) -and (Get-Date) -lt $Deadline) { Start-Sleep -Milliseconds 500 }
    if (-not (Test-Path -LiteralPath $ResultFile)) {
        $Last = (Get-ScheduledTaskInfo -TaskName $TaskName).LastTaskResult
        throw "The task as $RunAs did not finish within $TimeoutSeconds s (last result $Last). Does the gMSA have ""Log on as a batch job"" on this host (Install-StagedRebootTask.ps1 / Install-WinUpdateWorker.ps1), and does Test-ADServiceAccount pass? Nothing was saved."
    }
    Start-Sleep -Milliseconds 300   # the task may still be writing
    $Result = [IO.File]::ReadAllText($ResultFile).Trim()
    if ($Result -notlike 'OK *') { throw "The task as $RunAs could not save $Full`: $($Result -replace '^ERROR ', ''). It needs Modify on $Dir." }
    Write-Host "Saved $Full (account $($Credential.UserName)). Only $RunAs can read it, on $env:COMPUTERNAME."
} finally {
    if ($Registered) { Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue }
    Remove-Item -LiteralPath $Tmp -Recurse -Force -ErrorAction SilentlyContinue
}
exit 0
