# SCCM SQL check

Use when Configuration Manager logs (`smsexec.log`, `sitecomp.log`,
`CMUpdate.log`) show `Failed to connect to the SQL Server`.

`Get-SccmSqlCheck.ps1` is read-only. Run it on the site server in an elevated
64-bit Windows PowerShell:

```powershell
.\Get-SccmSqlCheck.ps1
```

It prints the site's SQL server and database (from the registry), the local SQL
and SMS services, and the result of one connection attempt.

The connection uses your account and the .NET SqlClient, while the site uses its
own account and driver. `Connected OK` therefore does not rule out a permission,
driver or certificate problem; check the SQL Server `ERRORLOG` next.
