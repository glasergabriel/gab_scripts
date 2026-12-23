# SCCM SQL check

Use when Configuration Manager logs (`smsexec.log`, `sitecomp.log`,
`CMUpdate.log`) show `Failed to connect to the SQL Server`.

`Get-SccmSqlCheck.ps1` is read-only. Run it on the site server in an elevated
64-bit Windows PowerShell:

```powershell
.\Get-SccmSqlCheck.ps1
```

It prints the site's SQL server and database (from the registry), the local SQL
and SMS services, the result of one connection attempt, the latest SQL lines of
`smsexec.log` and, when SQL Server is on the same computer, the latest login,
SSPI, certificate, encryption and error lines of its `ERRORLOG`.

In the `ERRORLOG`, `Login failed` or `SSPI` points to the site server's computer
account, its SQL permissions or Kerberos (SPNs); `certificate` or `encrypt`
points to the SQL certificate and the newer drivers the site uses.

It lists the installed SQL Server drivers with their install dates, to spot one
that changed just before the failures started.

Last come connections with the site's drivers (ODBC 18, MSOLEDBSQL 19) and the
certificate named in the `ERRORLOG`. If a driver fails with
`trust any certificate = No` and connects with `Yes`, the certificate is the
problem: it is not trusted here, expired, or does not carry the server's name.

## Test the site's account (`-AsSystem`)

```powershell
.\Get-SccmSqlCheck.ps1 -AsSystem
```

After its normal checks, the script runs them again as `SYSTEM`, the account of
the site services, through a temporary scheduled task that it removes
afterwards. A connection that works for you and fails here points to that
account: its SQL login and permissions, or Kerberos.

## Mail the result (`-Debug`)

```powershell
.\Get-SccmSqlCheck.ps1 -Debug
```

This adds the PowerShell version and the full connection error to the output and
mails all of it when the script ends. The mail has names, addresses, paths and URLs replaced by placeholders such as
`<computer-1>`; the console shows the real ones.

Set the address once: copy `Get-SccmSqlCheck.settings.example.psd1` to
`Get-SccmSqlCheck.settings.psd1` and edit it, or pass `-MailTo` (and
`-SmtpServer`, default `email`).

## Limits

The connection uses your account and the .NET SqlClient, while the site uses its
own account and driver. `Connected OK` therefore does not rule out a permission,
driver or certificate problem; read the two log sections.
