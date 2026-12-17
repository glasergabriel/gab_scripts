# Tests of Invoke-LocalUpdate.ps1. Windows PowerShell 5.1, no Pester.
# Unit tests of its pure functions, then dry runs against a fake
# distribution point (a small HTTP server on 127.0.0.1 in a background job).
# Nothing is installed and nothing is rebooted (no -Live).
. "$PSScriptRoot\TestKit.ps1"
$Local = Join-Path (Split-Path -Path $PSScriptRoot -Parent) 'Invoke-LocalUpdate.ps1'

Write-Host '=== Local update: functions shared with Staged-Reboot.ps1 are the same'
foreach ($N in 'Get-InnermostMessage', 'Format-Time', 'Get-BuildKey', 'ConvertTo-SccmState', 'Get-InstallDecision', 'Get-QueuedKb', 'ConvertFrom-DismExitCode', 'Select-DismPackages') {
    Assert-That ((Get-FunctionText $N) -eq (Get-FunctionText $N -Path $Local)) "$N identical"
}
foreach ($V in 'SccmEvalStates', 'SccmBusyStates') {
    Assert-That ((Get-AssignmentText $V) -eq (Get-AssignmentText $V -Path $Local)) "`$$V identical"
}

. ([scriptblock]::Create((Get-FunctionText 'Format-Time', 'ConvertTo-DpUrls', 'Protect-Text', 'Get-HostAlias', 'Get-NextStep', 'Add-Mask', 'Get-UpdateSource', 'ConvertTo-FolderPaths', 'Test-LockedFolder' -Path $Local)))
. ([scriptblock]::Create((Get-AssignmentText 'AdminSids' -Path $Local)))

Write-Host '=== Local update: distribution point URLs'
$U = @(ConvertTo-DpUrls -Path '\\pkgsrv.corp.example\Updates\0f1e2d3c-aaaa-bbbb-cccc-123456789abc\windows10.0-kb5099999-x64.cab' -DpBase 'http://dp01.corp.example/')
Assert-That ($U.Count -eq 2 -and $U[0] -eq 'http://dp01.corp.example/SMS_DP_SMSPKG$/0f1e2d3c-aaaa-bbbb-cccc-123456789abc/sccm?/windows10.0-kb5099999-x64.cab') 'content library form first' ($U -join ' ; ')
Assert-That ($U[1] -eq 'http://dp01.corp.example/SMS_DP_SMSPKG$/0f1e2d3c-aaaa-bbbb-cccc-123456789abc/windows10.0-kb5099999-x64.cab') 'plain folder form second'
Assert-That ((@(ConvertTo-DpUrls -Path 'x\y\a.cab' -DpBase 'dp01:8080'))[1] -eq 'http://dp01:8080/SMS_DP_SMSPKG$/y/a.cab') 'no scheme given: http'
Assert-That (@(ConvertTo-DpUrls -Path 'a.cab' -DpBase 'http://dp').Count -eq 0) 'path without folder: no URL'

Write-Host '=== Local update: update source (DP or folder)'
$S = Get-UpdateSource 'C:\Scripts\staged-reboot\Windows10.0-KB5131085-x64.cab'
Assert-That ($S.Kind -eq 'Folder' -and $S.Base -eq 'C:\Scripts\staged-reboot') 'path to the .cab = its folder' "$($S.Kind) $($S.Base)"
Assert-That ((Get-UpdateSource '\\files01\updates\').Kind -eq 'Folder' -and (Get-UpdateSource '\\files01\updates\').Base -eq '\\files01\updates') 'share = folder'
Assert-That ((Get-UpdateSource 'http://dp01:8080/').Base -eq 'http://dp01:8080' -and (Get-UpdateSource 'dp01').Base -eq 'http://dp01') 'URL or host name = distribution point'
$P = @(ConvertTo-FolderPaths -Path '\\pkgsrv\Updates\0f1e-guid\windows10.0-kb5099999-x64.cab' -Folder 'C:\Updates')
Assert-That ($P.Count -eq 2 -and $P[0] -eq 'C:\Updates\windows10.0-kb5099999-x64.cab' -and $P[1] -eq 'C:\Updates\0f1e-guid\windows10.0-kb5099999-x64.cab') 'folder: file directly, then in its content id folder' ($P -join ' ; ')

Write-Host '=== Local update: masking'
$MaskPairs = New-Object System.Collections.Generic.List[object]
Add-Mask 'WGSRV07' 'HOST-abc123'
Add-Mask 'dp01.corp.example' 'DP'
$T = Protect-Text 'wgsrv07 got it from http://DP01.corp.example/x and dp01 at 10.20.30.40, fe80::1:2:3:4, build 10.0.17763.9487, other.corp.example' $MaskPairs
Assert-That ($T -notmatch '(?i)wgsrv07|dp01|corp\.example|10\.20\.30\.40|fe80') 'names, domain and IPs masked' $T
Assert-That ($T -match 'HOST-abc123' -and $T -match 'http://DP/x' -and $T -match '<ip>' -and $T -match '<domain>') 'aliases in place' $T
Assert-That ($T -match '10\.0\.17763\.9487') 'build number is not taken for an IP address' $T
$T = Protect-Text '2026-12-08 13:58:12 at 2001:db8:0:0:0:0:0:1 and ::1' $MaskPairs
Assert-That ($T -eq '2026-12-08 13:58:12 at <ip> and <ip>') 'clock time stays, full and short IPv6 masked' $T
$A = Get-HostAlias 'wgsrv07'
Assert-That ($A -match '^HOST-[0-9a-f]{6}$' -and $A -eq (Get-HostAlias 'WGSRV07') -and $A -ne (Get-HostAlias 'wgsrv08')) 'host alias: stable, case-insensitive, differs per name' $A

Write-Host '=== Local update: only Windows Update makes a reboot pending (1.4.0)'
$Have = [System.IO.File]::ReadAllText($Local) -match '(?m)^function ConvertTo-LocalPending '
Assert-That $Have 'ConvertTo-LocalPending exists'
if ($Have) {
    . ([scriptblock]::Create((Get-FunctionText 'ConvertTo-LocalPending' -Path $Local)))
    $P = ConvertTo-LocalPending -PfroCount 5 -RebootPending $false -RebootRequired $false
    Assert-That ($P.NeedsReboot -eq $false -and $P.Reasons -eq 'PendingFileRenameOperations(5 entries)') 'PendingFileRenameOperations alone: no reboot, still listed' "$($P.NeedsReboot) / $($P.Reasons)"
    $P = ConvertTo-LocalPending -PfroCount 5 -RebootPending $true -RebootRequired $false
    Assert-That ($P.NeedsReboot -eq $true -and $P.Reasons -eq 'PendingFileRenameOperations(5 entries), RebootPending') 'CBS RebootPending: reboot' "$($P.NeedsReboot) / $($P.Reasons)"
    Assert-That ((ConvertTo-LocalPending -PfroCount 0 -RebootPending $false -RebootRequired $true).NeedsReboot -eq $true) 'WU RebootRequired: reboot'
}

Write-Host '=== Local update: next step'
$Now = Get-Date '2026-12-13 03:00'
$Inst = [pscustomobject]@{ Install = $true; Action = '' }
$Ok   = [pscustomobject]@{ Install = $false; Action = 'Install not needed (build OK)' }
Assert-That ((Get-NextStep -Decision $Inst -NeedsReboot $false -SccmState 'NoClient' -NoReboot $false -LastRebootAt $null -Now $Now).Step -eq 'Install') 'install decision: install'
Assert-That ((Get-NextStep -Decision $Ok -NeedsReboot $false -SccmState 'NoClient' -NoReboot $false -LastRebootAt $null -Now $Now).Step -eq 'None') 'build OK, nothing pending: nothing'
Assert-That ((Get-NextStep -Decision $Ok -NeedsReboot $true -PendingReasons 'RebootPending' -SccmState 'Ready' -NoReboot $false -LastRebootAt $null -Now $Now).Step -eq 'Reboot') 'reboot pending: reboot'
Assert-That ((Get-NextStep -Decision $Ok -NeedsReboot $true -SccmState 'Busy' -NoReboot $false -LastRebootAt $null -Now $Now).Step -eq 'None') 'SCCM installing: no reboot'
Assert-That ((Get-NextStep -Decision $Ok -NeedsReboot $true -SccmState 'Ready' -NoReboot $true -LastRebootAt $null -Now $Now).Step -eq 'None') '-NoReboot: no reboot'
Assert-That ((Get-NextStep -Decision $Ok -NeedsReboot $true -SccmState 'Ready' -NoReboot $false -LastRebootAt $Now.AddHours(-2) -Now $Now).Step -eq 'Guard') 'rebooted 2 h ago and still pending: not again'
Assert-That ((Get-NextStep -Decision $Ok -NeedsReboot $true -SccmState 'Ready' -NoReboot $false -LastRebootAt $Now.AddDays(-7) -Now $Now).Step -eq 'Reboot') 'rebooted a week ago: reboot again'

# ------------------------------------------------------------------------------
# Dry runs against a fake distribution point
# ------------------------------------------------------------------------------
$Work = Join-Path ([IO.Path]::GetTempPath()) "localupdate-tests-$PID"
if (Test-Path -LiteralPath $Work) { Remove-Item -LiteralPath $Work -Recurse -Force }
$Root = Join-Path $Work 'dp'
$Guid = '0f1e2d3c-aaaa-bbbb-cccc-123456789abc'
$null = New-Item -ItemType Directory -Path (Join-Path $Root "SMS_DP_SMSPKG`$\$Guid") -Force
[IO.File]::WriteAllBytes((Join-Path $Root "SMS_DP_SMSPKG`$\$Guid\windows10.0-kb5099999-x64.cab"), [byte[]](1..200))

# Fake DP: TcpListener (no URL reservation or admin needed). Serves files
# under $Root for HEAD/GET; 401 for paths with "locked"; 404 otherwise.
$Port = 18000 + ($PID % 1000)
$Server = Start-Job -ArgumentList $Root, $Port -ScriptBlock {
    param($Root, $Port)
    $L = New-Object Net.Sockets.TcpListener([Net.IPAddress]::Loopback, $Port)
    $L.Start()
    while ($true) {
        $C = $L.AcceptTcpClient()
        try {
            $S = $C.GetStream()
            $R = New-Object IO.StreamReader($S)
            $First = $R.ReadLine()
            while ($true) { $H = $R.ReadLine(); if ([string]::IsNullOrEmpty($H)) { break } }
            $Method, $Target = $First.Split(' ')[0, 1]
            $Path = [Uri]::UnescapeDataString(($Target -split '\?')[0]).TrimStart('/') -replace '/', '\'
            $File = Join-Path $Root $Path
            $Body = [byte[]]@()
            if ($Target -match 'locked') { $Status = '401 Unauthorized' }
            elseif ($Path -and (Test-Path -LiteralPath $File -PathType Leaf)) { $Status = '200 OK'; $Body = [IO.File]::ReadAllBytes($File) }
            else { $Status = '404 Not Found' }
            $Head = [Text.Encoding]::ASCII.GetBytes("HTTP/1.1 $Status`r`nContent-Length: $($Body.Length)`r`nContent-Type: application/octet-stream`r`nConnection: close`r`n`r`n")
            $S.Write($Head, 0, $Head.Length)
            if ($Method -eq 'GET' -and $Body.Length) { $S.Write($Body, 0, $Body.Length) }
            $S.Flush()
        } catch {} finally { $C.Close() }
    }
}
$Dp = "http://127.0.0.1:$Port"
$Up = $false
foreach ($I in 1..40) { try { $null = Invoke-WebRequest -Uri "$Dp/ping" -Method Head -UseBasicParsing -TimeoutSec 2 } catch { if ("$($_.Exception.Message)" -match '404') { $Up = $true; break } }; Start-Sleep -Milliseconds 250 }
Assert-That $Up 'fake distribution point started'

$Cv = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
$OsLabel = if ($Cv.ProductName -match 'Server') { 'Windows Server' } else { 'Windows 11' }
function New-BuildsFile {
    param([string]$Name, [int]$Ubr, [string]$Id = $Guid, [string]$File = 'windows10.0-kb5099999-x64.cab', [string]$Kb = 'KB5099999')
    $P = Join-Path $Root $Name
    @('os,build,kb,released,files', "$OsLabel,$($Cv.CurrentBuildNumber).$Ubr,$Kb,2026-12-08,`"\\pkgsrv.corp.example\Updates\$Id\$File`"") | Set-Content -LiteralPath $P -Encoding Ascii
    return $P
}
function Invoke-Local {
    param([string]$Name, [string]$Arguments)
    $Dir = Join-Path $Work $Name
    $Out = & powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "& '$Local' -WorkDir '$Dir' $Arguments; exit `$LASTEXITCODE" 2>&1 | Out-String
    $Code = $LASTEXITCODE
    $Log = (@(Get-ChildItem -LiteralPath (Join-Path $Dir 'logs') -Filter *.log -ErrorAction SilentlyContinue) | ForEach-Object { Get-Content -LiteralPath $_.FullName -Raw }) -join "`n"
    return [pscustomobject]@{ Code = $Code; Out = $Out; Log = $Log; Dir = $Dir }
}
$Behind = New-BuildsFile 'behind.csv' ([int]$Cv.UBR + 100)

Write-Host '=== Local update: dry run, build behind, files on the DP'
$R = Invoke-Local 'behind' "-BuildsPath '$Behind' -DistributionPoint '$Dp'"
Assert-That ($R.Code -eq 0 -and $R.Out -match 'DRY RUN: would download and install KB5099999') 'would install KB5099999' "exit $($R.Code)"
Assert-That ($R.Log -match "SMS_DP_SMSPKG\`$/$Guid/windows10.0-kb5099999-x64.cab") 'falls back to the plain folder URL'
Assert-That ($R.Log -notmatch [regex]::Escape($env:COMPUTERNAME) -and $R.Log -notmatch [regex]::Escape("\$env:USERNAME") -and $R.Log -notmatch '127\.0\.0\.1' -and $R.Log -match 'HOST-[0-9a-f]{6}') 'log: no computer name, account or IP'
Assert-That (Test-Path -LiteralPath (Join-Path $R.Dir 'history.csv')) 'history.csv written'
Assert-That (-not (Test-Path -LiteralPath (Join-Path $R.Dir 'install'))) 'nothing downloaded in a dry run'

Write-Host '=== Local update: expected builds file over HTTP'
$R = Invoke-Local 'http' "-BuildsPath '$Dp/behind.csv' -DistributionPoint '$Dp'"
Assert-That ($R.Code -eq 0 -and $R.Out -match 'would download and install') 'read from the URL' "exit $($R.Code)"

Write-Host '=== Local update: file missing on the DP'
$Missing = New-BuildsFile 'missing.csv' ([int]$Cv.UBR + 100) -File 'windows10.0-kb5000000-x64.cab'
$R = Invoke-Local 'missing' "-BuildsPath '$Missing' -DistributionPoint '$Dp'"
Assert-That ($R.Code -eq 1 -and $R.Out -match 'not found on the distribution point') 'FAILED, names the file' "exit $($R.Code)"

Write-Host '=== Local update: DP wants a login'
$Locked = New-BuildsFile 'locked.csv' ([int]$Cv.UBR + 100) -Id 'locked-guid'
$R = Invoke-Local 'locked' "-BuildsPath '$Locked' -DistributionPoint '$Dp'"
Assert-That ($R.Code -eq 1 -and $R.Out -match 'allow anonymous') 'FAILED with the anonymous-access hint' "exit $($R.Code)"

Write-Host '=== Local update: files from a local folder (path to the .cab given)'
$Folder = Join-Path $Work 'updates'
$null = New-Item -ItemType Directory -Path $Folder -Force
[IO.File]::WriteAllBytes((Join-Path $Folder 'Windows10.0-KB5099999-x64.cab'), [byte[]](1..100))
$R = Invoke-Local 'folder' "-BuildsPath '$Behind' -DistributionPoint '$(Join-Path $Folder 'Windows10.0-KB5099999-x64.cab')'"
Assert-That ($R.Code -eq 0 -and $R.Out -match 'DRY RUN: would install KB5099999' -and $R.Out -match 'found in the folder') 'found in the folder, installed from there (no copy)' "exit $($R.Code)"

Write-Host '=== Local update: file in the content id subfolder, relative paths'
$Sub = Join-Path $Work 'updates2'
$null = New-Item -ItemType Directory -Path (Join-Path $Sub $Guid) -Force
[IO.File]::WriteAllBytes((Join-Path $Sub "$Guid\windows10.0-kb5099999-x64.cab"), [byte[]](1..100))
Copy-Item -LiteralPath $Behind -Destination (Join-Path $Work 'rel.csv')
$Dir = Join-Path $Work 'relative'
$Out = & powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "Set-Location '$Work'; & '$Local' -WorkDir '$Dir' -BuildsPath .\rel.csv -UpdateFolder .\updates2; exit `$LASTEXITCODE" 2>&1 | Out-String
Assert-That ($LASTEXITCODE -eq 0 -and $Out -match 'would install KB5099999') 'found in <folder>\<content id>; .\ paths and -UpdateFolder work' "exit $LASTEXITCODE"

Write-Host '=== Local update: file not in the folder'
$R = Invoke-Local 'folder-missing' "-BuildsPath '$Missing' -DistributionPoint '$Folder'"
Assert-That ($R.Code -eq 1 -and $R.Out -match 'not found in the folder') 'FAILED, names the folder' "exit $($R.Code)"

Write-Host '=== Local update: kb that is not KB + digits'
$BadKb = New-BuildsFile 'badkb.csv' ([int]$Cv.UBR + 100) -Kb '..\..\Windows'
$R = Invoke-Local 'badkb' "-BuildsPath '$BadKb' -DistributionPoint '$Dp'"
Assert-That ($R.Code -eq 1 -and $R.Out -match 'is not like KB5012345') 'FAILED, no folder made from it' "exit $($R.Code)"

Write-Host '=== Local update: work folder lock check'
$Plain = Join-Path $Work 'plain-folder'
$null = New-Item -ItemType Directory -Path $Plain -Force
$Junction = Join-Path $Work 'junction'
$null = & cmd.exe /c mklink /J "$Junction" "$Plain"
Assert-That (-not (Test-LockedFolder (Join-Path $Work 'no-such-folder'))) 'missing folder: not locked'
Assert-That (-not (Test-LockedFolder $Plain)) 'folder with inherited user rights: not locked'
Assert-That ((Test-Path -LiteralPath $Junction) -and -not (Test-LockedFolder $Junction)) 'junction: not locked'
cmd.exe /c rmdir "$Junction"

Write-Host '=== Local update: build OK'
$Same = New-BuildsFile 'same.csv' ([int]$Cv.UBR)
$R = Invoke-Local 'same' "-BuildsPath '$Same' -DistributionPoint '$Dp'"
Assert-That ($R.Code -eq 0 -and $R.Out -match 'RESULT: OK' -and $R.Out -notmatch 'would download') 'OK, no install' "exit $($R.Code)"

Write-Host '=== Local update: check after boot'
$R = Invoke-Local 'boot-none' '-AfterBoot'
Assert-That ($R.Code -eq 0 -and $R.Out -match 'nothing to check') 'no reboot by the script: nothing to check' "exit $($R.Code)"
$Boot = (Get-CimInstance Win32_OperatingSystem).LastBootUpTime
$Dir = Join-Path $Work 'boot-done'
$null = New-Item -ItemType Directory -Path $Dir -Force
[pscustomobject]@{ RebootAt = $Boot.AddMinutes(-3).ToString('o'); Reason = 'KB5099999 installed'; BuildBefore = '10.0.26300.1'; ExpectedUbr = [int]$Cv.UBR; Checked = $false } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $Dir 'state.json') -Encoding Ascii
$R = Invoke-Local 'boot-done' '-AfterBoot'
Assert-That ($R.Log -match 'After the reboot: rebooted \(KB5099999 installed\).*build 10\.0\.26300\.1 ->') 'reports build before -> after' $R.Log
Assert-That ((Get-Content -LiteralPath (Join-Path $Dir 'state.json') -Raw | ConvertFrom-Json).Checked -eq $true) 'reported once (state checked)'
$Dir = Join-Path $Work 'boot-missed'
$null = New-Item -ItemType Directory -Path $Dir -Force
[pscustomobject]@{ RebootAt = (Get-Date).AddHours(1).ToString('o'); Reason = 'x'; BuildBefore = '10.0.1.1'; ExpectedUbr = $null; Checked = $false } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $Dir 'state.json') -Encoding Ascii
$R = Invoke-Local 'boot-missed' '-AfterBoot'
Assert-That ($R.Code -eq 3 -and $R.Out -match 'did not happen') 'reboot that did not happen: ATTENTION' "exit $($R.Code)"

$IsAdmin = (New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $IsAdmin) {
    Write-Host '=== Local update: -Live needs administrator rights'
    $R = Invoke-Local 'live-noadmin' "-BuildsPath '$Behind' -DistributionPoint '$Dp' -Live"
    Assert-That ($R.Code -eq 1 -and $R.Out -match 'needs administrator') 'refused, nothing changed' "exit $($R.Code)"
}

Stop-Job $Server -ErrorAction SilentlyContinue
Remove-Job $Server -Force -ErrorAction SilentlyContinue
Remove-Item -LiteralPath $Work -Recurse -Force -ErrorAction SilentlyContinue
