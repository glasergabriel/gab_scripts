#Requires -Version 5.1
# Update-FromGitHub.ps1 - version 1.1.1
<#
.SYNOPSIS
    Downloads every script of the gab_scripts repository from GitHub into this
    folder, keeping your own files.

.DESCRIPTION
    1. Downloads the repository as one zip (HTTPS, TLS 1.2, through the
       proxy - see -Proxy).
    2. Unpacks it into a temporary folder and removes the "downloaded from
       the internet" mark (Unblock-File), so the scripts run.
    3. Copies the files here, one folder per script:
         * scripts and text files: replaced. The old copy of every file that
           changes goes to _backup\<time>\ first.
         * example files (*.example.*): copied only when missing - your edited
           copy is never overwritten.
         * never touched (not in the repository): your user and server lists,
           *.settings.psd1, KeePass databases, run folders and logs.
         * not copied: .git* files and the docs folder.
    4. Shows the versions before and after, and which files changed.
    Nothing is deleted. A folder that is a git clone is refused: use git pull.

.PARAMETER TargetDir
    Where the files go. Default: the folder of this script.

.PARAMETER Branch
    Branch, tag or commit to download. Default: main.

.PARAMETER Repository
    owner/name on GitHub. Default: glasergabriel/gab_scripts.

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
    C:\Scripts\gab_scripts\Update-FromGitHub.ps1 -WhatIf
    C:\Scripts\gab_scripts\Update-FromGitHub.ps1
    C:\Scripts\gab_scripts\Update-FromGitHub.ps1 -Proxy http://proxy.corp.example:8080

.NOTES
    First time on a computer (the script is not there yet), in PowerShell 5.1:
      [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
      New-Item -ItemType Directory C:\Scripts\gab_scripts -Force | Out-Null
      Invoke-WebRequest https://raw.githubusercontent.com/glasergabriel/gab_scripts/main/Update-FromGitHub.ps1 -OutFile C:\Scripts\gab_scripts\Update-FromGitHub.ps1 -UseBasicParsing
      Unblock-File C:\Scripts\gab_scripts\Update-FromGitHub.ps1
      C:\Scripts\gab_scripts\Update-FromGitHub.ps1
    Behind a proxy, add to the Invoke-WebRequest line:
      -Proxy http://proxy.corp.example:8080 -ProxyUseDefaultCredentials
    and run the script with -Proxy http://proxy.corp.example:8080.
    Exit code: 0 = done (or nothing to change), 1 = download or copy failed.
    Windows PowerShell 5.1. Keep this file pure ASCII.
#>
[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [string]$TargetDir = $PSScriptRoot,
    [string]$Branch = 'main',
    [string]$Repository = 'glasergabriel/gab_scripts',
    [string]$Proxy,
    [System.Management.Automation.PSCredential]
    [System.Management.Automation.Credential()]
    $ProxyCredential = [System.Management.Automation.PSCredential]::Empty,
    # For tests\Test-Update-FromGitHub.ps1: only load the functions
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

$ErrorActionPreference = 'Stop'
# -WhatIf: handled here (preview list), not passed down - else Get-FileHash and
# the temporary download folder would be 'what-if' too
$Preview = [bool]$WhatIfPreference
$WhatIfPreference = $false
$ProgressPreference    = 'SilentlyContinue'   # Invoke-WebRequest is very slow with the progress bar in 5.1
$Stamp = Get-Date -Format 'yyyy-MM-dd_HHmmss'
$Url   = "https://github.com/$Repository/archive/$Branch.zip"
$Temp  = Join-Path ([System.IO.Path]::GetTempPath()) "gab-scripts-update-$Stamp"

# $ScriptVersion of every script, by its path under $Dir
function Get-Versions {
    param([string]$Dir)
    $V = [ordered]@{}
    $Root = (Resolve-Path -LiteralPath $Dir).ProviderPath.TrimEnd('\')
    foreach ($F in Get-ChildItem -LiteralPath $Root -Filter '*.ps1' -File -Recurse -ErrorAction SilentlyContinue) {
        $Rel = $F.FullName.Substring($Root.Length).TrimStart('\')
        if ($Rel -match '(^|\\)_backup\\') { continue }   # at any depth
        $M = [regex]::Match((Get-Content -Raw -LiteralPath $F.FullName), '(?m)^\$ScriptVersion\s*=\s*''([^'']+)''')
        if ($M.Success) { $V[$Rel] = $M.Groups[1].Value }
    }
    return $V
}

# Copies the unpacked repository over $Target. Returns what was (or with
# -Preview would be) replaced, added and kept.
function Copy-RepositoryFiles {
    param([string]$Source, [string]$Target, [string]$Backup, [bool]$Preview)
    $Root = (Get-Item -LiteralPath $Source).FullName.TrimEnd('\')
    $Changed = New-Object System.Collections.Generic.List[string]
    $Added   = New-Object System.Collections.Generic.List[string]
    $Kept    = New-Object System.Collections.Generic.List[string]
    foreach ($F in Get-ChildItem -LiteralPath $Root -Recurse -File -Force) {
        $Rel = $F.FullName.Substring($Root.Length).TrimStart('\')
        if ($F.Name -like '.git*' -or $Rel -like 'docs\*') { continue }
        $Dest = Join-Path $Target $Rel
        $Exists = Test-Path -LiteralPath $Dest
        if ($Exists -and (Get-FileHash -LiteralPath $Dest).Hash -eq (Get-FileHash -LiteralPath $F.FullName).Hash) { continue }
        if ($Exists -and $F.Name -like '*.example.*') { $Kept.Add($Rel); continue }   # your edited example file stays
        if ($Exists) { $Changed.Add($Rel) } else { $Added.Add($Rel) }
        if ($Preview) { continue }
        $null = New-Item -ItemType Directory -Path (Split-Path -Path $Dest -Parent) -Force
        if ($Exists) {
            $B = Join-Path $Backup $Rel
            $null = New-Item -ItemType Directory -Path (Split-Path -Path $B -Parent) -Force
            Copy-Item -LiteralPath $Dest -Destination $B -Force
        }
        Copy-Item -LiteralPath $F.FullName -Destination $Dest -Force
    }
    return [pscustomobject]@{ Changed = $Changed.ToArray(); Added = $Added.ToArray(); Kept = $Kept.ToArray() }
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

if ($FunctionsOnly) { return }

try {
    if (Test-Path -LiteralPath (Join-Path $TargetDir '.git')) { throw "$TargetDir is a git clone. Update it with: git -C `"$TargetDir`" pull" }
    if (-not $Preview) { $null = New-Item -ItemType Directory -Path $TargetDir -Force }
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
    $Backup = Join-Path $TargetDir "_backup\$Stamp"
    $Done = Copy-RepositoryFiles -Source $Root -Target $TargetDir -Backup $Backup -Preview $Preview

    # 4. Report
    $After = if ($Preview) { Get-Versions $Root } else { Get-Versions $TargetDir }
    Write-Host ""
    Write-Host "Versions$(if ($Preview) { ' (after the update)' }):"
    foreach ($K in $After.Keys) {
        $Old = $Before[$K]
        $Note = if (-not $Old) { '(new)' } elseif ($Old -ne $After[$K]) { "(was $Old)" } else { '(same)' }
        Write-Host ("  {0,-60} {1,-8} {2}" -f $K, $After[$K], $Note) -ForegroundColor $(if ($Note -eq '(same)') { 'Gray' } else { 'Green' })
    }
    Write-Host ""
    if ($Preview) { Write-Host "-WhatIf: nothing was changed. It would:" -ForegroundColor Yellow }
    Write-Host "Replaced: $($Done.Changed.Count)$(if ($Done.Changed.Count) { ' - ' + ($Done.Changed -join ', ') })"
    Write-Host "Added:    $($Done.Added.Count)$(if ($Done.Added.Count) { ' - ' + ($Done.Added -join ', ') })"
    if ($Done.Changed.Count -and -not $Preview) { Write-Host "Old copies: $Backup" -ForegroundColor Gray }
    if ($Done.Kept.Count) { Write-Host "Kept your: $($Done.Kept -join ', ') (new example in the repository not copied)" -ForegroundColor Gray }
    $Code = 0
} catch {
    Write-Host "FAILED: $($_.Exception.Message)" -ForegroundColor Red
    Write-Host "Nothing more was changed. Files already copied are listed in the backup folder (if any)." -ForegroundColor Red
    $Code = 1
} finally {
    if (Test-Path -LiteralPath $Temp) { Remove-Item -LiteralPath $Temp -Recurse -Force -ErrorAction SilentlyContinue }
}
exit $Code
