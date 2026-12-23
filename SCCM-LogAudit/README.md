# SCCM log audit

A read-only health check of a Configuration Manager site server from its logs:
services, the main site logs, the logs with the most errors (with their most
frequent messages) and inboxes holding many files, with the age of their files
and the change since the previous run (saved in
`Get-SccmLogAudit.previous.json` next to the script).

Run it on the site server in an elevated 64-bit Windows PowerShell:

```powershell
.\Get-SccmLogAudit.ps1 -Since '2026-12-23 14:40'
```

Without `-Since` it covers the last 2 hours (`-Hours`). Use `-Since` after a fix,
so that errors from before it are not counted.

CMTrace-format logs mark errors. The other site logs do not, so there an "error"
is a line with a word such as `error` or `failed`: read the message before acting.

## Mail the report (`-Debug`)

```powershell
.\Get-SccmLogAudit.ps1 -Debug
```

Copy `Get-SccmLogAudit.settings.example.psd1` to
`Get-SccmLogAudit.settings.psd1` and edit it, or pass `-MailTo` (and
`-SmtpServer`, default `email`). The mail has names, addresses, paths and URLs replaced by placeholders such as
`<computer-1>`; the console shows the real ones.
