# Full-run tests: a temporary copy of Staged-Reboot.ps1 with the stubs of
# Stubs.ps1 (fake servers, no reboot, no SQL, no mail) runs complete LIVE and
# dry runs; the tests check the summary report and the log of each run.
# -Sections: run only the sections with these exact titles (Invoke-Tests.ps1
# -Only Short); a section may use variables of an earlier one, so list both.
param([string[]]$Sections)
. "$PSScriptRoot\TestKit.ps1"

$Work = New-TestDir 'run'
$Copy = Join-Path $Work 'Staged-Reboot.ps1'
$Text = [System.IO.File]::ReadAllText($ScriptUnderTest)
$Start = "# ==============================================================================`r`n# START"
if (-not $Text.Contains($Start)) { throw 'START marker not found in the script' }
$Stubs = [System.IO.File]::ReadAllText((Join-Path $PSScriptRoot 'Stubs.ps1'))
$Text = $Text.Replace($Start, $Stubs + "`r`n" + $Start)
$Text = $Text.Replace('Import-Module FailoverClusters -ErrorAction Stop', '$null = 1   # TEST')
$Text = $Text.Replace('(Get-Item -Path WSMan:\localhost\Client\TrustedHosts -ErrorAction Stop).Value', '(throw "TEST: TrustedHosts skipped").Value')
[System.IO.File]::WriteAllText($Copy, $Text, (New-Object System.Text.UTF8Encoding($true)))
"@{ DomainSuffix = '.corp.example'; MailSmtpServer = 'smtp.test'; MailFrom = 'from@test.example'; MailTo = 'to@test.example' }" | Set-Content -LiteralPath (Join-Path $Work 'Staged-Reboot.settings.psd1') -Encoding Ascii
$Csv = Join-Path $Work 'waves.csv'
@('servername,wave', 'web-01,Wave1_App', 'web-02,Wave2_App', 'sql-01,Wave3_SQL_AG', 'sql-02,Wave3_SQL_AG') | Set-Content -LiteralPath $Csv -Encoding Ascii

# Runs the copy with the given T_* variables. Returns exit code, report rows by server, log text, console text.
function Invoke-TestRun {
    param([string]$Name, [hashtable]$Env = @{}, [string]$Extra = '-Live -Force', [scriptblock]$Before, [string]$CsvFile = $Csv, [string]$Prelude = '', [switch]$DefaultOutputDir)
    $Out  = if ($DefaultOutputDir) { Join-Path $Work 'logs' } else { Join-Path $Work "out_$Name" }
    $OutArg = if ($DefaultOutputDir) { '' } else { "-OutputDir '$Out'" }
    $Lock = Join-Path $Work "lock_$Name"
    $null = New-Item -Path $Lock -ItemType Directory -Force
    if (-not $DefaultOutputDir) { $null = New-Item -Path $Out -ItemType Directory -Force }
    $Vars = @{ T_LOCKDIR = $Lock; T_MAILFILE = (Join-Path $Work "mail_$Name.json") } + $Env
    foreach ($K in $Vars.Keys) { Set-Item -Path "Env:$K" -Value $Vars[$K] }
    if ($Before) { & $Before $Lock }
    try {
        $Console = & powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "$Prelude& '$Copy' -CsvPath '$CsvFile' $OutArg -LogLevel Debug $Extra; exit `$LASTEXITCODE" 2>&1 | Out-String
        $Code = $LASTEXITCODE
    } finally {
        foreach ($K in $Vars.Keys) { Remove-Item -Path "Env:$K" -ErrorAction SilentlyContinue }
    }
    $RunDir = Get-ChildItem -LiteralPath $Out -Directory | Select-Object -First 1
    $Rows = @{}
    $Report = if ($RunDir) { Join-Path $RunDir.FullName 'LOCAL_ONLY_real_names\Reboot_Summary_Report.csv' } else { '' }
    if ($Report -and (Test-Path -LiteralPath $Report)) { foreach ($R in @(Import-Csv -LiteralPath $Report)) { $Rows[($R.Server -split '\.')[0]] = $R } }   # a stopped run has no report
    $Log = if ($RunDir) { [System.IO.File]::ReadAllText((Join-Path $RunDir.FullName 'debug_bundle\run.log')) } else { '' }
    [System.IO.File]::WriteAllText((Join-Path $Work "console_$Name.txt"), $Console)
    return [PSCustomObject]@{ Code = $Code; Rows = $Rows; Log = $Log; Console = $Console; LockDir = $Lock; MailFile = $Vars.T_MAILFILE }
}
function Get-Actions { param($R, [string[]]$Names = @('web-01', 'web-02', 'sql-01', 'sql-02')) ($Names | ForEach-Object { "$_=$($R.Rows[$_].Action)" }) -join ', ' }

# Only some sections: cut this file's text at the section titles and run the
# chosen ones, then the clean-up. The markers are split in the code below so
# that only the real marker lines match.
if ($Sections) {
    $All = [System.IO.File]::ReadAllText($PSCommandPath)
    $From = $All.IndexOf('# ---- SECTIONS' + ' START ----'); $To = $All.IndexOf('# ---- SECTIONS' + ' END ----')
    $Run = @()
    foreach ($Chunk in [regex]::Split($All.Substring($From, $To - $From), "(?m)^(?=Write-Host '=== )")) {
        $Title = [regex]::Match($Chunk, "^Write-Host '=== ([^']*)'").Groups[1].Value
        if ($Title -and $Sections -contains $Title) { $Run += $Title; . ([scriptblock]::Create($Chunk)) }
    }
    $Missing = @($Sections | Where-Object { $Run -notcontains $_ })
    Assert-That ($Missing.Count -eq 0) 'every section asked for exists' ($Missing -join '; ')
    . ([scriptblock]::Create($All.Substring($To)))
    return
}

# ---- SECTIONS START ----
Write-Host '=== Normal LIVE run'
$R = Invoke-TestRun 'basic'
Assert-That ($R.Code -eq 0) 'exit code 0' "exit $($R.Code)"
Assert-That (@($R.Rows.Values | Where-Object { $_.Status -eq 'Rebooted' }).Count -eq 4) 'all 4 servers Rebooted' (Get-Actions $R)
Assert-That (@(Get-ChildItem -LiteralPath $R.LockDir -File).Count -eq 0) 'run markers removed at the end'
Assert-That ($R.Log -notmatch 'web-01|sql-01|corp\.example') 'debug log has no real names'
Assert-That ($R.Rows['sql-01'].FailBack -match '^AG-TEST failed back from sql-02') 'AG moved off sql-01 is failed back at the end' $R.Rows['sql-01'].FailBack
Assert-That ($R.Log -match '(?s)=== SQL fail back.*=== STAGE 3') 'fail back runs at the end of Stage 2, before the post-check'

Write-Host '=== Only PendingFileRenameOperations: not rebooted (2.29.0)'
$R = Invoke-TestRun 'pfro-only' @{ T_PFROONLY = 'web' }
Assert-That ($R.Rows['web-01'].Action -eq 'Skipped (no reboot required)' -and $R.Rows['web-02'].Action -eq 'Skipped (no reboot required)' -and $R.Rows['sql-01'].Status -eq 'Rebooted') 'web servers skipped, the SQL nodes (Windows Update pending) rebooted' (Get-Actions $R)
$Flat = $R.Log -replace '\s+', ' '
Assert-That ($Flat -match 'SKIPPED - no Windows Update reboot pending \(PendingFileRenameOperations\(3 entries\) alone does not count\)') 'log says why: only PendingFileRenameOperations' (($R.Log -split "`n" | Where-Object { $_ -match 'SKIPPED' } | Select-Object -First 1))

Write-Host '=== Workstations: logged-on users are not rebooted (2.30.0)'
$R = Invoke-TestRun 'ws-user' @{ T_CLIENT = 'web'; T_LOGGEDON = 'web-01:CORP\jdoe' } -Extra '-Live -Force -RebootAll'
Assert-That ($R.Rows['web-01'].Action -eq 'Skipped (user logged on)' -and $R.Rows['web-01'].LoggedOn -eq 'CORP\jdoe') 'workstation with a user: not rebooted, even with -RebootAll' "$(Get-Actions $R) | LoggedOn '$($R.Rows['web-01'].LoggedOn)'"
Assert-That ($R.Rows['web-02'].Status -eq 'Rebooted' -and $R.Rows['web-02'].LoggedOn -eq 'none') 'workstation with nobody logged on: rebooted' "$(Get-Actions $R) | LoggedOn '$($R.Rows['web-02'].LoggedOn)'"
Assert-That ($R.Rows['sql-01'].Status -eq 'Rebooted' -and $R.Rows['sql-01'].LoggedOn -eq '') 'servers: not checked, rebooted as before' "$(Get-Actions $R) | LoggedOn '$($R.Rows['sql-01'].LoggedOn)'"
Assert-That ($R.Code -eq 0) 'a user logged on is not a problem: exit code 0' "exit $($R.Code)"
Assert-That ($R.Log -notmatch 'jdoe' -and $R.Log -match 'SKIPPED - a user is logged on') 'debug log: says why, no user name' (($R.Log -split "`n" | Where-Object { $_ -match 'web-01|USER-' } | Select-Object -First 2) -join ' / ')
$R = Invoke-TestRun 'ws-unknown' @{ T_CLIENT = 'web'; T_LOGGEDON = 'web-01:Fail' }
Assert-That ($R.Rows['web-01'].Action -eq 'Skipped (logged-on users unknown)' -and $R.Rows['web-01'].Error -match 'RPC server is unavailable') 'users not readable: not rebooted, reason in the report' "$(Get-Actions $R) | $($R.Rows['web-01'].Error)"
Assert-That ($R.Code -ne 0) 'users not readable: needs attention (exit code not 0)' "exit $($R.Code)"
$R = Invoke-TestRun 'ws-late' @{ T_CLIENT = 'web'; T_LOGONLATE = 'web-02:CORP\late' }
Assert-That ($R.Rows['web-02'].Action -eq 'Skipped (user logged on)' -and $R.Rows['web-01'].Status -eq 'Rebooted') 'user logs on after the pre-check: checked again right before the reboot' (Get-Actions $R)

Write-Host '=== Dry run'
$R = Invoke-TestRun 'dryrun' -Extra '' -Prelude "Write-Error 'oldhost-77 typed in this console before the run' -ErrorAction SilentlyContinue; "
Assert-That (@($R.Rows.Values | Where-Object { $_.Action -eq 'DryRun (simulated)' }).Count -eq 4) 'all 4 simulated' (Get-Actions $R)
Assert-That ($R.Log -match 'lock\.taken' -eq $false -and @(Get-ChildItem -LiteralPath $R.LockDir -File).Count -eq 0) 'no run markers written'
Assert-That ($R.Code -eq 0) 'clean dry run: exit code 0 (no pre-flight blocker)' "exit $($R.Code)"
Assert-That ($R.Log -notmatch 'oldhost-77' -and $R.Log -match '1 older record\(s\) from before the run left out') 'console errors from before the run not in the debug log'
Assert-That ($R.Rows['sql-01'].FailBack -match 'would fail back' -and $R.Log -notmatch 'TEST: Move-AgToHome') 'dry run: fail back only announced'

Write-Host '=== SQL error before any change'
$R = Invoke-TestRun 'sql-untouched' @{ T_SQL = 'untouched' }
Assert-That ($R.Rows['sql-01'].Action -eq 'Skipped (SQL error)' -and $R.Rows['sql-02'].Action -eq 'Skipped (SQL error)') 'both SQL nodes skipped' (Get-Actions $R)
Assert-That ($R.Rows['web-01'].Status -eq 'Rebooted' -and $R.Rows['web-02'].Status -eq 'Rebooted') 'other waves still rebooted'
Assert-That ($R.Code -eq 3) 'exit code 3 (attention)' "exit $($R.Code)"

Write-Host '=== SQL error after a change'
$R = Invoke-TestRun 'sql-touched' @{ T_SQL = 'touched' }
Assert-That ($R.Rows['sql-01'].Action -eq 'Error' -and $R.Rows['sql-02'].Action -eq 'Skipped (SQL_AG stopped)') 'node with the error = Error, next SQL node not touched' (Get-Actions $R)
Assert-That ($R.Rows['sql-01'].FailBack -match 'NOT failed back: .*SQL_AG work was stopped' -and $R.Log -notmatch 'TEST: Move-AgToHome') 'SQL_AG stopped: no fail back, says why' $R.Rows['sql-01'].FailBack

Write-Host '=== Fail back not possible'
$R = Invoke-TestRun 'failback-fail' @{ T_FAILBACKFAIL = '1' }
Assert-That (@($R.Rows.Values | Where-Object { $_.Status -eq 'Rebooted' }).Count -eq 4) 'all 4 servers still Rebooted' (Get-Actions $R)
Assert-That ($R.Rows['sql-01'].FailBack -match 'FAILED: .*not ready') 'FailBack column says FAILED and why' $R.Rows['sql-01'].FailBack
Assert-That ($R.Code -eq 3 -and $R.Log -match '!! SQL fail back') 'exit code 3, listed under attention' "exit $($R.Code)"

Write-Host '=== SQL cluster with a Failed role (offline quorum witness)'
$R = Invoke-TestRun 'cluster-failed' @{ T_CLUSTERFAILED = '1' }
Assert-That ($R.Rows['sql-01'].Action -eq 'Skipped (SQL cluster check)' -and $R.Rows['sql-02'].Action -eq 'Skipped (SQL cluster check)') 'both SQL nodes skipped before anything is paused' (Get-Actions $R)
Assert-That ($R.Log -notmatch 'TEST: Enter-SqlMaintenance') 'no SQL maintenance started'
Assert-That ($R.Rows['web-01'].Status -eq 'Rebooted' -and $R.Rows['web-02'].Status -eq 'Rebooted') 'other waves still rebooted'
Assert-That ($R.Code -eq 3 -and $R.Log -match '!! SQL cluster: .*Failed state: Cluster Group') 'exit code 3, the Failed role named in the attention list' "exit $($R.Code)"

Write-Host '=== SCCM installing, done before the end of the run'
$R = Invoke-TestRun 'sccm-late' @{ T_SCCMBUSY = 'web-01' }
Assert-That ($R.Log -match 'web-01|SRV-\d+' -and $R.Console -match 'DEFERRED') 'server deferred in its wave'
Assert-That ($R.Rows['web-01'].Status -eq 'Rebooted') 'rebooted after the last wave' (Get-Actions $R)
Assert-That ($R.Code -eq 0) 'exit code 0' "exit $($R.Code)"

Write-Host '=== SCCM still installing after the wait'
$R = Invoke-TestRun 'sccm-never' @{ T_SCCMBUSY = 'web-01'; T_SCCMNEVER = '1' }
Assert-That ($R.Rows['web-01'].Action -eq 'Skipped (SCCM busy)' -and $R.Rows['web-01'].Status -ne 'Rebooted') 'skipped, not rebooted' (Get-Actions $R)
Assert-That ($R.Rows['web-02'].Status -eq 'Rebooted') 'the rest is rebooted'
Assert-That ($R.Code -eq 3 -and $R.Console -match 'SCCM .*still installing updates') 'ATTENTION with the SCCM reason' "exit $($R.Code)"

Write-Host '=== Another run holds a server'
$R = Invoke-TestRun 'lock' -Before { param($Dir) "RunId=OTHER-RUN`r`nHost=OTHERHOST`r`nUser=DOM\other" | Set-Content -LiteralPath (Join-Path $Dir 'web-02.corp.example.lock') -Encoding Ascii }
Assert-That ($R.Rows['web-02'].Action -eq 'Skipped (locked by another run)') 'that server skipped' (Get-Actions $R)
Assert-That ($R.Rows['web-01'].Status -eq 'Rebooted') 'the other servers rebooted'
$Left = @(Get-ChildItem -LiteralPath $R.LockDir -File | ForEach-Object { $_.Name })
Assert-That ($Left.Count -eq 1 -and $Left[0] -eq 'web-02.corp.example.lock') "only the other run's marker is left" ($Left -join ', ')
Assert-That ($R.Log -notmatch 'OTHERHOST|DOM\\other') "other run's host and account not in the debug log"

Write-Host '=== Server answers late after the reboot (second restart)'
$R = Invoke-TestRun 'late-boot' @{ T_FLAKY = 'web-02' }
Assert-That ($R.Rows['web-02'].Status -eq 'Rebooted') 'reported Rebooted, not Unreachable' (Get-Actions $R)
Assert-That ($R.Log -match 'Booted again after the confirmed reboot') 'second boot noted'

Write-Host '=== -Debug mails the debug files'
$R = Invoke-TestRun 'debug-mail' -Extra '-Live -Force -Debug'
$Mail = if (Test-Path -LiteralPath $R.MailFile) { Get-Content -LiteralPath $R.MailFile -Raw | ConvertFrom-Json } else { $null }
Assert-That ($null -ne $Mail) 'mail sent' ($R.Console -split "`n" | Where-Object { $_ -match 'Debug:' } | Out-String)
Assert-That ($Mail -and @($Mail.Attachments) -contains 'run.log' -and @($Mail.Attachments) -contains 'summary_report.html' -and -not (@($Mail.Attachments) -match '\.zip$')) 'each bundle file attached, no zip' "$($Mail.Attachments -join ', ')"
Assert-That ($Mail -and $Mail.Subject -notmatch 'web-|sql-|corp\.example') 'subject without real names' $Mail.Subject
Assert-That ($Mail -and $Mail.Subject -match ' \| Staged-Reboot\.ps1 -CsvPath \S+ .*-Live -Force -Debug$') 'subject ends with the command line that was run (2.27.0)' $Mail.Subject
Assert-That ($R.Log -match 'INFO  \[INIT\] Command line: Staged-Reboot\.ps1 -CsvPath \S+ .*-Live -Force -Debug') 'log: the command line at the start' (($R.Log -split "`n" | Select-Object -First 8) -join ' / ')
$R = Invoke-TestRun 'f5alive-path' -Extra '-F5AliveFile .\urls.txt -Debug'
$Mail = if (Test-Path -LiteralPath $R.MailFile) { Get-Content -LiteralPath $R.MailFile -Raw | ConvertFrom-Json } else { $null }
Assert-That (($R.Console -replace '\s+', ' ') -match 'warm-up URL list is -F5WarmUrlsFile') 'a list file given as -F5AliveFile: names -F5WarmUrlsFile' $R.Console
Assert-That ($Mail -and $Mail.Subject -match 'INCOMPLETE \| Staged-Reboot\.ps1 .*-F5AliveFile \.\\urls\.txt') 'run stopped at the start: the subject still shows the command line' $Mail.Subject

Write-Host '=== -InstallOnly (no SCCM client / SCCM error)'
$Msu = Join-Path $Work 'windows11.0-kb5099999-x64.msu'
'fake update' | Set-Content -LiteralPath $Msu -Encoding Ascii
$Builds = Join-Path $Work 'install_builds.csv'   # not expected_builds.csv: the script would pick that up in later tests
@('os,build,kb,released,files', "Windows Server 2025,26100.40000,KB5099999,2026-12-08,`"$Msu`"") | Set-Content -LiteralPath $Builds -Encoding Ascii
$InstallEnv = @{ T_NOPENDING = '1'; T_SCCMNOCLIENT = 'web-01'; T_SCCMERROR = 'web-02'; T_INSTALLFAIL = 'web-02'; T_SCCMWAITING = 'sql-01' }
$R = Invoke-TestRun 'install' $InstallEnv -Extra "-Live -Force -InstallOnly -ExpectedBuildsPath '$Builds'"
Assert-That ($R.Rows['web-01'].Action -eq 'Installed (reboot pending)') 'no SCCM client: installed' (Get-Actions $R)
Assert-That ($R.Rows['web-02'].Action -like 'Install FAILED (0x800F0823*') 'SCCM error + DISM error: FAILED with the reason' (Get-Actions $R)
Assert-That ($R.Rows['sql-01'].Action -eq 'Install skipped (SCCM has KB5099999 WaitServiceWindow - not installed yet)') 'SCCM lists the update (waiting): left alone, says which state' (Get-Actions $R)
Assert-That ($R.Rows['sql-02'].Action -eq 'Installed (reboot pending)') 'SCCM lists nothing although behind (not deployed): installed' (Get-Actions $R)
Assert-That ($R.Console -notmatch 'TEST: REBOOT' -and $R.Console -notmatch 'Enter-SqlMaintenance') 'nothing rebooted, no SQL touched'
Assert-That ($R.Code -eq 3 -and $R.Console -match 'Install .*FAILED') 'exit 3, ATTENTION names the failed install' "exit $($R.Code)"
Assert-That (@(Get-ChildItem -LiteralPath $R.LockDir -File).Count -eq 0) 'run markers removed at the end'

Write-Host '=== -InstallOnly: a pending reboot is not this update while SCCM still has it queued'
$R = Invoke-TestRun 'install-queued' @{ T_SCCMWAITING = 'sql-01' } -Extra "-Live -Force -InstallOnly -ExpectedBuildsPath '$Builds'"
Assert-That ($R.Rows['sql-01'].Action -eq 'Install skipped (SCCM has KB5099999 WaitServiceWindow - not installed yet)') 'pending reboot + update queued in SCCM: not "waiting for a reboot"' (Get-Actions $R)
Assert-That ($R.Rows['sql-02'].Action -eq 'Install not needed (update waiting for a reboot)') 'pending reboot, SCCM lists nothing: waiting for a reboot (as before)' (Get-Actions $R)
Assert-That ($R.Rows['sql-01'].BuildCheck -eq 'BEHIND - KB5099999 WaitServiceWindow in SCCM (not installed yet)' -and $R.Rows['sql-01'].BuildAttention -eq 'True') 'build check names the queued update and needs attention' "$($R.Rows['sql-01'].BuildCheck) / $($R.Rows['sql-01'].BuildAttention)"
Assert-That ($R.Code -eq 3 -and $R.Log -match '!! Build .*KB5099999 WaitServiceWindow in SCCM') 'not SUCCESS: exit 3, ATTENTION names the queued update' "exit $($R.Code)"

Write-Host '=== -InstallOnly dry run'
$R = Invoke-TestRun 'install-dry' $InstallEnv -Extra "-InstallOnly -ExpectedBuildsPath '$Builds'"
Assert-That ($R.Rows['web-01'].Action -eq 'DryRun (would install)' -and $R.Rows['web-02'].Action -eq 'DryRun (would install)' -and $R.Rows['sql-02'].Action -eq 'DryRun (would install)') 'all 3 would install' (Get-Actions $R)
Assert-That ($R.Log -match 'Would copy and install .*not deployed to it') 'says why sql-02 gets it'
Assert-That ($R.Console -notmatch 'TEST: INSTALL') 'nothing installed'

Write-Host '=== -InstallOnly without update files'
$Old = Join-Path $Work 'expected_builds_old.csv'
@('os,build,kb,released', 'Windows Server 2025,26100.40000,KB5099999,2026-12-08') | Set-Content -LiteralPath $Old -Encoding Ascii
$R = Invoke-TestRun 'install-nofiles' $InstallEnv -Extra "-Live -Force -InstallOnly -ExpectedBuildsPath '$Old'"
Assert-That ($R.Code -ne 0 -and $R.Console -match 'Update-ExpectedBuilds' -and $R.Console -notmatch 'TEST: INSTALL') 'stops before any change and names Update-ExpectedBuilds.ps1' "exit $($R.Code)"

Write-Host '=== -InstallOnly with a kb that is not KB + digits'
$BadKb = Join-Path $Work 'expected_builds_badkb.csv'
@('os,build,kb,released,files', "Windows Server 2025,26100.40000,KB1&calc,2026-12-08,`"$Msu`"") | Set-Content -LiteralPath $BadKb -Encoding Ascii
$R = Invoke-TestRun 'install-badkb' $InstallEnv -Extra "-Live -Force -InstallOnly -ExpectedBuildsPath '$BadKb'"
Assert-That ($R.Code -ne 0 -and $R.Console -match 'is not like KB5012345' -and $R.Console -notmatch 'TEST: INSTALL') 'stops before any change' "exit $($R.Code)"

Write-Host '=== ExpectedBuildsPath from the settings file'
$SettingsFile = Join-Path $Work 'Staged-Reboot.settings.psd1'
$SettingsText = [System.IO.File]::ReadAllText($SettingsFile)
try {
    $SettingsText.Replace('@{', "@{ ExpectedBuildsPath = '$Builds';") | Set-Content -LiteralPath $SettingsFile -Encoding Ascii
    $R = Invoke-TestRun 'builds-settings' $InstallEnv -Extra '-InstallOnly'
    Assert-That ($R.Log -match 'No -ExpectedBuildsPath given: using .* \(settings file\)' -and $R.Rows['web-01'].Action -eq 'DryRun (would install)') 'the settings file names the expected builds file' (Get-Actions $R)
    $SettingsText.Replace('@{', "@{ ExpectedBuildsPath = '$(Join-Path $Work 'missing_builds.csv')';") | Set-Content -LiteralPath $SettingsFile -Encoding Ascii
    $R = Invoke-TestRun 'builds-settings-missing' $InstallEnv -Extra '-Live -Force -InstallOnly'
    Assert-That ($R.Code -ne 0 -and $R.Console -match 'ExpectedBuildsPath in the settings file\) not found' -and $R.Console -notmatch 'TEST: INSTALL') 'file in the settings file missing: stops before any change' "exit $($R.Code)"
} finally {
    [System.IO.File]::WriteAllText($SettingsFile, $SettingsText)
}

# F5 wave + app check: web-01, web-02 in one F5_Drain wave, app-01 after it
$F5Csv = Join-Path $Work 'f5_waves.csv'
@('servername,wave,checkurl', 'web-01,Wave1_F5_Drain,', 'web-02,Wave1_F5_Drain,', 'app-01,Wave2_App,http://app-01/health') | Set-Content -LiteralPath $F5Csv -Encoding Ascii
# IsAlive folders: <T_F5DIR>\<node>\<folder>\IsAlive.aspx (stub of Get-F5Root)
$F5FoldersFile = Join-Path $Work 'f5_folders.txt'
@('CRM\CRM', '', 'wwwroot\Config\') | Set-Content -LiteralPath $F5FoldersFile -Encoding Ascii
function New-F5Site { param([string]$Node, [string]$Folder, [string]$File = 'IsAlive.aspx')
    $D = Join-Path (Join-Path $env:T_F5DIR $Node) $Folder
    $null = New-Item -Path $D -ItemType Directory -Force
    'ok' | Set-Content -LiteralPath (Join-Path $D $File) }
# The files under one node, e.g. "CRM\CRM\IsAlive.aspx|wwwroot\Config\IsAlive.aspx"
function Get-F5Files { param([string]$Dir, [string]$Node)
    $Base = Join-Path $Dir $Node
    (@(Get-ChildItem -LiteralPath $Base -Recurse -File | ForEach-Object { $_.FullName.Substring($Base.Length + 1) } | Sort-Object)) -join '|' }
$F5Setup = { param($Lock) foreach ($N in 'web-01', 'web-02') { foreach ($F in 'CRM\CRM', 'wwwroot\Config') { New-F5Site $N $F } } }
$F5Arg   = "-F5FoldersFile '$F5FoldersFile'"
$F5Extra = "-Live -Force -F5DrainSeconds 0 -F5MonitorSettleSeconds 0 $F5Arg"
$F5InPool = 'CRM\CRM\IsAlive.aspx|wwwroot\Config\IsAlive.aspx'

Write-Host '=== App check passes: F5 nodes back in the pool'
$R = Invoke-TestRun 'app-ok' @{ T_F5DIR = (Join-Path $Work 'f5_app-ok') } -Extra $F5Extra -CsvFile $F5Csv -Before $F5Setup
Assert-That (@($R.Rows.Values | Where-Object { $_.Status -eq 'Rebooted' }).Count -eq 3) 'all 3 rebooted' (Get-Actions $R @('web-01', 'web-02', 'app-01'))
Assert-That ($R.Rows['web-01'].F5State -eq 'InPool' -and $R.Rows['web-02'].F5State -eq 'InPool' -and $R.Rows['web-01'].AppAfter -like 'OK*' -and $R.Rows['app-01'].AppAfter -like 'OK*') 'F5 nodes InPool, app check OK'
Assert-That ($R.Code -eq 0) 'exit code 0' "exit $($R.Code)"
Assert-That ((Get-F5Files (Join-Path $Work 'f5_app-ok') 'web-01') -eq $F5InPool -and (Get-F5Files (Join-Path $Work 'f5_app-ok') 'web-02') -eq $F5InPool) 'IsAlive.aspx back in both folders of both nodes' (Get-F5Files (Join-Path $Work 'f5_app-ok') 'web-01')
Assert-That (([regex]::Matches($R.Log, '2 folder\(s\) restored')).Count -eq 2) 'each node: 2 folder(s) restored'

Write-Host '=== App check fails on the first F5 node'
$R = Invoke-TestRun 'app-fail' @{ T_F5DIR = (Join-Path $Work 'f5_app-fail'); T_APPFAIL = 'web-01' } -Extra $F5Extra -CsvFile $F5Csv -Before $F5Setup
Assert-That ($R.Rows['web-01'].Status -eq 'Rebooted' -and $R.Rows['web-01'].F5State -eq 'DRAINED' -and $R.Rows['web-01'].AppAfter -like 'FAILED*') 'failing node rebooted but kept OUT of the pool' "$($R.Rows['web-01'].F5State) / $($R.Rows['web-01'].AppAfter)"
Assert-That ($R.Rows['web-02'].Action -eq 'Skipped (wave stopped)' -and $R.Rows['web-02'].F5State -eq 'InPool') 'next F5 node not touched' (Get-Actions $R @('web-01', 'web-02', 'app-01'))
Assert-That ($R.Rows['app-01'].Status -eq 'Rebooted') 'the next wave still runs'
Assert-That ($R.Code -eq 3 -and $R.Console -match 'App .*FAILED.*kept OUT of the F5 pool') 'exit 3, ATTENTION names the app check' "exit $($R.Code)"
Assert-That ((Get-F5Files (Join-Path $Work 'f5_app-fail') 'web-01') -eq 'CRM\CRM\IsAliveFalse.aspx|wwwroot\Config\IsAliveFalse.aspx') 'failing node: both folders stay IsAliveFalse.aspx' (Get-F5Files (Join-Path $Work 'f5_app-fail') 'web-01')
Assert-That ($R.Console -match 'Rename IsAliveFalse\.aspx back to IsAlive\.aspx') 'ATTENTION says how to restore by hand'

Write-Host '=== F5 folders: one folder already out of the pool from an earlier run'
$Dir = Join-Path $Work 'f5_pre-drained'
$R = Invoke-TestRun 'f5f-predrained' @{ T_F5DIR = $Dir } -Extra $F5Extra -CsvFile $F5Csv -Before { param($Lock) & $F5Setup $Lock; Rename-Item -LiteralPath (Join-Path $env:T_F5DIR 'web-01\CRM\CRM\IsAlive.aspx') -NewName 'IsAliveFalse.aspx' }
Assert-That ($R.Rows['web-01'].Status -eq 'Rebooted' -and (Get-F5Files $Dir 'web-01') -eq $F5InPool) 'drained and restored, the earlier-drained folder too' (Get-F5Files $Dir 'web-01')
Assert-That ($R.Log -match 'Already out of the pool') 'the earlier-drained folder is named in the log'

Write-Host '=== F5 folders: an IsAlive.aspx outside the list'
$Dir = Join-Path $Work 'f5_unlisted'
$R = Invoke-TestRun 'f5f-unlisted' @{ T_F5DIR = $Dir } -Extra $F5Extra -CsvFile $F5Csv -Before { param($Lock) & $F5Setup $Lock; New-F5Site 'web-01' 'Shop\Old' }
Assert-That ($R.Rows['web-01'].Action -eq 'Skipped (F5: IsAlive.aspx outside the list: Shop\Old)' -and $R.Rows['web-01'].Status -ne 'Rebooted') 'server skipped, not rebooted, says which folder' "$($R.Rows['web-01'].Action) / $($R.Rows['web-01'].Status)"
Assert-That ((Get-F5Files $Dir 'web-01') -eq 'CRM\CRM\IsAlive.aspx|Shop\Old\IsAlive.aspx|wwwroot\Config\IsAlive.aspx' -and $R.Rows['web-02'].Status -eq 'Rebooted' -and $R.Code -eq 3) 'nothing renamed on it, the other node rebooted, exit 3' "$(Get-F5Files $Dir 'web-01') / exit $($R.Code)"

Write-Host '=== F5 folders: backup copies are ignored (2.28.0)'
$Dir = Join-Path $Work 'f5_copy'
$CopySetup = { param($Lock) & $F5Setup $Lock; New-F5Site 'web-01' 'wwwroot\Config - Copy'; New-F5Site 'web-02' 'CRMCopy\CRM' }
$R = Invoke-TestRun 'f5f-copy' @{ T_F5DIR = $Dir } -Extra $F5Extra -CsvFile $F5Csv -Before $CopySetup
Assert-That ($R.Rows['web-01'].Status -eq 'Rebooted' -and $R.Rows['web-02'].Status -eq 'Rebooted' -and $R.Code -eq 0) 'default list (*Copy*, *Backup*): both nodes rebooted, exit 0' "$($R.Rows['web-01'].Action) / $($R.Rows['web-02'].Action) / exit $($R.Code)"
Assert-That ((Get-F5Files $Dir 'web-01') -eq 'CRM\CRM\IsAlive.aspx|wwwroot\Config - Copy\IsAlive.aspx|wwwroot\Config\IsAlive.aspx') 'the copy''s IsAlive.aspx is never renamed' (Get-F5Files $Dir 'web-01')
$Flat = $R.Log -replace '\s+', ' '
Assert-That ($Flat -match 'WARN .*\[F5\]\[[^\]]+\] ignored, not drained \(matches -F5IgnoreFolders \*Copy\*\): wwwroot\\Config - Copy') 'log: the ignored folder and the pattern, as a warning' (($R.Log -split "`n" | Where-Object { $_ -match 'ignored' } | Select-Object -First 2) -join ' / ')
Assert-That ($R.Rows['web-02'].Access -match 'F5 ignored: CRMCopy\\CRM') 'Access column: the ignored folder' $R.Rows['web-02'].Access
$R = Invoke-TestRun 'f5f-copy-off' @{ T_F5DIR = (Join-Path $Work 'f5_copy_off') } -Extra "$F5Extra -F5IgnoreFolders ''" -CsvFile $F5Csv -Before $CopySetup
Assert-That ($R.Rows['web-01'].Action -eq 'Skipped (F5: IsAlive.aspx outside the list: wwwroot\Config - Copy)') '-F5IgnoreFolders '''': a copy blocks the server again' $R.Rows['web-01'].Action
$R = Invoke-TestRun 'f5f-copy-listed' @{ T_F5DIR = (Join-Path $Work 'f5_copy_listed') } -Extra "$F5Extra -F5IgnoreFolders '*'" -CsvFile $F5Csv -Before $CopySetup
Assert-That ($R.Code -eq 1 -and ($R.Console -replace '\s+', ' ') -match '-F5IgnoreFolders: .*only wildcards') 'a pattern of only wildcards stops the run before any change' "exit $($R.Code)"

Write-Host '=== F5 folders: no listed folder on the server'
$Dir = Join-Path $Work 'f5_missing'
$R = Invoke-TestRun 'f5f-missing' @{ T_F5DIR = $Dir } -Extra $F5Extra -CsvFile $F5Csv -Before { param($Lock) foreach ($F in 'CRM\CRM', 'wwwroot\Config') { New-F5Site 'web-02' $F } }
Assert-That ($R.Rows['web-01'].Action -eq 'Skipped (F5: no listed IsAlive.aspx folder found)' -and $R.Rows['web-01'].Status -ne 'Rebooted') 'not drainable: skipped, not rebooted' "$($R.Rows['web-01'].Action) / $($R.Rows['web-01'].Status)"

Write-Host '=== F5 folders: both files in one folder'
$Dir = Join-Path $Work 'f5_both'
$R = Invoke-TestRun 'f5f-both' @{ T_F5DIR = $Dir } -Extra $F5Extra -CsvFile $F5Csv -Before { param($Lock) & $F5Setup $Lock; New-F5Site 'web-01' 'CRM\CRM' 'IsAliveFalse.aspx' }
Assert-That ($R.Rows['web-01'].Action -eq 'Error' -and $R.Rows['web-01'].Status -ne 'Rebooted' -and $R.Rows['web-01'].Error -match 'Both IsAlive\.aspx and IsAliveFalse\.aspx exist in: CRM\\CRM') 'error, not rebooted, names the folder' "$($R.Rows['web-01'].Action) / $($R.Rows['web-01'].Error)"
Assert-That ((Get-F5Files $Dir 'web-01') -eq 'CRM\CRM\IsAlive.aspx|CRM\CRM\IsAliveFalse.aspx|wwwroot\Config\IsAlive.aspx') 'nothing renamed' (Get-F5Files $Dir 'web-01')

Write-Host '=== F5 folders: dry run'
$Dir = Join-Path $Work 'f5_dry'
$R = Invoke-TestRun 'f5f-dry' @{ T_F5DIR = $Dir } -Extra $F5Arg -CsvFile $F5Csv -Before $F5Setup
Assert-That ($R.Log -match '\[DRY-RUN\]\[F5 DRAIN\]\[[^\]]+\] Would rename IsAlive\.aspx -> IsAliveFalse\.aspx in 2 folder\(s\)' -and (Get-F5Files $Dir 'web-01') -eq $F5InPool) 'dry run: announced, nothing renamed' (Get-F5Files $Dir 'web-01')
Assert-That ($R.Rows['web-01'].Access -match 'F5 folders 2/2 in pool') 'Access column: folders in pool' $R.Rows['web-01'].Access
# Relative list path, started from the script folder (2026-12-17: read from the user's profile folder)
$R = Invoke-TestRun 'f5f-relative' @{ T_F5DIR = (Join-Path $Work 'f5_rel') } -Extra "-F5FoldersFile .\$(Split-Path -Leaf $F5FoldersFile)" -CsvFile $F5Csv -Before $F5Setup -Prelude "Set-Location -LiteralPath '$Work'; "
Assert-That ($R.Code -eq 0 -and $R.Rows['web-01'].Access -match 'F5 folders 2/2 in pool') 'relative -F5FoldersFile: read from the current folder' "exit $($R.Code): $(($R.Console -split "`n" | Where-Object { $_ -match 'F5FoldersFile' } | Select-Object -First 2) -join ' / ')"

Write-Host '=== F5 warm-up passes'
$WarmExtra = "$F5Extra -F5HealthPorts 9001,9002"
$Dir = Join-Path $Work 'f5w_ok'
$R = Invoke-TestRun 'f5w-ok' @{ T_F5DIR = $Dir } -Extra $WarmExtra -CsvFile $F5Csv -Before $F5Setup
Assert-That ($R.Console -match 'TEST: WARM web-01\S* exe=False targets=2' -and (Get-F5Files $Dir 'web-01') -eq $F5InPool -and $R.Code -eq 0) 'warm-up on the server, then back in the pool, exit 0' "exit $($R.Code)"

Write-Host '=== F5 warm-up: one target fails the first round'
$Dir = Join-Path $Work 'f5w_flaky'
$R = Invoke-TestRun 'f5w-flaky' @{ T_F5DIR = $Dir; T_WARMFLAKY = 'web-01' } -Extra "$WarmExtra -F5WakeUpExe C:\x\w.exe" -CsvFile $F5Csv -Before $F5Setup
Assert-That ($R.Console -match 'TEST: WARM web-01\S* exe=True targets=2' -and $R.Console -match 'TEST: WARM web-01\S* exe=False targets=1') 'exe only once; the second round asks only the failed target'
Assert-That ($R.Rows['web-01'].F5State -eq 'InPool' -and (Get-F5Files $Dir 'web-01') -eq $F5InPool) 'passes in the second round: back in the pool'

Write-Host '=== F5 warm-up fails'
$Dir = Join-Path $Work 'f5w_fail'
$R = Invoke-TestRun 'f5w-fail' @{ T_F5DIR = $Dir; T_WARMFAIL = 'web-01' } -Extra $WarmExtra -CsvFile $F5Csv -Before $F5Setup
Assert-That ($R.Rows['web-01'].Status -eq 'Rebooted' -and $R.Rows['web-01'].F5State -eq 'DRAINED' -and $R.Rows['web-01'].AppAfter -like 'F5 warm-up FAILED: 2 of 2 not OK*') 'rebooted, kept OUT of the pool, says why' "$($R.Rows['web-01'].F5State) / $($R.Rows['web-01'].AppAfter)"
Assert-That ($R.Rows['web-02'].Action -eq 'Skipped (wave stopped)' -and $R.Code -eq 3 -and (Get-F5Files $Dir 'web-01') -eq 'CRM\CRM\IsAliveFalse.aspx|wwwroot\Config\IsAliveFalse.aspx') 'wave stopped, exit 3, folders stay IsAliveFalse.aspx' "$($R.Rows['web-02'].Action) / exit $($R.Code)"

Write-Host '=== F5 warm-up: WinRM down after the reboot'
$Dir = Join-Path $Work 'f5w_winrm'
$R = Invoke-TestRun 'f5w-winrm' @{ T_F5DIR = $Dir; T_WARMWINRM = 'web-01' } -Extra $WarmExtra -CsvFile $F5Csv -Before $F5Setup
Assert-That ($R.Rows['web-01'].F5State -eq 'DRAINED' -and $R.Rows['web-01'].AppAfter -match 'WinRM' -and $R.Rows['web-02'].Action -eq 'Skipped (wave stopped)') 'kept OUT of the pool, names WinRM, wave stopped' $R.Rows['web-01'].AppAfter

Write-Host '=== F5 warm-up: dry run'
$Dir = Join-Path $Work 'f5w_pre'
$R = Invoke-TestRun 'f5w-pre' @{ T_F5DIR = $Dir; T_WINRMPRE = 'web-02' } -Extra "$F5Arg -F5HealthPorts 9001" -CsvFile $F5Csv -Before $F5Setup
Assert-That ($R.Console -match 'Pre-flight web-02.*WinRM not reachable' -and $R.Code -eq 3) 'WinRM down found in the dry run' "exit $($R.Code)"
Assert-That ($R.Log -match '\[DRY-RUN\]\[F5 WARM\]' -and $R.Console -notmatch 'TEST: WARM') 'dry run: warm-up announced, not run'

Write-Host '=== F5 folders: start checks'
$R = Invoke-TestRun 'f5f-needlist' -Extra '' -CsvFile $F5Csv
Assert-That ($R.Console -match 'F5_Drain waves need -F5FoldersFile') 'F5_Drain wave without the folder list: refused'
$R = Invoke-TestRun 'f5f-nofile' -Extra "-F5FoldersFile '$(Join-Path $Work 'nope.txt')'" -CsvFile $F5Csv
Assert-That ($R.Console -match '-F5FoldersFile not found') 'folder list file missing: refused'
$R = Invoke-TestRun 'f5f-portsonly' -Extra '-F5HealthPorts 9001'
Assert-That ($R.Console -match 'need -F5FoldersFile') 'warm-up settings without the folder list: refused'

Write-Host '=== Pre-flight in a dry run'
$R = Invoke-TestRun 'preflight' @{ T_BLOCKED = 'sql-01:1433,web-02:5985' } -Extra ''
Assert-That ($R.Code -eq 3 -and $R.Console -match 'Pre-flight sql-01.*SQL port TCP 1433') 'blocked SQL port = ATTENTION in the dry run' "exit $($R.Code)"
Assert-That ($R.Console -notmatch 'Pre-flight web-02' -and $R.Log -match 'WinRM BLOCKED') 'WinRM blocked alone is shown, not a blocker'
Assert-That ($R.Rows['sql-01'].Access -match 'SQL 1433 BLOCKED') 'report column Access' $R.Rows['sql-01'].Access
$R = Invoke-TestRun 'preflight-app' @{ T_F5DIR = (Join-Path $Work 'f5_pre'); T_APPFAIL = 'web-02'; T_APPFAILBEFORE = '1' } -Extra $F5Arg -CsvFile $F5Csv -Before { param($Lock) foreach ($F in 'CRM\CRM', 'wwwroot\Config') { New-F5Site 'web-02' $F } }
Assert-That ($R.Console -match 'Pre-flight web-01.*no listed IsAlive\.aspx folder found' -and $R.Console -match 'Pre-flight web-02.*app check already fails') 'missing IsAlive folders and failing app found in the dry run'

Write-Host '=== Power cycle: start checks'
$VcArg = '-VCenter vc-01.corp.example'
$R = Invoke-TestRun 'pc-dry' -Extra "-PowerCycle web-01,sql-01 $VcArg"
Assert-That ($R.Code -eq 0) 'dry run, both VMs found: exit 0' "exit $($R.Code)"
Assert-That (([regex]::Matches($R.Log, '\[PowerCycle\]\[[^\]]+\] VM [^:]+: PoweredOn, VMware Tools running')).Count -eq 2) 'both VMs checked in vCenter'
Assert-That ($R.Log -match 'TEST: disconnect') 'disconnected from vCenter at the end'
Assert-That ($R.Log -notmatch 'vc-01|vm-web-01|vm-sql-01|corp\.example') 'vCenter and VM names sanitized in the debug log'
$R = Invoke-TestRun 'pc-missing' @{ T_VMMISSING = 'web-01' } -Extra "-Live -Force -PowerCycle web-01 $VcArg"
Assert-That ($R.Rows['web-01'].Action -eq 'Skipped (power cycle: VM not found in vCenter)') 'VM not found: skipped, says why' $R.Rows['web-01'].Action
Assert-That ($R.Console -notmatch 'TEST: REBOOT web-01' -and $R.Console -notmatch 'TEST: SHUTDOWN web-01') 'VM not found: not restarted the normal way either'
Assert-That ($R.Code -eq 3 -and $R.Rows['web-02'].Status -eq 'Rebooted') 'exit 3 (attention); the other servers are rebooted' "exit $($R.Code), web-02 $($R.Rows['web-02'].Status)"
$R = Invoke-TestRun 'pc-notools' @{ T_VMNOTOOLS = 'web-01' } -Extra "-PowerCycle web-01 $VcArg"
Assert-That ($R.Rows['web-01'].Action -eq 'Skipped (power cycle: VMware Tools not running (a guest shutdown needs it))') 'Tools not running: skipped, says why' $R.Rows['web-01'].Action
$R = Invoke-TestRun 'pc-vcfail-live' @{ T_VCENTERFAIL = '1' } -Extra "-Live -Force -PowerCycle web-01 $VcArg"
Assert-That ($R.Code -ne 0 -and $R.Console -match 'vCenter not reachable' -and $R.Console -notmatch 'TEST: REBOOT') 'live, vCenter not reachable: stops before any change' "exit $($R.Code)"
$R = Invoke-TestRun 'pc-vcfail-dry' @{ T_VCENTERFAIL = '1' } -Extra "-PowerCycle web-01 $VcArg"
Assert-That ($R.Rows['web-01'].Action -eq 'Skipped (power cycle: vCenter not reachable)' -and $R.Code -eq 3) 'dry run, vCenter not reachable: shown per server, exit 3' "$($R.Rows['web-01'].Action), exit $($R.Code)"
$R = Invoke-TestRun 'pc-sso-hint' @{ T_VCENTERFAIL = 'Could not determine user name and/or password for server vc-01.' } -Extra "-PowerCycle web-01 $VcArg"
Assert-That (($R.Console -replace '\s+', ' ') -match 'save a vCenter credential file.*-VCenterCredentialFile') 'Windows sign-in refused by vCenter: says to use a credential file'

Write-Host '=== Power cycle: vCenter credential file (2.27.0)'
$VcCredFile = Join-Path $Work 'vc.cred'
New-Object System.Management.Automation.PSCredential('CORP\vcsvc', (ConvertTo-SecureString 'TestOnly-1' -AsPlainText -Force)) | Export-Clixml -LiteralPath $VcCredFile
$R = Invoke-TestRun 'pc-cred' -Extra "-PowerCycle web-01 $VcArg -VCenterCredentialFile '$VcCredFile'"
Assert-That ($R.Code -eq 0 -and $R.Console -match 'TEST: connected to vc-01\S* with credential CORP\\vcsvc') 'credential file: vCenter signed in with its account' "exit $($R.Code)"
Assert-That ($R.Log -notmatch 'vcsvc|TestOnly' -and $R.Log -match 'VCACCOUNT') 'vCenter account sanitized in the debug log (VCACCOUNT), password never logged'
$BadCred = Join-Path $Work 'vc-bad.cred'
'not a credential' | Export-Clixml -LiteralPath $BadCred
$R = Invoke-TestRun 'pc-cred-bad-live' -Extra "-Live -Force -PowerCycle web-01 $VcArg -VCenterCredentialFile '$BadCred'"
$Flat = $R.Console -replace '\s+', ' '
Assert-That ($R.Code -ne 0 -and $Flat -match 'vCenter credential file does not hold a credential' -and $Flat -notmatch 'Is PowerCLI installed' -and $R.Console -notmatch 'TEST: REBOOT') 'live, bad credential file: stops before any change, says why' "exit $($R.Code)"
$R = Invoke-TestRun 'pc-cred-bad-dry' -Extra "-PowerCycle web-01 $VcArg -VCenterCredentialFile '$BadCred'"
Assert-That ($R.Rows['web-01'].Action -eq 'Skipped (power cycle: vCenter not reachable)' -and $R.Console -notmatch 'TEST: connected') 'dry run, bad credential file: no sign-in, shown per server' $R.Rows['web-01'].Action
$R = Invoke-TestRun 'pc-cred-missing' -Extra "-PowerCycle web-01 $VcArg -VCenterCredentialFile '$(Join-Path $Work 'nope.cred')'"
Assert-That ($R.Console -match 'vCenter credential file not found' -and $R.Console -notmatch 'TEST: connected') 'credential file missing: refused'
$R = Invoke-TestRun 'pc-cred-unused' -Extra "-VCenterCredentialFile '$VcCredFile'"
Assert-That ($R.Code -eq 0 -and $R.Log -match 'vCenter credential file given, but no power cycle') 'credential file without a power cycle: not used' "exit $($R.Code)"

$R = Invoke-TestRun 'pc-novc' -Extra '-PowerCycle web-01'
Assert-That ($R.Code -ne 0 -and $R.Console -match 'needs -VCenter') 'no -VCenter: refused'
$R = Invoke-TestRun 'pc-unknown' -Extra "-PowerCycle web-01,web-09 $VcArg"
Assert-That ($R.Code -ne 0 -and $R.Console -match 'not in the CSV: web-09') 'a name not in the CSV: refused, names it'
$R = Invoke-TestRun 'pc-both' -Extra "-PowerCycle web-01 -PowerCycleAll $VcArg"
Assert-That ($R.Code -ne 0 -and $R.Console -match 'not both') '-PowerCycle with -PowerCycleAll: refused'
$R = Invoke-TestRun 'pc-install' -Extra "-InstallOnly -PowerCycleAll $VcArg"
Assert-That ($R.Code -ne 0 -and $R.Console -match 'never reboots') '-InstallOnly with a power cycle: refused'

Write-Host '=== Power cycle in the waves'
$R = Invoke-TestRun 'pc-live' @{ T_NOPENDING = '1' } -Extra "-Live -Force -PowerCycle web-01,sql-01 $VcArg"
Assert-That ($R.Rows['web-01'].Action -eq 'Power-cycled' -and $R.Rows['sql-01'].Action -eq 'Power-cycled') 'picked servers power-cycled although no reboot was pending' (Get-Actions $R)
Assert-That ($R.Rows['web-01'].RebootMethod -eq 'PowerCycle' -and $R.Rows['web-01'].Status -eq 'Rebooted') 'report: RebootMethod PowerCycle, boot verified' "$($R.Rows['web-01'].RebootMethod) / $($R.Rows['web-01'].Status)"
Assert-That ($R.Rows['web-02'].Action -eq 'Skipped (no reboot required)' -and $R.Rows['sql-02'].Action -eq 'Skipped (no reboot required)') 'servers not picked: the usual rule'
Assert-That ($R.Console -match 'TEST: SHUTDOWN web-01' -and $R.Console -match 'TEST: POWERON web-01' -and $R.Console -notmatch 'TEST: REBOOT web-01') 'guest shutdown + power on, no shutdown /r'
Assert-That ($R.Console -match '(?s)TEST: Enter-SqlMaintenance sql-01.*TEST: SHUTDOWN sql-01.*TEST: POWERON sql-01') 'SQL node: maintenance first, then the power cycle'
Assert-That ($R.Code -eq 0) 'exit 0' "exit $($R.Code)"
$R = Invoke-TestRun 'pc-all' -Extra "-Live -Force -PowerCycleAll $VcArg"
Assert-That (@($R.Rows.Values | Where-Object { $_.Action -eq 'Power-cycled' }).Count -eq 4) '-PowerCycleAll: all 4 power-cycled' (Get-Actions $R)
$R = Invoke-TestRun 'pc-neveroff' @{ T_VMNEVEROFF = 'sql-01' } -Extra "-Live -Force -PowerCycleAll $VcArg"
Assert-That ($R.Rows['sql-01'].Action -eq 'Error' -and $R.Rows['sql-01'].Error -match 'NOT powered off hard') 'VM never off: error, no hard power-off' "$($R.Rows['sql-01'].Action) / $($R.Rows['sql-01'].Error)"
Assert-That ($R.Console -notmatch 'TEST: POWERON sql-01') 'VM never off: not powered on either'
Assert-That ($R.Rows['sql-02'].Action -eq 'Skipped (SQL_AG stopped)') 'VM never off in a SQL_AG wave: no further SQL node touched' $R.Rows['sql-02'].Action
Assert-That ($R.Code -eq 3) 'exit 3' "exit $($R.Code)"
$ParCsv = Join-Path $Work 'pc_parallel.csv'
@('servername,wave', 'web-01,Wave1_App', 'web-02,Wave1_App') | Set-Content -LiteralPath $ParCsv -Encoding Ascii
$R = Invoke-TestRun 'pc-parallel' @{ T_VMNEVEROFF = 'web-02' } -Extra "-Live -Force -PowerCycleAll $VcArg" -CsvFile $ParCsv
Assert-That ($R.Rows['web-01'].Action -eq 'Power-cycled' -and $R.Rows['web-02'].Action -eq 'Error') 'parallel wave: one VM never off, the other one still power-cycled' (Get-Actions $R @('web-01', 'web-02'))
Assert-That ($R.Console -match '(?s)TEST: SHUTDOWN web-01.*TEST: SHUTDOWN web-02.*TEST: POWERON web-01') 'parallel wave: both shut down before the first power-on'
$R = Invoke-TestRun 'pc-startfail' @{ T_VMSTARTFAIL = 'web-01' } -Extra "-Live -Force -PowerCycle web-01 $VcArg"
Assert-That ($R.Rows['web-01'].Action -eq 'Error' -and $R.Rows['web-01'].Error -match 'powered OFF') 'power-on fails: error says the VM is powered off' $R.Rows['web-01'].Error
$R = Invoke-TestRun 'pc-dryrun' -Extra "-PowerCycle web-01 $VcArg"
Assert-That ($R.Rows['web-01'].Action -eq 'DryRun (simulated)' -and $R.Log -match '\[DRY-RUN\]\[PowerCycle\]' -and $R.Console -notmatch 'TEST: SHUTDOWN') 'dry run: power cycle only announced' $R.Rows['web-01'].Action
Write-Host '=== Power cycle, then one more restart (-PowerCycleThenRestart)'
$R = Invoke-TestRun 'pcr-live' @{ T_NOPENDING = '1' } -Extra "-Live -Force -PowerCycle web-01,sql-01 -PowerCycleThenRestart $VcArg"
Assert-That ($R.Rows['web-01'].Action -eq 'Power-cycled + restarted' -and $R.Rows['sql-01'].Action -eq 'Power-cycled + restarted') 'picked servers (parallel and SQL wave): power-cycled, then restarted' (Get-Actions $R)
Assert-That ($R.Console -match '(?s)TEST: POWERON web-01\S*.*TEST: REBOOT web-01' -and $R.Console -match '(?s)TEST: POWERON sql-01\S*.*TEST: REBOOT sql-01\S*.*TEST: Exit-SqlMaintenance sql-01') 'restart after the power-on; the SQL node is resumed only after it'
Assert-That (([regex]::Matches($R.Console, 'TEST: waited for web-01')).Count -eq 2 -and ([regex]::Matches($R.Console, 'TEST: waited for sql-01')).Count -eq 2) 'both boots waited for' $R.Console
Assert-That ($R.Rows['web-01'].Status -eq 'Rebooted' -and $R.Rows['sql-01'].Status -eq 'Rebooted') 'boot after the restart verified' "$($R.Rows['web-01'].Status) / $($R.Rows['sql-01'].Status)"
$W = $R.Rows['web-01']
Assert-That ($W.PowerOffAt -and $W.PowerOnAt -and $W.BootAfterPowerOn -and $W.RestartIssuedAt -and $W.BootAfterRestart -and $W.BootAfterRestart -ne $W.BootAfterPowerOn) 'report: off, on, boot, restart, boot - two different boots' "off $($W.PowerOffAt) on $($W.PowerOnAt) boot $($W.BootAfterPowerOn) restart $($W.RestartIssuedAt) boot $($W.BootAfterRestart)"
Assert-That ($R.Rows['web-02'].PowerOffAt -eq '' -and $R.Rows['web-02'].BootAfterRestart -eq '' -and $R.Console -notmatch 'TEST: REBOOT web-02') 'servers not picked: no restart, no power-cycle times'
Assert-That ($R.Code -eq 0) 'exit 0' "exit $($R.Code)"
$R = Invoke-TestRun 'pcr-noswitch' @{ T_NOPENDING = '1' } -Extra "-Live -Force -PowerCycle web-01 $VcArg"
Assert-That ($R.Rows['web-01'].Action -eq 'Power-cycled' -and $R.Console -notmatch 'TEST: REBOOT web-01' -and $R.Rows['web-01'].BootAfterPowerOn -and -not $R.Rows['web-01'].BootAfterRestart) 'without the switch: power cycle only, no restart' "$($R.Rows['web-01'].Action) / $($R.Rows['web-01'].BootAfterRestart)"
$R = Invoke-TestRun 'pcr-needpc' -Extra "-PowerCycleThenRestart $VcArg"
Assert-That ($R.Code -ne 0 -and $R.Console -match 'needs -PowerCycle') 'the switch without a power cycle: refused'
$R = Invoke-TestRun 'pcr-dry' -Extra "-PowerCycle web-01 -PowerCycleThenRestart $VcArg"
Assert-That ($R.Log -match '\[DRY-RUN\]\[PowerCycle\]\[[^\]]+\] Would .*then restart Windows once more' -and $R.Console -notmatch 'TEST: REBOOT web-01' -and $R.Console -notmatch 'TEST: SHUTDOWN') 'dry run: the restart is announced, nothing done'
$Dir = Join-Path $Work 'f5_pcr'
$R = Invoke-TestRun 'pcr-restartfail' @{ T_F5DIR = $Dir; T_REBOOTFAIL = 'web-01' } -Extra "$F5Extra -PowerCycle web-01 -PowerCycleThenRestart $VcArg" -CsvFile $F5Csv -Before $F5Setup
Assert-That ($R.Rows['web-01'].Action -eq 'Error' -and $R.Rows['web-01'].Error -match 'restart after the power cycle could not be issued') 'restart not issued: Error, says why' "$($R.Rows['web-01'].Action) / $($R.Rows['web-01'].Error)"
Assert-That ((Get-F5Files $Dir 'web-01') -eq $F5InPool) 'restart not issued: the working node is still put back into the F5 pool' (Get-F5Files $Dir 'web-01')
Assert-That ($R.Rows['web-02'].Action -eq 'Skipped (wave stopped)' -and $R.Code -eq 3) 'one-at-a-time wave: no further node; exit 3' "$($R.Rows['web-02'].Action), exit $($R.Code)"
Write-Host '=== Power cycle: BitLocker status before the shutdown'
$R = Invoke-TestRun 'pcb-on' @{ T_NOPENDING = '1'; T_BITLOCKER = 'web-01:On' } -Extra "-Live -Force -PowerCycle web-01,sql-01 $VcArg"
Assert-That ($R.Rows['web-01'].BitLocker -eq 'On (C:)' -and $R.Rows['sql-01'].BitLocker -eq 'Off') 'report column BitLocker for each picked server' "web-01 $($R.Rows['web-01'].BitLocker), sql-01 $($R.Rows['sql-01'].BitLocker)"
Assert-That ($R.Log -match 'BitLocker protection is ON' -and $R.Rows['web-01'].Action -eq 'Power-cycled') 'BitLocker on: a warning, the server is still power-cycled' $R.Rows['web-01'].Action
Assert-That ($R.Rows['web-02'].BitLocker -eq '' -and $R.Log -notmatch 'TEST: BITLOCKER web-02') 'servers not picked: not checked'
Assert-That ($R.Rows['web-01'].Access -match 'BitLocker On \(C:\)') 'BitLocker in the Access column' $R.Rows['web-01'].Access
$R = Invoke-TestRun 'pcb-dry' @{ T_BITLOCKER = 'web-01:Fail' } -Extra "-PowerCycle web-01 $VcArg"
Assert-That ($R.Rows['web-01'].BitLocker -like 'Unknown: *' -and $R.Code -eq 0) 'dry run: read too; a failed read is Unknown, not a blocker' "$($R.Rows['web-01'].BitLocker), exit $($R.Code)"
Write-Host '=== Default output folder: logs next to the script (2.26.1)'
$R = Invoke-TestRun 'outdir' -Extra '' -DefaultOutputDir
$Runs = @(Get-ChildItem -LiteralPath (Join-Path $Work 'logs') -Directory -Filter 'StagedReboot_*' -ErrorAction SilentlyContinue)
Assert-That ($R.Code -eq 0 -and $Runs.Count -eq 1 -and $R.Rows.Count -eq 4) 'no -OutputDir: the run folder goes to <script folder>\logs' "exit $($R.Code), $($Runs.Count) run folder(s), $($R.Rows.Count) rows"
Write-Host '=== Hardware check and the reboot wait for physical servers (2.26.0)'
$R = Invoke-TestRun 'hw-mix' @{ T_PHYSICAL = 'sql-01'; T_HWFAIL = 'web-02' }
Assert-That ($R.Rows['web-01'].Hardware -eq 'VM (VMware, Inc. VMware20,1)' -and $R.Rows['sql-01'].Hardware -eq 'Physical (HPE ProLiant DL380 Gen10)' -and $R.Rows['web-02'].Hardware -like 'Unknown: *') 'report column Hardware' (($R.Rows.Values | ForEach-Object { "$($_.Server)=$($_.Hardware)" }) -join '; ')
Assert-That ($R.Console -match 'TEST: waited for web-01[^ ]* \(timeout 30 min\)' -and $R.Console -match 'TEST: waited for sql-02[^ ]* \(timeout 30 min\)') 'VMs: the normal reboot limit' $R.Console
Assert-That ($R.Console -match 'TEST: waited for sql-01[^ ]* \(timeout 40 min\)' -and $R.Console -match 'TEST: waited for web-02[^ ]* \(timeout 40 min\)') 'physical and unknown: the physical-server limit' $R.Console
Assert-That ($R.Code -eq 0 -and @($R.Rows.Values | Where-Object { $_.Status -eq 'Rebooted' }).Count -eq 4) 'all rebooted' (Get-Actions $R)
$R = Invoke-TestRun 'hw-limits' @{ T_PHYSICAL = 'sql-01' } -Extra '-Live -Force -RebootTimeoutMinutes 60 -PhysicalRebootTimeoutMinutes 45'
Assert-That ($R.Console -match 'TEST: waited for sql-01[^ ]* \(timeout 60 min\)' -and $R.Console -match 'TEST: waited for web-01[^ ]* \(timeout 60 min\)') 'a normal limit above the physical one wins' $R.Console
$R = Invoke-TestRun 'hw-dry' @{ T_PHYSICAL = 'web-01' } -Extra ''
Assert-That ($R.Code -eq 0 -and $R.Rows['web-01'].Hardware -like 'Physical*' -and $R.Rows['sql-01'].Hardware -like 'VM*') 'dry run: hardware read too' "exit $($R.Code), $($R.Rows['web-01'].Hardware)"
Assert-That ($R.Log -match 'physical or unknown hardware: up to 40 min') 'dry run: says which servers get the longer wait' ''
$R = Invoke-TestRun 'hw-pc' @{ T_PHYSICAL = 'web-01'; T_VMMISSING = 'web-01'; T_NOPENDING = '1' } -Extra "-Live -Force -PowerCycle web-01 $VcArg"
Assert-That ($R.Rows['web-01'].Action -eq 'Skipped (power cycle: physical server (HPE ProLiant DL380 Gen10), not a VM)' -and $R.Console -notmatch 'TEST: REBOOT web-01') 'power cycle of a physical server: skipped, named physical' $R.Rows['web-01'].Action
$R = Invoke-TestRun 'pc-basic'
Assert-That (@($R.Rows.Values | Where-Object { $_.RebootMethod -eq 'Reboot' }).Count -eq 4) 'no power cycle asked: RebootMethod Reboot for all' (($R.Rows.Values | ForEach-Object { $_.RebootMethod }) -join ',')

Write-Host '=== SQL account is masked from the first log line (2.31.1)'
$CredFile = Join-Path $Work 'svc-patch.cred'   # the file name holds the account name, and it is on the command line
(New-Object System.Management.Automation.PSCredential('CORP\svc-patch', (ConvertTo-SecureString 'x' -AsPlainText -Force))) | Export-Clixml -LiteralPath $CredFile
$R = Invoke-TestRun 'sqlcred-name' -Extra "-Live -Force -SqlCredentialFile '$CredFile'"
$Hit = ($R.Log -split "`n" | Where-Object { $_ -match 'svc-patch' } | Select-Object -First 1)
Assert-That ($R.Log -match 'SQLACCOUNT\.cred' -and -not $Hit) 'no SQL account name in the debug log, also not in the command line' "$Hit"
Assert-That ($R.Console -notmatch 'SANITIZER FOUND') 'leak check clean: the bundle is zipped and mailed'

# ---- SECTIONS END ----
if ($global:TestResults.Failed -eq 0) { Remove-Item -LiteralPath $Work -Recurse -Force -ErrorAction SilentlyContinue }
else { Write-Host "  Test files kept for review: $Work" -ForegroundColor Yellow }
