# Checks Send-PortalReport.ps1 against a fake portal on localhost. No server needed.
# Run: powershell -File .\tests\Test-Send-PortalReport.ps1
$ErrorActionPreference = 'Stop'
$Root = Join-Path $PSScriptRoot '..'
$Shell = (Get-Process -Id $PID).Path

$script:Failed = 0
function Assert {
    param([string]$Name, [bool]$Condition)
    if ($Condition) { Write-Host "ok    $Name" }
    else { Write-Host "FAIL  $Name"; $script:Failed++ }
}

$Base = Join-Path ([IO.Path]::GetTempPath()) ('spr-test-{0}' -f [guid]::NewGuid().ToString('N'))
$Tool = Join-Path $Base 'Tool'
$null = New-Item -ItemType Directory -Path $Tool -Force
Copy-Item (Join-Path $Root 'Send-PortalReport.ps1') $Base
# The same block every script of the repository has, taken from one of them
$Source = Get-Content -Raw (Join-Path $Root 'Remove-OneDrive/Remove-OneDrive.ps1')
$Hook = [regex]::Match($Source, '(?s)# -Report: send this run.*?\r?\n}\r?\n').Value
$Script = "param([string]`$Name, [switch]`$Loud, [int]`$Code, [Alias('Report')][switch]`$SendReport)" + "`r`n" + $Hook + @'
Write-Host "hello $Name loud=$Loud"
$File = Join-Path $PSScriptRoot 'result.csv'
Set-Content -LiteralPath $File -Value 'a,b'
$global:PortalReportFiles += @($File)
exit $Code
'@
Set-Content -LiteralPath (Join-Path $Tool 'Tool.ps1') -Value $Script

$Port = 18765
$Url = "http://localhost:$Port"
$Server = Start-Job -ArgumentList $Url, $Base -ScriptBlock {
    param($Url, $Base)
    $L = New-Object Net.HttpListener
    $L.Prefixes.Add("$Url/")
    $L.Start()
    $N = 0
    while ($true) {
        $Next = $L.GetContextAsync()
        while (-not $Next.Wait(200)) { }   # a blocking call could not be stopped
        $C = $Next.Result
        $Reader = New-Object IO.StreamReader($C.Request.InputStream, [Text.Encoding]::UTF8)
        $N++
        [IO.File]::WriteAllText((Join-Path $Base "got$N.json"), $Reader.ReadToEnd())
        $C.Response.StatusCode = 200
        $C.Response.Close()
    }
}
try {
    Start-Sleep -Seconds 3
    $env:ProgramData = Join-Path $Base 'programdata'
    $env:INFRAPORTAL_URL = $Url
    $Out = & $Shell -NoProfile -File (Join-Path $Tool 'Tool.ps1') -Report -Name world -Loud -Code 3
    Assert 'the exit code of the script is kept' ($LASTEXITCODE -eq 3)
    Assert 'the script ran once, with its parameters' (@($Out | Where-Object { $_ -eq 'hello world loud=True' }).Count -eq 1)
    $Got = Get-Content -Raw (Join-Path $Base 'got1.json') | ConvertFrom-Json
    Assert 'script and exit code are reported' ($Got.Script -eq 'Tool.ps1' -and $Got.ExitCode -eq 3)
    Assert 'console output is reported' ($Got.Output -like '*hello world loud=True*')
    Assert 'the report file is attached' (@($Got.Files).Count -eq 1 -and $Got.Files[0].Name -eq 'result.csv')

    $env:INFRAPORTAL_URL = 'http://localhost:1'
    $null = & $Shell -NoProfile -File (Join-Path $Tool 'Tool.ps1') -Report -Code 0
    Assert 'a portal that is down does not fail the script' ($LASTEXITCODE -eq 0)
    Assert 'the report is kept' (@(Get-ChildItem (Join-Path $env:ProgramData 'PortalReports') -Filter *.json).Count -eq 1)

    $env:INFRAPORTAL_URL = $Url
    $null = & $Shell -NoProfile -File (Join-Path $Tool 'Tool.ps1') -Report -Code 0
    Assert 'the kept report is sent with the next run' ((Test-Path (Join-Path $Base 'got3.json')) -and
        @(Get-ChildItem (Join-Path $env:ProgramData 'PortalReports') -Filter *.json).Count -eq 0)

    $null = & $Shell -NoProfile -File (Join-Path $Tool 'Tool.ps1') -Code 0
    Assert 'without -Report nothing is sent' (-not (Test-Path (Join-Path $Base 'got4.json')))

    $env:INFRAPORTAL_URL = ''
    $Out = & $Shell -NoProfile -File (Join-Path $Tool 'Tool.ps1') -Report -Name x -Code 2
    Assert 'without a portal address the script just runs' ($LASTEXITCODE -eq 2 -and $Out -contains 'hello x loud=False')

    . (Join-Path $Root 'Send-PortalReport.ps1') -FunctionsOnly
    Assert 'secrets are left out of the parameters' ((Format-ReportParameters @{ Password = 'p@ss'; SendReport = $true }) -eq '-Password ***')
} finally {
    Stop-Job $Server
    Remove-Job $Server -Force
    Remove-Item -LiteralPath $Base -Recurse -Force -ErrorAction SilentlyContinue
}
if ($script:Failed) { Write-Host "$script:Failed check(s) FAILED"; exit 1 }
Write-Host 'All checks passed.'
