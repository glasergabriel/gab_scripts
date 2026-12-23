# Removes company data from a script's debug mail text. Dot-sourced by the
# scripts; used on the mail only, the console keeps the real names.
# Masks what it is told about (Known) and what looks like a name, address or
# path. A company word written plainly in a log message, and not in Known,
# is not recognized.

# The names this computer knows about itself, plus the script's own (name -> kind)
function Get-DebugKnownNames {
    param([hashtable]$Extra = @{})
    $names = @{}
    $found = @{ computer = @($env:COMPUTERNAME); user = @($env:USERNAME); domain = @($env:USERDOMAIN, $env:USERDNSDOMAIN) }
    try {
        $system = Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction Stop
        if ($system.PartOfDomain) { $found.domain += $system.Domain }
    } catch { Write-Verbose "No computer system information: $($_.Exception.Message)" }
    $windows = Get-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction SilentlyContinue
    $found.company = @($windows.RegisteredOrganization)
    foreach ($kind in $found.Keys) {
        foreach ($name in $found[$kind]) { if ($name) { $names[$name] = $kind } }
    }
    foreach ($name in $Extra.Keys) { if ($name) { $names[$name] = $Extra[$name] } }
    $names
}

function Protect-DebugText {
    param([string]$Text, [hashtable]$Known = @{})
    if (-not $Text) { return '' }

    $state = @{ Tokens = @{}; Count = @{} }
    # One placeholder per value, so the same server can still be followed
    $token = {
        param($Kind, $Value)
        $key = "$Kind|$($Value.ToLowerInvariant())"
        if (-not $state.Tokens.ContainsKey($key)) {
            $state.Count[$Kind] = 1 + [int]$state.Count[$Kind]
            $state.Tokens[$key] = "<$Kind-$($state.Count[$Kind])>"
        }
        $state.Tokens[$key]
    }
    $swap = {
        param($Text, $Pattern, $Kind)
        [regex]::Replace($Text, $Pattern, [Text.RegularExpressions.MatchEvaluator] { param($m) & $token $Kind $m.Value })
    }

    # Certificate subjects and AD distinguished names
    $part = '(?:CN|OU|DC|O|L|S|ST|C|E)=(?:"[^"\r\n]*"|[^,\r\n"()]+)'
    $Text = & $swap $Text "(?<![A-Za-z0-9])(?=(?:CN|OU|DC|O)=)$part(?:,\s*$part)*" 'dn'
    $Text = & $swap $Text '(?i)\b(?:https?|ldaps?|ftp|file)://[^\s"''<>\)\]]+' 'url'
    $Text = & $swap $Text '\b[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+\b' 'mail'
    # Paths, which may hold spaces; the name of a log or program file stays
    $end = '"''<>|;:*?\r\n,()'
    $Text = [regex]::Replace($Text, "(?:\\\\(?=[A-Za-z0-9])|(?<![A-Za-z])[A-Za-z]:\\)[^$end]*[^$end\s]", [Text.RegularExpressions.MatchEvaluator] {
            param($m)
            if ($m.Value -match '^(.*)\\([A-Za-z0-9_.-]+\.(?:log|lo_|ps1|psd1|exe|dll|mdf|ldf))$') { "$(& $token 'path' $Matches[1])\$($Matches[2])" }
            else { & $token 'path' $m.Value }
        })
    # DOMAIN\user and SERVER\INSTANCE, but not registry paths or built-in accounts
    $Text = & $swap $Text '(?<![\\:A-Za-z0-9_.$-])(?!(?:NT )?(?:AUTHORITY|SERVICE)\\|BUILTIN\\|HKLM\\|HKCU\\)[A-Za-z0-9_.-]+\\[A-Za-z0-9_.$-]*[A-Za-z0-9_$]' 'account'
    $Text = & $swap $Text '\bS-1-5-21(?:-\d+)+' 'sid'
    $Text = & $swap $Text '(?i)\b[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\b' 'guid'
    $Text = & $swap $Text '(?i)\b[0-9a-f]{40}\b' 'thumbprint'
    $Text = & $swap $Text '(?i)(?<=Serial Number: *)[0-9a-f]{8,}' 'serial'
    # Card and key container names (certutil -scinfo) can hold the company or user
    $Text = & $swap $Text '(?i)(?<=(?:\bCard|\bcontainer(?: name)?) *[:=] *)[^\s<][^\r\n]*' 'card'

    # Known names, longest first, with any DNS suffix after them
    $plain = 'SYSTEM', 'Administrator', 'WORKGROUP', 'User', 'MSSQLSERVER'
    foreach ($name in $Known.Keys | Sort-Object -Property Length -Descending) {
        if ($name.Length -lt 2 -or $plain -contains $name) { continue }
        $pattern = '(?i)(?<![A-Za-z0-9])' + [regex]::Escape($name) + '\$?(?:\.[A-Za-z0-9-]+)*(?![A-Za-z0-9])'
        $Text = & $swap $Text $pattern $Known[$name]
    }

    # Computers the script knows nothing about, as site logs name them: the word
    # after "Machine" (a name has a digit or is in capitals), and words shaped
    # like PC110-523 or ABC123XY
    $Text = & $swap $Text '(?<=(?i:\bmachine) )(?=[A-Za-z0-9-]*\d|[A-Z0-9-]{3,}\b)[A-Za-z0-9][A-Za-z0-9-]*[A-Za-z0-9]' 'computer'
    $Text = & $swap $Text '(?<![A-Za-z0-9_-])(?!KB|SHA|UTF|AES|TLS|RSA)[A-Z]{2,}\d{3}[A-Z0-9]*(?:-\d+)*(?![A-Za-z0-9_-])' 'computer'

    # IP addresses; a version between two "|" is not one
    $Text = & $swap $Text '(?<![\d.])(?<!\| )(?:(?:25[0-5]|2[0-4]\d|1?\d?\d)\.){3}(?:25[0-5]|2[0-4]\d|1?\d?\d)(?![\d.])(?! \|)' 'ip'
    $Text = [regex]::Replace($Text, '(?i)(?<![0-9a-f:])(?:[0-9a-f]{0,4}:){2,7}[0-9a-f]{0,4}(?:%\d+)?(?![0-9a-f:])', [Text.RegularExpressions.MatchEvaluator] {
            param($m)
            $address = $null
            if ($m.Value -match '::|(:[^:]*){3}' -and $m.Value -match '[0-9a-f]' -and
                [Net.IPAddress]::TryParse(($m.Value -replace '%\d+$'), [ref]$address)) { & $token 'ip' $m.Value } else { $m.Value }
        })

    # Any other DNS name (server.company.tld); file names and .NET names are not
    $Text = [regex]::Replace($Text, '(?<![A-Za-z0-9_.<-])(?:[A-Za-z0-9_-]+\.)+[A-Za-z]{2,24}(?![A-Za-z0-9_-])', [Text.RegularExpressions.MatchEvaluator] {
            param($m)
            if ($m.Value -match '(?i)^(System|Microsoft|Windows|dbo|sys)\.|\.(log|lo_|exe|dll|ps1|psd1|psm1|json|xml|txt|csv|mdf|ldf|bak|config|inf|mof|msi|cab|box|sys|cmd|bat|vbs)$') { $m.Value }
            else { & $token 'host' $m.Value }
        })

    # Quoted text in log messages: package, collection, login and file names
    $Text = [regex]::Replace($Text, '(?<![A-Za-z0-9])([''"])(?!\s)([^''"\r\n]+)(?<!\s)\1(?![A-Za-z0-9])', [Text.RegularExpressions.MatchEvaluator] {
            param($m)
            $quote = $m.Groups[1].Value
            if ($m.Groups[2].Value -match '^<[a-z]+-\d+>$') { $m.Value }
            else { $quote + (& $token 'text' $m.Groups[2].Value) + $quote }
        })
    $Text
}
