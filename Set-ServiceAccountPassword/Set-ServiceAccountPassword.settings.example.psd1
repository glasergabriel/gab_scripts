# Copy to Set-ServiceAccountPassword.settings.psd1 (same folder) and fill in.
# Used only by -Debug: mails the debug bundle files at the end of a run.
# The real settings file is not committed to git.
@{
    MailSmtpServer = 'relay.corp.example'      # relay that accepts mail from this computer
    MailFrom       = 'passwords@corp.example'
    MailTo         = 'you@example.com'         # one address, or @('a@example.com', 'b@example.com')
    # MailPort     = 25
    # MailUseSsl   = $false
}
