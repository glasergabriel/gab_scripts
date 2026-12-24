# Mails a script's report with the company data masked. Dot-sourced by the
# scripts that mail their whole report on -Debug. Settings: parameters first, then
# the script's own settings file, then gab_scripts.settings.psd1. Keep pure ASCII.

# Says what happened; never throws.
function Send-MaskedReportMail {
    param(
        [string]$SettingsFile,
        [string]$Subject,
        [string[]]$Lines,
        [hashtable]$Known = @{},
        [string[]]$MailTo,
        [string]$MailFrom,
        [string]$SmtpServer
    )
    $settings = @{}
    if (Test-Path -LiteralPath $SettingsFile) {
        try { $settings = Import-PowerShellDataFile -LiteralPath $SettingsFile -ErrorAction Stop }
        catch { return "Debug mail: cannot read $SettingsFile : $($_.Exception.Message)" }
    }
    $globalHelper = Join-Path $PSScriptRoot 'Get-GlobalSettings.ps1'
    if (Test-Path -LiteralPath $globalHelper) { . $globalHelper; $settings = Add-GlobalSettings $settings }
    $to = if ($MailTo) { $MailTo } else { @($settings.MailTo | Where-Object { $_ }) }
    if (-not $to) { return "Debug mail NOT sent: give -MailTo or set MailTo in $SettingsFile" }
    $from = if ($MailFrom) { $MailFrom } elseif ($settings.MailFrom) { $settings.MailFrom }
            elseif ($env:USERDNSDOMAIN) { "$($env:USERNAME)@$($env:USERDNSDOMAIN.ToLower())" }
            else { "$($env:USERNAME)@$($env:COMPUTERNAME)" }
    $relay = if ($SmtpServer) { $SmtpServer } elseif ($settings.MailSmtpServer) { $settings.MailSmtpServer } else { 'email' }
    # The mail carries no company data; if that cannot be ensured, nothing is sent
    try {
        $ErrorActionPreference = 'Stop'
        . (Join-Path $PSScriptRoot 'Protect-DebugText.ps1')
        $body = Protect-DebugText -Text ($Lines -join "`r`n") -Known (Get-DebugKnownNames $Known)
    } catch {
        return "Debug mail NOT sent: cannot mask the report: $($_.Exception.Message)"
    }
    $mail = @{
        SmtpServer    = $relay
        Port          = if ($settings.MailPort) { [int]$settings.MailPort } else { 25 }
        From          = $from
        To            = $to
        Subject       = $Subject
        Body          = $body
        Encoding      = [System.Text.Encoding]::UTF8
        ErrorAction   = 'Stop'
        WarningAction = 'SilentlyContinue'
    }
    if ($settings.MailUseSsl) { $mail.UseSsl = $true }
    try {
        Send-MailMessage @mail
        return "Debug mail sent to $($to -join ', ') via $relay"
    } catch {
        return "Debug mail FAILED via $relay : $($_.Exception.Message)"
    }
}
