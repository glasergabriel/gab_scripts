<#
.SYNOPSIS
    Sets up a group managed service account (gMSA) and a scheduled task that
    runs Staged-Reboot.ps1 as that account. No password is stored anywhere:
    Windows manages the gMSA password.

.DESCRIPTION
    Run once per admin host and once per task (one task per CSV / mode), in
    an elevated Windows PowerShell 5.1 window ON the admin host, as an
    account that may create service accounts in AD (for -CreateGmsa).
    Every step is skipped when it is already done:

      1. -CreateGmsa: checks the domain's KDS root key (needed once per
         domain before any gMSA can be created) and creates the gMSA.
      2. Allows this host (its computer account) to use the gMSA password.
      3. Installs the gMSA on this host and tests it.
      4. Gives the gMSA "Log on as a batch job" on this host.
      5. Folder rights for the gMSA: Modify on -OutputDir, Read on the
         script folder and on the CSV folder.
      6. Registers the scheduled task: no trigger (start it by hand),
         runs as the gMSA with highest privileges, one run at a time,
         writes a transcript with the console output (real names, local).

    The rights the gMSA needs on the SERVERS (local admin, SQL, cluster) are
    NOT set here - see readme.txt, "Running as a gMSA". They are printed at
    the end.

    -WhatIf shows every step without changing anything.

    Needs the ActiveDirectory module on this host:
      Install-WindowsFeature RSAT-AD-PowerShell

.PARAMETER GmsaName
    sAMAccountName of the gMSA without the trailing $, max 15 characters.

.PARAMETER TaskName
    Name of the scheduled task, e.g. 'Staged-Reboot mdev LIVE'.

.PARAMETER CsvPath
    Waves CSV the task runs with.

.PARAMETER ScriptArguments
    More Staged-Reboot.ps1 arguments, e.g. '-Live -Force -Debug'. A LIVE
    task needs -Force (nobody can type REBOOT in a scheduled task).

.PARAMETER CreateGmsa
    Create the gMSA when it does not exist yet. Without it a missing gMSA
    stops the script.

.PARAMETER OutputDir
    Run folders, zips and task transcripts. Default: the logs folder next to
    this script (C:\Scripts\stage-reboot\logs).

.EXAMPLE
    .\Install-StagedRebootTask.ps1 -GmsaName gmsa-reboot -CreateGmsa -TaskName 'Staged-Reboot mdev LIVE' -CsvPath C:\Scripts\stage-reboot\mdev_waves.csv -ScriptArguments '-Live -Force -Debug' -WhatIf
    Shows what would be done.

.EXAMPLE
    .\Install-StagedRebootTask.ps1 -GmsaName gmsa-reboot -TaskName 'Staged-Reboot mdev DRYRUN' -CsvPath C:\Scripts\stage-reboot\mdev_waves.csv
    A second task (dry run) for the same, existing gMSA.

.EXAMPLE
    Start-ScheduledTask -TaskName 'Staged-Reboot mdev LIVE'
    Starts a run. Get-ScheduledTaskInfo shows LastTaskResult = the exit code.
#>
[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [Parameter(Mandatory = $true)][ValidatePattern('^[A-Za-z0-9-]{1,15}$')][string]$GmsaName,
    [Parameter(Mandatory = $true)][string]$TaskName,
    [Parameter(Mandatory = $true)]
    [ValidateScript({ if (Test-Path -LiteralPath $_ -PathType Leaf) { $true } else { throw "CSV file not found: $_" } })]
    [string]$CsvPath,
    [string]$ScriptArguments = '',
    [switch]$CreateGmsa,
    [string]$OutputDir = '',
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

#Requires -Version 5.1
$ErrorActionPreference = 'Stop'
$ScriptPath = Join-Path $PSScriptRoot 'Staged-Reboot.ps1'
if (-not $OutputDir) { $OutputDir = Join-Path $PSScriptRoot 'logs' }
$CsvPath    = (Resolve-Path -LiteralPath $CsvPath).ProviderPath

function Write-Step { param([string]$Text) Write-Host ''; Write-Host "== $Text" -ForegroundColor Cyan }

# ------------------------------------------------------------------------------
# Checks before anything is changed
# ------------------------------------------------------------------------------
$Principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $Principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator) -and -not $WhatIfPreference) {
    throw 'Run this in an elevated PowerShell window (Run as administrator).'
}
if (-not (Test-Path -LiteralPath $ScriptPath -PathType Leaf)) { throw "Staged-Reboot.ps1 not found next to this script: $ScriptPath" }
if ($ScriptArguments -match '(^|\s)-Live\b' -and $ScriptArguments -notmatch '(^|\s)-Force\b') {
    throw 'A scheduled LIVE run cannot answer the REBOOT prompt: add -Force to -ScriptArguments.'
}
if ($ScriptArguments -match '-SqlCredential') {
    Write-Warning 'With a gMSA the SQL connections use the gMSA itself: -SqlCredential / -SqlCredentialFile are not needed (and the gMSA cannot read a credential file another account saved).'
}
if ($ScriptArguments -match '-VCenterCredentialFile') {
    Write-Warning 'The vCenter credential file must be saved FOR the gMSA, on this host: .\New-CredentialFile.ps1 -Path <file> -RunAs <DOMAIN\gmsa$> (readme 6e). A file you saved for yourself cannot be read by the gMSA.'
}
if ($ScriptArguments -match "['`"]") { throw '-ScriptArguments must not contain quotes. Use paths without spaces.' }
if (-not (Get-Module -ListAvailable -Name ActiveDirectory)) {
    throw 'The ActiveDirectory module is missing on this host: Install-WindowsFeature RSAT-AD-PowerShell'
}
Import-Module ActiveDirectory

$Domain   = Get-ADDomain
$Account  = "$($Domain.NetBIOSName)\$GmsaName`$"
$Computer = Get-ADComputer -Identity $env:COMPUTERNAME
Write-Host "gMSA $Account | admin host $($Computer.Name) | task '$TaskName'"

# ------------------------------------------------------------------------------
# 1 + 2. gMSA exists, and this host may use its password
# ------------------------------------------------------------------------------
Write-Step '1. gMSA'
$Gmsa = $null
try { $Gmsa = Get-ADServiceAccount -Identity $GmsaName -Properties PrincipalsAllowedToRetrieveManagedPassword } catch { $Gmsa = $null }
if ($null -eq $Gmsa) {
    if (-not $CreateGmsa) { throw "gMSA $GmsaName does not exist. Add -CreateGmsa to create it." }
    $Kds = @()
    try { $Kds = @(Get-KdsRootKey) } catch { Write-Warning "KDS root key could not be read ($($_.Exception.Message)). If creating the gMSA fails, ask a domain admin to check it." }
    if ($Kds.Count -eq 0) {
        throw @'
The domain has no KDS root key yet, so no gMSA can be created. A domain admin runs ONCE per domain:
    Add-KdsRootKey -EffectiveImmediately
Domain controllers use it only after about 10 hours (replication). Run this script again after that.
'@
    }
    if ($PSCmdlet.ShouldProcess($GmsaName, 'Create the gMSA (password readable by this admin host)')) {
        New-ADServiceAccount -Name $GmsaName -DNSHostName "$GmsaName.$($Domain.DNSRoot)" -KerberosEncryptionType AES128, AES256 `
            -PrincipalsAllowedToRetrieveManagedPassword $Computer.DistinguishedName -Description 'Staged-Reboot scheduled runs'
        Write-Host '   created'
    }
} else {
    Write-Host '   exists'
    $Allowed = @($Gmsa.PrincipalsAllowedToRetrieveManagedPassword)
    if ($Allowed -notcontains $Computer.DistinguishedName) {
        if ($PSCmdlet.ShouldProcess($GmsaName, "Allow $($Computer.Name) to use the gMSA password")) {
            Set-ADServiceAccount -Identity $GmsaName -PrincipalsAllowedToRetrieveManagedPassword (@($Allowed) + $Computer.DistinguishedName)
            Write-Host "   $($Computer.Name) added to PrincipalsAllowedToRetrieveManagedPassword"
        }
    } else {
        Write-Host "   $($Computer.Name) may already use its password"
    }
}

# ------------------------------------------------------------------------------
# 3. Install on this host
# ------------------------------------------------------------------------------
Write-Step '2. Install the gMSA on this host'
if ($PSCmdlet.ShouldProcess($GmsaName, 'Install-ADServiceAccount + Test-ADServiceAccount')) {
    Install-ADServiceAccount -Identity $GmsaName
    if (-not (Test-ADServiceAccount -Identity $GmsaName)) {
        throw "Test-ADServiceAccount $GmsaName failed. If this host was just added to the gMSA, wait for AD replication (or run: klist -li 0x3e7 purge) and try again."
    }
    Write-Host '   installed, test OK'
}

# ------------------------------------------------------------------------------
# 4. Log on as a batch job (needed to run a scheduled task)
# ------------------------------------------------------------------------------
Write-Step '3. "Log on as a batch job" on this host'
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class StagedRebootLsa {
    [StructLayout(LayoutKind.Sequential)] struct LSA_UNICODE_STRING { public ushort Length; public ushort MaximumLength; public IntPtr Buffer; }
    [StructLayout(LayoutKind.Sequential)] struct LSA_OBJECT_ATTRIBUTES { public int Length; public IntPtr RootDirectory; public IntPtr ObjectName; public int Attributes; public IntPtr SecurityDescriptor; public IntPtr SecurityQualityOfService; }
    [DllImport("advapi32.dll")] static extern uint LsaOpenPolicy(IntPtr SystemName, ref LSA_OBJECT_ATTRIBUTES ObjectAttributes, int DesiredAccess, out IntPtr PolicyHandle);
    [DllImport("advapi32.dll")] static extern uint LsaAddAccountRights(IntPtr PolicyHandle, byte[] AccountSid, LSA_UNICODE_STRING[] UserRights, int CountOfRights);
    [DllImport("advapi32.dll")] static extern uint LsaClose(IntPtr PolicyHandle);
    [DllImport("advapi32.dll")] static extern int LsaNtStatusToWinError(uint Status);
    public static void AddRight(byte[] sid, string right) {
        LSA_OBJECT_ATTRIBUTES attributes = new LSA_OBJECT_ATTRIBUTES();
        IntPtr policy;
        uint status = LsaOpenPolicy(IntPtr.Zero, ref attributes, 0x00000810, out policy);   // POLICY_CREATE_ACCOUNT | POLICY_LOOKUP_NAMES
        if (status != 0) throw new System.ComponentModel.Win32Exception(LsaNtStatusToWinError(status));
        try {
            LSA_UNICODE_STRING[] rights = new LSA_UNICODE_STRING[1];
            rights[0].Buffer = Marshal.StringToHGlobalUni(right);
            rights[0].Length = (ushort)(right.Length * 2);
            rights[0].MaximumLength = (ushort)((right.Length + 1) * 2);
            try { status = LsaAddAccountRights(policy, sid, rights, 1); }
            finally { Marshal.FreeHGlobal(rights[0].Buffer); }
            if (status != 0) throw new System.ComponentModel.Win32Exception(LsaNtStatusToWinError(status));
        } finally { LsaClose(policy); }
    }
}
'@
if ($PSCmdlet.ShouldProcess($Account, 'Grant SeBatchLogonRight on this host')) {
    $Sid   = (New-Object Security.Principal.NTAccount($Account)).Translate([Security.Principal.SecurityIdentifier])
    $Bytes = New-Object byte[] $Sid.BinaryLength
    $Sid.GetBinaryForm($Bytes, 0)
    [StagedRebootLsa]::AddRight($Bytes, 'SeBatchLogonRight')
    Write-Host '   granted (if a domain GPO sets "Log on as a batch job", add the gMSA there too - the GPO overwrites local changes)'
}

# ------------------------------------------------------------------------------
# 5. Folder rights
# ------------------------------------------------------------------------------
Write-Step '4. Folder rights'
if (-not (Test-Path -LiteralPath $OutputDir) -and $PSCmdlet.ShouldProcess($OutputDir, 'Create folder')) { $null = New-Item -Path $OutputDir -ItemType Directory -Force }
$Grants = [ordered]@{}
$Grants[$OutputDir] = 'M'
foreach ($Dir in @($PSScriptRoot, (Split-Path -Path $CsvPath -Parent))) {
    if (-not $Grants.Contains($Dir)) { $Grants[$Dir] = 'RX' }
}
foreach ($Dir in $Grants.Keys) {
    if ($PSCmdlet.ShouldProcess($Dir, "icacls: $Account $($Grants[$Dir]) (this folder, subfolders and files)")) {
        $Out = & icacls.exe $Dir /grant "${Account}:(OI)(CI)$($Grants[$Dir])" 2>&1
        if ($LASTEXITCODE -ne 0) { throw "icacls $Dir failed: $($Out | Out-String)" }
        Write-Host "   $Dir -> $($Grants[$Dir])"
    }
}

# ------------------------------------------------------------------------------
# 6. Scheduled task
# ------------------------------------------------------------------------------
Write-Step '5. Scheduled task'
$Safe    = $TaskName -replace '[^A-Za-z0-9_.-]', '_'
# The transcript keeps the console output of the run (real names - stays on this host)
$Command = "Start-Transcript -LiteralPath ('$OutputDir\task_$Safe`_' + (Get-Date -Format yyyy-MM-dd_HHmmss) + '.log') | Out-Null; " +
           "& '$ScriptPath' -CsvPath '$CsvPath' -OutputDir '$OutputDir' $ScriptArguments; " +
           "`$Code = `$LASTEXITCODE; Stop-Transcript | Out-Null; exit `$Code"
$Action   = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -Command `"$Command`"" -WorkingDirectory $PSScriptRoot
$TaskUser = New-ScheduledTaskPrincipal -UserId $Account -LogonType Password -RunLevel Highest
$Settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Hours 12) -MultipleInstances IgnoreNew -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
Write-Host "   powershell.exe $($Action.Arguments)"
if ($PSCmdlet.ShouldProcess($TaskName, "Register the scheduled task as $Account (no trigger)")) {
    $null = Register-ScheduledTask -TaskName $TaskName -Action $Action -Principal $TaskUser -Settings $Settings -Force `
        -Description "Staged-Reboot.ps1 -CsvPath $CsvPath $ScriptArguments (runs as $Account; start by hand)"
    Write-Host '   registered'
}

# ------------------------------------------------------------------------------
# What is left: rights on the servers (not done here)
# ------------------------------------------------------------------------------
Write-Host ''
Write-Host 'Still needed for the gMSA (see readme.txt, "Running as a gMSA"):' -ForegroundColor Yellow
Write-Host "  * Local Administrators on EVERY server in the CSV (best: put $Account in the AD group that already gives that)."
Write-Host '  * SQL_AG waves, on EVERY replica:'
Write-Host "      CREATE LOGIN [$Account] FROM WINDOWS;"
Write-Host "      GRANT VIEW SERVER STATE TO [$Account];"
Write-Host "      GRANT VIEW ANY DEFINITION TO [$Account];"
Write-Host "      GRANT ALTER ANY AVAILABILITY GROUP TO [$Account];"
Write-Host '  * -Debug: the mail relay in Staged-Reboot.settings.psd1 must accept mail from this host.'
Write-Host ''
Write-Host 'Start a run and follow it:' -ForegroundColor Yellow
Write-Host "  Start-ScheduledTask -TaskName '$TaskName'"
Write-Host "  Get-ChildItem '$OutputDir\task_$Safe`_*.log' | Sort-Object LastWriteTime | Select-Object -Last 1 | Get-Content -Wait"
Write-Host "  (Get-ScheduledTaskInfo -TaskName '$TaskName').LastTaskResult    # exit code: 0 ok, 3 attention, 1/2 aborted"
exit 0
