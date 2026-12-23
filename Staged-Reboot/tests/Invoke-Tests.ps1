<#
.SYNOPSIS
    Runs all Staged-Reboot tests. Exit code 0 = all passed.
.DESCRIPTION
    Unit.Tests.ps1 - single functions with fake data (seconds).
    Run.Tests.ps1  - complete runs of a stubbed copy of the script (a few minutes).
    LocalUpdate.Tests.ps1 - Invoke-LocalUpdate.ps1: functions + dry runs
                     against a fake distribution point on 127.0.0.1.
    Nothing touches a real server. Windows PowerShell 5.1, no Pester.
    -Only Short: the unit tests plus a few full-run sections (dry run, the
    run mail and log, power cycle start checks, vCenter credential file) -
    about a minute, for a quick check; run All before a release.
.EXAMPLE
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Invoke-Tests.ps1
.EXAMPLE
    .\tests\Invoke-Tests.ps1 -Only Unit
#>
param([ValidateSet('All', 'Short', 'Unit', 'Run', 'Local')][string]$Only = 'All')
$global:TestResults = [PSCustomObject]@{ Passed = 0; Failed = 0; Failures = (New-Object System.Collections.Generic.List[string]) }
$Sw = [System.Diagnostics.Stopwatch]::StartNew()
if ($Only -in 'All', 'Short', 'Unit') { Write-Host "`n##### Unit tests" -ForegroundColor Cyan; & "$PSScriptRoot\Unit.Tests.ps1" }
if ($Only -eq 'Short') {
    Write-Host "`n##### Full-run tests (short: some sections)" -ForegroundColor Cyan
    & "$PSScriptRoot\Run.Tests.ps1" -Sections 'Dry run', '-Debug mails the debug files', 'Power cycle: start checks', 'Power cycle: vCenter credential file (2.27.0)', 'ExpectedBuildsPath from the settings file', 'F5 folders: backup copies are ignored (2.28.0)', 'Only PendingFileRenameOperations: not rebooted (2.29.0)', 'Workstations: logged-on users are not rebooted (2.30.0)'
}
if ($Only -in 'All', 'Local') { Write-Host "`n##### Invoke-LocalUpdate tests" -ForegroundColor Cyan; & "$PSScriptRoot\LocalUpdate.Tests.ps1" }
if ($Only -in 'All', 'Run')  { Write-Host "`n##### Full-run tests" -ForegroundColor Cyan; & "$PSScriptRoot\Run.Tests.ps1" }
Write-Host ''
Write-Host ("{0} passed, {1} failed in {2:mm\:ss}" -f $global:TestResults.Passed, $global:TestResults.Failed, $Sw.Elapsed) -ForegroundColor $(if ($global:TestResults.Failed) { 'Red' } else { 'Green' })
foreach ($F in $global:TestResults.Failures) { Write-Host "  FAILED: $F" -ForegroundColor Red }
exit $(if ($global:TestResults.Failed) { 1 } else { 0 })
