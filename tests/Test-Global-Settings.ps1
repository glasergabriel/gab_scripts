# Checks Common\Get-GlobalSettings.ps1 and the PortalUrl of the global file.
# Run: powershell -File .\tests\Test-Global-Settings.ps1
$ErrorActionPreference = 'Stop'
$Root = Join-Path $PSScriptRoot '..'
$script:Failed = 0
function Assert {
    param([string]$Name, [bool]$Condition)
    if ($Condition) { Write-Host "ok    $Name" }
    else { Write-Host "FAIL  $Name"; $script:Failed++ }
}
$Base = Join-Path ([IO.Path]::GetTempPath()) ('gs-test-{0}' -f [guid]::NewGuid().ToString('N'))
try {
    $null = New-Item -ItemType Directory -Path (Join-Path $Base 'Common') -Force
    Copy-Item (Join-Path $Root 'Common/Get-GlobalSettings.ps1') (Join-Path $Base 'Common')
    . (Join-Path $Base 'Common/Get-GlobalSettings.ps1')
    Assert 'without the file the own settings stay' ((Add-GlobalSettings @{ MailTo = 'own' }).MailTo -eq 'own')
    Set-Content -LiteralPath (Join-Path $Base 'gab_scripts.settings.psd1') -Value "@{ PortalUrl = 'http://p.test/'; MailTo = 'global'; MailUseSsl = `$true }"
    $S = Add-GlobalSettings @{ MailTo = 'own'; MailUseSsl = $false }
    Assert 'the script''s own value wins' ($S.MailTo -eq 'own' -and $S.MailUseSsl -eq $false)
    Assert 'a missing value comes from the global file' ($S.PortalUrl -eq 'http://p.test/')
    . (Join-Path $Root 'Send-PortalReport.ps1') -FunctionsOnly
    $env:INFRAPORTAL_URL = ''
    Assert 'the portal address is read from the global file' ((Get-PortalReportUrl -Folder $Base) -eq 'http://p.test')
} finally { Remove-Item -LiteralPath $Base -Recurse -Force -ErrorAction SilentlyContinue }
if ($script:Failed) { Write-Host "$script:Failed check(s) FAILED"; exit 1 }
Write-Host 'All checks passed.'
