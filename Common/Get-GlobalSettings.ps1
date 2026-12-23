# Adds the settings of gab_scripts.settings.psd1 (top folder, one file for all
# scripts) to a script's own settings. Dot-sourced by the scripts. A value in the
# script's own settings file wins. Keep this file pure ASCII.
function Add-GlobalSettings {
    param([hashtable]$Settings = @{})
    $merged = @{}
    $file = Join-Path $PSScriptRoot '..\gab_scripts.settings.psd1'
    if (Test-Path -LiteralPath $file) {
        try {
            $global = Import-PowerShellDataFile -LiteralPath $file -ErrorAction Stop
            foreach ($key in $global.Keys) { $merged[$key] = $global[$key] }
        } catch { Write-Warning "$file could not be read: $($_.Exception.Message)" }
    }
    if ($Settings) {
        foreach ($key in $Settings.Keys) { $merged[$key] = $Settings[$key] }
    }
    $merged
}
