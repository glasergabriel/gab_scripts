# Windows client test (read-only). Start the F5 capture first, then run this.
# Usage: powershell -File .\client-test.ps1
[CmdletBinding()]
param(
    [string]$Vip = "192.168.18.80",
    [string[]]$Members = @("192.168.56.81", "192.168.56.82", "192.168.56.91"),
    [int]$Port = 8080,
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

$ScriptVersion = '1.0.0'
# -Debug: mail the masked log when done, without the 5.1 confirmation prompts
$MailDebug = [bool]$PSBoundParameters['Debug']
$DebugPreference = 'SilentlyContinue'

$log = Join-Path (Get-Location).ProviderPath ("client-test_{0}_{1}.log" -f $env:COMPUTERNAME, (Get-Date -Format "yyyyMMdd-HHmmss"))

function Out-Log($text) { $text | Tee-Object -FilePath $log -Append }

Out-Log "client-test $ScriptVersion  Client: $env:COMPUTERNAME  User: $env:USERDOMAIN\$env:USERNAME  Time: $(Get-Date -Format o)"
Get-NetIPAddress -AddressFamily IPv4 | Where-Object { $_.IPAddress -ne "127.0.0.1" } |
    ForEach-Object { Out-Log "Client IP: $($_.IPAddress)" }

foreach ($proxy in @($Vip) + $Members) {
    Out-Log "`n===== $proxy`:$Port ====="
    $tcp = Test-NetConnection -ComputerName $proxy -Port $Port -WarningAction SilentlyContinue
    Out-Log "TCP connect: $($tcp.TcpTestSucceeded)"
    if (-not $tcp.TcpTestSucceeded) { continue }

    foreach ($url in "http://example.com", "https://google.com") {
        foreach ($auth in "none", "ntlm") {
            $curlArgs = @("-v", "-sS", "-I", "--max-time", "30", "-x", "http://$($proxy):$Port")
            if ($auth -eq "ntlm") { $curlArgs += @("--proxy-ntlm", "-U", ":") }
            Out-Log "`n--- $url  auth=$auth ---"
            & curl.exe @curlArgs $url 2>&1 | ForEach-Object {
                # keep the NTLM tokens out of the log
                Out-Log ("$_" -replace '(Proxy-Auth\w+: (NTLM|Negotiate)) \S+', '$1 <removed>')
            }
            Out-Log "curl exit code: $LASTEXITCODE"
        }
    }
}
Write-Host "`nSaved to $log"
$global:PortalReportFiles += @($log)

if ($MailDebug) {
    try {
        . (Join-Path $PSScriptRoot '..\Common\Protect-DebugText.ps1')
        . (Join-Path $PSScriptRoot '..\Common\Get-GlobalSettings.ps1')
        $settings = Add-GlobalSettings @{}
        if (-not ($settings.MailTo -and $settings.MailSmtpServer -and $settings.MailFrom)) {
            throw 'MailTo, MailSmtpServer and MailFrom are needed in gab_scripts.settings.psd1'
        }
        $body = Protect-DebugText -Text (Get-Content -LiteralPath $log -Raw) -Known (Get-DebugKnownNames)
        $mail = @{ To = $settings.MailTo; From = $settings.MailFrom; SmtpServer = $settings.MailSmtpServer
                   Subject = "client-test $ScriptVersion debug"; Body = $body; ErrorAction = 'Stop' }
        if ($settings.MailPort) { $mail.Port = $settings.MailPort }
        if ($settings.MailUseSsl) { $mail.UseSsl = $true }
        Send-MailMessage @mail
        Write-Host 'Debug mail sent.'
    } catch { Write-Warning "Debug mail not sent: $($_.Exception.Message)" }
}
exit 0
