# Windows client test (read-only). Start the F5 capture first, then run this.
# Run it as a file; do not paste it into the console.
# Usage: powershell -File .\client-test.ps1
[CmdletBinding()]
param(
    [string]$Vip = "192.168.18.80",
    [string[]]$Members = @("192.168.56.81", "192.168.56.82", "192.168.56.91"),
    [int]$Port = 8080,
    [string]$PacUrl,   # default: the PAC set in Internet Options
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

$ScriptVersion = '1.2.0'
# -Debug: mail the masked log when done, without the 5.1 confirmation prompts
$MailDebug = [bool]$PSBoundParameters['Debug']
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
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
        # 1. Without authentication: curl shows the exchange. 407 is the normal answer.
        Out-Log "`n--- $url  auth=none ---"
        $curlArgs = @("-v", "-sS", "-I", "--max-time", "30", "-x", "http://$($proxy):$Port")
        & curl.exe @curlArgs $url 2>&1 | ForEach-Object {
            # empty stderr lines arrive as the exception type name in 5.1
            $line = "$_"
            if ($line -ne 'System.Management.Automation.RemoteException') {
                # keep authentication tokens out of the log
                Out-Log ($line -replace '(Proxy-Auth\w+: (NTLM|Negotiate)) \S+', '$1 <removed>')
            }
        }
        Out-Log "curl exit code: $LASTEXITCODE"

        # 2. With the Windows logon (Negotiate/NTLM). Newer curl.exe has no NTLM.
        Out-Log "`n--- $url  auth=windows ---"
        try {
            $answer = Invoke-WebRequest -Uri $url -Method Head -Proxy "http://$($proxy):$Port" `
                -ProxyUseDefaultCredentials -UseBasicParsing -DisableKeepAlive -TimeoutSec 30 -ErrorAction Stop
            Out-Log "HTTP status: $([int]$answer.StatusCode)"
        } catch {
            $status = $null
            if ($_.Exception.Response) { $status = [int]$_.Exception.Response.StatusCode }
            $message = $_.Exception.Message
            if ($_.Exception.InnerException) { $message += " | $($_.Exception.InnerException.Message)" }
            Out-Log "FAILED  HTTP status: $status  $message"
        }
    }
}
Out-Log "`n===== PAC ====="
$settingsKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings'
$inet = $null
try { $inet = Get-ItemProperty -Path $settingsKey -ErrorAction Stop } catch { }
Out-Log "Internet Options  AutoConfigURL: $($inet.AutoConfigURL)"
Out-Log "Internet Options  ProxyEnable: $($inet.ProxyEnable)  ProxyServer: $($inet.ProxyServer)"
$configured = -not $PacUrl
if ($configured) { $PacUrl = $inet.AutoConfigURL }

if (-not $PacUrl) {
    Out-Log 'No PAC is configured for this user. To test one: -PacUrl http://server/proxy.pac'
} else {
    Out-Log "PAC: $PacUrl"
    $pac = $null
    try {
        $web = New-Object Net.WebClient
        $web.Proxy = $null   # fetch the PAC directly
        $pac = $web.DownloadString($PacUrl)
        Out-Log "Downloaded, $($pac.Length) characters:`n$pac"
    } catch { Out-Log "FAILED to download the PAC: $($_.Exception.Message)" }

    # What Windows itself picks (only for the PAC in Internet Options)
    if ($configured) {
        foreach ($url in "http://example.com", "https://google.com") {
            $system = [Net.WebRequest]::GetSystemWebProxy()
            $chosen = $system.GetProxy([Uri]$url)
            if (-not $chosen -or $chosen.Authority -eq ([Uri]$url).Authority) { Out-Log "`n$url -> DIRECT"; continue }
            Out-Log "`n$url -> $($chosen.Authority)"
            try {
                $answer = Invoke-WebRequest -Uri $url -Method Head -Proxy $chosen -ProxyUseDefaultCredentials `
                    -UseBasicParsing -DisableKeepAlive -TimeoutSec 30 -ErrorAction Stop
                Out-Log "HTTP status: $([int]$answer.StatusCode)"
            } catch { Out-Log "FAILED  $($_.Exception.Message)" }
        }
    }

    # Every proxy the PAC names, whether or not it is picked for this PC
    if ($pac) {
        $named = [regex]::Matches($pac, '(?i)\bPROXY\s+([A-Za-z0-9_.-]+):(\d+)') |
            ForEach-Object { '{0}:{1}' -f $_.Groups[1].Value, $_.Groups[2].Value } | Sort-Object -Unique
        if (-not $named) { Out-Log "`nNo literal 'PROXY host:port' entry found in the PAC; read it above." }
        foreach ($entry in $named) {
            $hostName, $hostPort = $entry -split ':'
            $tcp = Test-NetConnection -ComputerName $hostName -Port ([int]$hostPort) -WarningAction SilentlyContinue
            Out-Log "PAC proxy $entry  TCP connect: $($tcp.TcpTestSucceeded)"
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
# pasted into a console, exit would close the window
if ($PSCommandPath) { exit 0 }
