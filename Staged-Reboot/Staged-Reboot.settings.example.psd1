# Staged-Reboot.settings.example.psd1
#
# Copy this file to Staged-Reboot.settings.psd1 in the same folder as the
# scripts (C:\Scripts\stage-reboot) and put in your real values:
#
#   Copy-Item .\Staged-Reboot.settings.example.psd1 .\Staged-Reboot.settings.psd1
#   notepad .\Staged-Reboot.settings.psd1
#   Import-PowerShellDataFile .\Staged-Reboot.settings.psd1    # check: no error
#
# Staged-Reboot.settings.psd1 is LOCAL: it is in .gitignore and must never be
# committed (public repository). No passwords here - the SQL account stays in
# its Export-Clixml file (-SqlCredentialFile).
#
# Every key is optional. A parameter given on the command line always wins
# over this file. Every value needs quotes ('...'), except numbers and
# $true / $false. Lines starting with # are ignored.
@{
    # --------------------------------------------------------------------
    # Servers
    # --------------------------------------------------------------------

    # AD DNS domain of the servers (leading dot optional). Added to short
    # names in the CSV and masked as <domain> in the debug bundle.
    # Read by: Staged-Reboot.ps1 (-DomainSuffix), Invoke-TestPlan.ps1.
    # Left out: names are used as written and the domain is not masked (WARN).
    DomainSuffix = '.corp.example'

    # --------------------------------------------------------------------
    # SCCM and the expected builds file
    # --------------------------------------------------------------------

    # SCCM server with the SMS Provider (usually the primary site server).
    # Read by: Update-ExpectedBuilds.ps1 (-SiteServer), Invoke-TestPlan.ps1
    # (test D1). Left out: Update-ExpectedBuilds.ps1 needs -SiteServer and
    # Invoke-TestPlan.ps1 skips D1.
    SiteServer = 'sccm01'

    # The expected builds file: Update-ExpectedBuilds.ps1 writes it here
    # (-OutputPath), Staged-Reboot.ps1 reads it from here (-ExpectedBuildsPath).
    # If the file does not exist, Staged-Reboot.ps1 stops before any change.
    # Left out: expected_builds.csv next to the scripts.
    # ExpectedBuildsPath = 'C:\Scripts\stage-reboot\expected_builds.csv'

    # --------------------------------------------------------------------
    # Mail: Staged-Reboot.ps1 -Debug (the debug bundle files, only when the
    # leak check is CLEAN) and the Invoke-TestPlan.ps1 report.
    # Left out: no mail, one line on the console; the run is not affected.
    # --------------------------------------------------------------------

    MailSmtpServer = 'relay.corp.example'           # internal relay that accepts mail from this host
    MailFrom       = 'staged-reboot@corp.example'
    MailTo         = 'you@example.com'              # one address, or @('a@example.com', 'b@example.com')
    # MailPort     = 25                             # default 25
    # MailUseSsl   = $false                         # default $false
}
