<#
.SYNOPSIS
  Read-only Secure Boot Platform Key report (Broadcom KB 423893). Changes no VM settings.
.DESCRIPTION
  VMs appear as VM001..., hosts as HOST01... (aliases stay the same between runs).
  The alias key is SecureBootPK_KEY_INTERNAL.csv: keep it internal, never share or commit it.
  The first run seeds aliases from the newest older SecureBootPK_*_KEY_INTERNAL.csv, if one exists.
  -Action    Label for this run, e.g. 'before power cycle' or 'after Tools repair'.
  -Detailed  Adds vCenter event history and deeper in-guest diagnostics (slower).
  Every run appends the Secure Boot VMs to SecureBootPK_history.csv, to give a timeline.
.EXAMPLE
  .\Get-SecureBootPKReport.ps1 -VMName <vm> -Detailed -Action 'before'
#>
param(
    [Parameter(Mandatory)][string]$VCenter,
    [string[]]$VMName,
    [string]$Action = '',
    [switch]$Detailed,
    [switch]$SkipGuest,
    [int]$EventDays = 30,
    [string]$OutFile = (".\SecureBootPK_{0:yyyyMMdd_HHmm}.csv" -f (Get-Date)),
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

Import-Module VMware.VimAutomation.Core -ErrorAction Stop
$vc = Connect-VIServer -Server $VCenter -ErrorAction Stop
if (-not $SkipGuest) { $cred = Get-Credential -Message 'Guest administrator account' }
$runTime = Get-Date -Format 's'

# ---- Stable aliases ----
$keyPath = '.\SecureBootPK_KEY_INTERNAL.csv'
$seed = $null
if (Test-Path $keyPath) { $seed = $keyPath }
else { $seed = Get-ChildItem '.\SecureBootPK_*_KEY_INTERNAL.csv' -ErrorAction SilentlyContinue | Sort-Object LastWriteTime | Select-Object -Last 1 -ExpandProperty FullName }
$alarmNames = @{}
$vmAlias = @{}
$hostAlias = @{}
if ($seed) {
    foreach ($row in (Import-Csv $seed)) {
        if ($row.Name -and $row.Alias) { $vmAlias[$row.Name] = $row.Alias }
        if ($row.HostName -and $row.HostAlias) { $hostAlias[$row.HostName] = $row.HostAlias }
    }
}
function Get-NextAlias($map, $prefix, $digits) {
    $max = 0
    foreach ($a in $map.Values) { if ($a -match ('^' + $prefix + '(\d+)$')) { $max = [Math]::Max($max, [int]$Matches[1]) } }
    return ($prefix + ([string]($max + 1)).PadLeft($digits, '0'))
}
function Get-VMAlias($n) {
    if (-not $vmAlias.ContainsKey($n)) { $vmAlias[$n] = Get-NextAlias $vmAlias 'VM' 3 }
    return $vmAlias[$n]
}
function Get-HostAlias($n) {
    if (-not $n) { return '' }
    if (-not $hostAlias.ContainsKey($n)) { $hostAlias[$n] = Get-NextAlias $hostAlias 'HOST' 2 }
    return $hostAlias[$n]
}

# ---- Scripts that run inside Windows guests ----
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
$r.UtcOffset=[TimeZoneInfo]::Local.GetUtcOffset((Get-Date)).TotalHours
'##'+($r|ConvertTo-Json -Compress)
'@

$guest2 = @'
$ErrorActionPreference='SilentlyContinue'
$r=@{}
$r.GuestLastBoot=(Get-CimInstance Win32_OperatingSystem).LastBootUpTime.ToString('s')
$r.NotOkDevices=((Get-PnpDevice -PresentOnly | Where-Object Status -ne 'OK' | ForEach-Object {"$($_.Class)|$($_.Status)|$($_.HardwareID | Select-Object -First 1)"}) -join ';')
$r.FirmwareDevices=((Get-PnpDevice -Class Firmware | ForEach-Object {"$($_.FriendlyName)|$($_.Status)"}) -join ';')
$r.PKDriverInStore=[bool]((pnputil /enum-drivers | Out-String) -match 'vmwplatformkeyfw')
$r.SetupApi=((Select-String -Path "$env:windir\INF\setupapi.dev.log" -Pattern 'vmwplatformkeyfw' | Select-Object -Last 3 | ForEach-Object {$_.Line.Trim()}) -join ' || ')
$r.ToolsLog=((Select-String -Path "$env:windir\Temp\vminst.log*","$env:TEMP\vminst.log*" -Pattern 'PlatformKey|vmwplatformkeyfw' | Select-Object -Last 3 | ForEach-Object {$_.Line.Trim()}) -join ' || ')
$dg=Get-CimInstance -Namespace root\Microsoft\Windows\DeviceGuard Win32_DeviceGuard
$r.DGConfigured=($dg.SecurityServicesConfigured -join ',')
$r.DGRunning=($dg.SecurityServicesRunning -join ',')
$r.CIEvents=((Get-WinEvent -FilterHashtable @{LogName='Microsoft-Windows-CodeIntegrity/Operational';Id=3033,3077} -MaxEvents 50 | Where-Object Message -match 'vmw' | Select-Object -First 3 | ForEach-Object {"$($_.Id) $($_.TimeCreated.ToString('s'))"}) -join ';')
$r.SBEvents=((Get-WinEvent -FilterHashtable @{LogName='System';ProviderName='Microsoft-Windows-TPM-WMI';Id=1769,1795,1796,1801,1808} -MaxEvents 6 | ForEach-Object {$m=($_.Message -replace '\s+',' '); "$($_.Id) $($_.TimeCreated.ToString('s')) $($m.Substring(0,[Math]::Min(180,$m.Length)))"}) -join ' || ')
$j=($r|ConvertTo-Json -Compress)
$j=$j -replace [regex]::Escape($env:COMPUTERNAME),'<name>'
if($env:USERDNSDOMAIN){$j=$j -replace [regex]::Escape($env:USERDNSDOMAIN),'<domain>'}
$j=$j -replace '\b\d{1,3}(\.\d{1,3}){3}\b','<ip>'
'##'+$j
'@

function Invoke-GuestJson($vm, $text) {
    $out = (Invoke-VMScript -VM $vm -GuestCredential $cred -ScriptType Powershell -ScriptText $text -ErrorAction Stop).ScriptOutput
    $line = $out -split "`r?`n" | Where-Object { $_ -like '##*' } | Select-Object -Last 1
    if ($line) { return ($line.Substring(2) | ConvertFrom-Json) }
    return $null
}

$eventTypes = @('VmPoweredOnEvent','DrsVmPoweredOnEvent','VmStartingEvent','VmPoweredOffEvent','VmStoppingEvent',
                'VmResettingEvent','VmGuestShutdownEvent','VmGuestRebootEvent','VmMigratedEvent','DrsVmMigratedEvent',
                'VmRelocatedEvent','VmReconfiguredEvent')
# Power, migrate and reconfigure tasks, matched on Info.DescriptionId (e.g. VirtualMachine.powerOn, Datacenter.powerOnVm)
$taskPattern = 'powerOn|powerOff|reset|shutdownGuest|rebootGuest|reconfigure|relocate|migrate'

# vCenter times as UTC with a Z suffix. Unspecified kinds are left as they are, without a Z.
function Format-UtcTime($t) {
    if (-not $t) { return '' }
    $d = ConvertTo-Utc $t
    $z = if ($d.Kind -eq [DateTimeKind]::Utc) { 'Z' } else { '' }
    return $d.ToString('s') + $z
}

function ConvertTo-Utc($t) {
    $d = [datetime]$t
    if ($d.Kind -eq [DateTimeKind]::Unspecified) { return $d }
    return $d.ToUniversalTime()
}

# The last real power-on in the event list, and whether it came after that host's last boot (so on its current build).
# A guest restart or a vCenter reset keeps the old firmware and logs no power-on event, so it does not count.
# vCenter's Runtime.BootTime is no proof: it also changes when the guest restarts.
$powerOnTypes = @('VmPoweredOnEvent','DrsVmPoweredOnEvent','VmStartingEvent')
function Get-LastPowerOn($events, $hostBootByName) {
    $r = [pscustomobject]@{ Time = $null; HostName = ''; AfterHostBoot = $null }
    $p = @($events | Where-Object { $powerOnTypes -contains $_.GetType().Name } | Sort-Object CreatedTime | Select-Object -Last 1)
    if (-not $p.Count) { return $r }
    $r.Time = $p[0].CreatedTime
    if ($p[0].Host) { $r.HostName = $p[0].Host.Name }
    $hb = $null
    if ($r.HostName -and $hostBootByName.ContainsKey($r.HostName)) { $hb = $hostBootByName[$r.HostName] }
    if ($hb) { $r.AfterHostBoot = ((ConvertTo-Utc $r.Time) -gt (ConvertTo-Utc $hb)) }
    return $r
}

# One event as "time label host". Reconfigures list which ConfigSpec properties changed (names only, no values),
# plus VbsEnabled when it was set. Tasks show as Task:<operation>. No user names or VM names.
function Format-VCEvent($e) {
    $type = $e.GetType().Name
    $label = $type -replace 'Event$',''
    if ($type -eq 'TaskEvent') { $label = 'Task:' + ($e.Info.DescriptionId -replace '^.*\.','') }
    if ($type -eq 'VmReconfiguredEvent' -and $e.ConfigSpec) {
        $cs = $e.ConfigSpec
        $changed = @($cs.PSObject.Properties | Where-Object {
            $_.Name -notin 'ChangeVersion','DynamicType','DynamicProperty' -and $null -ne $_.Value -and "$($_.Value)" -ne ''
        } | ForEach-Object { $_.Name })
        if ($cs.Flags -and $null -ne $cs.Flags.VbsEnabled) { $changed += "VbsEnabled=$($cs.Flags.VbsEnabled)" }
        $label += '[' + ($changed -join ',') + ']'
    }
    $hostName = ''
    if ($e.Host) { $hostName = Get-HostAlias $e.Host.Name }
    return ('{0} {1} {2}' -f (Format-UtcTime $e.CreatedTime), $label, $hostName).Trim()
}

$hostBootByName = @{}
foreach ($h in Get-VMHost) { $hostBootByName[$h.Name] = $h.ExtensionData.Runtime.BootTime }

$vms = if ($VMName) { Get-VM -Name $VMName } else { Get-VM }
$i = 0
$guestOff = $false
$loginFails = 0
$report = foreach ($vm in $vms) {
    $i++
    $alias = Get-VMAlias $vm.Name
    Write-Progress -Activity 'Collecting' -Status $alias -PercentComplete (100 * $i / @($vms).Count)
    $x = $vm.ExtensionData
    $esx = $vm.VMHost
    $hostAliasName = Get-HostAlias $esx.Name
    $hw = [int]($x.Config.Version -replace '\D')
    $secureBoot = [bool]$x.Config.BootOptions.EfiSecureBootEnabled
    $vtpm = [bool]($x.Config.Hardware.Device | Where-Object { $_ -is [VMware.Vim.VirtualTPM] })
    $alarm = foreach ($a in $x.TriggeredAlarmState) {
        # One definition is usually triggered on many VMs: ask vCenter once
        $key = "$($a.Alarm)"
        if (-not $alarmNames.ContainsKey($key)) { $alarmNames[$key] = (Get-View $a.Alarm).Info.Name }
        $name = $alarmNames[$key]
        if ($name -like '*Secure Boot*') { $name }
    }
    $hostBoot = $esx.ExtensionData.Runtime.BootTime
    $vmBoot = $x.Runtime.BootTime
    $isWindows = "$($x.Config.GuestFullName) $($vm.Guest.OSFullName)" -match 'Windows'

    # vCenter events (aliases only): always for Secure Boot VMs, to find the last real power-on
    $vcEvents = ''
    $vcEventTypes = ''
    $all = @()
    if ($secureBoot) {
        try { $all = @(Get-VIEvent -Entity $vm -Start (Get-Date).AddDays(-$EventDays) -MaxSamples 2000 -ErrorAction Stop) }
        catch { $vcEvents = 'Event query failed' }
    }
    $po = Get-LastPowerOn $all $hostBootByName
    if ($Detailed -and $all.Count) {
        $evs = $all | Where-Object {
                ($eventTypes -contains $_.GetType().Name) -or
                ($_.GetType().Name -eq 'TaskEvent' -and $_.Info.DescriptionId -match $taskPattern)
            } | Sort-Object CreatedTime | Select-Object -Last 20
        $vcEvents = (@($evs) | ForEach-Object { Format-VCEvent $_ }) -join '; '
        # Every event type vCenter logged in the window, with counts, to spot power events under other names
        $vcEventTypes = (@($all) | Group-Object { $_.GetType().Name } | Sort-Object Count -Descending |
            ForEach-Object { "$($_.Name)=$($_.Count)" }) -join ';'
    }
    if ($all.Count -ge 2000) { $vcEventTypes += ' (2000 cap hit: oldest events missing)' }

    $g = $null
    $g2 = $null
    $guestError = ''
    if (-not $SkipGuest -and -not $guestOff -and $secureBoot -and $isWindows -and $vm.PowerState -eq 'PoweredOn') {
        try {
            $g = Invoke-GuestJson $vm $guest
            if ($g) { $loginFails = 0 } else { $guestError = 'No data returned' }
            if ($g -and $Detailed) {
                try { $g2 = Invoke-GuestJson $vm $guest2 }
                catch { $guestError = "Detailed check failed: $($_.Exception.GetType().Name)" }
            }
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
        elseif ($vm.PowerState -ne 'PoweredOn') { 'Powered off: check after power-on' }
        elseif (-not $g) { 'Guest not checked' }
        elseif (-not $g.PKBytes) { 'Could not read PK: check elevation' }
        elseif (-not $vtpm) { 'SilentPK: restart the VM' }
        elseif (-not $toolsOk) { 'Install CU (July 2026+), then upgrade Tools' }
        elseif ($g.PKDevice -eq 'Missing' -and $po.AfterHostBoot -ne $true) { 'Full shutdown and power on (not restart), then restart and recheck' }
        elseif ($g.PKDevice -eq 'Missing') { 'Missing after a real power-on: repair Tools, reboot; if still missing, escalate' }
        elseif ($g.PKDevice -ne 'OK') { 'Device error (e.g. code 10): reboot once more (KB 423893), then recheck; if the error stays, repair Tools' }
        else { 'Device OK: reboot once more, then recheck' }

    [pscustomobject]@{
        RunTime          = $runTime
        Action           = $Action
        VM               = $alias
        NextStep         = $next
        PowerState       = $vm.PowerState
        GuestOS          = $vm.Guest.OSFullName
        VCenter          = "$($vc.Version) build $($vc.Build)"
        ESXiHost         = $hostAliasName
        ESXi             = "$($esx.Version) build $($esx.Build)"
        HostBootTime     = Format-UtcTime $hostBoot
        VMBootTime       = Format-UtcTime $vmBoot
        LastPowerOn      = Format-UtcTime $po.Time
        LastPowerOnHost  = Get-HostAlias $po.HostName
        PoweredOnAfterHostBoot = $po.AfterHostBoot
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
        VCEvents         = $vcEvents
        VCEventTypes     = $vcEventTypes
        GuestUtcOffset   = $g.UtcOffset
        GuestLastBoot    = $g2.GuestLastBoot
        NotOkDevices     = $g2.NotOkDevices
        FirmwareDevices  = $g2.FirmwareDevices
        PKDriverInStore  = $g2.PKDriverInStore
        SetupApi         = $g2.SetupApi
        ToolsLog         = $g2.ToolsLog
        DGConfigured     = $g2.DGConfigured
        DGRunning        = $g2.DGRunning
        CIEvents         = $g2.CIEvents
        SBEvents         = $g2.SBEvents
        GuestError       = $guestError
    }
}

$report | Export-Csv -Path $OutFile -NoTypeInformation -Encoding UTF8
# History: append, but if the columns changed since the file was started, rewrite it with all columns
# (Export-Csv -Append would drop or reject the new columns).
$histPath = '.\SecureBootPK_history.csv'
$newRows = @($report | Where-Object { $_.SecureBoot -eq $true })
if ($newRows.Count) {
    $cols = @($newRows[0].PSObject.Properties.Name)
    $old = @()
    if (Test-Path $histPath) { $old = @(Import-Csv $histPath) }
    $oldCols = @()
    if ($old.Count) { $oldCols = @($old[0].PSObject.Properties.Name) }
    if ($old.Count -and (Compare-Object $oldCols $cols)) {
        $cols += @($oldCols | Where-Object { $cols -notcontains $_ })
        @(@($old) + $newRows) | Select-Object $cols | Export-Csv -Path $histPath -NoTypeInformation -Encoding UTF8
    } else {
        $newRows | Export-Csv -Path $histPath -Append -NoTypeInformation -Encoding UTF8
    }
}
$report | Group-Object NextStep | Sort-Object Count -Descending | Format-Table Count, Name -AutoSize

$keyOut = @()
foreach ($k in ($vmAlias.GetEnumerator() | Sort-Object Value)) {
    $keyOut += [pscustomobject]@{ Alias = $k.Value; Name = $k.Key; HostAlias = ''; HostName = '' }
}
foreach ($k in ($hostAlias.GetEnumerator() | Sort-Object Value)) {
    $keyOut += [pscustomobject]@{ Alias = ''; Name = ''; HostAlias = $k.Value; HostName = $k.Key }
}
$keyOut | Export-Csv -Path $keyPath -NoTypeInformation -Encoding UTF8

Write-Host "Report (safe to share): $OutFile"
$global:PortalReportFiles += @($OutFile)   # aliased report, not the name key
Write-Host "Timeline (safe to share): .\SecureBootPK_history.csv"
Write-Host "Name key (keep internal): $keyPath"
Disconnect-VIServer -Server $vc -Confirm:$false
exit 0
