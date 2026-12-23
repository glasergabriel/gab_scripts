# One settings file for all scripts. Copy to gab_scripts.settings.psd1 (same
# folder) and fill in. The real file is not in git and Update-FromGitHub.ps1
# never touches it. Every key is optional. A parameter on the command line wins,
# then the script's own *.settings.psd1, then this file.
@{
    # InfraPortal address, for -Report
    PortalUrl      = 'http://portal.corp.example'

    # Mail, for -Debug
    MailTo         = 'you@example.com'         # one address, or @('a@example.com', 'b@example.com')
    MailSmtpServer = 'relay.corp.example'      # relay that accepts mail from this computer
    MailFrom       = 'scripts@corp.example'
    # MailPort     = 25
    # MailUseSsl   = $false

    # Staged-Reboot
    # DomainSuffix = '.corp.example'
    # SiteServer   = 'sccm01'
}
