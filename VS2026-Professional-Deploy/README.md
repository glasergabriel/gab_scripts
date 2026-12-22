# VS2026-Professional-Deploy

`Deploy-VS2026Professional.ps1` installs or updates Visual Studio 2026
Professional quietly from the network layout `\\vs\VS2026AIO`. Run it from PDQ
Deploy (Windows PowerShell 5.1, local admin).

Everything runs through the layout's own bootstrapper (`vs_professional.exe`,
else `vs_setup.exe`). It first updates the local Visual Studio Installer from
the layout's `vs_installer.opc` when needed.

| Computer | Command |
|----------|---------|
| No instance at the install path | install (no command word) |
| Instance already there | `update`, then `modify` (workloads) |

Parameters: `-CheckOnly` (checks only, changes nothing), `-LayoutPath`,
`-InstallPath`, `-MinFreeGB`.

**Without `-CheckOnly` a run ends** Visual Studio and build processes (unsaved
work is lost). Nothing is stopped or removed if the layout files are missing.

Exit codes: `0`, `3010` (restart needed) or `1641` = success; anything else =
failed. Add `3010` and `1641` to the success codes of the PDQ step.

Logs: `C:\Windows\Temp\VS_PDQ_Direct_Install.log`. On a failure also
`C:\Windows\Temp\VS_Diag_<ComputerName>_<Timestamp>.zip` with this log, the
`vswhere` output and the `dd_*.log` files of the run.

## Air-gapped computers

- Every installer command uses `--noWeb`.
- Missing root certificates are imported from `<layout>\certificates` into
  Local Machine\Root. `-CheckOnly` only reports them.
- Build or update the layout on a computer with internet, then copy the whole
  folder in.
- `Update-FromGitHub.ps1` needs internet: copy the script in by hand.

## Is it still working?

A quiet install shows no progress and can take a long time. In a second
window (PowerShell 5.1 as administrator):

```powershell
.\Get-VS2026InstallStatus.ps1              # two samples, 5 minutes apart
.\Get-VS2026InstallStatus.ps1 -Minutes 15  # slower, surer
```

Read-only. It compares CPU time, log size and free space, and ends with a
verdict: `WORKING`, `PROBABLY WORKING`, `NO ACTIVITY` or `NOT RUNNING`.
