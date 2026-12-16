# Checks for the copy step of Update-FromGitHub.ps1. No network needed.
# Run: powershell -File .\tests\Test-Update-FromGitHub.ps1
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '..\Update-FromGitHub.ps1') -FunctionsOnly

$script:Failed = 0
function Assert {
    param([string]$Name, [bool]$Condition)
    if ($Condition) { Write-Host "ok    $Name" }
    else { Write-Host "FAIL  $Name"; $script:Failed++ }
}
function New-File($Path, $Text) {
    New-Item -ItemType Directory -Path (Split-Path -Parent $Path) -Force | Out-Null
    [IO.File]::WriteAllText($Path, $Text)
}

$Base = Join-Path $env:TEMP ('ufg-test-{0}' -f [guid]::NewGuid().ToString('N'))
$Source = Join-Path $Base 'repo'
$Target = Join-Path $Base 'mine'
try {
    New-File "$Source\Tool\Tool.ps1" "`$ScriptVersion = '2.0.0'"
    New-File "$Source\Tool\same.txt" 'same'
    New-File "$Source\Tool\Tool.settings.example.psd1" 'new example'
    New-File "$Source\Tool\new.md" 'new'
    New-File "$Source\.gitignore" 'x'
    New-File "$Source\docs\plan.md" 'x'
    New-File "$Target\Tool\Tool.ps1" "`$ScriptVersion = '1.0.0'"
    New-File "$Target\Tool\same.txt" 'same'
    New-File "$Target\Tool\Tool.settings.example.psd1" 'my edit'
    New-File "$Target\Tool\users.txt" 'mine'

    Assert 'version is read from the script' ((Get-Versions $Target)['Tool\Tool.ps1'] -eq '1.0.0')

    $R = Copy-RepositoryFiles -Source $Source -Target $Target -Backup "$Target\_backup\t" -Preview $true
    Assert 'preview lists what would change' (($R.Changed -join ',') -eq 'Tool\Tool.ps1' -and ($R.Added -join ',') -eq 'Tool\new.md')
    Assert 'preview changes nothing' ((Get-Content -Raw "$Target\Tool\Tool.ps1") -like '*1.0.0*' -and -not (Test-Path "$Target\Tool\new.md"))

    $R = Copy-RepositoryFiles -Source $Source -Target $Target -Backup "$Target\_backup\t" -Preview $false
    Assert 'changed file is replaced' ((Get-Content -Raw "$Target\Tool\Tool.ps1") -like '*2.0.0*')
    Assert 'the old copy is kept in _backup' ((Get-Content -Raw "$Target\_backup\t\Tool\Tool.ps1") -like '*1.0.0*')
    Assert 'new file is added' (Test-Path "$Target\Tool\new.md")
    Assert 'an edited example file stays' ((Get-Content -Raw "$Target\Tool\Tool.settings.example.psd1") -eq 'my edit' -and ($R.Kept -join ',') -eq 'Tool\Tool.settings.example.psd1')
    Assert 'own files are not touched' ((Get-Content -Raw "$Target\Tool\users.txt") -eq 'mine')
    Assert 'git files and design notes are not copied' (-not (Test-Path "$Target\.gitignore") -and -not (Test-Path "$Target\docs"))
    Assert 'old copies do not count as scripts' (@((Get-Versions $Target).Keys).Count -eq 1)
}
finally { Remove-Item -LiteralPath $Base -Recurse -Force -ErrorAction SilentlyContinue }

if ($script:Failed) { Write-Host "$script:Failed check(s) failed"; exit 1 }
Write-Host 'All checks passed'
exit 0
