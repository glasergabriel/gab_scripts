# Unit tests: single functions of Staged-Reboot.ps1, taken out of the script
# with the PowerShell parser and run against fake data. No servers needed.
. "$PSScriptRoot\TestKit.ps1"

# Logging stub used by every block below
function Write-Log { param($Message, $Level = 'INFO', $Code, $Data) $script:LogLines.Add("[$Level] $Message") }
$script:LogLines = New-Object System.Collections.Generic.List[string]

. ([scriptblock]::Create((Get-FunctionText 'New-AliasName', 'Register-Alias', 'Test-IsIpAddress', 'ConvertTo-Fqdn', 'Get-ShortName', 'Register-HostAlias', 'Update-AliasRegex', 'Protect-Text', 'Get-InnermostMessage', 'Get-SqlOpenErrorText', 'Test-SqlClusterLayout', 'Get-FailedClusterRoles', 'Get-ClusterRolesOnNode', 'Wait-ClusterDrain','New-Stopwatch', 'Format-Time', 'Get-TcpAddresses', 'Start-TcpConnect', 'Connect-TcpAny', 'Test-TcpPort', 'Get-SqlTcpTarget', 'Invoke-SqlQuery', 'Get-ErrorDetail', 'Get-LockPath', 'Read-RunLock', 'Lock-Server', 'Unlock-AllServers', 'ConvertTo-SccmState', 'Send-DebugMail', 'Format-CommandLine')))
. ([scriptblock]::Create((Get-AssignmentText 'SccmEvalStates')))
. ([scriptblock]::Create((Get-AssignmentText 'SccmBusyStates')))

# Same state the script sets up for the alias registry and the sanitizer
$AliasByName = @{}; $AliasRows = New-Object System.Collections.Generic.List[object]; $AliasCounter = @{}; $InstAliases = @{}
$AliasRegex = $null; $AliasDirty = $false
$AliasEvaluator = [System.Text.RegularExpressions.MatchEvaluator] { param($M) $AliasByName[$M.Value] }
$DomainSuffix = '.corp.example'; $DomainCore = 'corp.example'
$Ipv4Regex = New-Object regex '(?<!\d)(?:\d{1,3}\.){3}\d{1,3}(?!\d)'; $Ipv6Regex = New-Object regex 'zzzz-never'; $SidRegex = New-Object regex 'S-1-5-21(?:-\d+){3,4}'
$UncRegex = New-Object regex '\\\\([A-Za-z0-9][A-Za-z0-9.-]*)'
$FqdnRegex = New-Object regex ('(?i)(?<![A-Za-z0-9_.-])[A-Za-z0-9][A-Za-z0-9-]*(?:\.[A-Za-z0-9-]+)*\.' + [regex]::Escape($DomainCore) + '(?![A-Za-z0-9-])')
$DomainRegex = New-Object regex ('(?i)' + [regex]::Escape($DomainCore))

Write-Host '=== Version'
$Src = [System.IO.File]::ReadAllText($ScriptUnderTest)
$Head = [regex]::Match($Src, '^# Staged-Reboot\.ps1 - version (\S+)').Groups[1].Value
$Var  = [regex]::Match($Src, "(?m)^\`$ScriptVersion = '([^']+)'").Groups[1].Value
Assert-That ($Head -and $Head -eq $Var) 'header comment version = $ScriptVersion' "header '$Head', variable '$Var'"

Write-Host '=== Sanitizer'
$null = Register-HostAlias -Name 'srv-dev-azuredevops01.corp.example'
$null = Register-HostAlias -Name 'srv-mdev-replica01.corp.example'
$null = Register-HostAlias -Name 'srv-mdev-replica02.corp.example'
$null = Register-HostAlias -Name 'sql-01.corp.example'
$Out = Protect-Text 'restart of SRV-DEV-AZUREDE | (SRV-MDEV-REPLIC) | sql-01 ok | srv-dev-azuredevops01 | 10.1.2.3 | other.corp.example'
Assert-That ($Out -notmatch 'AZUREDE|REPLIC|sql-01|azuredevops|10\.1\.2\.3|corp\.example') 'no real name, IP or domain left' $Out
Assert-That ($AliasByName['srv-mdev-replica02'] -ne $AliasByName['srv-mdev-replica01']) 'two hosts with the same 15-char prefix keep their own alias'

Write-Host '=== SQL error text'
$Np = New-Object Exception('... (provider: Named Pipes Provider, error: 40 - Could not open a connection to SQL Server)', (New-Object ComponentModel.Win32Exception 1326))
Assert-That ((Get-SqlOpenErrorText $Np 10539) -like 'TCP to SQL did not answer within 10 s*') 'named-pipes error after 10 s is reported as a TCP timeout'
Assert-That ((Get-SqlOpenErrorText $Np 300) -notlike 'TCP to SQL*') 'quick named-pipes error is reported as it is'

Write-Host '=== SQL cluster layout'
$ClusterModuleOk = $true; $SqlWaveTag = '*SQL_AG*'; $ClusterSkip = @{}
$State = [ordered]@{
    'sql-03.corp.example'       = [pscustomobject]@{ Wave = 'Wave3A_SQL_AG' }
    'sql-10.corp.example'       = [pscustomobject]@{ Wave = 'Wave2B_SQL' }
    'sql-07.corp.example'       = [pscustomobject]@{ Wave = 'Wave2A_SQL_AG' }
    'web-01.corp.example'       = [pscustomobject]@{ Wave = 'Wave1' }
}
$script:GroupCalls = 0
function Get-ClusterGroup { param($Name, $Cluster, $ErrorAction)
    $script:GroupCalls++
    @([pscustomobject]@{ Name = 'Cluster Group'; OwnerNode = 'SQL-03'; State = 'Online' }, [pscustomobject]@{ Name = 'Available Storage'; OwnerNode = 'SQL-10'; State = 'Offline' }) }
function Get-ClusterNode { param($Name, $Cluster, $ErrorAction)
    if ($Cluster -like 'sql-07*') { throw 'There are no more endpoints available from the endpoint mapper' }
    @([pscustomobject]@{ Name = 'SQL-03'; State = 'Up'; DrainStatus = 'NotInitiated' }, [pscustomobject]@{ Name = 'SQL-10'; State = 'Up'; DrainStatus = 'InProgress' }) }
$P = @(Test-SqlClusterLayout)
Assert-That ($P.Count -eq 2) 'node in a non-SQL_AG wave and a draining node are both found' "$($P.Count) problem(s)"
Assert-That ($ClusterSkip.ContainsKey('sql-03.corp.example') -and $ClusterSkip.ContainsKey('sql-10.corp.example')) 'servers of that cluster are marked to skip'
$State['sql-10.corp.example'].Wave = 'Wave3A_SQL_AG'; $ClusterSkip = @{}
function Get-ClusterNode { param($Name, $Cluster, $ErrorAction)
    if ($Cluster -like 'sql-07*') { throw 'endpoint mapper' }
    @([pscustomobject]@{ Name = 'SQL-03'; State = 'Up'; DrainStatus = 'Completed' }, [pscustomobject]@{ Name = 'SQL-10'; State = 'Up'; DrainStatus = 'NotInitiated' }) }
$script:GroupCalls = 0
Assert-That (@(Test-SqlClusterLayout).Count -eq 0) 'all nodes in the SQL_AG wave, none draining, no Failed role: no problem'
Assert-That ($script:GroupCalls -eq 1) 'roles read once per cluster, not once per server' "$script:GroupCalls call(s)"
function Get-ClusterGroup { param($Name, $Cluster, $ErrorAction)
    @([pscustomobject]@{ Name = 'Cluster Group'; OwnerNode = 'SQL-03'; State = 'Failed' }, [pscustomobject]@{ Name = 'Available Storage'; OwnerNode = 'SQL-10'; State = 'Offline' }) }
$ClusterSkip = @{}
$P = @(Test-SqlClusterLayout)
Assert-That ($P.Count -eq 1 -and $P[0] -match 'Failed state: Cluster Group \(owner SQL-03\)') 'Failed role (offline witness) is a problem; an Offline one is not' ($P -join ' / ')
Assert-That ($ClusterSkip['sql-03.corp.example'] -match 'Failed role' -and $ClusterSkip['sql-10.corp.example'] -match 'Failed role') 'servers of that cluster are marked to skip'
function Get-ClusterGroup { param($Name, $Cluster, $ErrorAction) throw 'RPC server unavailable' }
$ClusterSkip = @{}; $script:LogLines.Clear()
Assert-That (@(Test-SqlClusterLayout).Count -eq 0 -and $ClusterSkip.Count -eq 0 -and @($script:LogLines -match 'role list not readable').Count -eq 1) 'role list not readable: WARN, nothing skipped'

Write-Host '=== Cluster drain with a time limit'
$PollIntervalSeconds = 0
function Get-ClusterGroup { param($Name, $Cluster, $ErrorAction)
    @([pscustomobject]@{ Name = 'Cluster Group'; OwnerNode = 'SQL-03'; State = 'Failed' }, [pscustomobject]@{ Name = 'AG-X'; OwnerNode = 'SQL-10'; State = 'Online' }) }
$R = @(Get-ClusterRolesOnNode -Server 'sql-03.corp.example' -NodeName 'SQL-03')
Assert-That ($R.Count -eq 1 -and $R[0] -eq 'Cluster Group (Failed)') 'roles still on a node are listed with their state' ($R -join ', ')
$script:DrainSeq = @('NotInitiated', 'InProgress', 'InProgress', 'Completed'); $script:DrainPoll = 0
function Get-ClusterNode { param($Name, $Cluster, $ErrorAction)
    $D = $script:DrainSeq[[Math]::Min($script:DrainPoll, $script:DrainSeq.Count - 1)]; $script:DrainPoll++
    [pscustomobject]@{ Name = $Name; State = 'Paused'; DrainStatus = $D } }
$N = Wait-ClusterDrain -Server 'sql-03.corp.example' -NodeName 'SQL-03' -TimeoutMinutes 5
Assert-That ([string]$N.DrainStatus -eq 'Completed' -and $script:DrainPoll -eq 4) 'waits through NotInitiated / InProgress until Completed' "$($N.DrainStatus) after $script:DrainPoll poll(s)"
$script:DrainSeq = @('InProgress'); $script:DrainPoll = 0; $script:LogLines.Clear()
$Sw = [Diagnostics.Stopwatch]::StartNew()
$N = Wait-ClusterDrain -Server 'sql-03.corp.example' -NodeName 'SQL-03' -TimeoutMinutes 0
Assert-That ([string]$N.DrainStatus -eq 'InProgress' -and $Sw.Elapsed.TotalSeconds -lt 5) 'a drain that never ends returns at the time limit (no endless wait)' "$($N.DrainStatus) after $([int]$Sw.Elapsed.TotalSeconds) s"
Assert-That (@($script:LogLines -match "still on 'SQL-03': Cluster Group \(Failed\)").Count -eq 1) 'the role holding the drain is logged'
$script:DrainSeq = @('Failed'); $script:DrainPoll = 0
Assert-That ([string](Wait-ClusterDrain -Server 's' -NodeName 'SQL-03' -TimeoutMinutes 5).DrainStatus -eq 'Failed' -and $script:DrainPoll -eq 1) 'a Failed drain returns at once'

Write-Host '=== SQL port check (no SQL account used when the port is closed)'
$SqlSeen = @{}; $SqlCredBlocked = $null; $SqlDisabled = $null
$script:Impersonated = 0
$SqlIdentity = New-Object psobject
$SqlIdentity | Add-Member ScriptMethod Impersonate { $script:Impersonated++; throw 'IMPERSONATE CALLED' }
function Test-SqlCall($Inst) {
    $script:Impersonated = 0
    try { $null = @(Invoke-SqlQuery -Instance $Inst -Query 'select 1' -Name 'test'); return 'no error' } catch { return "$_" }
}
$R = Test-SqlCall '127.0.0.1,14999'
Assert-That ($R -like 'SQL port check: TCP 14999 is not reachable*' -and $script:Impersonated -eq 0) 'closed port: fails at once, account not used' $R
$L = New-Object Net.Sockets.TcpListener([Net.IPAddress]::Loopback, 0); $L.Start(); $Port = $L.LocalEndpoint.Port
$R = Test-SqlCall "127.0.0.1,$Port"
Assert-That ($script:Impersonated -eq 1) 'open port: goes on to the SQL logon' $R
$L.Stop()
$R = Test-SqlCall '127.0.0.1\INST1'
Assert-That ($script:Impersonated -eq 1) 'named instance: no port check'

Write-Host '=== SCCM client state'
$U = { param($Kb, $Code, $Pct = 0, $Err = 0) [pscustomobject]@{ ArticleID = $Kb; Name = "Update $Kb"; EvaluationState = $Code; PercentComplete = $Pct; ErrorCode = $Err } }
$S = ConvertTo-SccmState -Updates @((& $U '5001' 7 45), (& $U '5002' 14))
Assert-That ($S.State -eq 'Busy' -and $S.Text -match 'KB5001 Installing 45%') 'installing update = Busy' $S.Text
$S = ConvertTo-SccmState -Updates @((& $U '5003' 13 0 -2145124329))
Assert-That ($S.State -eq 'Error' -and $S.Text -match '0x80240017') 'failed update = Error with hex code' $S.Text
$S = ConvertTo-SccmState -Updates @((& $U '5004' 8)) -Reboot ([pscustomobject]@{ RebootPending = $true; IsHardRebootPending = $true; RebootDeadline = $null })
Assert-That ($S.State -eq 'Ready' -and $S.Text -match 'reboot pending \(hard\)') 'waiting for reboot = Ready' $S.Text
$S = ConvertTo-SccmState -Updates @()
Assert-That ($S.State -eq 'Ready' -and $S.Text -eq 'SCCM: no missing updates') 'nothing missing = Ready'
Assert-That ((ConvertTo-SccmState -NoClient).State -eq 'NoClient') 'no client'
Assert-That ((ConvertTo-SccmState -ReadError 'RPC server unavailable').State -eq 'Unknown') 'not readable = Unknown'

Write-Host '=== Run lock'
$LockDir = New-TestDir 'lock'
function Get-LockPath { param([string]$Server) Join-Path $LockDir "$Server.lock" }
$RunId = 'RUN-A'; $RunStart = Get-Date; $DryRun = $false; $LocksHeld = @{}; $LockStaleHours = 6
Assert-That ($null -eq (Lock-Server 'srv1')) 'free server: taken'
Assert-That ((Get-Content (Get-LockPath 'srv1') -Raw) -match 'RunId=RUN-A') 'marker names this run'
Assert-That ($null -eq (Lock-Server 'srv1')) 'own marker: refreshed, still held'
Set-Content -LiteralPath (Get-LockPath 'srv2') -Value "RunId=RUN-B`r`nHost=OTHERHOST`r`nUser=DOM\other" -Encoding Ascii
$R = Lock-Server 'srv2'
Assert-That ($R -like 'another run is working on this server (run RUN-B*') 'fresh marker of another run: skipped' $R
Assert-That ($AliasByName.ContainsKey('OTHERHOST') -and $AliasByName.ContainsKey('DOM\other')) "other run's host and account get aliases (not in the bundle)"
(Get-Item -LiteralPath (Get-LockPath 'srv2')).LastWriteTime = (Get-Date).AddHours(-7)
Assert-That ($null -eq (Lock-Server 'srv2')) 'stale marker (7 h): taken over'
$DryRun = $true
Assert-That ($null -eq (Lock-Server 'srv3') -and -not (Test-Path (Get-LockPath 'srv3'))) 'dry run: nothing written'
$DryRun = $false
Set-Content -LiteralPath (Get-LockPath 'srv4') -Value "RunId=RUN-C" -Encoding Ascii
Unlock-AllServers
Assert-That (-not (Test-Path (Get-LockPath 'srv1')) -and -not (Test-Path (Get-LockPath 'srv2'))) 'end of run: own markers removed'
Assert-That (Test-Path (Get-LockPath 'srv4')) "end of run: other run's marker left alone"
Remove-Item -LiteralPath $LockDir -Recurse -Force

Write-Host '=== -Debug mail'
$BundleDir = New-TestDir 'bundle'; $LocalDir = New-TestDir 'local'; $MailResult = Join-Path $LocalDir 'debug_mail_result.txt'
'log' | Set-Content (Join-Path $BundleDir 'run.log'); 'x' | Set-Content (Join-Path $BundleDir 'summary_report.csv')
$SettingsPath = 'settings.psd1'; $LeakReportPath = 'sanitizer_check.txt'; $ScriptVersion = 'test'; $RunMode = 'LIVE'; $CsvTag = 'waves'; $RunId = 'RUN-A'
$RunWatch = [Diagnostics.Stopwatch]::StartNew(); $script:RunCompleted = $true; $script:ExitCode = 3
$script:Mails = New-Object System.Collections.Generic.List[object]
function Send-MailMessage { param($SmtpServer, $Port, $From, $To, $Subject, $Body, $Attachments, [switch]$UseSsl, $ErrorAction) $script:Mails.Add([pscustomobject]@{ To = $To; Subject = $Subject; Attachments = $Attachments; Port = $Port }) }
$LocalSettings = @{ MailSmtpServer = 'smtp.test'; MailFrom = 'from@test'; MailTo = 'to@test' }
$MailDebug = $false; Send-DebugMail -Clean $true
Assert-That ($script:Mails.Count -eq 0) 'no -Debug: no mail'
$MailDebug = $true; Send-DebugMail -Clean $false
Assert-That ($script:Mails.Count -eq 0) 'leak check not clean: no mail'
$LocalSettings = @{ MailSmtpServer = 'smtp.test' }; Send-DebugMail -Clean $true
Assert-That ($script:Mails.Count -eq 0) 'mail settings missing: no mail'
$LocalSettings = @{ MailSmtpServer = 'smtp.test'; MailFrom = 'from@test'; MailTo = 'to@test' }; Send-DebugMail -Clean $true
$M = $script:Mails[0]
Assert-That ($script:Mails.Count -eq 1 -and @($M.Attachments).Count -eq 2 -and @($M.Attachments | Where-Object { $_ -like '*.zip' }).Count -eq 0) 'clean run with -Debug: each bundle file attached, no zip'
Assert-That ($M.Subject -like '*ATTENTION REQUIRED | Staged-Reboot.ps1' -and $M.Port -eq 25 -and "$($M.To)" -eq 'to@test') 'subject has the result, port 25, address from the settings file' $M.Subject
$Text = [System.IO.File]::ReadAllText($MailResult)
Assert-That ($Text -match 'missing in' -and $Text -match 'leak check' -and $Text -match 'debug files mailed' -and $Text -match 'SMTP server: smtp\.test port 25') 'each mail result also written to debug_mail_result.txt (local only)' $Text
function Send-MailMessage { param($SmtpServer, $Port, $From, $To, $Subject, $Body, $Attachments, [switch]$UseSsl, $ErrorAction) throw (New-Object System.Net.Mail.SmtpException ([System.Net.Mail.SmtpStatusCode]::MailboxUnavailable), 'Mailbox unavailable. 5.7.1 Unable to relay') }
Remove-Item -LiteralPath $MailResult; Send-DebugMail -Clean $true
$Text = [System.IO.File]::ReadAllText($MailResult)
Assert-That ($Text -match 'mail FAILED: Mailbox unavailable' -and $Text -match 'SMTP status MailboxUnavailable' -and $Text -match 'To: to@test') 'SMTP refusal: reason and status code in debug_mail_result.txt' $Text
Remove-Item -LiteralPath $BundleDir, $LocalDir -Recurse -Force

Write-Host '=== -InstallOnly: who gets the install'
. ([scriptblock]::Create((Get-FunctionText 'Get-InstallDecision', 'ConvertFrom-DismExitCode', 'Select-DismPackages', 'Get-QueuedKb')))
$Exp = [pscustomobject]@{ Build = 26100; Ubr = 40000; Kb = 'KB5099999'; Files = @('\\share\x\windows11.0-kb5099999-x64.msu') }
$Pre = [pscustomobject]@{ OsUbr = 33822; NeedsReboot = $false; PendingReasons = '' }
$Ok = [pscustomobject]@{ OsUbr = 40000; NeedsReboot = $false; PendingReasons = '' }
Assert-That ((Get-InstallDecision -Pre $Pre -Expected $Exp -SccmState 'NoClient').Install) 'behind, no SCCM client: install'
Assert-That ((Get-InstallDecision -Pre $Pre -Expected $Exp -SccmState 'Error').Install) 'behind, SCCM install failed: install'
Assert-That ((Get-InstallDecision -Pre $Pre -Expected $Exp -SccmState 'Ready').Action -eq 'Install skipped (SCCM client patches it)') 'SCCM client, missing count not known: no install'
Assert-That ((Get-InstallDecision -Pre $Pre -Expected $Exp -SccmState 'Ready' -SccmMissing 1).Action -eq 'Install skipped (SCCM client patches it)') 'SCCM lists an update: no install'
Assert-That ((Get-InstallDecision -Pre $Pre -Expected $Exp -SccmState 'Ready' -SccmMissing 0).Install) 'behind, SCCM lists nothing (not deployed): install'
Assert-That ((Get-InstallDecision -Pre $Ok -Expected $Exp -SccmState 'Ready' -SccmMissing 0).Action -eq 'Install not needed (build OK)') 'build OK, SCCM lists nothing: no install'
Assert-That ((Get-InstallDecision -Pre $Pre -Expected $Exp -SccmState 'Busy').Action -eq 'Install skipped (SCCM is installing)') 'SCCM installing: no install'
Assert-That ((Get-InstallDecision -Pre $Pre -Expected $Exp -SccmState 'Unknown').Install -eq $false) 'SCCM state unknown: no install'
Assert-That ((Get-InstallDecision -Pre $Ok -Expected $Exp -SccmState 'NoClient').Action -eq 'Install not needed (build OK)') 'build OK: no install'
$Wait = [pscustomobject]@{ OsUbr = 33822; NeedsReboot = $true; PendingReasons = 'RebootPending' }
Assert-That ((Get-InstallDecision -Pre $Wait -Expected $Exp -SccmState 'NoClient').Action -like 'Install not needed (update waiting*') 'update waiting for a reboot: no install'
Assert-That ((Get-InstallDecision -Pre $null -Expected $Exp -SccmState 'NoClient').Action -eq 'Install skipped (unreachable)') 'unreachable: no install'
Assert-That ((Get-InstallDecision -Pre $Pre -Expected $null -SccmState 'NoClient').Install -eq $false) 'no expected build for the version: no install'
$NoFiles = [pscustomobject]@{ Build = 26100; Ubr = 40000; Kb = 'KB5099999'; Files = @() }
Assert-That ((Get-InstallDecision -Pre $Pre -Expected $NoFiles -SccmState 'NoClient').Action -eq 'Install skipped (no update files from SCCM)') 'no files: no install'

Write-Host '=== SCCM still has this month''s update queued (2026-12-14: pending reboot, KB WaitInstall behind stuck Edge downloads)'
$Real = 'SCCM: KB5137282 WaitInstall, KB5143580 WaitInstall, Microsoft Edge-WebView2 Runtime Version 159 Update for x64 based Editions (Build 159.0.4402.55) Downloading | SCCM reboot pending'
Assert-That ((Get-QueuedKb -Kb 'KB5143580' -SccmText $Real) -eq 'KB5143580 WaitInstall') 'the KB and its state from the SCCM text' (Get-QueuedKb -Kb 'KB5143580' -SccmText $Real)
Assert-That ((Get-QueuedKb -Kb 'KB5143581' -SccmText $Real) -eq '') 'another KB: not listed'
Assert-That ((Get-QueuedKb -Kb 'KB514358' -SccmText $Real) -eq '') 'a shorter KB number is not a match'
Assert-That ((Get-QueuedKb -Kb 'KB5099999' -SccmText 'SCCM: KB5099999 Downloading 40%') -eq 'KB5099999 Downloading 40%') 'percent kept'
Assert-That ((Get-QueuedKb -Kb 'KB5099999' -SccmText 'SCCM: KB5099999 Error 0x80240017') -eq '') 'failed in SCCM: not queued (-InstallOnly may install it)'
Assert-That ((Get-QueuedKb -Kb 'KB5099999' -SccmText 'SCCM: KB5099999 PendingSoftReboot') -eq '') 'installed, waiting for the reboot: not queued'
Assert-That ((Get-QueuedKb -Kb 'KB5099999' -SccmText 'SCCM: no missing updates') -eq '' -and (Get-QueuedKb -Kb '' -SccmText $Real) -eq '') 'nothing listed / no KB: not queued'
Assert-That ((Get-InstallDecision -Pre $Wait -Expected $Exp -SccmState 'Busy' -Queued 'KB5099999 WaitInstall').Action -eq 'Install skipped (SCCM has KB5099999 WaitInstall - not installed yet)') 'pending reboot + KB queued in SCCM: skipped, not "waiting for a reboot"'
Assert-That ((Get-InstallDecision -Pre $Wait -Expected $Exp -SccmState 'Busy').Action -like 'Install not needed (update waiting*') 'pending reboot, KB not queued: waiting for a reboot (as before)'
Assert-That ((Get-InstallDecision -Pre $Ok -Expected $Exp -SccmState 'Busy' -Queued 'KB5099999 WaitInstall').Action -eq 'Install not needed (build OK)') 'build OK wins over a stale SCCM entry'

Write-Host '=== -InstallOnly: DISM result and packages'
Assert-That ((ConvertFrom-DismExitCode 0) -eq 'Installed' -and (ConvertFrom-DismExitCode 3010) -eq 'Installed (reboot pending)') '0 and 3010 = installed'
Assert-That ((ConvertFrom-DismExitCode -2146498530) -like 'Install not applicable (0x800F081E*') '0x800F081E = not applicable' (ConvertFrom-DismExitCode -2146498530)
Assert-That ((ConvertFrom-DismExitCode -2146498525) -like 'Install FAILED (0x800F0823*servicing stack*') '0x800F0823 = needs a servicing stack update'
Assert-That ((ConvertFrom-DismExitCode 87) -eq 'Install FAILED (DISM exit 0x00000057)') 'other code = FAILED with hex' (ConvertFrom-DismExitCode 87)
$P = @(Select-DismPackages -Files @('\\s\a\windows11.0-kb5043080-x64.msu', '\\s\b\windows11.0-kb5099999-x64.msu') -Kb 'KB5099999')
Assert-That ($P.Count -eq 1 -and $P[0] -eq 'windows11.0-kb5099999-x64.msu') 'checkpoint .msu files: only the KB one is passed to DISM' ($P -join ', ')
$P = @(Select-DismPackages -Files @('\\s\a\Windows10.0-KB5099999-x64.cab', '\\s\a\readme.txt') -Kb 'KB5099999')
Assert-That ($P.Count -eq 1 -and $P[0] -like '*.cab') 'no .msu: the .cab file' ($P -join ', ')

Write-Host '=== App check result'
. ([scriptblock]::Create((Get-FunctionText 'ConvertTo-AppHealth', 'Get-UrlStatus', 'Get-TcpAddresses', 'Start-TcpConnect', 'Test-TcpPorts', 'Get-SqlTcpTarget')))
$Run  = @([pscustomobject]@{ Name = 'W3SVC'; State = 'Running' }, [pscustomobject]@{ Name = 'AppSvc'; State = 'Stopped' })
$R = ConvertTo-AppHealth -Wanted @('W3SVC') -Found $Run
Assert-That ($R.Ok -and $R.Text -eq 'OK: W3SVC Running') 'running service = OK' $R.Text
$R = ConvertTo-AppHealth -Wanted @('w3svc', 'AppSvc') -Found $Run
Assert-That (-not $R.Ok -and $R.Text -eq 'FAILED: AppSvc Stopped') 'stopped service = FAILED (names not case sensitive)' $R.Text
$R = ConvertTo-AppHealth -Wanted @('W3SVC') -Optional @('W3SVC') -Found @()
Assert-That ($R.Ok) 'default W3SVC not installed = OK' $R.Text
$R = ConvertTo-AppHealth -Wanted @('MyApp') -Found @()
Assert-That (-not $R.Ok -and $R.Text -like '*MyApp not installed*') 'service from the CSV missing = FAILED' $R.Text
$R = ConvertTo-AppHealth -Wanted @('W3SVC') -ServiceError 'RPC server unavailable'
Assert-That (-not $R.Ok) 'services not readable = FAILED' $R.Text
Assert-That ((ConvertTo-AppHealth -Url 'http://x/' -UrlCode 200).Ok -and (ConvertTo-AppHealth -Url 'http://x/' -UrlCode 302).Ok -and (ConvertTo-AppHealth -Url 'http://x/' -UrlCode 401).Ok) 'URL 200 / 302 / 401 = up'
Assert-That (-not (ConvertTo-AppHealth -Url 'http://x/' -UrlCode 503).Ok -and -not (ConvertTo-AppHealth -Url 'http://x/' -UrlCode 404).Ok) 'URL 503 / 404 = FAILED'
Assert-That (-not (ConvertTo-AppHealth -Url 'http://x/' -UrlError 'Unable to connect').Ok) 'URL no answer = FAILED'

Write-Host '=== HTTP status of a URL (local test server)'
$Listener = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, 0)
$Listener.Start(); $HttpPort = $Listener.LocalEndpoint.Port; $Listener.Stop()
$Server = Start-Job -ArgumentList $HttpPort -ScriptBlock {
    # Answers each request with the status code in its path (GET /503 -> 503);
    # a connection without a request (the port probe) gets nothing
    param($Port)
    $L = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, $Port); $L.Start()
    $Texts = @{ '200' = 'OK'; '401' = 'Unauthorized'; '503' = 'Service Unavailable' }
    # Ends by itself (Stop-Job on a blocked Accept takes minutes): after 3
    # answered requests, or after 30 s
    $Served = 0; $Until = (Get-Date).AddSeconds(30)
    while ($Served -lt 3 -and (Get-Date) -lt $Until) {
        if (-not $L.Pending()) { Start-Sleep -Milliseconds 50; continue }
        $C = $L.AcceptTcpClient(); $S = $C.GetStream(); $S.ReadTimeout = 3000
        $Buf = New-Object byte[] 4096; $N = 0
        try { $N = $S.Read($Buf, 0, $Buf.Length) } catch {}
        $Req = [System.Text.Encoding]::ASCII.GetString($Buf, 0, $N)
        if ($Req -match '^GET /(\d{3})') {
            $Out = [System.Text.Encoding]::ASCII.GetBytes("HTTP/1.1 $($Matches[1]) $($Texts[$Matches[1]])`r`nContent-Length: 0`r`nConnection: close`r`n`r`n")
            $S.Write($Out, 0, $Out.Length); $S.Flush(); $Served++
        }
        $C.Close()
    }
    $L.Stop()
}
$Until = (Get-Date).AddSeconds(20)
while (-not (Test-TcpPorts -Targets @([pscustomobject]@{ Host = '127.0.0.1'; Port = $HttpPort }) -TimeoutMs 500)["127.0.0.1:$HttpPort"] -and (Get-Date) -lt $Until) { Start-Sleep -Milliseconds 300 }
$Codes = @('503', '401', '200' | ForEach-Object { $C = $_; try { Get-UrlStatus -Url "http://127.0.0.1:$HttpPort/$C" -TimeoutSec 5 } catch { "ERR $($_.Exception.Message)" } })
$null = Wait-Job $Server -Timeout 35; Remove-Job $Server -Force -ErrorAction SilentlyContinue
Assert-That ($Codes[0] -eq 503 -and $Codes[1] -eq 401 -and $Codes[2] -eq 200) 'Get-UrlStatus returns 503, 401, 200 (error responses are codes, not errors)' ($Codes -join ', ')
$E = try { Get-UrlStatus -Url 'http://127.0.0.1:1/' -TimeoutSec 3; 'no error' } catch { 'threw' }
Assert-That ($E -eq 'threw') 'Get-UrlStatus throws when nothing answers'

Write-Host '=== RPC port check before the event log open'
. ([scriptblock]::Create((Get-FunctionText 'Get-RpcPortBlock')))
$EpmL = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, 0); $EpmL.Start(); $EpmPort = $EpmL.LocalEndpoint.Port
$OpenL = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, 0); $OpenL.Start(); $DynOpen = $OpenL.LocalEndpoint.Port
$Tmp = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, 0); $Tmp.Start(); $DynClosed = $Tmp.LocalEndpoint.Port; $Tmp.Stop()
$If = [guid]'f6beaff7-1e19-4fbb-9f8f-b89e2018337c'
# Fake endpoint mapper: per connection a bind_ack, then an ept_map reply with a tower naming the given port
$Fake = [powershell]::Create().AddScript({
    param($L, [guid]$If, [int[]]$Ports)
    foreach ($P in $Ports) {
        $C = $L.AcceptTcpClient(); $S = $C.GetStream(); $S.ReadTimeout = 5000
        $Read = { $B = New-Object byte[] 16; $G = 0; while ($G -lt 16) { $G += $S.Read($B, $G, 16 - $G) }; $R = New-Object byte[] ([BitConverter]::ToUInt16($B, 8) - 16); $G = 0; while ($G -lt $R.Length) { $G += $S.Read($R, $G, $R.Length - $G) } }
        $Send = { param([byte]$Type, [byte[]]$Body) $All = [byte[]]([byte[]](5, 0, $Type, 3, 0x10, 0, 0, 0) + [BitConverter]::GetBytes([uint16](16 + $Body.Length)) + [byte[]](0, 0, 1, 0, 0, 0) + $Body); $S.Write($All, 0, $All.Length) }
        & $Read; & $Send 12 (New-Object byte[] 12)
        & $Read; & $Send 2 ([byte[]]((New-Object byte[] 28) + $If.ToByteArray() + [byte[]](1, 0, 7, 2, 0, [byte]($P -shr 8), [byte]($P -band 255)) + (New-Object byte[] 8)))
        $C.Close()
    }
}).AddArgument($EpmL).AddArgument($If).AddArgument([int[]]@($DynOpen, $DynClosed, 0))
$FakeRun = $Fake.BeginInvoke()
$R1 = Get-RpcPortBlock -ComputerName '127.0.0.1' -Interface $If -EpmPort $EpmPort
Assert-That ($R1 -eq '') 'dynamic port answers: not blocked' "'$R1'"
$R2 = Get-RpcPortBlock -ComputerName '127.0.0.1' -Interface $If -EpmPort $EpmPort
Assert-That ($R2 -match "blocked .*Port $DynClosed unreachable") 'dynamic port does not answer: blocked, with the port' "'$R2'"
$R3 = Get-RpcPortBlock -ComputerName '127.0.0.1' -Interface $If -EpmPort $EpmPort
Assert-That ($R3 -eq '') 'no TCP port in the reply: cannot tell, the open is tried as before' "'$R3'"
$null = $Fake.EndInvoke($FakeRun); $Fake.Dispose(); $EpmL.Stop(); $OpenL.Stop()
$E = try { Get-RpcPortBlock -ComputerName '127.0.0.1' -Interface $If -EpmPort $DynClosed; 'no throw' } catch { $_.Exception.Message }
Assert-That ($E -match "Port $DynClosed unreachable") 'endpoint mapper port closed: throws' $E
$R4 = Get-RpcPortBlock -ComputerName 'localhost' -Interface ([guid]::NewGuid())
Assert-That ($R4 -eq '') 'real endpoint mapper of this PC, unknown interface: cannot tell (not blocked)' "'$R4'"

Write-Host '=== Access probe'
$L2 = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, 0); $L2.Start(); $OpenPort = $L2.LocalEndpoint.Port
$P = Test-TcpPorts -Targets @([pscustomobject]@{ Host = '127.0.0.1'; Port = $OpenPort }, [pscustomobject]@{ Host = '127.0.0.1'; Port = 1 }, [pscustomobject]@{ Host = 'no-such-host.invalid'; Port = 445 }) -TimeoutMs 1500
# A name with two addresses (localhost: ::1 and 127.0.0.1), listener on IPv4 only
$Ans = @{}
$P2 = Test-TcpPorts -Targets @([pscustomobject]@{ Host = 'localhost'; Port = $OpenPort }) -TimeoutMs 1500 -Answered $Ans
$LocalCount = @([System.Net.Dns]::GetHostAddresses('localhost')).Count
# First address dead (TEST-NET, no answer), second one listening
$Dead = [System.Net.IPAddress]::Parse('192.0.2.1')
$Ms = try { Connect-TcpAny -Addresses @($Dead, [System.Net.IPAddress]::Loopback) -Port $OpenPort -TimeoutMs 1500 } catch { "ERR $($_.Exception.Message)" }
$L2.Stop()
Assert-That ($P["127.0.0.1:$OpenPort"] -eq $true -and $P['127.0.0.1:1'] -eq $false -and $P['no-such-host.invalid:445'] -eq $false) 'open port true, closed port and unknown host false' (($P.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join ', ')
Assert-That ($P2["localhost:$OpenPort"] -eq $true) 'two addresses, one listening: port open' "$($P2["localhost:$OpenPort"])"
if ($LocalCount -gt 1) {
    Assert-That ("$($Ans["localhost:$OpenPort"])" -eq "1 $LocalCount") 'two addresses: answered count 1 of 2' "$($Ans["localhost:$OpenPort"])"
}
Assert-That ($Ms -is [int]) 'dead first address does not hide the good second one' "$Ms"
$E = try { Connect-TcpAny -Addresses @($Dead, $Dead) -Port 445 -TimeoutMs 800; 'no throw' } catch { $_.Exception.Message }
Assert-That ($E -like 'Port 445 unreachable*2 addresses*') 'no address answers: throws and names the count' "$E"
$E = try { Test-TcpPort -ComputerName 'no-such-host.invalid' -Port 445 -TimeoutMs 800; 'no throw' } catch { $_.Exception.Message }
Assert-That ($E -like 'Port 445 unreachable*') 'unknown host: Test-TcpPort throws' "$E"
$T = Get-SqlTcpTarget 'sql-01.corp.example'
Assert-That ($T.Port -eq 1433 -and (Get-SqlTcpTarget 'sql-01,14330').Port -eq 14330 -and $null -eq (Get-SqlTcpTarget 'sql-01\PROD')) 'SQL probe port: 1433 / host,port / named instance none'

Write-Host '=== Failure cache (event log, WinRM, WMI)'
. ([scriptblock]::Create((Get-FunctionText 'Get-RecentFailure', 'Set-RecentFailure', 'Clear-ServerFailures')))
$FailureRetryMinutes = 5
$HungFailureMs       = 10000
$EventLogFailures = @{}; $WinRmFailures = @{}; $WmiFailures = @{}
Set-RecentFailure $EventLogFailures 'quick' 'refused' -Ms 200
Set-RecentFailure $EventLogFailures 'hung' 'RPC server unavailable' -Ms 21000
Set-RecentFailure $WmiFailures 'hung' 'Timed out' -Ms 30000
Assert-That ($null -ne (Get-RecentFailure $EventLogFailures 'quick') -and (Get-RecentFailure $EventLogFailures 'hung').Hung) 'fresh failures are returned; a 21 s one is marked hung'
$EventLogFailures['quick'].At = (Get-Date).AddMinutes(-6)
$EventLogFailures['hung'].At  = (Get-Date).AddMinutes(-90)
Assert-That ($null -eq (Get-RecentFailure $EventLogFailures 'quick')) 'a quick failure is tried again after 5 min'
Assert-That ($null -ne (Get-RecentFailure $EventLogFailures 'hung')) 'a hung failure is kept for the run'
Clear-ServerFailures 'hung'
Assert-That ($null -eq (Get-RecentFailure $EventLogFailures 'hung') -and $null -eq (Get-RecentFailure $WmiFailures 'hung')) 'reboot by the script clears all failures of the server'
# Dynamic RPC port found blocked: no open (no 21 s hang), kept for the run like a hung open
. ([scriptblock]::Create((Get-FunctionText 'Open-RemoteSystemLog')))
function Get-RpcPortBlock { param([string]$ComputerName, [guid]$Interface) 'dynamic RPC port blocked (firewall?): Port 49667 unreachable (timeout 1500 ms)' }
$Sw = [System.Diagnostics.Stopwatch]::StartNew()
$E = try { $null = Open-RemoteSystemLog -ComputerName 'blocked-host.invalid' -XPath '*'; 'no throw' } catch { $_.Exception.Message }
Assert-That ($E -match 'event log not reachable over RPC: dynamic RPC port blocked' -and $Sw.ElapsedMilliseconds -lt 5000) 'blocked dynamic port: fails at once with the reason' $E
Assert-That ((Get-RecentFailure $EventLogFailures 'blocked-host.invalid').Hung) 'blocked dynamic port: kept for the run (hung)'
Remove-Item Function:\Get-RpcPortBlock

Write-Host '=== Parallel checks: every helper a worker calls is in $CheckFunctions (2.29.1)'
# 2026-12-18: Test-UpdateReboot (2.29.0) was missing from the list, every
# parallel status read failed with "not recognized" - the server showed as unreachable.
$Ast = [System.Management.Automation.Language.Parser]::ParseFile($ScriptUnderTest, [ref]$null, [ref]$null)
$Defs = @{}
foreach ($F in $Ast.FindAll({ param($N) $N -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true)) { $Defs[$F.Name] = $F }
$Listed = @(. ([scriptblock]::Create((Get-AssignmentText 'CheckFunctions'))); $CheckFunctions)
$Gaps = foreach ($Name in $Listed) {
    if (-not $Defs.ContainsKey($Name)) { "$Name (not defined)"; continue }
    foreach ($C in $Defs[$Name].Body.FindAll({ param($N) $N -is [System.Management.Automation.Language.CommandAst] }, $true)) {
        $Called = $C.GetCommandName()
        if ($Called -and $Defs.ContainsKey($Called) -and $Listed -notcontains $Called -and $Called -ne 'Write-Log') { "$Name calls $Called" }
    }
}
$Gaps = @($Gaps | Sort-Object -Unique)
Assert-That ($Gaps.Count -eq 0) 'every script function a parallel worker calls is passed to the runspace' ($Gaps -join '; ')

Write-Host '=== Parallel checks'
. ([scriptblock]::Create((Get-FunctionText 'New-CheckSessionState', 'Start-ServerChecks', 'Get-ServerCheck', 'Stop-ServerChecks')))
. ([scriptblock]::Create((Get-AssignmentText 'CheckLogFunction')))
. ([scriptblock]::Create((Get-AssignmentText 'CheckWorker')))
$CheckJobs = @{}; $CheckSteps = @{}; $CheckPool = $null
$EventLogFailures = @{}; $WinRmFailures = @{}; $WmiFailures = @{}
$Logged = New-Object System.Collections.Generic.List[string]
function Write-Log { param([string]$Message, [string]$Level = 'INFO', [string]$Code = '', $Data = $null, $At = $null) $Logged.Add("$Level $Message") }
function Test-FakeStatus {
    param([string]$ComputerName)
    Write-Log "status $ComputerName" 'DEBUG'
    Start-Sleep -Milliseconds 1000
    if ($ComputerName -eq 'bad') { throw 'Port 445 unreachable (timeout 2000 ms)' }
    [pscustomobject]@{ Name = $ComputerName }
}
function Test-FakeSccm { param([string]$Server) Write-Log "sccm $Server" 'DEBUG'; Set-RecentFailure $WmiFailures $Server 'Timed out' -Ms 30000; "sccm ok $Server" }
$CheckFunctions = @('Test-FakeStatus', 'Test-FakeSccm', 'Set-RecentFailure', 'Get-RecentFailure')
$CheckVariables = @('FailureRetryMinutes', 'HungFailureMs')
function Invoke-FakeChecks {
    $Steps = @{}
    foreach ($N in 'a', 'b', 'c', 'bad') {
        $Steps[$N] = @(@{ Name = 'Status'; Command = 'Test-FakeStatus'; Params = @{ ComputerName = $N } }, @{ Name = 'Sccm'; Command = 'Test-FakeSccm'; Params = @{ Server = $N } })
    }
    $Logged.Clear(); $WmiFailures.Clear()
    $Sw = [System.Diagnostics.Stopwatch]::StartNew()
    Start-ServerChecks $Steps
    $Out = foreach ($N in 'a', 'b', 'c', 'bad') {
        try { $I = Get-ServerCheck $N 'Status'; "$($I.Name) $(Get-ServerCheck $N 'Sccm')" } catch { "$N ERR $($_.Exception.Message)" }
    }
    Stop-ServerChecks
    [pscustomobject]@{ Ms = $Sw.ElapsedMilliseconds; Out = ($Out -join '|'); Log = ((@($Logged) | Where-Object { $_ -notlike '*parallel*' }) -join '|') }
}
$WantOut = 'a sccm ok a|b sccm ok b|c sccm ok c|bad ERR Port 445 unreachable (timeout 2000 ms)'
$WantLog = 'DEBUG status a|DEBUG sccm a|DEBUG status b|DEBUG sccm b|DEBUG status c|DEBUG sccm c|DEBUG status bad'
$ParallelChecks = 4
$Par = Invoke-FakeChecks
Assert-That ($Par.Ms -lt 3000) '4 servers x 1 s checked at once' "$($Par.Ms) ms"
Assert-That ($Par.Out -eq $WantOut) 'results and errors per server, in the order the main loop asks' $Par.Out
Assert-That ($Par.Log -eq $WantLog) 'log lines written per server, in the main loop order' $Par.Log
Assert-That ($WmiFailures['a'].Hung -and $WmiFailures['c'].Hung -and -not $WmiFailures.ContainsKey('bad')) 'failure caches of the workers merged back'
$ParallelChecks = 1
$Seq = Invoke-FakeChecks
Assert-That ($Seq.Out -eq $WantOut -and $Seq.Log -eq $WantLog -and $Seq.Ms -ge 4000) 'ParallelChecks 1: same results, one server at a time' "$($Seq.Ms) ms | $($Seq.Out) | $($Seq.Log)"

# The real check functions and settings in a worker (a missing one fails here)
. ([scriptblock]::Create((Get-AssignmentText 'CheckFunctions')))
. ([scriptblock]::Create((Get-AssignmentText 'CheckVariables')))
. ([scriptblock]::Create((Get-FunctionText $CheckFunctions)))
foreach ($V in 'WinRmOptions', 'WmiOptions', 'HklmHive', 'SccmBusyStates', 'SccmEvalStates', 'LevelRank') { . ([scriptblock]::Create((Get-AssignmentText $V))) }
$FileMinRank = 0
$ParallelChecks = 2
$Steps = @{}
foreach ($N in 'no-such-host-1.invalid', 'no-such-host-2.invalid') { $Steps[$N] = @(@{ Name = 'Status'; Command = 'Get-ServerStatus'; Params = @{ ComputerName = $N } }) }
$Logged.Clear()
Start-ServerChecks $Steps
$Real = foreach ($N in $Steps.Keys) { try { $null = Get-ServerCheck $N 'Status'; 'no error' } catch { $_.Exception.Message } }
$UsedPool = @($Logged | Where-Object { $_ -like '*in parallel*' }).Count -eq 1
Stop-ServerChecks
Assert-That ($UsedPool -and @($Real | Where-Object { $_ -like 'Port 445 unreachable*' }).Count -eq 2) 'real Get-ServerStatus runs in a worker (all functions and settings there)' (($Real -join ' | ') + ' | ' + ($Logged -join ' | '))

Write-Host '=== Update-ExpectedBuilds: SiteServer from the settings file'
$UebDir = New-TestDir 'ueb'
Copy-Item -LiteralPath (Join-Path (Split-Path $ScriptUnderTest) 'Update-ExpectedBuilds.ps1') -Destination $UebDir
$Ueb = Join-Path $UebDir 'Update-ExpectedBuilds.ps1'
$Out = (& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $Ueb -NoWrite -OutputPath (Join-Path $UebDir 'x.csv') 2>&1 | Out-String); $Code = $LASTEXITCODE
Assert-That ($Code -eq 2 -and $Out -match 'no SCCM site server') 'no -SiteServer and no settings file: exit 2, says what to add' "exit $Code"
"@{ SiteServer = 'no-such-host.invalid' }" | Set-Content -LiteralPath (Join-Path $UebDir 'Staged-Reboot.settings.psd1') -Encoding Ascii
$Out = (& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $Ueb -NoWrite -OutputPath (Join-Path $UebDir 'x.csv') 2>&1 | Out-String); $Code = $LASTEXITCODE
Assert-That ($Out -match 'from the settings file: no-such-host\.invalid' -and $Code -eq 2) 'SiteServer from the settings file is used' "exit $Code"
$Out = (& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $Ueb -SiteServer 'other-host.invalid' -NoWrite -OutputPath (Join-Path $UebDir 'x.csv') 2>&1 | Out-String)
Assert-That ($Out -notmatch 'from the settings file') '-SiteServer wins over the settings file'
"@{ SiteServer = 'no-such-host.invalid'; ExpectedBuildsPath = 'D:\builds\eb.csv' }" | Set-Content -LiteralPath (Join-Path $UebDir 'Staged-Reboot.settings.psd1') -Encoding Ascii
$Out = (& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $Ueb -NoWrite 2>&1 | Out-String)
Assert-That ($Out -match 'Output file from the settings file: D:\\builds\\eb\.csv') 'ExpectedBuildsPath from the settings file is the output file'
$Out = (& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $Ueb -NoWrite -OutputPath (Join-Path $UebDir 'x.csv') 2>&1 | Out-String)
Assert-That ($Out -notmatch 'Output file from the settings file') '-OutputPath wins over the settings file'
"@{ SiteServer = 'no-such-host.invalid' }" | Set-Content -LiteralPath (Join-Path $UebDir 'Staged-Reboot.settings.psd1') -Encoding Ascii
$Out = (& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $Ueb -NoWrite 2>&1 | Out-String)
$NextTo = [regex]::Escape((Join-Path $UebDir 'expected_builds.csv'))
Assert-That ($Out -match "Output file: $NextTo \(next to the script, where Staged-Reboot\.ps1 reads it\)" -and $Out -notmatch 'stage-reboot') 'no -OutputPath, none in the settings file: expected_builds.csv next to the script (1.11.1)' $Out

Write-Host '=== Update-ExpectedBuilds: a new build not confirmed yet keeps the old line'
& {
    . $Ueb
    $Prev = @(
        [pscustomobject]@{ os = 'Windows 11 24H2'; build = '26100.30000'; kb = ''; released = ''; files = '' }
        [pscustomobject]@{ os = 'Windows Server 2016'; build = '10.0.14393.8600'; kb = 'KB5140001'; released = '2026-11-11'; files = '\\s\a.cab' }
    )
    $K = Get-KeptRow -Rows $Prev -Os 'Windows Server 2016' -Build 14393 -Kb 'KB5143581'
    Assert-That ($K -and $K.Row.build -eq '14393.8600' -and $K.Row.kb -eq 'KB5140001' -and $K.Row.files -eq '\\s\a.cab' -and -not $K.SameKb) 'old line kept as it is (build without 10.0., KB, files), not the new KB' "$($K.Row.build) $($K.Row.kb) $($K.SameKb)"
    $K = Get-KeptRow -Rows $Prev -Os 'Windows Server 2016' -Build 14393 -Kb 'KB5140001'
    Assert-That ($K.SameKb) 'line already for that KB: confirmed by an earlier run'
    Assert-That ($null -eq (Get-KeptRow -Rows $Prev -Os 'Windows Server 2022' -Build 20348 -Kb 'KB1')) 'no line for that version: nothing kept'
    Assert-That ($null -eq (Get-KeptRow -Rows $Prev -Os 'Windows Server 2025' -Build 26100 -Kb 'KB1')) 'a client line with the same build is never used for a server version'
    Assert-That ($null -eq (Get-KeptRow -Rows @() -Os 'Windows Server 2016' -Build 14393 -Kb 'KB1')) 'no current file: nothing kept'
}

# The whole script with SCCM and the servers faked: 2016 and 2022 have a new
# update no server has yet; 2019 is confirmed by a server.
$UebFake = Join-Path $UebDir 'ueb-fake.ps1'
$Stub = @'
function Invoke-Wql { param($Ns, $Query)
    if ($Query -match 'SMS_UpdateComplianceStatus') {
        if ($Query -match 'CI_ID = 19 ' -and $env:T_UEB -ne 'none') { return @([pscustomobject]@{ Name = 'srv19' }) }
        return @()
    }
    $D = '20261210000000.000000+000'
    return @(
        [pscustomobject]@{ CI_ID = 16; ArticleID = '5143581'; LocalizedDisplayName = '2026-12 Cumulative Update for Windows Server 2016 for x64-based Systems (KB5143581)'; DatePosted = $D; IsDeployed = $true; IsExpired = $false }
        [pscustomobject]@{ CI_ID = 19; ArticleID = '5143582'; LocalizedDisplayName = '2026-12 Cumulative Update for Windows Server 2019 for x64-based Systems (KB5143582)'; DatePosted = $D; IsDeployed = $true; IsExpired = $false }
        [pscustomobject]@{ CI_ID = 22; ArticleID = '5143584'; LocalizedDisplayName = '2026-12 Cumulative Update for Microsoft server operating system version 21H2 for x64-based Systems (KB5143584)'; DatePosted = $D; IsDeployed = $true; IsExpired = $false }
        if ($env:T_UEB_W11) {
            # Server 2025 and Windows 11 24H2 share build 26100: each must get its own update
            [pscustomobject]@{ CI_ID = 25; ArticleID = '5143580'; LocalizedDisplayName = '2026-12 Cumulative Update for Microsoft server operating system version 24H2 for x64-based Systems (KB5143580) (26100.34034)'; DatePosted = $D; IsDeployed = $true; IsExpired = $false }
            [pscustomobject]@{ CI_ID = 26; ArticleID = '5143590'; LocalizedDisplayName = '2026-12 Cumulative Update for Windows 11 Version 24H2 for x64-based Systems (KB5143590) (26100.31000)'; DatePosted = $D; IsDeployed = $true; IsExpired = $false }
            [pscustomobject]@{ CI_ID = 27; ArticleID = '5143591'; LocalizedDisplayName = '2026-12 Cumulative Update for Windows 11 Version 24H2 for arm64-based Systems (KB5143591) (26100.31001)'; DatePosted = '20261211000000.000000+000'; IsDeployed = $true; IsExpired = $false }
            [pscustomobject]@{ CI_ID = 28; ArticleID = '5143592'; LocalizedDisplayName = '2026-12 Hotpatch Cumulative Update for Windows 11 Version 24H2 for x64-based Systems (KB5143592) (26100.31002)'; DatePosted = '20261211000000.000000+000'; IsDeployed = $true; IsExpired = $false }
        }
    )
}
function Get-UpdateFiles { param($Namespace, $CiId) $P = [Environment]::GetEnvironmentVariable("T_UEB_CAB$CiId"); [pscustomobject]@{ Paths = @(if ($P) { $P }); Notes = @('test') } }
function Test-Smb { param($Name) $true }
function Get-RemoteBuild { param($Name) [pscustomobject]@{ Build = 17763; Ubr = 9625 } }
'@
$UebText = [IO.File]::ReadAllText($Ueb)
$Marker  = "if (`$MyInvocation.InvocationName -eq '.') { return }"
Assert-That ($UebText.Contains($Marker)) 'Update-ExpectedBuilds has the dot-source stop line the fake inserts after'
[IO.File]::WriteAllText($UebFake, $UebText.Replace($Marker, $Marker + "`r`n" + $Stub), (New-Object Text.ASCIIEncoding))
Remove-Item -LiteralPath (Join-Path $UebDir 'Staged-Reboot.settings.psd1') -Force
function Invoke-Ueb { param([string]$Csv, [string]$Mode = '')
    $env:T_UEB = $Mode
    try { $Out = (& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $UebFake -SiteServer 'sccm.invalid' -SiteCode 'TST' -OutputPath $Csv 2>&1 | Out-String) }
    finally { $env:T_UEB = '' }
    return [pscustomobject]@{ Out = $Out; Code = $LASTEXITCODE }
}
$PrevText = "os,build,kb,released,files`r`nWindows Server 2016,14393.8600,KB5140001,2026-11-11,""\\s\a.cab""`r`nWindows Server 2019,17763.9500,KB5140002,2026-11-11,""""`r`nWindows 11 24H2,26100.30000,,,""""`r`n"
$Csv = Join-Path $UebDir 'eb.csv'
[IO.File]::WriteAllText($Csv, $PrevText)
$R = Invoke-Ueb $Csv
$New = @(Import-Csv -LiteralPath $Csv)
$L16 = $New | Where-Object { $_.os -eq 'Windows Server 2016' }
$L19 = $New | Where-Object { $_.os -eq 'Windows Server 2019' }
Assert-That ($R.Code -eq 3) 'not confirmed / missing: exit 3' "exit $($R.Code)"
Assert-That ($L16 -and $L16.build -eq '14393.8600' -and $L16.kb -eq 'KB5140001' -and $L16.files -eq '\\s\a.cab') '2016: no server has the new update - last month''s line kept as it was' "$($L16.build) $($L16.kb) $($L16.files)"
Assert-That ($L19 -and $L19.build -eq '17763.9625' -and $L19.kb -eq 'KB5143582') '2019: confirmed by a server - new build written' "$($L19.build) $($L19.kb)"
Assert-That (-not ($New | Where-Object { $_.os -eq 'Windows Server 2022' })) '2022: no line in the old file - left out'
Assert-That (($New | Where-Object { $_.os -eq 'Windows 11 24H2' }).build -eq '26100.30000') 'client line still kept'
Assert-That ($R.Out -match 'NOT CONFIRMED YET: Windows Server 2016 \(still 14393\.8600 KB5140001 - run again once a server has KB5143581\)' -and $R.Out -match 'MISSING: Windows Server 2022' -and $R.Out -match '1 of them kept from the previous file') 'console names the kept and the missing version' $R.Out
Assert-That ((Get-Content -LiteralPath "$Csv.bak" -Raw) -eq $PrevText) 'previous file saved as .bak'

# The line is already for the newest update (an earlier run confirmed it): not "not confirmed"
[IO.File]::WriteAllText($Csv, $PrevText.Replace('KB5140001', 'KB5143581'))
$R = Invoke-Ueb $Csv
Assert-That ($R.Out -notmatch 'NOT CONFIRMED YET' -and $R.Out -match 'confirmed by an earlier run' -and $R.Out -match 'MISSING: Windows Server 2022' -and $R.Code -eq 3) 'line already for the new KB: kept as confirmed (only 2022 missing)' $R.Out

# Nothing confirmed by this run (only old lines): file not changed, exit 1
[IO.File]::WriteAllText($Csv, $PrevText)
$R = Invoke-Ueb $Csv 'none'
Assert-That ($R.Code -eq 1 -and [IO.File]::ReadAllText($Csv) -eq $PrevText) 'nothing confirmed, only old lines: file unchanged, exit 1' "exit $($R.Code)"

Write-Host '=== Update-ExpectedBuilds: Windows 11 lines from SCCM (1.11.0)'
& {
    . $Ueb
    Assert-That ((Get-TitleOs '2026-12 Cumulative Update for Windows 11 Version 24H2 for x64-based Systems (KB5143590) (26100.31000)').Os -eq 'Windows 11 24H2') 'Windows 11 24H2 title: the client version'
    Assert-That ((Get-TitleOs '2026-12 Cumulative Update for Microsoft server operating system version 24H2 for x64-based Systems (KB5143580) (26100.34034)').Os -eq 'Windows Server 2025') 'server 24H2 title: Server 2025, not Windows 11'
    Assert-That ((Get-TitleOs '2026-12 Cumulative Update for Windows 11, version 25H2 for x64-based Systems (KB1)').Os -eq 'Windows 11 25H2' -and (Get-TitleOs 'Cumulative Update for Windows 11 Version 23H2 for x64-based Systems (KB1)').Os -eq 'Windows 11 23H2') 'Windows 11 23H2 and 25H2 titles'
    Assert-That ($null -eq (Get-TitleOs '2026-12 Cumulative Update for Windows 11 Version 24H2 for arm64-based Systems (KB1)')) 'ARM64 update: skipped'
    Assert-That ($null -eq (Get-TitleOs '2026-12 Hotpatch Cumulative Update for Windows 11 Version 24H2 for x64-based Systems (KB1)')) 'Hotpatch update: skipped'
    $Prev = @(
        [pscustomobject]@{ os = 'Windows Server 2025'; build = '26100.33000'; kb = 'KB5140005'; released = ''; files = '' }
        [pscustomobject]@{ os = 'Windows 11 24H2'; build = '26100.30000'; kb = ''; released = ''; files = '' }
    )
    $K = Get-KeptRow -Rows $Prev -Os 'Windows 11 24H2' -Build 26100 -Kb 'KB1'
    Assert-That ($K -and $K.Row.build -eq '26100.30000' -and $K.Row.os -eq 'Windows 11 24H2') 'a Windows 11 version keeps the client line, never the Server 2025 one' "$($K.Row.os) $($K.Row.build)"
}
$env:T_UEB_W11 = '1'
try { [IO.File]::WriteAllText($Csv, $PrevText); $R = Invoke-Ueb $Csv } finally { $env:T_UEB_W11 = '' }
$New = @(Import-Csv -LiteralPath $Csv)
$W11 = @($New | Where-Object { $_.os -eq 'Windows 11 24H2' })
$S25 = @($New | Where-Object { $_.os -eq 'Windows Server 2025' })
Assert-That ($W11.Count -eq 1 -and $W11[0].build -eq '26100.31000' -and $W11[0].kb -eq 'KB5143590') 'Windows 11 24H2 line written from SCCM (x64 update), the hand-written line replaced' (($W11 | ForEach-Object { "$($_.build) $($_.kb)" }) -join '; ')
Assert-That ($S25.Count -eq 1 -and $S25[0].build -eq '26100.34034' -and $S25[0].kb -eq 'KB5143580') 'Server 2025 line from its own update' (($S25 | ForEach-Object { "$($_.build) $($_.kb)" }) -join '; ')
Assert-That ($R.Out -notmatch 'client line kept from the current file') 'the replaced client line is not kept as well' $R.Out

Write-Host '=== Update-ExpectedBuilds: build from the update file (real .cab files, makecab + expand)'
& {
    . $Ueb
    $Base = Join-Path (New-TestDir 'uebcab') 'Windows Updates'   # a space, like the real package share
    $null = New-Item -ItemType Directory -Path $Base -Force
    function New-Mum { param([string]$Dir, [string]$Name, [string]$Version)
        $null = New-Item -ItemType Directory -Path $Dir -Force
        $Text = "<?xml version=""1.0"" encoding=""utf-8"" standalone=""yes""?>`r`n<assembly xmlns=""urn:schemas-microsoft-com:asm.v3"" manifestVersion=""1.0"" copyright=""test""><assemblyIdentity name=""$Name"" version=""$Version"" processorArchitecture=""amd64"" language=""neutral"" buildType=""release"" publicKeyToken=""31bf3856ad364e35"" /><package identifier=""KB"" releaseType=""Security Update"" /></assembly>"
        [IO.File]::WriteAllText((Join-Path $Dir 'update.mum'), $Text, (New-Object Text.UTF8Encoding $true))
        return (Join-Path $Dir 'update.mum')
    }
    function New-TestCab { param([string]$Out, [string[]]$Files)
        $null = New-Item -ItemType Directory -Path (Split-Path $Out) -Force
        $Ddf = Join-Path (Split-Path $Out) ('make-' + [guid]::NewGuid().ToString('N').Substring(0, 6) + '.ddf')
        $Lines = @('.OPTION EXPLICIT', ".Set CabinetNameTemplate=""$(Split-Path $Out -Leaf)""", ".Set DiskDirectoryTemplate=""$(Split-Path $Out)""",
                   '.Set Cabinet=on', '.Set Compress=on', '.Set MaxDiskSize=0', '.Set RptFileName=nul', '.Set InfFileName=nul') + @($Files | ForEach-Object { """$_""" })
        [IO.File]::WriteAllLines($Ddf, [string[]]$Lines, (New-Object Text.ASCIIEncoding))
        $null = & makecab.exe /F $Ddf 2>&1
        Remove-Item -LiteralPath $Ddf -Force
        return $Out
    }
    $Src = Join-Path $Base 'src'
    $Cat = Join-Path $Src 'update.cat'; $null = New-Item -ItemType Directory -Path $Src -Force; [IO.File]::WriteAllText($Cat, 'x')
    $Toc = Join-Path $Src 'toc.xml'; [IO.File]::WriteAllText($Toc, '<toc/>')
    # 2016: a plain cumulative update - update.mum at the top
    $Dir16 = Join-Path $Base '52cee759'; $null = New-Item -ItemType Directory -Path $Dir16
    $Cab16 = New-TestCab (Join-Path $Dir16 'windows10.0-kb5143581-x64.cab') @((New-Mum (Join-Path $Src 'm16') 'Package_for_RollupFix' '14393.9784.1.1'), $Cat)
    # 2022: combined - Multiple_Packages at the top, the KB .cab and the SSU .cab inside
    $Inner = New-TestCab (Join-Path (Join-Path $Src 'inner') 'Windows10.0-KB5143584-x64.cab') @((New-Mum (Join-Path $Src 'm22') 'Package_for_RollupFix' '20348.4529.1.13'), $Cat)
    $Ssu   = New-TestCab (Join-Path (Join-Path $Src 'inner') 'SSU-20348.6004-x64.cab') @((New-Mum (Join-Path $Src 'mssu') 'Package_for_ServicingStack_6004' '20348.6004.1.1'), $Cat)
    $Dir22 = Join-Path $Base '9467ca43'; $null = New-Item -ItemType Directory -Path $Dir22
    $Cab22 = New-TestCab (Join-Path $Dir22 'windows10.0-kb5143584-x64.cab') @((New-Mum (Join-Path $Src 'mmulti') 'Multiple_Packages' '0.0.0.0'), $Toc, $Cat, $Ssu, $Inner)
    # .msu: no update.mum at the top, the KB .cab next to WSUSSCAN.cab
    $Wsus  = New-TestCab (Join-Path (Join-Path $Src 'inner') 'WSUSSCAN.cab') @($Cat)
    $Msu   = New-TestCab (Join-Path $Dir22 'windows10.0-kb5143584-x64.msu') @($Inner, $Wsus)
    Assert-That ((Test-Path -LiteralPath $Cab16) -and (Test-Path -LiteralPath $Cab22) -and (Test-Path -LiteralPath $Msu)) 'test .cab files made' "$Cab16 | $Cab22 | $Msu"

    $Names = @(Get-CabFileNames $Cab22)
    Assert-That ($Names.Count -eq 5 -and $Names -contains 'Windows10.0-KB5143584-x64.cab' -and $Names -contains 'SSU-20348.6004-x64.cab') 'file names inside a .cab (path with a space)' ($Names -join ', ')
    $TmpBefore = @(Get-ChildItem -LiteralPath ([IO.Path]::GetTempPath()) -Directory -Filter 'ueb-*').Count

    $R = Get-PackageBuild -Path $Cab16 -Kb 'KB5143581' -Build 14393
    Assert-That ($R.Ubr -eq 9784 -and $R.Note -match '14393\.9784\.1\.1') 'plain update: UBR from Package_for_RollupFix in update.mum' "$($R.Ubr) $($R.Note)"
    $R = Get-PackageBuild -Path $Cab22 -Kb 'KB5143584' -Build 20348
    Assert-That ($R.Ubr -eq 4529 -and $R.Note -match 'in Windows10\.0-KB5143584-x64\.cab') 'combined update: UBR from the inner KB .cab, not the servicing stack (6004)' "$($R.Ubr) $($R.Note)"
    $R = Get-PackageBuild -Path $Msu -Kb 'KB5143584' -Build 20348
    Assert-That ($R.Ubr -eq 4529) '.msu: UBR from the KB .cab inside it' "$($R.Ubr) $($R.Note)"
    $R = Get-PackageBuild -Path $Cab16 -Kb 'KB5143581' -Build 20348
    Assert-That ($R.Ubr -eq 0 -and $R.Note -match 'is not build 20348') 'package of another Windows build: not used' "$($R.Ubr) $($R.Note)"
    $R = Get-PackageBuild -Path $Cab22 -Kb 'KB5999999' -Build 20348
    Assert-That ($R.Ubr -eq 0 -and $R.Note -match 'Multiple_Packages' -and $R.Note -match 'no KB5999999 \.cab inside') 'combined update without a .cab of that KB: says so' "$($R.Note)"
    $R = Get-PackageBuild -Path $Cat -Kb 'KB5143581' -Build 14393
    Assert-That ($R.Ubr -eq 0 -and $R.Note -match 'no update\.mum') 'not a .cab: 0, no error' "$($R.Note)"
    $R = Get-PackageBuild -Path (Join-Path $Base 'missing.cab') -Kb 'KB5143581' -Build 14393
    Assert-That ($R.Ubr -eq 0) 'missing file: 0, no error' "$($R.Note)"
    $TmpAfter = @(Get-ChildItem -LiteralPath ([IO.Path]::GetTempPath()) -Directory -Filter 'ueb-*').Count
    Assert-That ($TmpAfter -eq $TmpBefore) 'temp folders removed' "$TmpBefore before, $TmpAfter after"

    $P2025 = @('\\s\u\d\Windows11.0-KB5043080-x64.msu', '\\s\u\d\SSU-26100.34029-x64-express.cab', '\\s\u\d\Windows11.0-KB5134644-x64-baseless.cab',
               '\\s\u\d\Windows11.0-KB5143580-x64.msu', '\\s\u\d\AA63_Microsoft-Windows-FodMetadataServicing-Server-Metadata-Package.cab', '\\s\u\d\Windows11.0-KB5143580-x64.cab')
    $Sel = @(Select-BuildFiles -Paths $P2025 -Kb 'KB5143580')
    Assert-That ($Sel.Count -eq 2 -and $Sel[0] -like '*KB5143580-x64.cab' -and $Sel[1] -like '*KB5143580-x64.msu') 'files read for the build: the KB .cab, then its .msu; never checkpoint, SSU or metadata' ($Sel -join ', ')
    Assert-That (@(Select-BuildFiles -Paths @('\\s\windows10.0-kb51435810-x64.cab') -Kb 'KB5143581').Count -eq 0) 'a longer KB number is not a match'
    $script:UebCab16 = $Cab16; $script:UebCab22 = $Cab22
}

# The whole script: 2016 and 2022 from their files, on the day no server has them
$env:T_UEB_CAB16 = $script:UebCab16; $env:T_UEB_CAB22 = $script:UebCab22
try {
    [IO.File]::WriteAllText($Csv, $PrevText)
    $R = Invoke-Ueb $Csv
} finally { $env:T_UEB_CAB16 = ''; $env:T_UEB_CAB22 = '' }
$New = @(Import-Csv -LiteralPath $Csv)
$L16 = $New | Where-Object { $_.os -eq 'Windows Server 2016' }
$L22 = $New | Where-Object { $_.os -eq 'Windows Server 2022' }
Assert-That ($R.Code -eq 0 -and $R.Out -notmatch 'NOT CONFIRMED|MISSING') 'every version confirmed: exit 0' "exit $($R.Code)"
Assert-That ($L16.build -eq '14393.9784' -and $L16.kb -eq 'KB5143581' -and $L22.build -eq '20348.4529' -and $L22.kb -eq 'KB5143584') 'new builds read from the update files, no server needed' "$($L16.build) $($L16.kb) / $($L22.build) $($L22.kb)"
Assert-That ($R.Out -match 'build from the update file: Package_for_RollupFix 20348\.4529\.1\.13 in Windows10\.0-KB5143584-x64\.cab' -and $R.Out -match 'combined update - unpacking') 'console says where the build came from' $R.Out

Write-Host '=== SQL fail back (the AG goes back to its original primary)'
& {
    . ([scriptblock]::Create((Get-FunctionText 'Add-FailBack', 'Move-AgToHome', 'Invoke-AgFailover', 'Get-AgHealthForRow', 'Get-AgHealth')))
    function Resolve-SqlInstance { param($Name) "$Name.corp.example".ToLowerInvariant() }
    function Write-AgDiagnostics { }
    $PollIntervalSeconds = 0; $SqlSyncTimeoutMinutes = 1
    $script:FailBacks = [ordered]@{}
    $Home1 = [pscustomobject]@{ SqlInstance = 'sql-01.corp.example' }
    Add-FailBack -AgName 'AG1' -Server 'sql-01.corp.example' -St $Home1 -Replica 'SQL-01' -MovedTo 'sql-02.corp.example'
    Add-FailBack -AgName 'AG1' -Server 'sql-02.corp.example' -St ([pscustomobject]@{ SqlInstance = 'sql-02.corp.example' }) -Replica 'SQL-02' -MovedTo 'sql-01.corp.example'
    Assert-That ($script:FailBacks.Count -eq 1 -and $script:FailBacks['AG1'].Instance -eq 'sql-01.corp.example') 'an AG moved twice still goes back to where it was before the run'

    # Fake SQL: the AG is on sql-02 now; sql-01 is a healthy synchronous secondary
    $script:Fake = @{ Role = 'SECONDARY'; Health = 'HEALTHY'; Mode = 'SYNCHRONOUS_COMMIT'; Ready = 3 }
    $script:Calls = New-Object System.Collections.Generic.List[string]
    function Invoke-SqlQuery { param($Name, $Instance, $Query, $Parameters, $TimeoutSeconds, [switch]$NonQuery)
        $script:Calls.Add("$Name@$Instance")
        switch ($Name) {
            'local-ags'      { [pscustomobject]@{ ag_name = 'AG1'; local_replica = 'SQL-01'; local_role = $script:Fake.Role; primary_replica = 'SQL-02' } }
            'ag-health'      { [pscustomobject]@{ ag_health = $script:Fake.Health } }
            'ag-replicas'    { [pscustomobject]@{ replica_server_name = 'SQL-01'; availability_mode_desc = $script:Fake.Mode; synchronization_health_desc = 'HEALTHY'; connected_state_desc = 'CONNECTED' } }
            'failover-ready' { [pscustomobject]@{ total = 3; ready = $script:Fake.Ready } }
            'ag-failover'    { $script:Fake.Role = 'PRIMARY' }
            'local-role'     { [pscustomobject]@{ role_desc = $script:Fake.Role } }
        }
    }
    $Fb = $script:FailBacks['AG1']
    $R = Move-AgToHome -Fb $Fb
    Assert-That ($R -match '^failed back from sql-02.*PRIMARY again' -and $script:Calls -contains 'ag-failover@sql-01.corp.example') 'healthy: ALTER ... FAILOVER runs on the original primary' $R
    $script:Calls.Clear()
    Assert-That ((Move-AgToHome -Fb $Fb) -eq 'already PRIMARY on its original node' -and $script:Calls -notcontains 'ag-failover@sql-01.corp.example') 'already primary there: nothing done'
    foreach ($Case in @(@{ K = 'Mode'; V = 'ASYNCHRONOUS_COMMIT'; Want = 'mode ASYNCHRONOUS_COMMIT' }, @{ K = 'Ready'; V = 2; Want = 'failover-ready databases 2/3' }, @{ K = 'Health'; V = 'NOT_HEALTHY'; Want = 'NOT_HEALTHY \(not HEALTHY\)' })) {
        $script:Fake = @{ Role = 'SECONDARY'; Health = 'HEALTHY'; Mode = 'SYNCHRONOUS_COMMIT'; Ready = 3 }
        $script:Fake[$Case.K] = $Case.V
        $script:Calls.Clear()
        $E = try { Move-AgToHome -Fb $Fb; 'no throw' } catch { $_.Exception.Message }
        Assert-That ($E -match $Case.Want -and $script:Calls -notcontains 'ag-failover@sql-01.corp.example') "not safe ($($Case.Want -replace '\\', '')): no failover, says why" $E
    }
}
Write-Host '=== Power cycle (VMware): helpers'
. ([scriptblock]::Create((Get-FunctionText 'Split-NameList', 'Resolve-PowerCycleList', 'Get-PowerCycleProblem', 'Get-ShortName')))
$L = @(Split-NameList @('web-01,web-02', ' sql-01 ', 'WEB-01', ''))
Assert-That (($L -join '|') -eq 'web-01|web-02|sql-01') 'Split-NameList: comma lists split, trimmed, duplicates (any case) and empties dropped' ($L -join '|')
$P = Resolve-PowerCycleList -Requested @('WEB-01.corp.example', 'nope') -All $false -CsvServers @('web-01', 'web-02')
Assert-That ((@($P.Servers) -join '|') -eq 'web-01' -and (@($P.Unknown) -join '|') -eq 'nope') 'Resolve-PowerCycleList: FQDN in other case matches the CSV short name; unknown names listed as typed' "servers $(@($P.Servers) -join '|'), unknown $(@($P.Unknown) -join '|')"
$P = Resolve-PowerCycleList -Requested @() -All $true -CsvServers @('web-01', 'web-02.corp.example')
Assert-That ((@($P.Servers) -join '|') -eq 'web-01|web-02.corp.example' -and @($P.Unknown).Count -eq 0) 'Resolve-PowerCycleList -All: every CSV server, as written in the CSV' (@($P.Servers) -join '|')
$P = Resolve-PowerCycleList -Requested @() -All $false -CsvServers @('web-01')
Assert-That (@($P.Servers).Count -eq 0 -and @($P.Unknown).Count -eq 0) 'Resolve-PowerCycleList: nothing asked, nothing picked'
$Ok = [pscustomobject]@{ Count = 1; Name = 'web-01'; PowerState = 'PoweredOn'; ToolsRunning = $true }
Assert-That ((Get-PowerCycleProblem $Ok) -eq '') 'Get-PowerCycleProblem: one VM, on, Tools running = no problem'
Assert-That ((Get-PowerCycleProblem ([pscustomobject]@{ Count = 0; Name = ''; PowerState = ''; ToolsRunning = $false })) -eq 'VM not found in vCenter') 'Get-PowerCycleProblem: not found'
Assert-That ((Get-PowerCycleProblem ([pscustomobject]@{ Count = 2; Name = 'web-01'; PowerState = 'PoweredOn'; ToolsRunning = $true })) -eq 'more than one VM matches (2)') 'Get-PowerCycleProblem: ambiguous'
Assert-That ((Get-PowerCycleProblem ([pscustomobject]@{ Count = 1; Name = 'web-01'; PowerState = 'PoweredOff'; ToolsRunning = $false })) -eq 'VM is PoweredOff') 'Get-PowerCycleProblem: not powered on'
Assert-That ((Get-PowerCycleProblem ([pscustomobject]@{ Count = 1; Name = 'web-01'; PowerState = 'PoweredOn'; ToolsRunning = $false })) -eq 'VMware Tools not running (a guest shutdown needs it)') 'Get-PowerCycleProblem: Tools not running'
Write-Host '=== Power cycle (VMware): BitLocker status (2.25.0)'
. ([scriptblock]::Create((Get-FunctionText 'ConvertTo-BitLockerText', 'Get-BitLockerStatus', 'Get-InnermostMessage')))
$Vol = { param($D, $P) [pscustomobject]@{ Drive = $D; Protection = $P } }
$Bl  = { param([bool]$Installed, [object[]]$Volumes) [pscustomobject]@{ Installed = $Installed; Volumes = $Volumes } }
foreach ($Case in @(
    @{ Info = (& $Bl $false @()); Want = 'Off (not installed)'; Name = 'BitLocker not installed' }
    @{ Info = (& $Bl $true @()); Want = 'Off'; Name = 'no volumes' }
    @{ Info = (& $Bl $true @((& $Vol 'C:' 0), (& $Vol 'D:' 0))); Want = 'Off'; Name = 'no volume protected' }
    @{ Info = (& $Bl $true @((& $Vol 'C:' 1), (& $Vol 'D:' 0))); Want = 'On (C:)'; Name = 'C: protected' }
    @{ Info = (& $Bl $true @((& $Vol 'C:' 1), (& $Vol 'D:' 2))); Want = 'On (C:); unknown: D:'; Name = 'one protected, one unknown (locked)' }
    @{ Info = (& $Bl $true @((& $Vol 'D:' 2))); Want = 'Unknown (D:)'; Name = 'only an unknown volume' }
    @{ Info = (& $Bl $true @((& $Vol '' 1))); Want = 'On (no letter)'; Name = 'protected volume without a drive letter' })) {
    $Got = ConvertTo-BitLockerText $Case.Info
    Assert-That ($Got -eq $Case.Want) "ConvertTo-BitLockerText: $($Case.Name) = $($Case.Want)" $Got
}
function Get-BitLockerInfo { param([string]$Server) throw 'WinRM: Access is denied.; WMI (DCOM): The RPC server is unavailable.' }
$Got = try { Get-BitLockerStatus -Server 'web-01' } catch { "threw: $($_.Exception.Message)" }
Assert-That ($Got -eq 'Unknown: WinRM: Access is denied.; WMI (DCOM): The RPC server is unavailable.') 'Get-BitLockerStatus: read failed = Unknown with the reason, never throws' $Got
Write-Host '=== Hardware: VM or physical (2.26.0)'
. ([scriptblock]::Create((Get-FunctionText 'ConvertTo-HardwareInfo')))
foreach ($Case in @(
    @{ Maker = 'VMware, Inc.'; Model = 'VMware20,1'; Kind = 'VM'; Text = 'VM (VMware, Inc. VMware20,1)' }
    @{ Maker = 'Microsoft Corporation'; Model = 'Virtual Machine'; Kind = 'VM'; Text = 'VM (Microsoft Corporation Virtual Machine)' }
    @{ Maker = 'QEMU'; Model = 'Standard PC (Q35 + ICH9, 2009)'; Kind = 'VM'; Text = 'VM (QEMU Standard PC (Q35 + ICH9, 2009))' }
    @{ Maker = 'Red Hat'; Model = 'KVM'; Kind = 'VM'; Text = 'VM (Red Hat KVM)' }
    @{ Maker = 'Xen'; Model = 'HVM domU'; Kind = 'VM'; Text = 'VM (Xen HVM domU)' }
    @{ Maker = 'Nutanix'; Model = 'AHV'; Kind = 'VM'; Text = 'VM (Nutanix AHV)' }
    @{ Maker = 'Amazon EC2'; Model = 'm5.large'; Kind = 'VM'; Text = 'VM (Amazon EC2 m5.large)' }
    @{ Maker = 'HPE'; Model = 'ProLiant DL380 Gen10'; Kind = 'Physical'; Text = 'Physical (HPE ProLiant DL380 Gen10)' }
    @{ Maker = 'HPE'; Model = 'HPE ProLiant DL360 Gen11'; Kind = 'Physical'; Text = 'Physical (HPE ProLiant DL360 Gen11)' }
    @{ Maker = 'Dell Inc.'; Model = 'PowerEdge R740'; Kind = 'Physical'; Text = 'Physical (Dell Inc. PowerEdge R740)' }
    @{ Maker = 'Microsoft Corporation'; Model = 'Surface Pro 9'; Kind = 'Physical'; Text = 'Physical (Microsoft Corporation Surface Pro 9)' }
    @{ Maker = ''; Model = ''; Kind = 'Unknown'; Text = 'Unknown: no maker or model' }
    @{ Maker = ''; Model = ''; Error = 'The RPC server is unavailable.'; Kind = 'Unknown'; Text = 'Unknown: The RPC server is unavailable.' })) {
    $Got = ConvertTo-HardwareInfo -Maker $Case.Maker -Model $Case.Model -Reason "$($Case.Error)"
    Assert-That ($Got.Kind -eq $Case.Kind -and $Got.Text -eq $Case.Text) "ConvertTo-HardwareInfo: $($Case.Maker) / $($Case.Model) = $($Case.Text)" "$($Got.Kind) | $($Got.Text)"
}
. ([scriptblock]::Create((Get-FunctionText 'Get-RebootTimeout')))
$RebootTimeoutMinutes = 30; $PhysicalRebootTimeoutMinutes = 40
$Hw = { param($K) [pscustomobject]@{ HardwareKind = $K } }
Assert-That ((Get-RebootTimeout @{ a = (& $Hw 'VM'); b = (& $Hw 'VM') }) -eq 30) 'Get-RebootTimeout: only VMs = 30'
Assert-That ((Get-RebootTimeout @{ a = (& $Hw 'VM'); b = (& $Hw 'Physical') }) -eq 40) 'Get-RebootTimeout: one physical = 40'
Assert-That ((Get-RebootTimeout @{ a = (& $Hw 'Unknown') }) -eq 40) 'Get-RebootTimeout: unknown = 40'
Assert-That ((Get-RebootTimeout @{ a = (& $Hw '') }) -eq 40) 'Get-RebootTimeout: not read = 40'
$RebootTimeoutMinutes = 60
Assert-That ((Get-RebootTimeout @{ a = (& $Hw 'Physical') }) -eq 60) 'Get-RebootTimeout: never below the normal limit'
Write-Host '=== Pending reboot: only Windows Update counts (2.29.0)'
. ([scriptblock]::Create((Get-FunctionText 'Test-UpdateReboot', 'ConvertTo-RemoteState', 'Get-PendingRebootState')))
$Raw = [pscustomobject]@{ Name = 'Windows Server 2019 Datacenter'; Display = '1809'; Build = '17763'; Ubr = '9020'; PfroCount = 26; RebootPending = $false; RebootRequired = $false }
$S = ConvertTo-RemoteState -Raw $Raw -Source 'WinRM'
Assert-That ($S.Pending.NeedsReboot -eq $false -and $S.Pending.Reasons -eq 'PendingFileRenameOperations(26 entries)') 'WinRM/WMI: PendingFileRenameOperations alone = no reboot, still listed' "$($S.Pending.NeedsReboot) / $($S.Pending.Reasons)"
$Raw.RebootPending = $true
$S = ConvertTo-RemoteState -Raw $Raw -Source 'WinRM'
Assert-That ($S.Pending.NeedsReboot -eq $true -and $S.Pending.Reasons -eq 'PendingFileRenameOperations(26 entries), RebootPending') 'WinRM/WMI: CBS RebootPending = reboot' "$($S.Pending.NeedsReboot) / $($S.Pending.Reasons)"
$Raw.RebootPending = $false; $Raw.RebootRequired = $true
Assert-That ((ConvertTo-RemoteState -Raw $Raw -Source 'WMI').Pending.NeedsReboot -eq $true) 'WinRM/WMI: WU RebootRequired = reboot'
# Remote Registry: a fake HKLM with the keys given
function New-FakeHklm { param([string[]]$Keys, $Pfro)
    $H = [pscustomobject]@{ Keys = $Keys; Pfro = $Pfro }
    $H | Add-Member ScriptMethod OpenSubKey { param($P)
        if ($P -eq 'SYSTEM\CurrentControlSet\Control\Session Manager') { $K = [pscustomobject]@{ V = $this.Pfro }; $K | Add-Member ScriptMethod GetValue { param($N) $this.V }; $K | Add-Member ScriptMethod Close { }; return $K }
        if ($this.Keys -contains $P) { $K = [pscustomobject]@{}; $K | Add-Member ScriptMethod Close { }; return $K }
        return $null }
    return $H }
$CbsKey = 'SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending'
$S = Get-PendingRebootState -ComputerName 'web-01' -Hklm (New-FakeHklm @() @('\??\C:\a', '', '\??\C:\b'))
Assert-That ($S.NeedsReboot -eq $false -and $S.Reasons -eq 'PendingFileRenameOperations(2 entries)') 'Remote Registry: PendingFileRenameOperations alone = no reboot, still listed' "$($S.NeedsReboot) / $($S.Reasons)"
$S = Get-PendingRebootState -ComputerName 'web-01' -Hklm (New-FakeHklm @($CbsKey) @('\??\C:\a'))
Assert-That ($S.NeedsReboot -eq $true -and $S.Reasons -match 'RebootPending') 'Remote Registry: CBS RebootPending = reboot' "$($S.NeedsReboot) / $($S.Reasons)"
$S = Get-PendingRebootState -ComputerName 'web-01' -Hklm (New-FakeHklm @() $null)
Assert-That ($S.NeedsReboot -eq $false -and $S.Reasons -eq '') 'Remote Registry: nothing pending = no reboot' "$($S.NeedsReboot) / $($S.Reasons)"

Write-Host '=== Workstations: logged-on users (2.30.0)'
. ([scriptblock]::Create((Get-FunctionText 'Test-ClientOs', 'ConvertTo-LoggedOnInfo', 'Register-UserAliases')))
Assert-That ((Test-ClientOs 'Windows 10 Enterprise (24H2)') -eq $true) 'Windows 11 (calls itself Windows 10) is a workstation'
Assert-That ((Test-ClientOs 'Windows Server 2025 Standard (24H2)') -eq $false) 'a server is not a workstation'
Assert-That ((Test-ClientOs 'Unknown') -eq $false -and (Test-ClientOs '') -eq $false) 'unknown or empty OS name: treated as a server'
$I = ConvertTo-LoggedOnInfo -Users @()
Assert-That ($I.State -eq 'None' -and $I.Text -eq 'none') 'no explorer.exe: nobody logged on' "$($I.State) / $($I.Text)"
$I = ConvertTo-LoggedOnInfo -Users @('CORP\b', 'CORP\a', 'CORP\b', ' ')
Assert-That ($I.State -eq 'Users' -and $I.Text -eq 'CORP\a, CORP\b' -and @($I.Users).Count -eq 2) 'users sorted, each once' "$($I.State) / $($I.Text)"
$I = ConvertTo-LoggedOnInfo -Users @('CORP\a') -Reason 'WinRM: refused; WMI (DCOM): RPC server unavailable'
Assert-That ($I.State -eq 'Unknown' -and $I.Text -eq 'unknown: WinRM: refused; WMI (DCOM): RPC server unavailable') 'not readable: unknown with the reasons' "$($I.State) / $($I.Text)"
Register-UserAliases (ConvertTo-LoggedOnInfo -Users @('CORP\jdoe77'))
$Out = Protect-Text 'logged on: CORP\jdoe77 (jdoe77)'
Assert-That ($Out -notmatch 'jdoe77') 'logged-on user names are replaced in the debug log' $Out

Write-Host '=== Reboot wait: the status check says which step it is in'
. ([scriptblock]::Create((Get-FunctionText 'Get-ServerStatus', 'Get-RemoteBootTime', 'New-Stopwatch', 'Format-Time', 'Format-Uptime', 'Format-Flag', 'Get-InnermostMessage')))
$script:Steps = New-Object System.Collections.Generic.List[string]
function Write-Log { param([string]$Message, [string]$Level = 'INFO', [string]$Code = '', $Data = $null, $At = $null) }
function Test-TcpPort { param($ComputerName, $Port) $script:Steps.Add("tcp:$($Progress.Step)"); 1 }
function net { $script:Steps.Add("net:$($Progress.Step)"); $global:LASTEXITCODE = 0 }
function Open-RemoteSystemLog { param($ComputerName, $XPath) $script:Steps.Add("log:$($Progress.Step)"); throw 'RPC server unavailable' }
function Close-RemoteSystemLog { param($Log) }
function Get-ChildItem { $script:Steps.Add("dir:$($Progress.Step)"); [pscustomobject]@{ LastWriteTime = (Get-Date) } }
$P = [hashtable]::Synchronized(@{})
$S = Get-ServerStatus -ComputerName 'web-01' -DiagLevel 'TRACE' -BootOnly -Progress $P
Remove-Item Function:\Get-ChildItem, Function:\net, Function:\Test-TcpPort, Function:\Open-RemoteSystemLog, Function:\Close-RemoteSystemLog
$Want = 'tcp:TCP 445|net:net use|log:event log (boot time)|dir:pagefile listing (boot time)|net:net use /delete'
Assert-That (($script:Steps -join '|') -eq $Want -and $S.BootSource -eq 'PagefileHeuristic') 'Get-ServerStatus -Progress: each step names itself before it starts' ($script:Steps -join '|')

Write-Host '=== Reboot wait: checks with a time limit'
. ([scriptblock]::Create((Get-FunctionText 'New-CheckSessionState', 'New-BootPoller', 'Invoke-BootPolls', 'Close-BootPoller', 'Set-RecentFailure', 'Get-RecentFailure')))
. ([scriptblock]::Create((Get-AssignmentText 'CheckLogFunction')))
. ([scriptblock]::Create((Get-AssignmentText 'CheckWorker')))
$EventLogFailures = @{}; $WinRmFailures = @{}; $WmiFailures = @{}
$FailureRetryMinutes = 5; $HungFailureMs = 10000
$Logged = New-Object System.Collections.Generic.List[string]
function Write-Log { param([string]$Message, [string]$Level = 'INFO', [string]$Code = '', $Data = $null, $At = $null) $Logged.Add("$Level $Message") }
function Test-FakeBootStatus {
    param([string]$ComputerName, [string]$DiagLevel = 'DEBUG', [switch]$BootOnly, [hashtable]$Progress)
    if ($Progress) { $Progress.Step = 'net use' }
    if ($ComputerName -eq 'slow') { [System.Threading.Thread]::Sleep(4000) }   # like a hung net use / RPC call: a stop does not end it
    if ($ComputerName -eq 'down') { throw 'Port 445 unreachable (timeout 2000 ms)' }
    Write-Log "status $ComputerName" $DiagLevel
    [pscustomobject]@{ BootTime = [datetime]'2026-12-16 10:00:00'; BootSource = 'Event6005' }
}
$CheckFunctions = @('Test-FakeBootStatus'); $CheckVariables = @()
$Poller = New-BootPoller -Count 3 -Command 'Test-FakeBootStatus'
$Sw = [System.Diagnostics.Stopwatch]::StartNew()
$R = Invoke-BootPolls -Servers @('fast', 'slow', 'down') -TimeoutSeconds 1 -Poller $Poller
$Ms = $Sw.ElapsedMilliseconds
Assert-That ($Ms -lt 3000) 'a check that hangs is given up at the time limit' "$Ms ms"
Assert-That ($R['fast'].Status.BootSource -eq 'Event6005' -and -not $R['fast'].TimedOut) 'answering server: its status' "$($R['fast'] | Out-String)"
Assert-That ($null -eq $R['down'].Status -and $R['down'].Error -like 'Port 445 unreachable*' -and -not $R['down'].TimedOut) 'unreachable server: its error' "$($R['down'].Error)"
Assert-That ($R['slow'].TimedOut -and $R['slow'].Step -eq 'net use' -and $R['slow'].Error -eq 'no answer within 1 s (during net use)') 'hung check: timed out, says during which step' "$($R['slow'].Error)"
Assert-That ($Logged -contains 'TRACE status fast') 'log lines of a finished check are written'
$null = Invoke-BootPolls -Servers @('slow') -TimeoutSeconds 1 -Poller $Poller
$Sw.Restart()
$R = Invoke-BootPolls -Servers @('slow') -TimeoutSeconds 1 -Poller $Poller
Assert-That ($R['slow'].TimedOut -and $R['slow'].Error -like '*still hung*' -and $Sw.ElapsedMilliseconds -lt 900) 'two checks of a server still hung: no third one is started' "$($R['slow'].Error), $($Sw.ElapsedMilliseconds) ms"
Close-BootPoller $Poller

Write-Host '=== Reboot wait: a reboot counts only when the new boot time stays'
. ([scriptblock]::Create((Get-FunctionText 'Wait-ServersRebooted', 'Test-RebootCompleted', 'Add-Timeline', 'Get-SecondsBetween')))
$ShutdownGraceSeconds = 0; $PollIntervalSeconds = 0; $PollTimeoutSeconds = 30; $BootStableSeconds = 1; $WaitProgressSeconds = 0; $ClockSkewToleranceMinutes = 5
$Ctx = [pscustomobject]@{ Server = '' }
function Clear-ServerFailures { param($Name) }
function New-BootPoller { param($Count, $Command) [pscustomobject]@{ Fake = $true } }
function Close-BootPoller { param($Poller) }
function Invoke-BootPolls {
    param([string[]]$Servers, [int]$TimeoutSeconds, $Poller)
    Start-Sleep -Milliseconds 300
    $Out = @{}
    foreach ($S in $Servers) {
        $Q = $script:Seq[$S]
        $Out[$S] = $Q[[math]::Min($script:Calls, $Q.Count - 1)]
    }
    $script:Calls++
    return $Out
}
function New-UpPoll { param($Boot) [pscustomobject]@{ Status = [pscustomobject]@{ BootTime = $Boot; BootSource = 'Event6005'; LastBoot = (Format-Time $Boot); Uptime = '0d 0h 0m' }; Error = $null; TimedOut = $false; Step = '' } }
function New-DownPoll { param([string]$Err, [bool]$TimedOut = $false, [string]$Step = '') [pscustomobject]@{ Status = $null; Error = $Err; TimedOut = $TimedOut; Step = $Step } }
function Invoke-FakeWait {
    param([object[]]$Polls)
    $St = [pscustomobject]@{ Server = 'web-01'; IssuedAt = (Get-Date); PreBootTime = (Get-Date).AddDays(-3); Verified = $false
        Timing = [ordered]@{}; Timeline = (New-Object System.Collections.Generic.List[object]); LastPoll = '' }
    $script:Seq = @{ 'web-01' = $Polls }; $script:Calls = 0; $Logged.Clear()
    Wait-ServersRebooted -Targets @{ 'web-01' = $St } -TimeoutMinutes 1
    return $St
}
$B1 = (Get-Date).AddSeconds(5); $B2 = (Get-Date).AddSeconds(45)

$St = Invoke-FakeWait @((New-UpPoll $B1))
$Seen = @($St.Timeline | Where-Object { $_.step -eq 'boot.seen' })[0]
$Ver  = @($St.Timeline | Where-Object { $_.step -eq 'boot.verified' })[0]
Assert-That ($St.Verified -and $St.Timing['BootTimeAfter'] -eq $B1 -and $script:Calls -ge 2) 'same boot time on a later check: confirmed' "verified $($St.Verified), $script:Calls check(s)"
Assert-That ($null -ne $Seen -and $null -ne $Ver -and ($Ver.at - $Seen.at).TotalSeconds -ge 1) 'not confirmed before the boot time stayed for BootStableSeconds' "$(if ($Seen -and $Ver) { ($Ver.at - $Seen.at).TotalSeconds })"

$St = Invoke-FakeWait @((New-UpPoll $B1), (New-DownPoll 'Port 445 unreachable (timeout 2000 ms)'), (New-UpPoll $B2))
Assert-That ($St.Verified -and $St.Timing['BootTimeAfter'] -eq $B2) 'second restart right after the first boot: the second boot is the one confirmed' "boot after $(Format-Time $St.Timing['BootTimeAfter'])"
Assert-That (@($St.Timeline | Where-Object { $_.step -eq 'went.down.again' }).Count -eq 1) 'second restart: went.down.again on the timeline'

$St = Invoke-FakeWait @((New-UpPoll $B1), (New-UpPoll $B2))
Assert-That ($St.Verified -and $St.Timing['BootTimeAfter'] -eq $B2 -and @($St.Timeline | Where-Object { $_.step -eq 'boot.changed' }).Count -eq 1) 'boot time changed between two checks: the newer one is confirmed, boot.changed on the timeline'

$St = Invoke-FakeWait @((New-UpPoll $B1), (New-UpPoll $B1.AddSeconds(2)))
Assert-That ($St.Verified -and $St.Timing['BootTimeAfter'] -eq $B1.AddSeconds(2) -and @($St.Timeline | Where-Object { $_.step -eq 'boot.changed' }).Count -eq 0) 'boot time 2 s off (a timestamp read again): still the same boot'

$St = Invoke-FakeWait @((New-DownPoll 'no answer within 30 s (during net use)' $true 'net use'), (New-UpPoll $B1))
Assert-That ($St.Verified -and @($Logged | Where-Object { $_ -eq 'DEBUG [Poll #1][web-01] no answer within 30 s (during net use)' }).Count -eq 1) 'timed-out check: logged at DEBUG with its step, waiting goes on' (($Logged | Select-Object -First 4) -join ' | ')
Assert-That (@($Logged | Where-Object { $_ -like 'DEBUG `[Wait`]`[web-01`] still waiting *Last: poll #1: no answer within 30 s (during net use)*' }).Count -ge 1) 'still-waiting line at DEBUG names the last check' (($Logged | Where-Object { $_ -like '*Wait*' }) -join ' | ')

Write-Host '=== F5 drain: lists (2.24.0)'
. ([scriptblock]::Create((Get-FunctionText 'Read-ListFile', 'ConvertTo-F5Folder', 'Split-NameList', 'Split-PortList', 'Get-F5WarmTargets')))
$ListDir = New-TestDir 'f5lists'
$ListFile = Join-Path $ListDir 'list.txt'
[System.IO.File]::WriteAllText($ListFile, "a`r`n`r`n  B  `r`n# x`r`nb`r`nc")
$L = @(Read-ListFile $ListFile)
Assert-That (($L -join '|') -eq 'a|B|c') 'Read-ListFile: trimmed, blank and # lines dropped, duplicates (any case) dropped, first spelling kept' ($L -join '|')
Assert-That ((ConvertTo-F5Folder '  CRM\CRM\ ') -eq 'CRM\CRM') 'ConvertTo-F5Folder: trimmed, trailing \ dropped' (ConvertTo-F5Folder '  CRM\CRM\ ')
Assert-That ((ConvertTo-F5Folder '\wwwroot\Config\') -eq 'wwwroot\Config') 'ConvertTo-F5Folder: leading \ dropped'
$Thrown = 0
foreach ($Bad in @('..\x', 'C:\x', 'a"b', '')) { try { $null = ConvertTo-F5Folder $Bad } catch { $Thrown++ } }
Assert-That ($Thrown -eq 4) 'ConvertTo-F5Folder: .., drive, quote and empty refused' "$Thrown of 4 thrown"
$Ports = @(Split-PortList @('9001, 9002', '9001'))
Assert-That (($Ports -join ',') -eq '9001,9002') 'Split-PortList: comma lists split, duplicates dropped' ($Ports -join ',')
$Thrown = 0
foreach ($Bad in @('0', '70000', 'x')) { try { $null = Split-PortList @($Bad) } catch { $Thrown++ } }
Assert-That ($Thrown -eq 3) 'Split-PortList: 0, 70000 and x refused' "$Thrown of 3 thrown"
$T = @(Get-F5WarmTargets 'web-01.corp.example' @('http://localhost:84/A/B.svc', 'http://LOCALHOST:84/a/b.svc', 'http://other:80/x?localhost=1') @(9001))
Assert-That (($T -join '|') -eq 'http://web-01.corp.example:84/A/B.svc|http://other:80/x?localhost=1|http://localhost:9001/health-check') 'Get-F5WarmTargets: localhost host -> server, case duplicates dropped, health ports on localhost' ($T -join '|')

Write-Host '=== F5 drain: folder states, unlisted folders, rollback (2.24.0)'
. ([scriptblock]::Create((Get-FunctionText 'Get-F5FolderStates', 'Find-F5UnlistedAlive', 'Get-F5FileState', 'Enter-F5Drain', 'Exit-F5Drain')))
$F5Base = New-TestDir 'f5folders'
function Get-F5Root { param([string]$Server) Join-Path $F5Base $Server }
function Add-Timeline { }
function Write-LogError { param($Message, $Err, $Level, $Code) $script:LogLines.Add("[ERROR] $Message") }
$F5AliveFile = 'IsAlive.aspx'; $F5DrainedFile = 'IsAliveFalse.aspx'; $DryRun = $false; $F5DrainSeconds = 0
function New-Site { param([string]$Rel, [string[]]$Files) $D = Join-Path (Join-Path $F5Base 'web-01') $Rel; $null = New-Item -Path $D -ItemType Directory -Force; foreach ($F in $Files) { 'x' | Set-Content -LiteralPath (Join-Path $D $F) } }
function Get-StateText { (@(Get-F5FolderStates 'web-01') | ForEach-Object { "$($_.Folder)=$($_.State)" }) -join '|' }
New-Site 'A\A' 'IsAlive.aspx'; New-Site 'B\B' 'IsAliveFalse.aspx'; New-Site 'C\C' @('IsAlive.aspx', 'IsAliveFalse.aspx')
New-Site 'Shop\Old' 'IsAlive.aspx'; New-Site 'x\y\z\deep' 'IsAlive.aspx'
$F5Folders = @('A\A', 'B\B', 'C\C', 'D\D')
Assert-That ((Get-StateText) -eq 'A\A=InPool|B\B=Drained|C\C=Both|D\D=Missing') 'Get-F5FolderStates: InPool / Drained / Both / Missing' (Get-StateText)
$U = @(Find-F5UnlistedAlive 'web-01')
Assert-That (($U -join '|') -eq 'Shop\Old') 'Find-F5UnlistedAlive: unlisted folder found, listed ones and depth 4 ignored' ($U -join '|')
Assert-That ((Get-F5FileState 'web-01') -eq 'BOTH') 'Get-F5FileState: a folder with both files = BOTH'
$F5Folders = @('B\B', 'D\D')
Assert-That ((Get-F5FileState 'web-01') -eq 'DRAINED') 'Get-F5FileState: a drained folder = DRAINED'
$F5Folders = @('D\D')
Assert-That ((Get-F5FileState 'web-01') -eq 'NotFound') 'Get-F5FileState: no listed folder found = NotFound'

New-Site 'E\E' 'IsAlive.aspx'; New-Site 'F\F' 'IsAlive.aspx'
$F5Folders = @('A\A', 'E\E', 'F\F')
$script:RenameCalls = 0
function Rename-Item { param([string]$LiteralPath, [string]$NewName, $ErrorAction)
    $script:RenameCalls++
    if ($script:RenameCalls -eq 2) { throw 'TEST: access denied' }
    Microsoft.PowerShell.Management\Rename-Item -LiteralPath $LiteralPath -NewName $NewName -ErrorAction Stop }
$Err = ''
try { $null = Enter-F5Drain -Server 'web-01' -St $null } catch { $Err = $_.Exception.Message }
Remove-Item -Path Function:\Rename-Item
Assert-That ($Err -match 'failed at E\\E' -and $Err -match 'renamed back' -and (Get-StateText) -eq 'A\A=InPool|E\E=InPool|F\F=InPool') 'a rename failing half-way: the folders renamed so far are renamed back' "$Err / $(Get-StateText)"
$Ok = Enter-F5Drain -Server 'web-01' -St $null
Assert-That ($Ok -and (Get-StateText) -eq 'A\A=Drained|E\E=Drained|F\F=Drained') 'Enter-F5Drain: every listed folder out of the pool' (Get-StateText)
Exit-F5Drain -Server 'web-01' -St $null
Assert-That ((Get-StateText) -eq 'A\A=InPool|E\E=InPool|F\F=InPool') 'Exit-F5Drain: every folder back in the pool' (Get-StateText)

Write-Host '=== F5 drain: ignored folders (backup copies, 2.28.0)'
$Missing = @('Split-F5IgnoreList', 'Test-F5IgnoredFolder' | Where-Object { -not ([System.IO.File]::ReadAllText($ScriptUnderTest) -match "(?m)^function $_ ") })
Assert-That ($Missing.Count -eq 0) 'ignore-list helpers exist' ($Missing -join ', ')
if ($Missing.Count -eq 0) {
    . ([scriptblock]::Create((Get-FunctionText 'Split-NameList', 'Split-F5IgnoreList', 'Test-F5IgnoredFolder')))
    $L = @(Split-F5IgnoreList @('*Copy*, *Backup*', '', '*copy*'))
    Assert-That (($L -join '|') -eq '*Copy*|*Backup*') 'Split-F5IgnoreList: comma list, blanks and duplicates (any case) dropped' ($L -join '|')
    Assert-That (@(Split-F5IgnoreList @('')).Count -eq 0) 'Split-F5IgnoreList: an empty value = no ignore list'
    foreach ($Bad in '*', '**?', 'a\b', 'x;y', ('a' * 101)) {
        $Err = ''; try { $null = Split-F5IgnoreList @($Bad) } catch { $Err = $_.Exception.Message }
        Assert-That ($Err -ne '') "Split-F5IgnoreList refuses '$(if ($Bad.Length -gt 20) { 'a x 101' } else { $Bad })'" $Err
    }
    $Pat = @('*Copy*', '*Backup*')
    Assert-That ((Test-F5IgnoredFolder 'wwwroot\ConfigParams - Copy' $Pat) -eq '*Copy*') 'Test-F5IgnoredFolder: "<site> - Copy" matches'
    Assert-That ((Test-F5IgnoredFolder 'FinanceInfrCopy\FinanceInfr' $Pat) -eq '*Copy*') 'Test-F5IgnoredFolder: any level of the path matches'
    Assert-That ((Test-F5IgnoredFolder 'old\BACKUP_2025\CRM' $Pat) -eq '*Backup*') 'Test-F5IgnoredFolder: case does not matter'
    Assert-That ((Test-F5IgnoredFolder 'Shop\Old' $Pat) -eq '') 'Test-F5IgnoredFolder: other folders do not match'
    Assert-That ((Test-F5IgnoredFolder 'wwwroot\ConfigParams - Copy' @()) -eq '') 'Test-F5IgnoredFolder: empty list ignores nothing'
}

Write-Host '=== F5 warm-up: results and the remote script (2.24.0)'
. ([scriptblock]::Create((Get-FunctionText 'ConvertTo-WarmHealth')))
. ([scriptblock]::Create((Get-AssignmentText 'F5WarmScript')))
function New-WarmRow { param($T, $C, $E = '') [PSCustomObject]@{ Target = $T; Code = $C; Error = $E } }
$H = ConvertTo-WarmHealth ([PSCustomObject]@{ Results = @((New-WarmRow 'a' 200), (New-WarmRow 'b' 200), (New-WarmRow 'c' 200)) })
Assert-That ($H.Ok -and $H.Text -eq 'OK: 3 of 3 answered 200') 'ConvertTo-WarmHealth: all 200 = OK' $H.Text
$Rows = @(1..12 | ForEach-Object { New-WarmRow "u$_" 500 }) + @(New-WarmRow 'v' $null 'Unable to connect')
$H = ConvertTo-WarmHealth ([PSCustomObject]@{ Results = $Rows }) -Total 20
Assert-That (-not $H.Ok -and @($H.Failed).Count -eq 13 -and $H.Text -like 'FAILED: 13 of 20 not OK: u1 (500), u2 (500)*' -and $H.Text -like '*u10 (500) (+3 more)' -and $H.Text -notmatch 'u11') 'ConvertTo-WarmHealth: at most 10 failures named, then a count; total from -Total' $H.Text

# Fake web server: /ok = 200, /redir = 302 to /ok, anything else = 500
$WarmPort = 19000 + ($PID % 1000)
$WarmJob = Start-Job -ArgumentList $WarmPort -ScriptBlock {
    param($Port)
    $L = New-Object Net.Sockets.TcpListener([Net.IPAddress]::Loopback, $Port)
    $L.Start()
    while ($true) {
        # Pending() + sleep, not a blocking accept: Stop-Job waits 120 s for a job blocked in AcceptTcpClient
        if (-not $L.Pending()) { Start-Sleep -Milliseconds 50; continue }
        $C = $L.AcceptTcpClient()
        try {
            $S = $C.GetStream(); $R = New-Object IO.StreamReader($S)
            $First = $R.ReadLine()
            while ($true) { $H = $R.ReadLine(); if ([string]::IsNullOrEmpty($H)) { break } }
            $Path = $First.Split(' ')[1]
            $Head = if ($Path -eq '/ok') { "HTTP/1.1 200 OK`r`nContent-Length: 2`r`nConnection: close`r`n`r`nok" }
                    elseif ($Path -eq '/redir') { "HTTP/1.1 302 Found`r`nLocation: http://127.0.0.1:$Port/ok`r`nContent-Length: 0`r`nConnection: close`r`n`r`n" }
                    else { "HTTP/1.1 500 Internal Server Error`r`nContent-Length: 0`r`nConnection: close`r`n`r`n" }
            $B = [Text.Encoding]::ASCII.GetBytes($Head); $S.Write($B, 0, $B.Length); $S.Flush()
        } catch {} finally { $C.Close() }
    }
}
$Base = "http://127.0.0.1:$WarmPort"
foreach ($I in 1..40) { $Tc = New-Object Net.Sockets.TcpClient; try { $Tc.Connect('127.0.0.1', $WarmPort); break } catch { Start-Sleep -Milliseconds 250 } finally { $Tc.Close() } }
try {
    $R = & $F5WarmScript -Exe '' -ExeArgs '' -Targets @("$Base/ok", "$Base/redir", "$Base/bad", 'http://127.0.0.1:1/x') -Seconds 60 -TimeoutSec 5
    $Codes = (@($R.Results) | ForEach-Object { "$($_.Code)" }) -join ','
    Assert-That ($Codes -eq '200,200,500,' -and @($R.Results)[3].Error) 'F5WarmScript: 200, redirect followed, 500 read from the answer, no answer = error' "$Codes / $(@($R.Results)[3].Error)"
    $R = & $F5WarmScript -Exe "$env:ComSpec" -ExeArgs '/c exit 3' -Targets @() -Seconds 60 -TimeoutSec 5
    Assert-That ($R.ExeExit -eq 3 -and -not $R.ExeError) 'F5WarmScript: the exe runs, its exit code comes back' "exit $($R.ExeExit) $($R.ExeError)"
    $R = & $F5WarmScript -Exe '' -ExeArgs '' -Targets @("$Base/ok") -Seconds 0 -TimeoutSec 5
    Assert-That (@($R.Results)[0].Error -eq 'not checked (deadline)' -and $null -eq @($R.Results)[0].Code) 'F5WarmScript: nothing called after the deadline' @($R.Results)[0].Error
} finally {
    Stop-Job $WarmJob; Remove-Job $WarmJob -Force
}

Write-Host '=== Command line for the run mail subject (2.27.0)'
. ([scriptblock]::Create((Get-FunctionText 'Format-CommandLine')))
$B = [ordered]@{ CsvPath = '.\msite_waves.appl.csv'; Live = [System.Management.Automation.SwitchParameter]$true; PowerCycle = @('web-01', 'web-02'); OutputDir = "C:\My Logs\it's"; RebootTimeoutMinutes = 45
                 SqlCredential = (New-Object System.Management.Automation.PSCredential('CORP\sqlsvc', (ConvertTo-SecureString 'x' -AsPlainText -Force))); RebootAll = [System.Management.Automation.SwitchParameter]$false }
$Cl = Format-CommandLine $B
Assert-That ($Cl -eq "Staged-Reboot.ps1 -CsvPath .\msite_waves.appl.csv -Live -PowerCycle web-01,web-02 -OutputDir 'C:\My Logs\it''s' -RebootTimeoutMinutes 45 -SqlCredential <credential> -RebootAll:`$false") 'parameters as typed: switches, lists, quoted spaces, no credential' $Cl
Assert-That ((Format-CommandLine ([ordered]@{})) -eq 'Staged-Reboot.ps1') 'no parameters: the script name alone' (Format-CommandLine ([ordered]@{}))

Write-Host '=== Get-SccmClientStatus.ps1 (1.0.0, 1.1.0, 1.2.0)'
$SccmScript = Join-Path (Split-Path -Path $PSScriptRoot -Parent) 'Get-SccmClientStatus.ps1'
. ([scriptblock]::Create((Get-FunctionText 'ConvertFrom-CmLogLine', 'Get-LogErrors', 'Format-HexCode', 'Format-ClientUpdate', 'ConvertFrom-DmtfDate', 'Get-LocalSccmStatus', 'New-RemoteBlock', 'Format-EnforcementMessage', 'Get-CiLabel', 'Join-KbStatus' -Path $SccmScript)))
$Line = '<![LOG[Update (Site_X/SUM_abc) failed with 0x80010002]LOG]!><time="09:30:12.345-120" date="12-20-2026" component="UpdatesHandler" context="" type="3" thread="1" file="x.cpp:1">'
Assert-That ((ConvertFrom-CmLogLine $Line) -eq '12-20-2026 09:30:12 Update (Site_X/SUM_abc) failed with 0x80010002') 'SCCM log line: date, time and message' (ConvertFrom-CmLogLine $Line)
Assert-That ((ConvertFrom-CmLogLine 'plain line') -eq 'plain line') 'other log line: kept as it is'
$SccmDir = New-TestDir 'sccm'
$Log = Join-Path $SccmDir 'UpdatesHandler.log'
[IO.File]::WriteAllLines($Log, [string[]]@(
    '<![LOG[Job started]LOG]!><time="09:00:00.000-120" date="12-20-2026" component="a">'
    '<![LOG[old failure 1]LOG]!><time="09:01:00.000-120" date="12-20-2026" component="a">'
    '<![LOG[ErrorCode = 0x00000000]LOG]!><time="09:02:00.000-120" date="12-20-2026" component="a">'
    '<![LOG[Download failed 0x80D02002]LOG]!><time="09:03:00.000-120" date="12-20-2026" component="a">'
    '<![LOG[Install error 0x80010002]LOG]!><time="09:04:00.000-120" date="12-20-2026" component="a">'
    '<![LOG[Scan failed]LOG]!><time="09:05:00.000-120" date="12-20-2026" component="a">'
    '<![LOG[DTSFlag is 0x8348058e]LOG]!><time="09:05:30.000-120" date="12-20-2026" component="a">'
    '<![LOG[Done]LOG]!><time="09:06:00.000-120" date="12-20-2026" component="a">'))
$E = Get-LogErrors $Log
Assert-That ($E -eq '12-20-2026 09:03:00 Download failed 0x80D02002 || 12-20-2026 09:04:00 Install error 0x80010002 || 12-20-2026 09:05:00 Scan failed') 'log: the last 3 error lines, a 0x00000000 result and a DTSFlag line are not errors (1.1.0)' $E
Assert-That ((Format-EnforcementMessage 14) -eq 'Failed to download update (14)' -and (Format-EnforcementMessage 10) -eq 'Successfully installed update (10)' -and (Format-EnforcementMessage 11) -eq 'Failed to install update (11)' -and (Format-EnforcementMessage 99) -eq 'enforcement message 99' -and (Format-EnforcementMessage 0) -eq '' -and (Format-EnforcementMessage $null) -eq '') 'enforcement message as text (1.1.0)'
Assert-That ((Get-CiLabel '2026-12 Cumulative Update for Windows 11 Version 24H2 for x64-based Systems (KB5143579) (26100.10251)') -eq 'Win11 24H2' -and (Get-CiLabel '2026-12 Cumulative Update for Windows 11, version 25H2 for x64-based Systems (KB5143579)') -eq 'Win11 25H2' -and (Get-CiLabel '2026-12 Cumulative Update for Microsoft server operating system version 24H2 for x64-based Systems (KB5143580)') -eq 'Server 24H2' -and (Get-CiLabel 'Something else') -eq 'Something else') 'update title: short Windows version label (1.1.0)'
$Parts = @([pscustomobject]@{ Label = 'Win11 24H2'; Text = 'Required (missing)' }, [pscustomobject]@{ Label = 'Win11 25H2'; Text = '' }, [pscustomobject]@{ Label = 'Win11 23H2'; Text = $null })
Assert-That ((Join-KbStatus $Parts) -eq 'Win11 24H2: Required (missing)') 'KB status: only the versions with a status, each named (1.1.0)' (Join-KbStatus $Parts)
Assert-That ((Join-KbStatus @($Parts[1], $Parts[2])) -eq 'no status' -and (Join-KbStatus @()) -eq '' -and (Join-KbStatus $null) -eq '') 'KB status: none with a status - "no status"; no update - empty'
Assert-That ((Get-LogErrors (Join-Path $SccmDir 'none.log')) -eq '(no log)') 'missing log: (no log)'
Assert-That ((Format-HexCode -2147418110) -eq '0x80010002' -and (Format-HexCode ([uint32]2147942403)) -eq '0x80070003' -and (Format-HexCode 0) -eq '0x00000000' -and (Format-HexCode $null) -eq '') 'error codes as 8-digit hex (negative, unsigned, 0, none)'
Assert-That ((Format-ClientUpdate '5143579' 13 ([uint32]2147549186)) -eq 'KB5143579 Error 0x80010002' -and (Format-ClientUpdate '5137282' 8 0) -eq 'KB5137282 PendingSoftReboot' -and (Format-ClientUpdate '1' 99 0) -eq 'KB1 State99') 'client update: KB, state name, error code only when not 0'
Assert-That ((ConvertFrom-DmtfDate '20261220093000.000000+000') -match '^2026-12-2\d \d\d:\d\d$' -and (ConvertFrom-DmtfDate '') -eq '' -and (ConvertFrom-DmtfDate 'garbage') -eq '') 'SCCM date: yyyy-MM-dd HH:mm, empty or bad: empty'
$S = Get-LocalSccmStatus
Assert-That ($S.Computer -eq $env:COMPUTERNAME -and -not $S.ClientVersion -and $S.Services -match 'ccmexec=missing' -and $S.UpdatesHandler -eq '(no log)') 'no SCCM client here: one row, no client version, ccmexec missing, no log' ($S | Out-String)
# The block sent to the computers must work on its own (no function of this session there)
$Enc = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes((New-RemoteBlock).ToString() + ' | ConvertTo-Json -Compress'))
$Json = (& powershell.exe -NoProfile -EncodedCommand $Enc 2>&1 | Out-String)
Assert-That ($Json -match '"Computer":"' -and $Json -match 'ccmexec=missing') 'remote block runs in a fresh PowerShell (all helpers inside)' $Json
# Content of the -Kb update: package, source folder, state on each distribution point (1.2.0)
. ([scriptblock]::Create((Get-FunctionText 'Format-DpState', 'Get-NalServer', 'Get-ContentStatus' -Path $SccmScript)))
Assert-That ((Format-DpState 0) -eq 'Installed (0)' -and (Format-DpState 3) -eq 'Install failed (3)' -and (Format-DpState 2) -eq 'Install retrying (2)' -and (Format-DpState 42) -eq 'state 42') 'distribution point state as text (1.2.0)'
Assert-That ((Get-NalServer '["Display=\\DP01.corp.test\"]MSWNET:["SMS_SITE=PS1"]\\DP01.corp.test\') -eq 'DP01.corp.test' -and (Get-NalServer 'odd') -eq 'odd') 'distribution point name from its NAL path (1.2.0)'
$SrcRoot = Join-Path $SccmDir 'Windows Updates'
$null = New-Item -ItemType Directory -Path (Join-Path $SrcRoot '259905ae-809e-4981-b20a-aaec0ddd1139') -Force
[IO.File]::WriteAllText((Join-Path $SrcRoot '259905ae-809e-4981-b20a-aaec0ddd1139\windows11.0-kb5143579-x64.msu'), 'x')
$FakeSms = {
    param([string]$Namespace, [string]$Query)
    switch -Regex ($Query) {
        'FROM SMS_CIToContent WHERE CI_ID = 101$' { [pscustomobject]@{ ContentID = 501; ContentUniqueID = '259905ae-809e-4981-b20a-aaec0ddd1139' } }
        'FROM SMS_CIToContent WHERE CI_ID = 102$' { [pscustomobject]@{ ContentID = 502; ContentUniqueID = 'aaaaaaaa-0000-0000-0000-000000000502' } }
        'FROM SMS_CIToContent WHERE CI_ID = 103$' { [pscustomobject]@{ ContentID = 503; ContentUniqueID = 'bbbbbbbb-0000-0000-0000-000000000503' } }
        'FROM SMS_PackageToContent WHERE ContentID = 501$' { [pscustomobject]@{ PackageID = 'PS100012' } }
        'FROM SMS_PackageToContent WHERE ContentID = 503$' { [pscustomobject]@{ PackageID = 'PS100013' } }
        "FROM SMS_SoftwareUpdatesPackage WHERE PackageID = 'PS100012'$" { [pscustomobject]@{ PackageID = 'PS100012'; Name = 'Win11 2026-12'; PkgSourcePath = $SrcRoot } }
        "FROM SMS_SoftwareUpdatesPackage WHERE PackageID = 'PS100013'$" { [pscustomobject]@{ PackageID = 'PS100013'; Name = 'Servers 2026-12'; PkgSourcePath = $SrcRoot } }
        "FROM SMS_PackageStatusDistPointsSummarizer WHERE PackageID = 'PS100012'$" {
            [pscustomobject]@{ ServerNALPath = '["Display=\\DP01.corp.test\"]MSWNET:["SMS_SITE=PS1"]\\DP01.corp.test\'; State = 0; LastCopied = '20261218100000.000000+000' }
            [pscustomobject]@{ ServerNALPath = '["Display=\\DP02.corp.test\"]MSWNET:["SMS_SITE=PS1"]\\DP02.corp.test\'; State = 3; LastCopied = '' }
        }
    }
}.GetNewClosure()
$FakeCi = @(
    [pscustomobject]@{ CI_ID = 101; ArticleID = '5143579'; IsContentProvisioned = $true;  LocalizedDisplayName = '2026-12 Cumulative Update for Windows 11 Version 24H2 for x64-based Systems (KB5143579)' }
    [pscustomobject]@{ CI_ID = 102; ArticleID = '5143579'; IsContentProvisioned = $false; LocalizedDisplayName = '2026-12 Cumulative Update for Windows 11 Version 25H2 for x64-based Systems (KB5143579)' }
    [pscustomobject]@{ CI_ID = 103; ArticleID = '5143580'; IsContentProvisioned = $true;  LocalizedDisplayName = '2026-12 Cumulative Update for Microsoft server operating system version 24H2 for x64-based Systems (KB5143580)' }
    [pscustomobject]@{ CI_ID = 104; ArticleID = '5143581'; IsContentProvisioned = $false; LocalizedDisplayName = 'Something else' })
$Cs = @(Get-ContentStatus -Query $FakeSms -Ns 'root\sms\site_PS1' -Ci $FakeCi)
$Dp1 = @($Cs | Where-Object { $_.DistributionPoint -eq 'DP01.corp.test' })[0]
$Dp2 = @($Cs | Where-Object { $_.DistributionPoint -eq 'DP02.corp.test' })[0]
Assert-That ($Cs.Count -eq 5) 'content check: one row per distribution point, else one row per update content (1.2.0)' ($Cs | Format-List | Out-String)
Assert-That ($Dp1.Update -eq 'Win11 24H2' -and $Dp1.Kb -eq 'KB5143579' -and $Dp1.ContentId -eq '259905ae-809e-4981-b20a-aaec0ddd1139' -and $Dp1.Package -eq 'Win11 2026-12 (PS100012)' -and $Dp1.State -eq 'Installed (0)' -and $Dp1.LastCopied -match '^2026-12-1\d ' -and $Dp1.ContentProvisioned -eq 'yes' -and $Dp1.SourceFolder -eq 'ok (1 file(s))') 'content on a distribution point: package, content id, state, last copied, source folder with its files (1.2.0)' ($Dp1 | Format-List | Out-String)
Assert-That ($Dp2.State -eq 'Install failed (3)' -and $Dp2.Note -match 'not on this distribution point') 'content that failed on a distribution point is named (1.2.0)' ($Dp2 | Format-List | Out-String)
$No = @($Cs | Where-Object { $_.Update -eq 'Win11 25H2' })[0]
Assert-That ($No.ContentProvisioned -eq 'no' -and -not $No.Package -and $No.Note -match 'in no deployment package') 'content in no deployment package (1.2.0)' ($No | Format-List | Out-String)
$Srv = @($Cs | Where-Object { $_.Update -eq 'Server 24H2' })[0]
Assert-That ($Srv.SourceFolder -eq 'missing' -and -not $Srv.DistributionPoint -and $Srv.Note -match 'on no distribution point') 'package on no distribution point, its source folder missing (1.2.0)' ($Srv | Format-List | Out-String)
$None = @($Cs | Where-Object { $_.Update -eq 'Something else' })[0]
Assert-That ($None.Note -match 'no content in SCCM') 'update with no content in SCCM (1.2.0)' ($None | Format-List | Out-String)
$Bad = @(Get-ContentStatus -Query { param($N, $Q) if ($Q -match 'SMS_CIToContent') { [pscustomobject]@{ ContentID = 9; ContentUniqueID = 'c' } } elseif ($Q -match 'SMS_PackageToContent') { [pscustomobject]@{ PackageID = "X' OR 1=1" } } else { throw "query not expected: $Q" } } -Ns 'n' -Ci @($FakeCi[0]))
Assert-That ($Bad.Count -eq 1 -and $Bad[0].Note -match 'not a package id') 'a package id that is not one is never put in a query (1.2.0)' ($Bad | Format-List | Out-String)

# The whole script (copied away from any settings file)
Copy-Item -LiteralPath $SccmScript -Destination $SccmDir
$SccmCopy = Join-Path $SccmDir 'Get-SccmClientStatus.ps1'
function Invoke-Sccm { param([string[]]$ArgList)
    $Out = (& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $SccmCopy @ArgList 2>&1 | Out-String)
    return [pscustomobject]@{ Out = $Out; Code = $LASTEXITCODE }
}
$R = Invoke-Sccm @('-NoGridView')
Assert-That ($R.Code -eq 2 -and $R.Out -match 'no computers') 'no -CsvPath and no -ComputerName: exit 2' "exit $($R.Code) $($R.Out)"
[IO.File]::WriteAllText((Join-Path $SccmDir 'bad.csv'), "server,wave`r`npc-a,W1`r`n")
$R = Invoke-Sccm @('-CsvPath', (Join-Path $SccmDir 'bad.csv'), '-NoGridView')
Assert-That ($R.Code -eq 2 -and $R.Out -match 'no column servername') 'CSV without servername: exit 2' "exit $($R.Code) $($R.Out)"
$R = Invoke-Sccm @('-ComputerName', 'pc-a.invalid', '-Kb', 'KB12x', '-NoGridView')
Assert-That ($R.Code -eq 2 -and $R.Out -match 'not a KB number') 'bad -Kb: exit 2' "exit $($R.Code) $($R.Out)"
[IO.File]::WriteAllText((Join-Path $SccmDir 'waves.csv'), "servername,wave`r`npc-a.invalid,W1`r`n#pc-c.invalid,W1`r`npc-b.invalid,W2`r`npc-a.invalid,W2`r`n")
$R = Invoke-Sccm @('-CsvPath', (Join-Path $SccmDir 'waves.csv'), '-Kb', 'KB5143579', '-OutputDir', $SccmDir, '-NoGridView')
$Rows = @(Import-Csv -LiteralPath (Join-Path $SccmDir 'sccm_client_check.csv'))
Assert-That ($R.Code -eq 0 -and $R.Out -match 'on 2 computer\(s\)' -and $R.Out -match 'site check skipped' -and $R.Out -match '0 of 2 computer\(s\) answered') 'waves CSV: 2 names (comment and duplicate dropped), no site server: site check skipped' "exit $($R.Code) $($R.Out)"
Assert-That ($Rows.Count -eq 2 -and @($Rows | Where-Object { $_.Note -match 'no answer' }).Count -eq 2) 'computers that did not answer are rows of the CSV too' ($Rows | Out-String)

Write-Host '=== New-CredentialFile.ps1 (2.27.0)'
$CredScript = Join-Path (Split-Path -Path $PSScriptRoot -Parent) 'New-CredentialFile.ps1'
$CredWork = Join-Path ([IO.Path]::GetTempPath()) ("credtest_" + [guid]::NewGuid().ToString('N'))
$null = New-Item -Path $CredWork -ItemType Directory -Force
try {
    $TestCred = New-Object System.Management.Automation.PSCredential('CORP\vcsvc', (ConvertTo-SecureString 'TestOnly-P@ss 1' -AsPlainText -Force))
    # This account: plain Export-Clixml, read back with the same password
    $Plain = Join-Path $CredWork 'own.cred'
    $Out = & $CredScript -Path $Plain -Credential $TestCred 6>&1 | Out-String
    $Back = Import-Clixml -LiteralPath $Plain
    Assert-That ($Back.UserName -eq 'CORP\vcsvc' -and $Back.GetNetworkCredential().Password -eq 'TestOnly-P@ss 1') 'own account: file reads back with the same account and password'
    Assert-That ($Out -notmatch 'TestOnly') 'own account: password never printed' $Out
    # gMSA hand-over: machine-protected input -> the task-side save -> a normal credential file
    . ([scriptblock]::Create((Get-FunctionText 'Protect-CredentialForMachine', 'Save-ProtectedCredential' -Path $CredScript)))
    $Hand = Join-Path $CredWork 'hand'; $null = New-Item -Path $Hand -ItemType Directory
    $Target = Join-Path $CredWork 'gmsa.cred'
    Protect-CredentialForMachine -Credential $TestCred -Target $Target | Export-Clixml -LiteralPath (Join-Path $Hand 'input.xml')
    Assert-That ([IO.File]::ReadAllText((Join-Path $Hand 'input.xml')) -notmatch 'TestOnly') 'hand-over file holds no clear-text password'
    Save-ProtectedCredential -Folder $Hand
    $Result = [IO.File]::ReadAllText((Join-Path $Hand 'result.txt')).Trim()
    $Back = Import-Clixml -LiteralPath $Target
    Assert-That ($Result -like 'OK *' -and $Back.GetNetworkCredential().Password -eq 'TestOnly-P@ss 1' -and $Back.UserName -eq 'CORP\vcsvc') 'task side: saves the credential, result OK' $Result
    Assert-That (-not (Test-Path -LiteralPath (Join-Path $Hand 'input.xml'))) 'task side: hand-over file deleted'
    # A failing save is reported in result.txt, not lost
    $Hand2 = Join-Path $CredWork 'hand2'; $null = New-Item -Path $Hand2 -ItemType Directory
    Protect-CredentialForMachine -Credential $TestCred -Target (Join-Path $CredWork 'no\such\folder\x.cred') | Export-Clixml -LiteralPath (Join-Path $Hand2 'input.xml')
    Save-ProtectedCredential -Folder $Hand2
    $Result = [IO.File]::ReadAllText((Join-Path $Hand2 'result.txt')).Trim()
    Assert-That ($Result -like 'ERROR *' -and -not (Test-Path -LiteralPath (Join-Path $Hand2 'input.xml'))) 'task side: error written to result.txt, hand-over file deleted' $Result
    # -RunAs must be a gMSA name (trailing $)
    $Out = & powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "try { & '$CredScript' -Path '$(Join-Path $CredWork 'x.cred')' -RunAs 'CORP\someuser' -Credential (New-Object PSCredential('a', (ConvertTo-SecureString 'b' -AsPlainText -Force))) } catch { `$_.Exception.Message }" 2>&1 | Out-String
    Assert-That ($Out -match 'trailing \$') '-RunAs without a trailing $: refused' $Out
} finally {
    Remove-Item -LiteralPath $CredWork -Recurse -Force -ErrorAction SilentlyContinue
}
