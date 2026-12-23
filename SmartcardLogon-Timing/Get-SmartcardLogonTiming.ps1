<#
.SYNOPSIS
    Read-only timing of recent Windows logons, stage by stage, for smartcard users.
.DESCRIPTION
    Run on the computer with the slow logon, elevated. From the event logs it
    takes each recent logon and shows how long authentication (smartcard
    verification and domain), the user profile, Group Policy, logon scripts and
    Winlogon subscribers took, plus certificate checks (CAPI2) of 1 second or
    more. Then, as the current user, it times the domain controller lookup and
    a download from each revocation (CRL, OCSP) and issuer URL of the smartcard
    certificates in your Personal store. Changes nothing.

    Two logs are only readable elevated: Group Policy and CAPI2. CAPI2 is off by
    default; the script prints the command that turns it on.

    Time before you press Enter on the PIN, and time after the desktop appears,
    are not measured.

    -Debug (common parameter): mails the output with names, addresses, paths
    and URLs replaced by placeholders (..\Common\Protect-DebugText.ps1); the
    console shows the real ones. Mail settings come from -MailTo / -MailFrom /
    -SmtpServer or from Get-SmartcardLogonTiming.settings.psd1 next to the
    script (copy the .example file).
.PARAMETER Last
    How many logons to show, newest first. Default 5.
.PARAMETER SlowSeconds
    A logon longer than this is marked SLOW. Default 30.
.PARAMETER SkipNetworkTests
    Only read the event logs.
.PARAMETER CardTest
    Also read the smartcard with certutil -scinfo -silent, time it and show
    where it waited. Can take some minutes. Run with the card inserted.
.PARAMETER User
    Show only this account's logons (DOMAIN\name). For a shared server.
.PARAMETER Farm
    For the admin of a server in the middle (RDS farm). Needs -User. Adds the
    server's smart card services, drivers, redirection policy and network delay,
    and saves a masked copy of the report next to the script.
.PARAMETER PC
    With -Farm: the computer the user connects to from this server, to time the
    network to it.
.PARAMETER MailTo
    Who gets the -Debug mail. Default: MailTo from the settings file.
.PARAMETER MailFrom
    Sender. Default: MailFrom from the settings file, else
    <user>@<DNS domain of the logged-on user>.
.PARAMETER SmtpServer
    SMTP relay (no authentication). Default: MailSmtpServer from the settings
    file, else "email".
.PARAMETER FunctionsOnly
    Load the functions and do nothing (for the tests).
.EXAMPLE
    .\Get-SmartcardLogonTiming.ps1
.EXAMPLE
    .\Get-SmartcardLogonTiming.ps1 -Last 10 -SlowSeconds 45 -Debug
.NOTES
    Exit codes: 0 = no slow logon, 1 = at least one slow logon, 2 = no logons
    found. A failed mail does not change the exit code.
#>
[CmdletBinding()]
param(
    [int]$Last = 5,
    [int]$SlowSeconds = 30,
    [switch]$SkipNetworkTests,
    [switch]$CardTest,
    [string]$User,
    [switch]$Farm,
    [string]$PC,
    [string[]]$MailTo,
    [string]$MailFrom,
    [string]$SmtpServer,
    [switch]$FunctionsOnly,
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


$ScriptVersion = '1.4.0'
$mailDebug = [bool]$PSBoundParameters['Debug']
$DebugPreference = 'SilentlyContinue'
$report = New-Object System.Collections.Generic.List[string]

$AuthStage = 'Authentication (smartcard / PIN / domain)'
$Capi2Log = 'Microsoft-Windows-CAPI2/Operational'

function Out-Report {
    param([string]$Line)
    $report.Add($Line)
    Write-Output $Line
}

# Turns one event's XML into the small object the timing works on
function ConvertFrom-EventXml {
    param([string]$Source, [string]$Xml)
    $root = ([xml]$Xml).Event
    $data = @{}
    if ($Source -eq 'CAPI2') {
        $body = $root.UserData.FirstChild
        if ($body) {
            $data.TaskId = [string]$body.CorrelationAuxInfo.TaskId
            $data.Url = (@($body.SelectNodes(".//*[local-name()='URL']") | ForEach-Object { $_.InnerText }) -join ' ')
            $data.Result = [string]$body.Result.value
        }
    } else {
        $index = 0
        foreach ($item in @($root.EventData.Data)) {
            if ($null -eq $item) { continue }
            if ($item -is [string]) { $data["$index"] = $item }
            elseif ($item.Name) { $data[$item.Name] = [string]$item.'#text' }
            else { $data["$index"] = [string]$item.'#text' }
            $index++
        }
    }
    [pscustomobject]@{
        Time       = [datetime]::Parse($root.System.TimeCreated.SystemTime, [Globalization.CultureInfo]::InvariantCulture,
                                       [Globalization.DateTimeStyles]::RoundtripKind).ToLocalTime()
        Source     = $Source
        Id         = [int]$root.System.SelectSingleNode("*[local-name()='EventID']").InnerText
        Data       = $data
        ActivityId = [string]$root.System.Correlation.ActivityID
        UserSid    = [string]$root.System.Security.UserID
    }
}

function New-Stage {
    param([string]$Name, [datetime]$From, [datetime]$To, $Seconds = $null)
    if ($null -eq $Seconds) { $Seconds = [math]::Round(($To - $From).TotalSeconds, 1) }
    [pscustomobject]@{ Name = $Name; Seconds = $Seconds; From = $From; To = $To }
}

# One line for each certificate check (CAPI2 task) of 1 second or more
function Get-SlowCertificateCheck {
    param($Events)
    $tasks = $Events | Where-Object { $_ -and $_.Data.TaskId } | Group-Object { $_.Data.TaskId }
    foreach ($task in $tasks) {
        $times = @($task.Group | Sort-Object Time)
        $seconds = [math]::Round(($times[-1].Time - $times[0].Time).TotalSeconds, 1)
        if ($seconds -lt 1) { continue }
        $urls = @($times | ForEach-Object { $_.Data.Url } | Where-Object { $_ } | Select-Object -Unique) -join ' '
        $errors = @($times | ForEach-Object { $_.Data.Result } | Where-Object { $_ -and $_ -ne '0' } | Select-Object -Unique) -join ', '
        $note = "$($times[0].Time.ToString('HH:mm:ss')) certificate check took ${seconds}s $urls"
        if ($errors) { $note += " (error $errors)" }
        $note
    }
}

# Where a command waited: the gaps between its output lines
function Get-SlowStep {
    param($Lines, [double]$MinSeconds = 2)
    $before = [pscustomobject]@{ Seconds = 0; Text = '(start)' }
    foreach ($line in $Lines) {
        # A blank line says nothing about where it waited
        if (-not $line.Text.Trim()) { continue }
        $gap = $line.Seconds - $before.Seconds
        if ($gap -ge $MinSeconds) {
            # No quotes around the lines: the mail masks quoted text
            "waited $([math]::Round($gap, 1))s`n      after : $($before.Text.Trim())`n      before: $($line.Text.Trim())"
        }
        $before = $line
    }
}

# Splits the events into logons (one per User Profile Service logon notification)
# and times the stages of each. Newest first.
function Get-LogonTiming {
    param($Events, [int]$SlowSeconds)
    $all = @($Events | Where-Object { $_ } | Sort-Object Time)
    $anchors = @($all | Where-Object { $_.Source -eq 'Profile' -and $_.Id -eq 1 })
    $previous = [datetime]::MinValue
    $logons = @()
    for ($i = 0; $i -lt $anchors.Count; $i++) {
        $anchor = $anchors[$i]
        $limit = $anchor.Time.AddMinutes(10)
        if ($i + 1 -lt $anchors.Count -and $anchors[$i + 1].Time -lt $limit) { $limit = $anchors[$i + 1].Time }
        $stages = @()
        $notes = @()

        # Authentication ends just before the profile is loaded
        $start = $anchor.Time
        $done = $all | Where-Object { $_.Source -eq 'Winlogon' -and $_.Id -eq 2 -and $_.Time -le $anchor.Time -and
                                      $_.Time -gt $previous -and ($anchor.Time - $_.Time).TotalSeconds -le 30 } | Select-Object -Last 1
        if ($done) {
            $begin = $all | Where-Object { $_.Source -eq 'Winlogon' -and $_.Id -eq 1 -and $_.Time -le $done.Time -and
                                           $_.Time -gt $previous } | Select-Object -Last 1
            if ($begin) {
                $start = $begin.Time
                $stages += New-Stage $AuthStage $begin.Time $done.Time
            }
        }
        $window = @($all | Where-Object { $_.Time -ge $start -and $_.Time -lt $limit })

        $loaded = $window | Where-Object { $_.Source -eq 'Profile' -and $_.Id -eq 2 -and $_.Data.Session -eq $anchor.Data.Session } | Select-Object -First 1
        if ($loaded) { $stages += New-Stage 'User profile' $anchor.Time $loaded.Time }
        else { $notes += 'No "profile loaded" event: the profile step did not finish' }

        $user = $anchor.UserSid
        $policy = $window | Where-Object { $_.Source -eq 'GroupPolicy' -and $_.Id -eq 4001 } | Select-Object -First 1
        if ($policy) {
            if ($policy.Data.PrincipalSamName) { $user = $policy.Data.PrincipalSamName }
            $same = @($window | Where-Object { $_.Source -eq 'GroupPolicy' -and $_.ActivityId -eq $policy.ActivityId })
            $end = $same | Where-Object { $_.Id -eq 8001 } | Select-Object -First 1
            if ($end) { $stages += New-Stage 'Group Policy' $policy.Time $end.Time }
            else { $notes += 'Group Policy did not report completion' }
            foreach ($cse in $same | Where-Object { $_.Id -eq 5016 }) {
                $seconds = [math]::Round([int]$cse.Data.CSEElaspedTimeInMilliSeconds / 1000, 1)
                if ($seconds -ge 1) { $stages += New-Stage "  GP extension: $($cse.Data.CSEExtensionName)" $cse.Time.AddSeconds(-$seconds) $cse.Time $seconds }
            }
            foreach ($ran in $same | Where-Object { $_.Id -eq 5018 }) {
                $seconds = [int]$ran.Data.ScriptElaspedTimeInSeconds
                $type = if ($ran.Data.ScriptType -eq '1') { 'logon' } else { "type $($ran.Data.ScriptType)" }
                $stages += New-Stage "  GP script: $type" $ran.Time.AddSeconds(-$seconds) $ran.Time $seconds
            }
        }

        # Winlogon subscribers: event 2 = logon, 4 = start shell, 12 = after logon
        $open = @{}
        foreach ($e in $window | Where-Object { $_.Source -eq 'Winlogon' -and $_.Id -in 811, 812 -and $_.Data.Event -in '2', '4', '12' }) {
            $key = "$($e.Data.SubscriberName)|$($e.Data.Event)"
            if ($e.Id -eq 811) { $open[$key] = $e.Time; continue }
            if (-not $open.ContainsKey($key)) { continue }
            if (($e.Time - $open[$key]).TotalSeconds -ge 1) {
                $stages += New-Stage "  Winlogon: $($e.Data.SubscriberName)" $open[$key] $e.Time
            }
            $open.Remove($key)
        }

        $last = $start
        foreach ($stage in $stages) { if ($stage.To -gt $last) { $last = $stage.To } }
        $total = [math]::Round(($last - $start).TotalSeconds, 1)

        foreach ($e in $window | Where-Object { $_.Source -eq 'Application' -and $_.Id -in 6005, 6006 }) {
            $what = if ($e.Id -eq 6005) { 'took long' } else { 'finished after taking long' }
            $notes += "$($e.Time.ToString('HH:mm:ss')) Winlogon subscriber $($e.Data['0']) $what"
        }

        # Certificate work (chain building, CRL and OCSP downloads) during the logon
        $notes += @(Get-SlowCertificateCheck -Events @($window | Where-Object { $_.Source -eq 'CAPI2' -and $_.Time -le $last }))

        $logons += [pscustomobject]@{
            Start = $start; User = $user; TotalSeconds = $total; Slow = ($total -gt $SlowSeconds)
            Stages = $stages; Notes = $notes
        }
        $previous = if ($loaded) { $loaded.Time } else { $anchor.Time }
    }
    [array]::Reverse($logons)
    $logons
}

# On a shared server other people log on in between: keeps one user's events
function Select-UserEvents {
    param($Events, [string]$Sid, [string]$Name)
    foreach ($e in $Events) {
        if ($e.Source -eq 'Profile' -and $e.UserSid -ne $Sid) { continue }
        if ($e.Source -eq 'Winlogon' -and $e.Id -in 811, 812 -and $e.UserSid -ne $Sid) { continue }
        if ($e.Source -eq 'GroupPolicy' -and $e.Id -eq 4001 -and $e.Data.PrincipalSamName -ne $Name) { continue }
        $e
    }
}

# The address a user's RDP session came from (Terminal Services session event)
function Get-ClientAddress {
    param([string]$Xml, [string]$Name)
    $body = ([xml]$Xml).Event.UserData.EventXML
    if ($body.User -eq $Name -and $body.Address -and $body.Address -ne 'LOCAL') { [string]$body.Address }
}

# Milliseconds to open a TCP connection, or nothing when it does not open
function Get-TcpTime {
    param([string]$Computer, [int]$Port)
    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $timer = [Diagnostics.Stopwatch]::StartNew()
        $pending = $client.BeginConnect($Computer, $Port, $null, $null)
        if (-not $pending.AsyncWaitHandle.WaitOne(3000)) { return }
        $client.EndConnect($pending)
        [math]::Round($timer.Elapsed.TotalMilliseconds, 1)
    } catch { return }
    finally { $client.Close() }
}

function Get-UrlFromText {
    param([string]$Text)
    [regex]::Matches($Text, 'https?://[^\s\)\(,]+') | ForEach-Object { $_.Value } | Select-Object -Unique
}

# Why a log cannot be opened, or nothing. Without this an unreadable log looks
# empty: Get-WinEvent answers "no events found" for it.
function Get-LogProblem {
    param([string]$LogName)
    try { $null = Get-WinEvent -ListLog $LogName -ErrorAction Stop }
    catch { "$($LogName): $($_.Exception.Message)" }
}

# Reads one log; says so in the report when it cannot
function Read-LogEvents {
    param([string]$Source, [hashtable]$Filter, [int]$Max)
    $problem = Get-LogProblem $Filter.LogName
    if ($problem) { $script:unread += $problem; return }
    try {
        $found = @(Get-WinEvent -FilterHashtable $Filter -MaxEvents $Max -ErrorAction Stop)
        foreach ($record in $found) { ConvertFrom-EventXml -Source $Source -Xml $record.ToXml() }
    } catch {
        if ($_.FullyQualifiedErrorId -notlike 'NoMatchingEventsFound*') {
            $script:unread += "$($Filter.LogName): $($_.Exception.Message)"
        }
    }
}

# Times DC lookup and the certificate URLs, as the current user; never throws
function Test-SmartcardNetwork {
    Out-Report ''
    Out-Report "Network checks as $env:USERDOMAIN\$env:USERNAME :"
    if ((Get-CimInstance Win32_ComputerSystem).PartOfDomain) {
        $timer = [Diagnostics.Stopwatch]::StartNew()
        $answer = @(& nltest.exe "/dsgetdc:$((Get-CimInstance Win32_ComputerSystem).Domain)" /force 2>&1)
        Out-Report ('  Domain controller lookup: {0:n1}s {1}' -f $timer.Elapsed.TotalSeconds,
                    (($answer | Where-Object { $_ -match 'DC:|failed|ERROR' } | ForEach-Object { "$_".Trim() }) -join ' '))
    } else {
        Out-Report '  Not joined to a domain: no domain controller lookup'
    }

    # Smartcard logon (EKU 1.3.6.1.4.1.311.20.2.2) certificates
    $certs = @(Get-ChildItem Cert:\CurrentUser\My | Where-Object { $_.EnhancedKeyUsageList.ObjectId -contains '1.3.6.1.4.1.311.20.2.2' })
    if (-not $certs) {
        Out-Report '  No smartcard logon certificate in your Personal store. Insert the card and run as the card user.'
        return
    }
    $urls = @()
    foreach ($cert in $certs) {
        Out-Report "  Certificate: $($cert.Subject), valid to $($cert.NotAfter.ToString('yyyy-MM-dd'))"
        $chain = New-Object System.Security.Cryptography.X509Certificates.X509Chain
        $chain.ChainPolicy.RevocationMode = 'NoCheck'
        $null = $chain.Build($cert)
        foreach ($element in $chain.ChainElements) {
            # CRL distribution points and authority information access (OCSP, issuer)
            foreach ($extension in $element.Certificate.Extensions | Where-Object { $_.Oid.Value -in '2.5.29.31', '1.3.6.1.5.5.7.1.1' }) {
                $urls += Get-UrlFromText ($extension.Format($true))
            }
        }
    }
    $urls = @($urls | Select-Object -Unique)
    if (-not $urls) { Out-Report '  No http revocation URLs in the certificate chain (LDAP only is not tested)' }
    foreach ($url in $urls) {
        $timer = [Diagnostics.Stopwatch]::StartNew()
        try {
            $response = Invoke-WebRequest -Uri $url -UseBasicParsing -TimeoutSec 20 -ErrorAction Stop
            $result = "HTTP $($response.StatusCode)"
        } catch {
            # An OCSP address may refuse a plain GET; any HTTP answer means it is reachable
            $result = $_.Exception.Message
        }
        Out-Report ('  {0:n1}s {1} : {2}' -f $timer.Elapsed.TotalSeconds, $url, $result)
    }
}

# Reads the card the way certutil does (card, certificates, revocation checks)
# and shows where it waited. -silent: no PIN is asked.
function Test-SmartcardCard {
    Out-Report ''
    Out-Report 'Card test (certutil -scinfo -silent), can take some minutes...'
    $began = Get-Date
    $timer = [Diagnostics.Stopwatch]::StartNew()
    $lines = @(& certutil.exe -scinfo -silent 2>&1 | ForEach-Object {
            [pscustomobject]@{ Seconds = $timer.Elapsed.TotalSeconds; Text = "$_" }
        })
    Out-Report ('  took {0:n1}s, {1} lines of output' -f $timer.Elapsed.TotalSeconds, $lines.Count)
    if (-not ($lines | Where-Object { $_.Text -match 'CN=' })) { Out-Report '  no certificate was read from a card' }
    foreach ($step in Get-SlowStep -Lines $lines -MinSeconds 2) { Out-Report "  $step" }

    # What Windows itself recorded meanwhile; works even if certutil printed all at once
    $checks = @(Read-LogEvents CAPI2 @{ LogName = $Capi2Log; StartTime = $began } 20000)
    foreach ($note in Get-SlowCertificateCheck -Events $checks) { Out-Report "  ! $note" }
}

# What a smartcard over RDP depends on, on a server in the middle
function Out-FarmInfo {
    param([string]$Name)
    Out-Report ''
    Out-Report '===== Server in the middle (-Farm) ====='
    $windows = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction SilentlyContinue
    Out-Report "  $($windows.ProductName), build $($windows.CurrentBuild).$($windows.UBR)"
    $fixes = Get-HotFix -ErrorAction SilentlyContinue | Sort-Object InstalledOn -Descending | Select-Object -First 3
    Out-Report "  Latest updates: $(($fixes | ForEach-Object { "$($_.HotFixID) $(if ($_.InstalledOn) { $_.InstalledOn.ToString('yyyy-MM-dd') })" }) -join ', ')"
    foreach ($service in Get-Service SCardSvr, ScDeviceEnum, CertPropSvc -ErrorAction SilentlyContinue) {
        Out-Report "  Service $($service.Name): $($service.Status)"
    }
    $policy = Get-ItemProperty 'HKLM:\SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services' -ErrorAction SilentlyContinue
    $value = if ($null -ne $policy.fEnableSmartCard) { $policy.fEnableSmartCard } else { 'not set' }
    Out-Report "  Policy fEnableSmartCard (0 = redirection blocked): $value"
    Out-Report '  Installed smart card drivers:'
    foreach ($card in Get-ChildItem 'HKLM:\SOFTWARE\Microsoft\Cryptography\Calais\SmartCards' -ErrorAction SilentlyContinue) {
        $driver = $card.GetValue('80000001')
        $file = if ($driver) { Get-Item (Join-Path $env:SystemRoot "System32\$(Split-Path -Leaf $driver)") -ErrorAction SilentlyContinue }
        Out-Report "    $($card.PSChildName): $(if ($driver) { "$(Split-Path -Leaf $driver) $($file.VersionInfo.FileVersion)" } else { $card.GetValue('Crypto Provider') })"
    }

    # Network delay of each leg, as far as this server can see it
    if ($PC) {
        $times = @(1..5 | ForEach-Object { Get-TcpTime -Computer $PC -Port 3389 } | Where-Object { $null -ne $_ })
        if ($times) {
            $m = $times | Measure-Object -Minimum -Average -Maximum
            Out-Report ('  Network to the PC (TCP 3389): min {0:n1} / avg {1:n1} / max {2:n1} ms' -f $m.Minimum, $m.Average, $m.Maximum)
        } else { Out-Report '  Network to the PC: port 3389 did not open (name or firewall)' }
    }
    try {
        $sessions = Get-WinEvent -FilterHashtable @{ LogName = 'Microsoft-Windows-TerminalServices-LocalSessionManager/Operational'; Id = 21, 25 } -MaxEvents 2000 -ErrorAction Stop
        $address = $sessions | ForEach-Object { Get-ClientAddress -Xml $_.ToXml() -Name $Name } | Select-Object -First 1
        if (-not $address) { Out-Report '  Network to the client: no RDP session of this user found' }
        else {
            $replies = @(Test-Connection -ComputerName $address -Count 5 -ErrorAction SilentlyContinue)
            if ($replies) {
                $m = $replies | Measure-Object ResponseTime -Minimum -Average -Maximum
                Out-Report ('  Network to the client {0} (ping): min {1} / avg {2:n0} / max {3} ms' -f $address, $m.Minimum, $m.Average, $m.Maximum)
            } else { Out-Report "  Network to the client $address : no ping reply (often blocked)" }
        }
    } catch { Out-Report "  Network to the client: $($_.Exception.Message)" }
}

# The masked report as a file that can be sent on
function Save-MaskedReport {
    $file = Join-Path $PSScriptRoot 'Get-SmartcardLogonTiming.farm.txt'
    try {
        $ErrorActionPreference = 'Stop'
        . (Join-Path $PSScriptRoot '..\Common\Protect-DebugText.ps1')
        $known = @{}
        if ($User) { $known[($User -split '\\')[-1]] = 'user' }
        if ($PC) { $known[$PC] = 'computer' }
        Protect-DebugText -Text ($report -join "`r`n") -Known (Get-DebugKnownNames $known) |
            Set-Content -LiteralPath $file -Encoding UTF8
        "Send this file (names masked, please read it first): $file"
    } catch {
        "No file written: cannot mask the report: $($_.Exception.Message)"
    }
}

# Mails the report. Says what happened; never throws.
function Send-DebugMail {
    $settings = @{}
    $file = Join-Path $PSScriptRoot 'Get-SmartcardLogonTiming.settings.psd1'
    if (Test-Path -LiteralPath $file) {
        try { $settings = Import-PowerShellDataFile -LiteralPath $file -ErrorAction Stop }
        catch { return "Debug mail: cannot read $file : $($_.Exception.Message)" }
    }
    $globalHelper = Join-Path $PSScriptRoot '..\Common\Get-GlobalSettings.ps1'
    if (Test-Path -LiteralPath $globalHelper) { . $globalHelper; $settings = Add-GlobalSettings $settings }
    $to = if ($MailTo) { $MailTo } else { @($settings.MailTo | Where-Object { $_ }) }
    if (-not $to) { return "Debug mail NOT sent: give -MailTo or set MailTo in $file" }
    $from = if ($MailFrom) { $MailFrom } elseif ($settings.MailFrom) { $settings.MailFrom }
            elseif ($env:USERDNSDOMAIN) { "$($env:USERNAME)@$($env:USERDNSDOMAIN.ToLower())" }
            else { "$($env:USERNAME)@$($env:COMPUTERNAME)" }
    $relay = if ($SmtpServer) { $SmtpServer } elseif ($settings.MailSmtpServer) { $settings.MailSmtpServer } else { 'email' }
    # The mail carries no company data; if that cannot be ensured, nothing is sent
    try {
        $ErrorActionPreference = 'Stop'
        . (Join-Path $PSScriptRoot '..\Common\Protect-DebugText.ps1')
        $known = @{}
        $body = Protect-DebugText -Text ($report -join "`r`n") -Known (Get-DebugKnownNames $known)
    } catch {
        return "Debug mail NOT sent: cannot mask the report: $($_.Exception.Message)"
    }
    $mail = @{
        SmtpServer    = $relay
        Port          = if ($settings.MailPort) { [int]$settings.MailPort } else { 25 }
        From          = $from
        To            = $to
        Subject       = "Get-SmartcardLogonTiming $ScriptVersion debug"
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

if ($FunctionsOnly) { return }

$script:unread = @()
Out-Report "Get-SmartcardLogonTiming $ScriptVersion on $env:COMPUTERNAME, $(Get-Date -Format 'yyyy-MM-dd HH:mm')"

if ($Farm -and -not $User) {
    Out-Report 'ERROR: -Farm needs -User DOMAIN\name, so that other users'' logons stay out of the report.'
    exit 2
}
$userSid = $null
if ($User) {
    try {
        $userSid = (New-Object Security.Principal.NTAccount $User).Translate([Security.Principal.SecurityIdentifier])
        $userName = $userSid.Translate([Security.Principal.NTAccount]).Value
        $userSid = $userSid.Value
    } catch {
        Out-Report "ERROR: account '$User' not found: $($_.Exception.Message)"
        exit 2
    }
}

$events = @()
$profileMax = if ($userSid) { 20000 } else { $Last * 4 }
$events += Read-LogEvents Profile @{ LogName = 'Microsoft-Windows-User Profile Service/Operational'; Id = 1, 2 } $profileMax
if ($userSid) { $events = @(Select-UserEvents -Events $events -Sid $userSid -Name $userName) }
$oldest = $events | Where-Object { $_.Id -eq 1 } | Sort-Object Time -Descending | Select-Object -First $Last | Select-Object -Last 1
if ($oldest) {
    $since = $oldest.Time.AddMinutes(-3)
    $events = @($events | Where-Object { $_.Time -ge $oldest.Time })
    $events += Read-LogEvents Winlogon @{ LogName = 'Microsoft-Windows-Winlogon/Operational'; Id = 1, 2, 811, 812; StartTime = $since } 20000
    $events += Read-LogEvents GroupPolicy @{ LogName = 'Microsoft-Windows-GroupPolicy/Operational'; Id = 4001, 5016, 5018, 8001; StartTime = $since } 20000
    $events += Read-LogEvents Application @{ LogName = 'Application'; Id = 6005, 6006; StartTime = $since } 1000
    $events += Read-LogEvents CAPI2 @{ LogName = $Capi2Log; StartTime = $since } 20000
}
if ($userSid) { $events = @(Select-UserEvents -Events $events -Sid $userSid -Name $userName) }

$logons = @(Get-LogonTiming -Events $events -SlowSeconds $SlowSeconds)
foreach ($logon in $logons) {
    Out-Report ''
    Out-Report ('{0}  {1}  total {2}s{3}' -f $logon.Start.ToString('yyyy-MM-dd HH:mm:ss'), $logon.User, $logon.TotalSeconds,
                $(if ($logon.Slow) { "  SLOW (over ${SlowSeconds}s)" }))
    foreach ($stage in $logon.Stages) { Out-Report ('  {0,7:n1}s  {1}' -f $stage.Seconds, $stage.Name) }
    foreach ($note in $logon.Notes) { Out-Report "    ! $note" }
}
if (-not $logons) { Out-Report 'No logons found in the User Profile Service log.' }

if ($script:unread) {
    Out-Report ''
    Out-Report 'Logs that could not be read (their stages are missing above; run elevated):'
    foreach ($line in $script:unread) { Out-Report "  $line" }
}
$capi2 = Get-WinEvent -ListLog $Capi2Log -ErrorAction SilentlyContinue
if ($capi2 -and -not $capi2.IsEnabled) {
    Out-Report ''
    Out-Report 'CAPI2 log is off, so certificate checks during logon are not shown. To turn it on (elevated), then log off and on:'
    Out-Report "  wevtutil set-log $Capi2Log /enabled:true /maxsize:52428800"
}

if (-not $SkipNetworkTests) {
    try { Test-SmartcardNetwork }
    catch { Out-Report "  Network checks failed: $($_.Exception.Message)" }
}
if ($CardTest) {
    $script:unread = @()
    try { Test-SmartcardCard }
    catch { Out-Report "  Card test failed: $($_.Exception.Message)" }
    foreach ($line in $script:unread) { Out-Report "  could not read $line" }
}

if ($Farm) {
    try { Out-FarmInfo -Name $userName }
    catch { Out-Report "  Farm checks failed: $($_.Exception.Message)" }
    Write-Output (Save-MaskedReport)
}

if ($mailDebug) { Write-Output (Send-DebugMail) }
if (-not $logons) { exit 2 }
if ($logons | Where-Object { $_.Slow }) { exit 1 }
exit 0
