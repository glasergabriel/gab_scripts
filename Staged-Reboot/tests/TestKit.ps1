# Shared helpers for the Staged-Reboot tests. Windows PowerShell 5.1, no Pester.
# Dot-source it: . "$PSScriptRoot\TestKit.ps1"

$ScriptUnderTest = Join-Path (Split-Path -Path $PSScriptRoot -Parent) 'Staged-Reboot.ps1'
if (-not (Get-Variable -Name TestResults -Scope Global -ErrorAction SilentlyContinue)) {
    $global:TestResults = [PSCustomObject]@{ Passed = 0; Failed = 0; Failures = (New-Object System.Collections.Generic.List[string]) }
}

function Assert-That {
    param([bool]$Condition, [string]$Name, [string]$Detail = '')
    if ($Condition) {
        $global:TestResults.Passed++
        Write-Host "  PASS  $Name" -ForegroundColor Green
    } else {
        $global:TestResults.Failed++
        $global:TestResults.Failures.Add($Name)
        Write-Host "  FAIL  $Name$(if ($Detail) { "  ($Detail)" })" -ForegroundColor Red
    }
}

# Source text of the named functions of the script, to dot-source in the
# caller's scope:  . ([scriptblock]::Create((Get-FunctionText 'A', 'B')))
function Get-FunctionText {
    param([string[]]$Name, [string]$Path = $ScriptUnderTest)
    $Ast = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$null, [ref]$null)
    $Found = @($Ast.FindAll({ $args[0] -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $Name -contains $args[0].Name }, $true))
    $Missing = @($Name | Where-Object { @($Found | ForEach-Object { $_.Name }) -notcontains $_ })
    if ($Missing.Count -gt 0) { throw "Functions not found in $Path`: $($Missing -join ', ')" }
    return (($Found | ForEach-Object { $_.Extent.Text }) -join "`r`n`r`n")
}

# Source text of a top-level assignment of the script ($Name = ...), e.g. a lookup table.
function Get-AssignmentText {
    param([string]$Variable, [string]$Path = $ScriptUnderTest)
    $Ast = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$null, [ref]$null)
    $A = $Ast.EndBlock.Statements | Where-Object { $_ -is [System.Management.Automation.Language.AssignmentStatementAst] -and $_.Left.Extent.Text -eq "`$$Variable" } | Select-Object -First 1
    if (-not $A) { throw "Assignment `$$Variable not found in $Path" }
    return $A.Extent.Text
}

function New-TestDir {
    param([string]$Name)
    $Dir = Join-Path ([System.IO.Path]::GetTempPath()) "StagedRebootTests\$Name-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
    $null = New-Item -Path $Dir -ItemType Directory -Force
    return $Dir
}
