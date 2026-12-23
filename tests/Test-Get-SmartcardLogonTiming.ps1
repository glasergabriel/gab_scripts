# Checks for the timing logic of Get-SmartcardLogonTiming.ps1. No event logs or network needed.
# Run: powershell -File .\tests\Test-Get-SmartcardLogonTiming.ps1
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '..\SmartcardLogon-Timing\Get-SmartcardLogonTiming.ps1') -FunctionsOnly

$script:Failed = 0
function Assert {
    param([string]$Name, [bool]$Condition)
    if ($Condition) { Write-Host "ok    $Name" }
    else { Write-Host "FAIL  $Name"; $script:Failed++ }
}
$T0 = [datetime]'2026-01-05T08:00:00'
function Ev($Seconds, $Source, $Id, $Data = @{}, $Activity = '', $Sid = 'S-1-5-21-1') {
    [pscustomobject]@{ Time = $T0.AddSeconds($Seconds); Source = $Source; Id = $Id; Data = $Data; ActivityId = $Activity; UserSid = $Sid }
}
function Stage($Logon, $Name) { $Logon.Stages | Where-Object { $_.Name -eq $Name } }

$events = @(
    Ev 0    Winlogon 1 @{} '' 'S-1-5-18'
    Ev 20   Winlogon 2 @{} '' 'S-1-5-18'
    Ev 20.5 Winlogon 811 @{ Event = '2'; SubscriberName = 'Profiles' }
    Ev 21   Profile 1 @{ Session = '1' }
    Ev 24   Profile 2 @{ Session = '1' }
    Ev 24.5 Winlogon 812 @{ Event = '2'; SubscriberName = 'Profiles' }
    Ev 25   GroupPolicy 4001 @{ PrincipalSamName = 'CORP\dana' } 'gp1'
    Ev 30   GroupPolicy 5016 @{ CSEElaspedTimeInMilliSeconds = '4200'; CSEExtensionName = 'Drive Maps' } 'gp1'
    Ev 31   GroupPolicy 5018 @{ ScriptElaspedTimeInSeconds = '3'; ScriptType = '1' } 'gp1'
    Ev 37   GroupPolicy 8001 @{ PolicyElaspedTimeInSeconds = '12' } 'gp1'
    Ev 38   Application 6005 @{ '0' = 'GPClient' }
    Ev 1    CAPI2 53 @{ TaskId = 't1'; Url = 'http://crl.corp.example/ca.crl'; Result = '0' }
    Ev 16   CAPI2 53 @{ TaskId = 't1'; Url = ''; Result = '80092013' }
    Ev 2    CAPI2 11 @{ TaskId = 't2'; Url = ''; Result = '0' }
    Ev 2.1  CAPI2 11 @{ TaskId = 't2'; Url = ''; Result = '0' }
)
$logons = @(Get-LogonTiming -Events $events -SlowSeconds 30)
$l = $logons[0]
Assert 'one logon per profile notification' ($logons.Count -eq 1)
Assert 'user name comes from Group Policy' ($l.User -eq 'CORP\dana')
Assert 'total runs from the start of authentication to the last stage' ($l.TotalSeconds -eq 37)
Assert 'logon over the limit is slow' ($l.Slow)
Assert 'authentication time' ((Stage $l 'Authentication (smartcard / PIN / domain)').Seconds -eq 20)
Assert 'profile time' ((Stage $l 'User profile').Seconds -eq 3)
Assert 'group policy time' ((Stage $l 'Group Policy').Seconds -eq 12)
Assert 'group policy extension time' ((Stage $l '  GP extension: Drive Maps').Seconds -eq 4.2)
Assert 'logon script time' ((Stage $l '  GP script: logon').Seconds -eq 3)
Assert 'winlogon subscriber time' ((Stage $l '  Winlogon: Profiles').Seconds -eq 4)
Assert 'long-running subscriber warning is noted' (($l.Notes -join '|') -like '*GPClient*took long*')
Assert 'slow certificate check is listed with url and error' (($l.Notes -join '|') -like '*15s*http://crl.corp.example/ca.crl*80092013*')
Assert 'fast certificate checks are left out' (($l.Notes -join '|') -notlike '*0.1s*')
Assert 'quick logon is not slow' (-not (@(Get-LogonTiming -Events $events -SlowSeconds 60))[0].Slow)

# Two logons: the second has no authentication or Group Policy events
$two = @($events) + @(Ev 3600 Profile 1 @{ Session = '2' }) + @(Ev 3602 Profile 2 @{ Session = '2' })
$logons = @(Get-LogonTiming -Events $two -SlowSeconds 30)
Assert 'newest logon first' ($logons.Count -eq 2 -and $logons[0].TotalSeconds -eq 2)
Assert 'earlier stages do not leak into a later logon' (-not (Stage $logons[0] 'Group Policy') -and -not (Stage $logons[0] 'Authentication (smartcard / PIN / domain)'))
Assert 'no events gives no logons' (@(Get-LogonTiming -Events @() -SlowSeconds 30).Count -eq 0)

$xml = @'
<Event xmlns="http://schemas.microsoft.com/win/2004/08/events/event"><System><EventID>53</EventID><TimeCreated SystemTime="2026-01-05T06:00:00.0000000Z"/><Correlation/><Security UserID="S-1-5-18"/></System>
<UserData><CryptRetrieveObjectByUrlWire><URL scheme="http">http://crl.corp.example/ca.crl</URL><EventAuxInfo ProcessName="lsass.exe"/><CorrelationAuxInfo TaskId="{AAA}" SeqNumber="1"/><Result value="80092013">offline</Result></CryptRetrieveObjectByUrlWire></UserData></Event>
'@
$e = ConvertFrom-EventXml -Source CAPI2 -Xml $xml
Assert 'CAPI2 event: task, url and result' ($e.Id -eq 53 -and $e.Data.TaskId -eq '{AAA}' -and $e.Data.Url -eq 'http://crl.corp.example/ca.crl' -and $e.Data.Result -eq '80092013')
$xml = @'
<Event xmlns="http://schemas.microsoft.com/win/2004/08/events/event"><System><EventID>812</EventID><TimeCreated SystemTime="2026-01-05T06:00:01.5000000Z"/><Correlation ActivityID="{BBB}"/><Security UserID="S-1-5-21-9"/></System>
<EventData><Data Name="Event">2</Data><Data Name="SubscriberName">Sens</Data></EventData></Event>
'@
$e = ConvertFrom-EventXml -Source Winlogon -Xml $xml
Assert 'named event data, activity and user' ($e.Data.SubscriberName -eq 'Sens' -and $e.ActivityId -eq '{BBB}' -and $e.UserSid -eq 'S-1-5-21-9')
Assert 'time is converted to local time' ($e.Time.ToUniversalTime() -eq [datetime]'2026-01-05T06:00:01.5')

$urls = @(Get-UrlFromText "[1]CRL Distribution Point`r`n  URL=http://crl.corp.example/ca.crl`r`n  URL=ldap:///CN=ca (ldap:///CN=ca)`r`n  URL=http://ocsp.corp.example/ocsp")
Assert 'http urls are read from certificate extension text' (($urls -join ' ') -eq 'http://crl.corp.example/ca.crl http://ocsp.corp.example/ocsp')

Assert 'a log that cannot be opened is reported, not treated as empty' ([bool](Get-LogProblem 'Microsoft-Windows-NoSuchLog/Operational'))
Assert 'a readable log has no problem' (-not (Get-LogProblem 'Application'))

# The card test: where the time jumps between certutil's lines
function Line($Seconds, $Text) { [pscustomobject]@{ Seconds = $Seconds; Text = $Text } }
$steps = @(Get-SlowStep -Lines @((Line 0.5 'Reader: A'), (Line 0.6 'Card: B'), (Line 90.6 'Verifying certificate'), (Line 91 ''), (Line 158 'done')) -MinSeconds 2)
Assert 'each jump is listed with the lines around it' ($steps.Count -eq 2 -and $steps[0] -like '*90*Card: B*Verifying certificate*' -and $steps[1] -like '*67*done*')
Assert 'a wait before the first line is a jump' (@(Get-SlowStep -Lines @(Line 30 'x') -MinSeconds 2)[0] -like '*30*start*x*')
Assert 'no jumps, nothing listed' (@(Get-SlowStep -Lines @((Line 0.1 'a'), (Line 0.2 'b')) -MinSeconds 2).Count -eq 0)
. (Join-Path $PSScriptRoot '..\Common\Protect-DebugText.ps1')
$steps = @(Get-SlowStep -Lines @((Line 1 'Reader: Acme USB Reader'), (Line 1.1 ''), (Line 40 ''), (Line 40.1 'Performing AT_KEYEXCHANGE public key matching test...')) -MinSeconds 2)
Assert 'blank lines are not used as the lines around a jump' ($steps.Count -eq 1 -and $steps[0] -like '*Acme USB Reader*public key matching*')
$mailed = Protect-DebugText -Text ($steps -join "`n")
Assert 'the lines around a jump are readable in the mail' ($mailed -like '*Acme USB Reader*public key matching test*')

# Farm server: many users log on at once, only one user's events may count
$mine = 'S-1-5-21-1'; $other = 'S-1-5-21-2'
$shared = @(
    Ev 0 Profile 1 @{ Session = '3' } '' $mine
    Ev 1 Profile 1 @{ Session = '4' } '' $other
    Ev 2 Winlogon 811 @{ Event = '2'; SubscriberName = 'GPClient' } '' $other
    Ev 2 GroupPolicy 4001 @{ PrincipalSamName = 'CORP\robin' } 'gpX' 'S-1-5-18'
    Ev 3 GroupPolicy 4001 @{ PrincipalSamName = 'CORP\dana' } 'gpY' 'S-1-5-18'
    Ev 4 Profile 2 @{ Session = '3' } '' $mine
    Ev 9 GroupPolicy 8001 @{} 'gpY' 'S-1-5-18'
)
$picked = @(Select-UserEvents -Events $shared -Sid $mine -Name 'CORP\dana')
Assert "another user's logon and subscribers are dropped" (-not ($picked | Where-Object { $_.UserSid -eq $other }))
Assert "another user's Group Policy is dropped" (-not ($picked | Where-Object { $_.Data.PrincipalSamName -eq 'CORP\robin' }))
$l = @(Get-LogonTiming -Events $picked -SlowSeconds 30)
Assert 'the own logon is timed' ($l.Count -eq 1 -and (Stage $l[0] 'Group Policy').Seconds -eq 6)

$xml = @'
<Event xmlns="http://schemas.microsoft.com/win/2004/08/events/event"><System><EventID>25</EventID></System>
<UserData><EventXML xmlns="Event_NS"><User>CORP\dana</User><SessionID>3</SessionID><Address>10.9.8.7</Address></EventXML></UserData></Event>
'@
Assert 'client address of the own session' ((Get-ClientAddress -Xml $xml -Name 'CORP\dana') -eq '10.9.8.7')
Assert 'no client address for another user' (-not (Get-ClientAddress -Xml $xml -Name 'CORP\robin'))
Assert 'a console session has no address' (-not (Get-ClientAddress -Xml ($xml -replace '10.9.8.7', 'LOCAL') -Name 'CORP\dana'))
Assert 'a closed port gives no time' ($null -eq (Get-TcpTime -Computer '127.0.0.1' -Port 1))

if ($script:Failed) { Write-Host "$script:Failed check(s) failed"; exit 1 }
Write-Host 'All checks passed'
exit 0
