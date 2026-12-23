#Requires -Version 5.1
# Update-FromGitHub.ps1 - version 1.1.1
<#
.SYNOPSIS
    Downloads every file of the Staged-Reboot repository from GitHub into
    this folder (default C:\Scripts\stage-reboot), keeping your own files.

.DESCRIPTION
    1. Downloads the repository as one zip (HTTPS, TLS 1.2, through the
       proxy - see -Proxy).
    2. Unpacks it into a temporary folder and removes the "downloaded from
       the internet" mark (Unblock-File), so the scripts run.
    3. Copies the files here:
         * scripts, tests and text files: replaced. The old copy of every
           file that changes goes to _backup\<time>\ first.
         * example files (*.example.csv, *.example.psd1): copied only when
           missing - your edited copy is never overwritten.
         * never touched (not in the repository): your waves CSVs,
           expected_builds.csv, Staged-Reboot.settings.psd1, *.cred, the run
           folders and logs.
    4. Shows the versions before and after, and which files changed.
    Nothing is deleted. Run Invoke-TestPlan.ps1 afterwards (test-plan.txt A).

.PARAMETER TargetDir
    Where the files go. Default: the folder of this script.

.PARAMETER Branch
    Branch, tag or commit to download. Default: main.

.PARAMETER Repository
    owner/name on GitHub. Default: glasergabriel/windows-update-reboot.

.PARAMETER Proxy
    The web proxy, e.g. http://proxy.corp.example:8080 (or proxy:8080).
    Without it the first one found is used: HTTPS_PROXY / HTTP_PROXY, the
    Windows Internet Options proxy (also a PAC script), the WinHTTP proxy
    (netsh winhttp show proxy); none found = direct. The console shows
    which one was used.

.PARAMETER ProxyCredential
    Only when the proxy needs another account than the logged-on one:
    -ProxyCredential DOMAIN\user asks for the password (nothing is saved).
    Without it the proxy gets your Windows logon (Kerberos/NTLM).

.EXAMPLE
    C:\Scripts\stage-reboot\Update-FromGitHub.ps1 -WhatIf
    C:\Scripts\stage-reboot\Update-FromGitHub.ps1
    C:\Scripts\stage-reboot\Update-FromGitHub.ps1 -Proxy http://proxy.corp.example:8080
    C:\Scripts\stage-reboot\Update-FromGitHub.ps1 -Proxy http://proxy.corp.example:8080 -ProxyCredential DOMAIN\user

.NOTES
    First time on a host (the script is not there yet), in PowerShell 5.1:
      [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
      New-Item -ItemType Directory C:\Scripts\stage-reboot -Force | Out-Null
      Invoke-WebRequest https://raw.githubusercontent.com/glasergabriel/windows-update-reboot/main/Update-FromGitHub.ps1 -OutFile C:\Scripts\stage-reboot\Update-FromGitHub.ps1 -UseBasicParsing
      Unblock-File C:\Scripts\stage-reboot\Update-FromGitHub.ps1
      C:\Scripts\stage-reboot\Update-FromGitHub.ps1
    Behind a proxy, add to the Invoke-WebRequest line:
      -Proxy http://proxy.corp.example:8080 -ProxyUseDefaultCredentials
    (another account: -Proxy ... -ProxyCredential DOMAIN\user) and run the
    script with -Proxy http://proxy.corp.example:8080.
    Exit code: 0 = done (or nothing to change), 1 = download or copy failed.
    Windows PowerShell 5.1. Keep this file pure ASCII.
#>
[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [string]$TargetDir = $PSScriptRoot,
    [string]$Branch = 'main',
    [string]$Repository = 'glasergabriel/windows-update-reboot',
    [string]$Proxy,
    [System.Management.Automation.PSCredential]
    [System.Management.Automation.Credential()]
    $ProxyCredential = [System.Management.Automation.PSCredential]::Empty
)

$ErrorActionPreference = 'Stop'
# -WhatIf: handled here (preview list), not passed down - else Get-FileHash and
# the temporary download folder would be 'what-if' too
$Preview = [bool]$WhatIfPreference
$WhatIfPreference = $false
$ProgressPreference    = 'SilentlyContinue'   # Invoke-WebRequest is very slow with the progress bar in 5.1
$Stamp = Get-Date -Format 'yyyy-MM-dd_HHmmss'
$Url   = "https://github.com/$Repository/archive/$Branch.zip"
$Temp  = Join-Path ([System.IO.Path]::GetTempPath()) "staged-reboot-update-$Stamp"

function Get-Versions {
    param([string]$Dir)
    $V = [ordered]@{}
    foreach ($F in Get-ChildItem -LiteralPath $Dir -Filter '*.ps1' -File -ErrorAction SilentlyContinue) {
        $Head = Get-Content -LiteralPath $F.FullName -TotalCount 3 -ErrorAction SilentlyContinue
        $M = [regex]::Match(($Head -join "`n"), '- version (\S+)')
        if ($M.Success) { $V[$F.Name] = $M.Groups[1].Value }
    }
    return $V
}

function ConvertTo-ProxyUri {
    # "proxy:8080", "http://proxy:8080" or "http=p:80;https=p:8443" -> [Uri] or $null
    param([string]$Text)
    $T = "$Text".Trim()
    if (-not $T) { return $null }
    if ($T -match '=') {
        $Parts = @{}
        foreach ($P in $T -split ';') { if ($P -match '^\s*(\w+)\s*=\s*(\S+)') { $Parts[$Matches[1].ToLower()] = $Matches[2] } }
        $T = if ($Parts['https']) { $Parts['https'] } elseif ($Parts['http']) { $Parts['http'] } else { '' }
        if (-not $T) { return $null }
    }
    $T = ($T -split '[;\s]')[0]
    if ($T -notmatch '://') { $T = "http://$T" }
    $U = $null
    if ([Uri]::TryCreate($T, [UriKind]::Absolute, [ref]$U)) { return $U }
    return $null
}

function Get-WinHttpProxy {
    # The machine proxy set with "netsh winhttp set proxy" (read from the
    # registry: the netsh text is translated on non-English Windows)
    try {
        $Raw = (Get-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Internet Settings\Connections' -Name WinHttpSettings -ErrorAction Stop).WinHttpSettings
        if ($Raw.Length -lt 16 -or -not ([BitConverter]::ToInt32($Raw, 8) -band 2)) { return '' }   # flag 2 = proxy server set
        $Len = [BitConverter]::ToInt32($Raw, 12)
        if ($Len -le 0 -or 16 + $Len -gt $Raw.Length) { return '' }
        return [Text.Encoding]::ASCII.GetString($Raw, 16, $Len)
    } catch { return '' }
}

function Resolve-Proxy {
    # First found wins: -Proxy, HTTPS_PROXY/HTTP_PROXY, Windows Internet
    # Options (also a PAC script), WinHTTP (netsh). $null = direct.
    param([string]$Given, [Uri]$Target)
    $Found = @()
    if ($Given) { $Found += , @($Given, '-Proxy') }
    foreach ($N in 'HTTPS_PROXY', 'HTTP_PROXY') {
        $E = [Environment]::GetEnvironmentVariable($N)
        if ($E) { $Found += , @($E, "the $N environment variable") }
    }
    try {
        $S = [System.Net.WebRequest]::GetSystemWebProxy().GetProxy($Target)
        if ($S -and $S.AbsoluteUri -ne $Target.AbsoluteUri) { $Found += , @($S.AbsoluteUri, 'Windows Internet Options') }
    } catch { }
    $W = Get-WinHttpProxy
    if ($W) { $Found += , @($W, 'WinHTTP (netsh winhttp show proxy)') }
    foreach ($F in $Found) {
        $U = ConvertTo-ProxyUri $F[0]
        if ($U) {
            if ($U.UserInfo) { Write-Host "The proxy address has a user name/password in it - ignored; use -ProxyCredential." -ForegroundColor Yellow }
            $Clean = [Uri]('{0}://{1}:{2}' -f $U.Scheme, $U.Host, $U.Port)   # no user:password@
            return [pscustomobject]@{ Uri = $Clean; Show = $Clean.Authority; From = $F[1] }
        }
        if ($F[1] -eq '-Proxy') { throw "-Proxy '$Given' is not an address. Example: -Proxy http://proxy.corp.example:8080" }
    }
    return $null
}

function Get-DownloadHint {
    param($Err, $ProxyUsed)
    $Status = $null
    $Ex = $Err.Exception
    while ($Ex) {
        if ($Ex -is [System.Net.WebException] -and $Ex.Response) { $Status = [int]$Ex.Response.StatusCode; break }
        $Ex = $Ex.InnerException
    }
    if ($Status -eq 407) {
        if ($ProxyCredential -ne [System.Management.Automation.PSCredential]::Empty) {
            return "The proxy rejected the account $($ProxyCredential.UserName): check the name and password."
        }
        return "The proxy wants a login that your Windows account does not give: add -ProxyCredential DOMAIN\user (asks for the password)."
    }
    if (-not $ProxyUsed) {
        return "No proxy was found on this host. Behind a proxy? Add -Proxy http://<proxy>:<port> (the address is in Internet Options > Connections > LAN settings on a PC that can browse)."
    }
    return "Proxy $($ProxyUsed.Show) (from $($ProxyUsed.From)) was used: is the address and port right? Can this host open https://github.com in a browser? Another proxy: -Proxy http://<proxy>:<port>."
}

try {
    if (-not (Test-Path -LiteralPath $TargetDir)) {
        if (-not $Preview) { $null = New-Item -ItemType Directory -Path $TargetDir -Force }
    }
    $Before = if (Test-Path -LiteralPath $TargetDir) { Get-Versions $TargetDir } else { @{} }

    # 1. Download (TLS 1.2 is not on by default in Windows PowerShell 5.1)
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    # The temporary download folder is made even with -WhatIf (only the target is protected)
    $null = New-Item -ItemType Directory -Path $Temp -Force
    $Zip = Join-Path $Temp 'repo.zip'
    $Web = @{ UseBasicParsing = $true }
    $ProxyUsed = Resolve-Proxy -Given $Proxy -Target ([Uri]$Url)
    if ($ProxyUsed) {
        $Web.Proxy = $ProxyUsed.Uri
        if ($ProxyCredential -ne [System.Management.Automation.PSCredential]::Empty) {
            $Web.ProxyCredential = $ProxyCredential
            $Login = "as $($ProxyCredential.UserName)"
        } else {
            $Web.ProxyUseDefaultCredentials = $true
            $Login = 'with your Windows account'
        }
        Write-Host "Proxy: $($ProxyUsed.Show) (from $($ProxyUsed.From)), log on $Login"
    } else {
        Write-Host "Proxy: none (direct to the internet)"
    }
    # The zip of a branch name is cached by GitHub for some minutes after a
    # push: ask for the newest commit first and download exactly that one.
    try {
        $Commit = Invoke-RestMethod @Web -Uri "https://api.github.com/repos/$Repository/commits/$Branch" -Headers @{ 'User-Agent' = 'Update-FromGitHub' }
        $Url = "https://github.com/$Repository/archive/$($Commit.sha).zip"
        Write-Host "Newest commit on ${Branch}: $($Commit.sha.Substring(0, 7)) ($($Commit.commit.committer.date)) - $(($Commit.commit.message -split "`n")[0])"
    } catch {
        Write-Host "Could not read the newest commit ($($_.Exception.Message)) - downloading '$Branch' as it is (may be a few minutes old)." -ForegroundColor Yellow
    }
    Write-Host "Downloading $Url ..."
    try { Invoke-WebRequest @Web -Uri $Url -OutFile $Zip }
    catch { throw "Download failed: $($_.Exception.Message)`r`n  $(Get-DownloadHint -Err $_ -ProxyUsed $ProxyUsed)" }
    Write-Host ("  {0:N0} KB" -f ((Get-Item -LiteralPath $Zip).Length / 1KB))

    # 2. Unpack, remove the internet mark
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $Unpacked = Join-Path $Temp 'x'
    [System.IO.Compression.ZipFile]::ExtractToDirectory($Zip, $Unpacked)
    $Root = @(Get-ChildItem -LiteralPath $Unpacked -Directory)[0].FullName   # GitHub puts everything in "<repo>-<branch>\"
    Get-ChildItem -LiteralPath $Root -Recurse -File | Unblock-File

    # 3. Copy
    $Backup  = Join-Path $TargetDir "_backup\$Stamp"
    $Changed = New-Object System.Collections.Generic.List[string]
    $Added   = New-Object System.Collections.Generic.List[string]
    $Kept    = New-Object System.Collections.Generic.List[string]
    foreach ($F in Get-ChildItem -LiteralPath $Root -Recurse -File) {
        $Rel = $F.FullName.Substring($Root.Length).TrimStart('\')
        if ($Rel -like '.git*') { continue }                          # .gitignore, .gitattributes
        $Dest = Join-Path $TargetDir $Rel
        $Exists = Test-Path -LiteralPath $Dest
        if ($Exists -and $Rel -like '*.example.*') { $Kept.Add($Rel); continue }   # your edited example file stays
        if ($Exists -and (Get-FileHash -LiteralPath $Dest).Hash -eq (Get-FileHash -LiteralPath $F.FullName).Hash) { continue }
        if ($Exists) { $Changed.Add($Rel) } else { $Added.Add($Rel) }
        if ($Preview) { continue }
        $DestDir = Split-Path -Path $Dest -Parent
        if (-not (Test-Path -LiteralPath $DestDir)) { $null = New-Item -ItemType Directory -Path $DestDir -Force }
        if ($Exists) {
            $B = Join-Path $Backup $Rel
            $null = New-Item -ItemType Directory -Path (Split-Path -Path $B -Parent) -Force
            Copy-Item -LiteralPath $Dest -Destination $B -Force
        }
        Copy-Item -LiteralPath $F.FullName -Destination $Dest -Force
    }

    # 4. Report
    $After = if ($Preview) { Get-Versions $Root } else { Get-Versions $TargetDir }
    Write-Host ""
    Write-Host "Versions$(if ($Preview) { ' (after the update)' }):"
    foreach ($K in $After.Keys) {
        $Old = $Before[$K]
        $Note = if (-not $Old) { '(new)' } elseif ($Old -ne $After[$K]) { "(was $Old)" } else { '(same)' }
        Write-Host ("  {0,-30} {1,-8} {2}" -f $K, $After[$K], $Note) -ForegroundColor $(if ($Note -eq '(same)') { 'Gray' } else { 'Green' })
    }
    Write-Host ""
    if ($Preview) { Write-Host "-WhatIf: nothing was changed. It would:" -ForegroundColor Yellow }
    Write-Host "Replaced: $($Changed.Count)$(if ($Changed.Count) { ' - ' + ($Changed -join ', ') })"
    Write-Host "Added:    $($Added.Count)$(if ($Added.Count) { ' - ' + ($Added -join ', ') })"
    if ($Changed.Count -and -not $Preview) { Write-Host "Old copies: $Backup" -ForegroundColor Gray }
    if ($Kept.Count) { Write-Host "Kept your: $($Kept -join ', ') (new example in the repository not copied)" -ForegroundColor Gray }
    if (-not $Preview -and -not (Test-Path -LiteralPath (Join-Path $TargetDir 'Staged-Reboot.settings.psd1'))) {
        Write-Host "No Staged-Reboot.settings.psd1 yet: copy Staged-Reboot.settings.example.psd1 to it and fill it in (test-plan.txt A2)." -ForegroundColor Yellow
    }
    Write-Host "Next: $(Join-Path $TargetDir 'Invoke-TestPlan.ps1')" -ForegroundColor Green
    $Code = 0
} catch {
    Write-Host "FAILED: $($_.Exception.Message)" -ForegroundColor Red
    Write-Host "Nothing more was changed. Files already copied are listed in the backup folder (if any)." -ForegroundColor Red
    $Code = 1
} finally {
    if (Test-Path -LiteralPath $Temp) { Remove-Item -LiteralPath $Temp -Recurse -Force -ErrorAction SilentlyContinue }
}
exit $Code
