<#
.SYNOPSIS
  Read-only Secure Boot Platform Key report (Broadcom KB 423893). Changes no VM settings.
.DESCRIPTION
  The report holds no server names or IPs: VMs appear as VM001, hosts as HOST01.
  The alias-to-name key is saved to a separate file. Keep that file internal.
.EXAMPLE
  .\Get-SecureBootPKReport.ps1
  (prompts for vCenter and the guest account)
#>
param(
    [Parameter(Mandatory)][string]$VCenter,
    [string[]]$VMName,
    [switch]$SkipGuest,
    [string]$OutFile = (".\SecureBootPK_{0:yyyyMMdd_HHmm}.csv" -f (Get-Date))
)

Import-Module VMware.VimAutomation.Core -ErrorAction Stop
$vc = Connect-VIServer -Server $VCenter -ErrorAction Stop
if (-not $SkipGuest) { $cred = Get-Credential -Message 'Guest administrator account' }

# Runs inside Windows guests. Kept short because of the Invoke-VMScript length limit.
$guest = @'
$ErrorActionPreference='SilentlyContinue'
$r=@{}
$r.Elevated=([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole('Administrators')
$pk=Get-SecureBootUEFI PK; if($pk){$r.PKBytes=$pk.Bytes.Length}
foreach($n in 'kek','db'){$v=Get-SecureBootUEFI $n; if($v){$t=[Text.Encoding]::ASCII.GetString($v.Bytes)
 if($n -eq 'kek'){$r.KEK2023=$t -match 'KEK 2K CA 2023'}else{$r.DB2023=$t -match 'Windows UEFI CA 2023'}}}
$d=Get-PnpDevice -FriendlyName '*Platform Key*' | Select-Object -First 1
if($d){$r.PKDevice="$($d.Status)";$r.PKProblem="$($d.Problem)"
 $r.PKDriver=(Get-PnpDeviceProperty -InstanceId $d.InstanceId DEVPKEY_Device_DriverVersion).Data}else{$r.PKDevice='Missing'}
$o=Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
$r.OSBuild="$($o.CurrentBuild).$($o.UBR)"
$h=Get-HotFix | Where-Object InstalledOn | Sort-Object InstalledOn | Select-Object -Last 1
if($h){$r.LastHotfix="$($h.HotFixID) $($h.InstalledOn.ToString('yyyy-MM-dd'))"}
$r.ToolsInstalled=(Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*' | Where-Object DisplayName -eq 'VMware Tools').InstallDate
$r.CA2023Status=(Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\SecureBoot\Servicing').UEFICA2023Status
$e=Get-WinEvent -FilterHashtable @{LogName='System';ProviderName='Microsoft-Windows-TPM-WMI';Id=1769,1795,1796,1801,1808}
if($e){$r.LastEvent="$($e[0].Id) $($e[0].TimeCreated.ToString('s'))"
 $f=$e | Where-Object Id -eq 1808 | Select-Object -Last 1; if($f){$r.First1808=$f.TimeCreated.ToString('s')}}
$r.VBSStatus=(Get-CimInstance -Namespace root\Microsoft\Windows\DeviceGuard Win32_DeviceGuard).VirtualizationBasedSecurityStatus
$r.BitLockerC="$((Get-BitLockerVolume -MountPoint $env:SystemDrive).ProtectionStatus)"
'##'+($r|ConvertTo-Json -Compress)
'@

$vms = if ($VMName) { Get-VM -Name $VMName } else { Get-VM }
$i = 0
$guestOff = $false
$loginFails = 0
$hostAlias = @{}
$key = @()
$report = foreach ($vm in $vms) {
    $i++
    $alias = 'VM{0:D3}' -f $i
    if (-not $hostAlias.ContainsKey($vm.VMHost.Name)) {
        $hostAlias[$vm.VMHost.Name] = 'HOST{0:D2}' -f ($hostAlias.Count + 1)
    }
    $key += [pscustomobject]@{ Alias = $alias; Name = $vm.Name; HostAlias = $hostAlias[$vm.VMHost.Name]; HostName = $vm.VMHost.Name }
    Write-Progress -Activity 'Collecting' -Status $alias -PercentComplete (100 * $i / @($vms).Count)
    $x = $vm.ExtensionData
    $esx = $vm.VMHost
    $hw = [int]($x.Config.Version -replace '\D')
    $secureBoot = [bool]$x.Config.BootOptions.EfiSecureBootEnabled
    $vtpm = [bool]($x.Config.Hardware.Device | Where-Object { $_ -is [VMware.Vim.VirtualTPM] })
    $alarm = foreach ($a in $x.TriggeredAlarmState) {
        $name = (Get-View $a.Alarm).Info.Name
        if ($name -like '*Secure Boot*') { $name }
    }
    $hostBoot = $esx.ExtensionData.Runtime.BootTime
    $vmBoot = $x.Runtime.BootTime
    $isWindows = "$($x.Config.GuestFullName) $($vm.Guest.OSFullName)" -match 'Windows'

    $g = $null
    $guestError = ''
    if (-not $SkipGuest -and -not $guestOff -and $secureBoot -and $isWindows -and $vm.PowerState -eq 'PoweredOn') {
        try {
            $out = (Invoke-VMScript -VM $vm -GuestCredential $cred -ScriptType Powershell -ScriptText $guest -ErrorAction Stop).ScriptOutput
            $line = $out -split "`r?`n" | Where-Object { $_ -like '##*' } | Select-Object -Last 1
            if ($line) { $g = $line.Substring(2) | ConvertFrom-Json; $loginFails = 0 } else { $guestError = 'No data returned' }
        } catch {
            $guestError = "Guest check failed: $($_.Exception.GetType().Name)"
            if ($_.Exception.GetType().Name -match 'InvalidGuestLogin|GuestAuth') {
                $loginFails++
                if ($loginFails -ge 2) {
                    $guestOff = $true
                    Write-Warning 'Guest login failed twice. Guest checks stopped to avoid locking the account. Use DOMAIN\user or .\localadmin and rerun with -VMName on one VM.'
                }
            }
        }
    }

    $tools = $null
    [void][version]::TryParse("$($vm.Guest.ToolsVersion)", [ref]$tools)
    $toolsOk = $tools -and ($tools -ge [version]'13.1.5' -or ($tools.Major -eq 12 -and $tools -ge [version]'12.5.5'))

    $next = if (-not $secureBoot) { 'Out of scope: Secure Boot off' }
        elseif ($g.PKBytes -gt 45) { 'PK already updated' }
        elseif ($hw -lt 14) { 'Upgrade VM hardware to 14+' }
        elseif (-not $isWindows) { 'Non-Windows: see KB 423893' }
        elseif (-not $g) { 'Guest not checked' }
        elseif (-not $g.PKBytes) { 'Could not read PK: check elevation' }
        elseif (-not $vtpm) { 'SilentPK: restart the VM' }
        elseif (-not $toolsOk) { 'Install CU (July 2026+), then upgrade Tools' }
        elseif ($g.PKDevice -eq 'Missing') { 'Full shutdown and power on; if still missing, repair Tools' }
        elseif ($g.PKDevice -ne 'OK') { 'Restart guest, then recheck' }
        else { 'Review: check CU level and Tools version for this OS' }

    [pscustomobject]@{
        VM               = $alias
        NextStep         = $next
        PowerState       = $vm.PowerState
        GuestOS          = $vm.Guest.OSFullName
        VCenter          = "$($vc.Version) build $($vc.Build)"
        ESXiHost         = $hostAlias[$esx.Name]
        ESXi             = "$($esx.Version) build $($esx.Build)"
        HostBootTime     = $hostBoot
        VMPowerOnTime    = $vmBoot
        PoweredOnAfterHostBoot = $(if ($vmBoot -and $hostBoot) { $vmBoot -gt $hostBoot })
        HWVersion        = $hw
        Firmware         = $x.Config.Firmware
        SecureBoot       = $secureBoot
        vTPM             = $vtpm
        VBSSetting       = [bool]$x.Config.Flags.VbsEnabled
        Alarm            = $alarm -join '; '
        ToolsVersion     = $vm.Guest.ToolsVersion
        ToolsInstalled   = $g.ToolsInstalled
        OSBuild          = $g.OSBuild
        LastHotfix       = $g.LastHotfix
        PKBytes          = $g.PKBytes
        PKDevice         = $g.PKDevice
        PKProblem        = $g.PKProblem
        PKDriver         = $g.PKDriver
        KEK2023          = $g.KEK2023
        DB2023           = $g.DB2023
        CA2023Status     = $g.CA2023Status
        LastEvent        = $g.LastEvent
        First1808        = $g.First1808
        VBSStatus        = $g.VBSStatus
        BitLockerC       = $g.BitLockerC
        Elevated         = $g.Elevated
        GuestError       = $guestError
    }
}

$report | Export-Csv -Path $OutFile -NoTypeInformation -Encoding UTF8
$report | Group-Object NextStep | Sort-Object Count -Descending | Format-Table Count, Name -AutoSize
$keyFile = $OutFile -replace '\.csv$', '_KEY_INTERNAL.csv'
$key | Export-Csv -Path $keyFile -NoTypeInformation -Encoding UTF8
Write-Host "Report (safe to share): $OutFile"
Write-Host "Name key (keep internal): $keyFile"
Disconnect-VIServer -Server $vc -Confirm:$false
