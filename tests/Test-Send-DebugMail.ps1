# Checks Common\Send-DebugMail.ps1 with a stubbed Send-MailMessage: nothing is sent.
# Run: powershell -File .\tests\Test-Send-DebugMail.ps1
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '..\Common\Send-DebugMail.ps1')
$script:Failed = 0
function Assert {
    param([string]$Name, [bool]$Condition)
    if ($Condition) { Write-Host "ok    $Name" }
    else { Write-Host "FAIL  $Name"; $script:Failed++ }
}
$script:Mail = $null
function Send-MailMessage {
    param($SmtpServer, $Port, $From, $To, $Subject, $Body, $Encoding, [switch]$UseSsl)
    $script:Mail = $PSBoundParameters
}
$File = Join-Path ([IO.Path]::GetTempPath()) ('dm-{0}.psd1' -f [guid]::NewGuid().ToString('N'))
try {
    Set-Content -LiteralPath $File -Value "@{ MailTo = 'to@test.invalid'; MailSmtpServer = 'relay.invalid'; MailPort = 2525 }"
    $Said = Send-MaskedReportMail -SettingsFile $File -Subject 'S 1.0 debug' -Lines 'on SECRETHOST now' -Known @{ SECRETHOST = 'computer' }
    Assert 'mailed with the settings file''s relay and port' ($Said -like 'Debug mail sent to to@test.invalid via relay.invalid' -and $script:Mail.Port -eq 2525)
    Assert 'the body is masked' ($script:Mail.Body -notmatch 'SECRETHOST')
    $script:Mail = $null
    $Said = Send-MaskedReportMail -SettingsFile $File -Subject 's' -Lines 'x' -SmtpServer 'other.invalid' -MailTo 'me@test.invalid'
    Assert 'parameters win over the file' ($script:Mail.SmtpServer -eq 'other.invalid' -and $script:Mail.To -eq 'me@test.invalid')
} finally { Remove-Item -LiteralPath $File -Force -ErrorAction SilentlyContinue }
if ($script:Failed) { Write-Host "$script:Failed check(s) FAILED"; exit 1 }
Write-Host 'All checks passed.'
