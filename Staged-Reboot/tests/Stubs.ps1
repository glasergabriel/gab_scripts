# ==============================================================================
# TEST STUBS - Run.Tests.ps1 inserts this file into a temporary copy of
# Staged-Reboot.ps1, right before "# START" (after all real functions, so the
# stubs replace them). Nothing here touches a real server. Scenario switches
# come from environment variables (T_*), set by Run.Tests.ps1.
# ==============================================================================
$PollIntervalSeconds  = 1
$ParallelChecks       = 1   # the stubs share test state ($SccmCalls, $FlakyCalls): one server at a time
$PostCheckWaitMinutes = 1
$SccmPollSeconds      = 1
$SccmBusyWaitMinutes  = 0.05
$SccmCalls            = @{}
$FlakyCalls           = 0

function Get-LockPath { param([string]$Server) Join-Path $env:T_LOCKDIR "$Server.lock" }

function Get-ServerStatus {
    param([string]$ComputerName, [string]$DiagLevel = 'DEBUG', [switch]$BootOnly, [switch]$NoBoot)
    $St   = $State[$ComputerName]
    $Boot = (Get-Date).AddDays(-4)
    if ($Ctx.Stage -eq 'STAGE3' -and $St.RebootIssued) {
        $Boot = Get-TestBoot $St
        if ($env:T_FLAKY -and $ComputerName -like "$($env:T_FLAKY)*") {
            $script:FlakyCalls++
            if ($env:T_NEVER -or $script:FlakyCalls -le 2) { throw 'Port 445 unreachable (timeout 2000 ms)' }
            $Boot = (Get-Date).AddMinutes(2)   # booted a second time, after the confirmed reboot
        }
    }
    $Need = $Ctx.Stage -ne 'STAGE3' -and -not $env:T_NOPENDING
    $Why  = if ($Need) { 'RebootPending' } else { '' }
    # T_PFROONLY: only PendingFileRenameOperations on these servers (what the real reads then return)
    if ($Need -and $env:T_PFROONLY -and $ComputerName -like "$($env:T_PFROONLY)*") { $Need = $false; $Why = 'PendingFileRenameOperations(3 entries)' }
    [PSCustomObject]@{ Online = $true; NeedsReboot = $Need; PendingReasons = $Why
        BuildVer = '10.0.26100.33822'; OsBuild = 26100; OsUbr = 33822; OsName = $(if ($env:T_CLIENT -and $ComputerName -like "$($env:T_CLIENT)*") { 'Windows 10 Enterprise (24H2)' } else { 'Windows Server 2025 Standard (24H2)' }); BuildSource = 'Registry'
        BootTime = $(if ($NoBoot) { $null } else { $Boot }); BootSource = $(if ($NoBoot) { 'NotRead' } else { 'Event6005' }); LastBoot = $Boot.ToString('yyyy-MM-dd HH:mm:ss'); Uptime = '0d 0h 1m' }
}
# Boot 5 s after the reboot request; after the restart that follows a power
# cycle 2 min later (a real restart boots minutes after the power-on boot)
function Get-TestBoot { param($St) if ($St.Timing['RestartIssuedAt']) { $St.IssuedAt.AddMinutes(2) } else { $St.IssuedAt.AddSeconds(5) } }
function Wait-ServersRebooted { param($Targets, $TimeoutMinutes)
    foreach ($K in @($Targets.Keys)) { $Targets[$K].Verified = $true; $Targets[$K].Timing['BootTimeAfter'] = Get-TestBoot $Targets[$K] }
    Write-Log "TEST: waited for $(@($Targets.Keys) -join ', ') (timeout $TimeoutMinutes min)" 'WARN' }
# T_PHYSICAL: physical hardware; T_HWFAIL: hardware not readable; else a VMware VM
function Get-ServerHardware { param([string]$ComputerName)
    if ($env:T_HWFAIL -and $ComputerName -like "$($env:T_HWFAIL)*") { return ConvertTo-HardwareInfo -Maker '' -Model '' -Reason 'TEST: The RPC server is unavailable.' }
    if ($env:T_PHYSICAL -and $ComputerName -like "$($env:T_PHYSICAL)*") { return ConvertTo-HardwareInfo -Maker 'HPE' -Model 'ProLiant DL380 Gen10' }
    ConvertTo-HardwareInfo -Maker 'VMware, Inc.' -Model 'VMware20,1' }
# T_REBOOTFAIL: shutdown.exe fails for matching servers
function Invoke-RemoteReboot { param($Server)
    if ($env:T_REBOOTFAIL -and $Server -like "$($env:T_REBOOTFAIL)*") { throw 'TEST: shutdown.exe exit code 5: Access is denied.' }
    Write-Log "TEST: REBOOT $Server" 'WARN' }
function Write-RebootEvents { }
# Workstations: T_LOGGEDON "<server>:<DOMAIN\user>" or "<server>:Fail"; T_LOGONLATE
# "<server>:<DOMAIN\user>" = that user logs on after the pre-check (Stage 2 only)
function Get-LoggedOnUsers { param([string]$ComputerName)
    foreach ($Pair in @(@($env:T_LOGGEDON, $env:T_LOGONLATE) | Where-Object { $_ })) {
        $Want = $Pair -split ':', 2
        if ($ComputerName -notlike "$($Want[0])*") { continue }
        if ($Pair -eq $env:T_LOGONLATE -and $Ctx.Stage -ne 'STAGE2') { continue }
        if ($Want[1] -eq 'Fail') { return ConvertTo-LoggedOnInfo -Reason 'WinRM: TEST refused; WMI (DCOM): TEST The RPC server is unavailable' }
        return ConvertTo-LoggedOnInfo -Users @($Want[1])
    }
    return ConvertTo-LoggedOnInfo -Users @() }
function Get-DnsSummary { [ordered]@{ ok = $true; ipv4_count = 1; ipv6_count = 0; ms = 1 } }

function Get-SccmUpdateState { param([string]$Server, [string]$Level = 'DEBUG')
    $script:SccmCalls[$Server] = 1 + [int]$script:SccmCalls[$Server]
    # Busy from the wave check (call 2) on; done at call 3 unless T_SCCMNEVER
    $Busy = $env:T_SCCMBUSY -and $Server -like "$($env:T_SCCMBUSY)*" -and $Ctx.Stage -eq 'STAGE2' -and ($env:T_SCCMNEVER -or $script:SccmCalls[$Server] -le 2)
    if ($Busy) { return [PSCustomObject]@{ State = 'Busy'; Text = 'SCCM: KB5001 Installing 50%'; Updates = @() } }
    if ($env:T_SCCMNOCLIENT -and $Server -like "$($env:T_SCCMNOCLIENT)*") { return [PSCustomObject]@{ State = 'NoClient'; Text = 'SCCM: no client'; Updates = @() } }
    if ($env:T_SCCMERROR -and $Server -like "$($env:T_SCCMERROR)*") { return [PSCustomObject]@{ State = 'Error'; Text = 'SCCM: KB5099999 Error 0x80240017'; Updates = @() } }
    if ($env:T_SCCMWAITING -and $Server -like "$($env:T_SCCMWAITING)*") { return [PSCustomObject]@{ State = 'Ready'; Text = 'SCCM: KB5099999 WaitServiceWindow'; Updates = @([PSCustomObject]@{ Code = 14; Text = 'KB5099999 WaitServiceWindow'; Title = 'KB5099999' }) } }
    return [PSCustomObject]@{ State = 'Ready'; Text = 'SCCM: no missing updates'; Updates = @() }
}

function Get-ClusterNode { param($Name, $Cluster, $ErrorAction)
    $Nodes = @([pscustomobject]@{ Name = 'SQL-01'; State = 'Up'; DrainStatus = 'NotInitiated' }, [pscustomobject]@{ Name = 'SQL-02'; State = 'Up'; DrainStatus = 'NotInitiated' })
    if ($Name) { $Nodes = @($Nodes | Where-Object { $_.Name -eq $Name }) }
    $Nodes }
# T_CLUSTERFAILED: the core 'Cluster Group' is Failed (an offline quorum witness)
function Get-ClusterGroup { param($Name, $Cluster, $ErrorAction)
    @([pscustomobject]@{ Name = 'Cluster Group'; OwnerNode = 'SQL-01'; State = $(if ($env:T_CLUSTERFAILED) { 'Failed' } else { 'Online' }) }
      [pscustomobject]@{ Name = 'Available Storage'; OwnerNode = 'SQL-02'; State = 'Offline' }
      [pscustomobject]@{ Name = 'AG-TEST'; OwnerNode = 'SQL-01'; State = 'Online' }) }
function Get-SqlAgSummary { param($Instance)
    if ($env:T_SQL) { return [PSCustomObject]@{ Text = 'SQL ERROR: TEST pre-check'; AllHealthy = $false } }
    [PSCustomObject]@{ Text = 'AG TEST HEALTHY'; AllHealthy = $true } }
function Write-SqlNodeDiagnostics { }
function Enter-SqlMaintenance { param($Server, $St)
    Write-Log "TEST: Enter-SqlMaintenance $Server (mode $env:T_SQL)" 'WARN'
    if ($env:T_SQL -eq 'untouched') { throw 'TEST: TCP to SQL did not answer' }
    # sql-01 is the primary of AG-TEST: it is moved to sql-02 before its reboot
    if ($Server -like 'sql-01*') { Add-FailBack -AgName 'AG-TEST' -Server $Server -St $St -Replica 'SQL-01' -MovedTo 'sql-02.corp.example' }
    if ($env:T_SQL -eq 'touched' -and $Server -like 'sql-01*') { $St.SqlTouched = $true; $St.SqlPaused = $true; throw 'TEST: pause failed after failover' } }
# The SQL part of the fail back (T_FAILBACKFAIL: the original primary is not ready)
function Move-AgToHome { param($Fb)
    Write-Log "TEST: Move-AgToHome $($Fb.Ag) -> $($Fb.Instance)" 'WARN'
    if ($env:T_FAILBACKFAIL) { throw "TEST: AG '$($Fb.Ag)': the original primary is not ready (failover-ready databases 2/3)." }
    "failed back from $($Fb.MovedTo), PRIMARY again (1 s, HEALTHY after 1 s)" }
function Exit-SqlMaintenance { param($Server, $St) Write-Log "TEST: Exit-SqlMaintenance $Server ok" 'WARN' }
function Resume-SqlClusterNode { param($Server, $St) $St.SqlPaused = $false; Write-Log "TEST: resumed $Server" 'WARN' }

function Send-MailMessage { param($SmtpServer, $Port, $From, $To, $Subject, $Body, $Attachments, [switch]$UseSsl, $ErrorAction)
    [PSCustomObject]@{ To = $To; Subject = $Subject; Attachments = @($Attachments | ForEach-Object { [System.IO.Path]::GetFileName($_) }) } | ConvertTo-Json | Set-Content -LiteralPath $env:T_MAILFILE }


# -InstallOnly (T_NOPENDING: servers have no pending reboot; T_SCCMNOCLIENT /
# T_SCCMERROR: SCCM state of matching servers; T_INSTALLFAIL: DISM fails there)
$InstallPollSeconds = 1
$InstallCalls       = @{}
function Start-UpdateInstall { param([string]$Server, [string[]]$Files, [string]$Kb)
    Write-Log "TEST: INSTALL $Server $Kb $(@($Files | ForEach-Object { [System.IO.Path]::GetFileName($_) }) -join ',')" 'WARN'
    return $null }
function Get-UpdateInstallResult { param([string]$Server, [string]$Kb)
    $script:InstallCalls[$Server] = 1 + [int]$script:InstallCalls[$Server]
    if ($script:InstallCalls[$Server] -lt 2) { return $null }   # still running at the first poll
    $Code = if ($env:T_INSTALLFAIL -and $Server -like "$($env:T_INSTALLFAIL)*") { -2146498525 } else { 3010 }
    [PSCustomObject]@{ Code = $Code; Text = (ConvertFrom-DismExitCode $Code); Output = 'TEST dism output' } }
function Remove-InstallFiles { param([string]$Server, [string]$Kb) Write-Log "TEST: cleanup $Server" 'WARN' }

# App check and access probe (T_APPFAIL: app check fails on matching servers
# after their reboot - before it too with T_APPFAILBEFORE; T_BLOCKED: list of
# short-name:port that do not answer, e.g. "sql-01:1433,web-02:5985";
# T_F5DIR: folder with <short name>\<IsAlive folder>\IsAlive.aspx for F5_Drain waves)
$AppCheckMinutes     = 0.05
$AppCheckPollSeconds = 1
function Test-TcpPorts { param([object[]]$Targets, [int]$TimeoutMs)
    $Blocked = @("$env:T_BLOCKED" -split ',' | Where-Object { $_ })
    $R = @{}
    foreach ($T in $Targets) { $R["$($T.Host):$($T.Port)"] = $Blocked -notcontains "$(($T.Host -split '\.')[0]):$($T.Port)" }
    $R }
function Get-AppHealth { param([string]$Server, $St)
    $Fail = $env:T_APPFAIL -and $Server -like "$($env:T_APPFAIL)*" -and ($Ctx.Stage -eq 'STAGE2' -or $env:T_APPFAILBEFORE)
    if ($Fail) { return [PSCustomObject]@{ Ok = $false; Text = 'FAILED: W3SVC Stopped' } }
    [PSCustomObject]@{ Ok = $true; Text = 'OK: W3SVC Running' } }
function Get-F5Root { param([string]$Server) Join-Path $env:T_F5DIR (($Server -split '\.')[0]) }
# F5 warm-up (T_WARMFAIL: every target answers 500 on matching servers;
# T_WARMFLAKY: the first target answers 500 on the first call only;
# T_WARMWINRM: WinRM refused after the reboot; T_WINRMPRE: the pre-check's WinRM test fails)
$WarmCalls = @{}
function Invoke-F5WarmRemote { param([string]$Server, [string]$Exe, [string]$ExeArgs, [string[]]$Targets, [int]$Seconds)
    $script:WarmCalls[$Server] = 1 + [int]$script:WarmCalls[$Server]
    Write-Log "TEST: WARM $Server exe=$([bool]$Exe) targets=$(@($Targets).Count)" 'WARN'
    if ($env:T_WARMWINRM -and $Server -like "$($env:T_WARMWINRM)*") { throw 'TEST: WinRM refused' }
    $All   = $env:T_WARMFAIL -and $Server -like "$($env:T_WARMFAIL)*"
    $First = $env:T_WARMFLAKY -and $Server -like "$($env:T_WARMFLAKY)*" -and $script:WarmCalls[$Server] -eq 1
    $I = 0
    $Rows = @(foreach ($T in $Targets) { $I++; [PSCustomObject]@{ Target = $T; Code = $(if ($All -or ($First -and $I -eq 1)) { 500 } else { 200 }); Error = '' } })
    [PSCustomObject]@{ ExeExit = $(if ($Exe) { 0 } else { $null }); ExeError = ''; Results = $Rows } }
function Test-F5WinRm { param([string]$Server) if ($env:T_WINRMPRE -and $Server -like "$($env:T_WINRMPRE)*") { 'TEST: no WinRM' } else { '' } }

# Power cycle (VMware) - T_VCENTERFAIL: vCenter refuses the connection;
# T_VMMISSING / T_VMNOTOOLS: VM not found / VMware Tools not running for
# matching servers. VM name = vm-<short name> (not the server name: aliased).
function Connect-VCenter { param([string[]]$Servers, [System.Management.Automation.PSCredential]$Credential)
    if ($env:T_VCENTERFAIL) { throw $(if ($env:T_VCENTERFAIL -eq '1') { 'TEST: vCenter refused' } else { $env:T_VCENTERFAIL }) }
    Write-Log "TEST: connected to $($Servers -join ', ') $(if ($Credential) { "with credential $($Credential.UserName)" } else { 'as this account' })" 'WARN' }
function Get-VmInfo { param([string]$Server)
    $Short = ($Server -split '\.')[0]
    if ($env:T_VMMISSING -and $Server -like "$($env:T_VMMISSING)*") { return [PSCustomObject]@{ Count = 0; Name = ''; PowerState = ''; ToolsRunning = $false; Vm = $null } }
    $Tools = -not ($env:T_VMNOTOOLS -and $Server -like "$($env:T_VMNOTOOLS)*")
    [PSCustomObject]@{ Count = 1; Name = "vm-$Short"; PowerState = 'PoweredOn'; ToolsRunning = $Tools; Vm = "vm-$Short" } }
function Disconnect-VCenter { Write-Log 'TEST: disconnect' 'WARN' }
$PowerOffTimeoutSeconds = 3
$VmPollSeconds          = 1
# T_VMNEVEROFF: the VM never reports PoweredOff; T_VMSTARTFAIL: power-on fails
function Send-VmGuestShutdown { param([string]$Server) Write-Log "TEST: SHUTDOWN $Server" 'WARN' }
function Get-VmPowerState { param([string]$Server)
    if ($env:T_VMNEVEROFF -and $Server -like "$($env:T_VMNEVEROFF)*") { return 'PoweredOn' }
    'PoweredOff' }
# T_BITLOCKER "<server>:On|Fail": C: protected / the read fails; else all off
function Get-BitLockerInfo { param([string]$Server)
    Write-Log "TEST: BITLOCKER $Server" 'WARN'
    $Want = "$env:T_BITLOCKER" -split ':'
    if ($Want[0] -and $Server -like "$($Want[0])*") {
        if ($Want[1] -eq 'Fail') { throw 'WinRM: TEST refused; WMI (DCOM): TEST refused' }
        return [pscustomobject]@{ Installed = $true; Volumes = @([pscustomobject]@{ Drive = 'C:'; Protection = 1 }) }
    }
    [pscustomobject]@{ Installed = $true; Volumes = @([pscustomobject]@{ Drive = 'C:'; Protection = 0 }) } }
function Start-VmPower { param([string]$Server)
    if ($env:T_VMSTARTFAIL -and $Server -like "$($env:T_VMSTARTFAIL)*") { throw 'TEST: start refused' }
    Write-Log "TEST: POWERON $Server" 'WARN' }
